@preconcurrency import AVFoundation
import ImageIO
import LinkProtocol
import os

enum CameraControllerError: LocalizedError {
    case noCamera
    case configuration(String)
    case notRunning
    case unsupported(String)
    case captureFailed(String)

    var errorDescription: String? {
        switch self {
        case .noCamera: "No back wide-angle camera on this device."
        case .configuration(let s): "Camera configuration failed: \(s)"
        case .notRunning: "The camera is not running."
        case .unsupported(let s): "Not supported on this iPhone: \(s)"
        case .captureFailed(let s): "Capture failed: \(s)"
        }
    }
}

/// Owns the AVCaptureSession. Everything touching the session, device or outputs runs on
/// `sessionQueue`; video samples arrive on `videoQueue`.
///
/// Anti-flicker choices (plan §4): one physical lens (`builtInWideAngleCamera`, never a virtual
/// multi-camera device), `photoQualityPrioritization = .speed` (no multi-frame fusion whose
/// tone varies per shot), video HDR / auto video HDR off, geometric distortion correction off,
/// global tone mapping off, low-light boost off, face-driven AE/AF off, video stabilisation off
/// (so preview framing equals photo framing).
///
/// Orientation: both the preview stream and the photos use the sensor's native landscape
/// orientation (rotation angle 0), so a captured frame always lines up with the live stream
/// for onion skinning. Rotation, if any, is the Mac's job.
final class CameraController: NSObject, @unchecked Sendable {
    enum State: Sendable, Equatable {
        case idle
        case running
        case interrupted(String)
        case failed(String)
    }

    let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "dev.impossible.stillframe.camera.session")
    private let videoQueue = DispatchQueue(label: "dev.impossible.stillframe.camera.video", qos: .userInteractive)
    private let photoOutput = AVCapturePhotoOutput()
    private let videoOutput = AVCaptureVideoDataOutput()
    private let identity: DeviceIdentity

    // sessionQueue state
    private var device: AVCaptureDevice?
    private var isConfigured = false
    private var configurationError: String?
    private var report: CapabilityReport?
    private var wantsRunning = false
    private var inFlight: [Int64: PhotoCaptureProcessor] = [:]
    private var observations: [NSKeyValueObservation] = []
    private var notificationTokens: [NSObjectProtocol] = []
    private var settingsTimer: DispatchSourceTimer?
    private var settingsTick = 0
    private let settingsDirty = OSAllocatedUnfairLock(initialState: true)

    /// Set once before `start()`. Called on the video queue.
    var onVideoSample: (@Sendable (CMSampleBuffer) -> Void)?
    /// ~4 Hz while adjusting or changing, ~1 Hz otherwise. Called on the session queue.
    var onSettings: (@Sendable (CameraSettings) -> Void)?
    /// Called on the session queue.
    var onStateChange: (@Sendable (State) -> Void)?
    /// Called on the session queue after the first successful configuration.
    var onConfigured: (@Sendable (CapabilityReport) -> Void)?

    init(identity: DeviceIdentity) {
        self.identity = identity
        super.init()
    }

    private let publishedDeviceLock = NSLock()
    private var publishedDevice: AVCaptureDevice?
    /// The active capture device, once configured (used by the on-phone preview for rotation).
    var videoDevice: AVCaptureDevice? { publishedDeviceLock.withLock { publishedDevice } }

    // MARK: - Lifecycle

    func start() {
        sessionQueue.async {
            self.wantsRunning = true
            if !self.isConfigured {
                do {
                    try self.configure()
                } catch {
                    let message = error.localizedDescription
                    self.configurationError = message
                    self.onStateChange?(.failed(message))
                    return
                }
            }
            if !self.session.isRunning {
                self.session.startRunning()
            }
            self.onStateChange?(self.session.isRunning ? .running : .failed("The capture session did not start."))
        }
    }

    func stop() {
        sessionQueue.async {
            self.wantsRunning = false
            if self.session.isRunning { self.session.stopRunning() }
            self.onStateChange?(.idle)
        }
    }

    /// The capability report. Before configuration (e.g. permission not granted yet) this is an
    /// empty report whose probes explain why.
    func capabilityReport() async -> CapabilityReport {
        await withCheckedContinuation { continuation in
            sessionQueue.async {
                if let report = self.report {
                    continuation.resume(returning: report)
                } else {
                    let reason = self.configurationError ?? "camera not configured (permission pending or denied)"
                    continuation.resume(returning: CapabilityReport(
                        sourceKind: "companion", deviceName: self.identity.name,
                        deviceModel: self.identity.model, osVersion: self.identity.osVersion,
                        capabilities: .none, probes: ["error": reason]
                    ))
                }
            }
        }
    }

    func currentSettings() async -> CameraSettings {
        await withCheckedContinuation { continuation in
            sessionQueue.async { continuation.resume(returning: self.snapshotSettings()) }
        }
    }

    // MARK: - Configuration

    private func configure() throws {
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) else {
            throw CameraControllerError.noCamera
        }
        guard let format = Self.chooseFormat(for: device) else {
            throw CameraControllerError.configuration("no 8-bit format with 30 fps video")
        }

        session.beginConfiguration()
        var committed = false
        defer { if !committed { session.commitConfiguration() } }

        session.sessionPreset = .inputPriority
        let input: AVCaptureDeviceInput
        do { input = try AVCaptureDeviceInput(device: device) } catch {
            throw CameraControllerError.configuration(error.localizedDescription)
        }
        guard session.canAddInput(input) else { throw CameraControllerError.configuration("cannot add camera input") }
        session.addInput(input)

        guard session.canAddOutput(photoOutput) else { throw CameraControllerError.configuration("cannot add photo output") }
        session.addOutput(photoOutput)

        let subType = CMFormatDescriptionGetMediaSubType(format.formatDescription)
        videoOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: subType]
        videoOutput.alwaysDiscardsLateVideoFrames = true
        videoOutput.setSampleBufferDelegate(self, queue: videoQueue)
        guard session.canAddOutput(videoOutput) else { throw CameraControllerError.configuration("cannot add video output") }
        session.addOutput(videoOutput)

        do {
            try device.lockForConfiguration()
        } catch {
            throw CameraControllerError.configuration("lockForConfiguration: \(error.localizedDescription)")
        }
        device.activeFormat = format
        device.activeVideoMinFrameDuration = CMTime(value: 1, timescale: 30)
        device.automaticallyAdjustsVideoHDREnabled = false
        if format.isVideoHDRSupported { device.isVideoHDREnabled = false }
        if device.isGeometricDistortionCorrectionSupported { device.isGeometricDistortionCorrectionEnabled = false }
        if format.isGlobalToneMappingSupported { device.isGlobalToneMappingEnabled = false }
        if device.isLowLightBoostSupported { device.automaticallyEnablesLowLightBoostWhenAvailable = false }
        device.isSubjectAreaChangeMonitoringEnabled = false
        device.automaticallyAdjustsFaceDrivenAutoExposureEnabled = false
        device.isFaceDrivenAutoExposureEnabled = false
        device.automaticallyAdjustsFaceDrivenAutoFocusEnabled = false
        device.isFaceDrivenAutoFocusEnabled = false
        if device.isFocusModeSupported(.continuousAutoFocus) { device.focusMode = .continuousAutoFocus }
        if device.isExposureModeSupported(.continuousAutoExposure) { device.exposureMode = .continuousAutoExposure }
        if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) { device.whiteBalanceMode = .continuousAutoWhiteBalance }
        device.unlockForConfiguration()

        photoOutput.maxPhotoQualityPrioritization = .quality
        if photoOutput.isContentAwareDistortionCorrectionSupported { photoOutput.isContentAwareDistortionCorrectionEnabled = false }
        if photoOutput.isFastCapturePrioritizationSupported { photoOutput.isFastCapturePrioritizationEnabled = false }
        if photoOutput.isAutoDeferredPhotoDeliverySupported { photoOutput.isAutoDeferredPhotoDeliveryEnabled = false }

        for connection in [videoOutput.connection(with: .video), photoOutput.connection(with: .video)].compactMap({ $0 }) {
            if connection.isVideoRotationAngleSupported(0) { connection.videoRotationAngle = 0 }
        }
        if let videoConnection = videoOutput.connection(with: .video), videoConnection.isVideoStabilizationSupported {
            videoConnection.preferredVideoStabilizationMode = .off
        }

        session.commitConfiguration()
        committed = true

        // After commit, so the output already reflects the active format.
        if let maxDims = Self.largest(format.supportedMaxPhotoDimensions) {
            photoOutput.maxPhotoDimensions = maxDims
        }

        self.device = device
        publishedDeviceLock.withLock { publishedDevice = device }
        isConfigured = true
        configurationError = nil
        observe(device)
        startSettingsTimer()
        let report = makeReport(device: device)
        self.report = report
        onConfigured?(report)
    }

    /// Prefers, in order: the largest still the sensor can deliver; video whose aspect matches
    /// that still; video closest to 1920 px on the long edge; full-range; not binned.
    static func chooseFormat(for device: AVCaptureDevice) -> AVCaptureDevice.Format? {
        struct Scored { let format: AVCaptureDevice.Format; let key: [Int] }
        let scored: [Scored] = device.formats.compactMap { format in
            let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            let subType = CMFormatDescriptionGetMediaSubType(format.formatDescription)
            let fullRange = subType == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            let videoRange = subType == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            guard fullRange || videoRange else { return nil }
            guard min(dims.width, dims.height) >= 720 else { return nil }
            guard format.videoSupportedFrameRateRanges.contains(where: { $0.minFrameRate <= 30 && $0.maxFrameRate >= 30 }) else { return nil }
            guard let photo = largest(format.supportedMaxPhotoDimensions) else { return nil }
            let photoArea = Int(photo.width) * Int(photo.height)
            let photoAspect = Double(photo.width) / Double(photo.height)
            let videoAspect = Double(dims.width) / Double(dims.height)
            let aspectMatch = abs(photoAspect - videoAspect) < 0.01 ? 1 : 0
            let longEdge = Int(max(dims.width, dims.height))
            let sizePenalty = longEdge >= 1920 ? longEdge - 1920 : (1920 - longEdge) * 4
            return Scored(format: format, key: [photoArea, aspectMatch, -sizePenalty, fullRange ? 1 : 0, format.isVideoBinned ? 0 : 1])
        }
        return scored.max { $0.key.lexicographicallyPrecedes($1.key) }?.format
    }

    static func largest(_ dims: [CMVideoDimensions]) -> CMVideoDimensions? {
        dims.max { Int($0.width) * Int($0.height) < Int($1.width) * Int($1.height) }
    }

    // MARK: - Observation

    private func observe(_ device: AVCaptureDevice) {
        let markDirty: @Sendable () -> Void = { [settingsDirty] in settingsDirty.withLock { $0 = true } }
        observations = [
            device.observe(\.iso) { _, _ in markDirty() },
            device.observe(\.exposureDuration) { _, _ in markDirty() },
            device.observe(\.lensPosition) { _, _ in markDirty() },
            device.observe(\.deviceWhiteBalanceGains) { _, _ in markDirty() },
            device.observe(\.exposureMode) { _, _ in markDirty() },
            device.observe(\.focusMode) { _, _ in markDirty() },
            device.observe(\.whiteBalanceMode) { _, _ in markDirty() },
        ]

        let center = NotificationCenter.default
        notificationTokens.append(center.addObserver(forName: AVCaptureSession.wasInterruptedNotification, object: session, queue: nil) { [weak self] note in
            let raw = (note.userInfo?[AVCaptureSessionInterruptionReasonKey] as? NSNumber)?.intValue
            let reason = raw.flatMap(AVCaptureSession.InterruptionReason.init(rawValue:))
            self?.onStateChange?(.interrupted(Self.describe(reason)))
        })
        notificationTokens.append(center.addObserver(forName: AVCaptureSession.interruptionEndedNotification, object: session, queue: nil) { [weak self] _ in
            guard let self else { return }
            self.sessionQueue.async { self.onStateChange?(self.session.isRunning ? .running : .idle) }
        })
        notificationTokens.append(center.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil) { [weak self] note in
            let error = note.userInfo?[AVCaptureSessionErrorKey] as? AVError
            guard let self else { return }
            self.sessionQueue.async {
                if error?.code == .mediaServicesWereReset, self.wantsRunning {
                    self.session.startRunning()
                    self.onStateChange?(self.session.isRunning ? .running : .failed("Media services were reset."))
                } else {
                    self.onStateChange?(.failed(error?.localizedDescription ?? "Camera runtime error"))
                }
            }
        })
    }

    private static func describe(_ reason: AVCaptureSession.InterruptionReason?) -> String {
        switch reason {
        case .videoDeviceNotAvailableInBackground: "Camera paused while in the background"
        case .audioDeviceInUseByAnotherClient, .videoDeviceInUseByAnotherClient: "Camera in use by another app"
        case .videoDeviceNotAvailableWithMultipleForegroundApps: "Camera unavailable with multiple apps on screen"
        case .videoDeviceNotAvailableDueToSystemPressure: "Camera paused: device too hot"
        default: "Camera interrupted"
        }
    }

    private func startSettingsTimer() {
        let timer = DispatchSource.makeTimerSource(queue: sessionQueue)
        timer.schedule(deadline: .now() + 0.25, repeating: 0.25)
        timer.setEventHandler { [weak self] in self?.settingsTimerFired() }
        timer.resume()
        settingsTimer = timer
    }

    private func settingsTimerFired() {
        guard let device, session.isRunning else { return }
        settingsTick += 1
        let dirty = settingsDirty.withLock { value -> Bool in
            defer { value = false }
            return value
        }
        let adjusting = device.isAdjustingExposure || device.isAdjustingFocus || device.isAdjustingWhiteBalance
        if dirty || adjusting || settingsTick % 4 == 0 {
            onSettings?(snapshotSettings())
        }
    }

    // MARK: - Settings snapshot

    private func snapshotSettings() -> CameraSettings {
        guard let device else { return CameraSettings() }
        let temperatureTint = device.temperatureAndTintValues(for: device.deviceWhiteBalanceGains)
        return CameraSettings(
            iso: Double(device.iso),
            shutterSeconds: device.exposureDuration.seconds,
            lensPosition: Double(device.lensPosition),
            whiteBalanceTemperature: Double(temperatureTint.temperature),
            whiteBalanceTint: Double(temperatureTint.tint),
            exposureBias: Double(device.exposureTargetBias),
            locked: lockedProperties(device),
            isAdjusting: device.isAdjustingExposure || device.isAdjustingFocus || device.isAdjustingWhiteBalance
        )
    }

    private func lockedProperties(_ device: AVCaptureDevice) -> Set<CameraProperty> {
        var locked = Set<CameraProperty>()
        if device.exposureMode == .custom || device.exposureMode == .locked {
            locked.formUnion([.exposure, .iso, .shutter])
        }
        if device.focusMode == .locked { locked.insert(.focus) }
        if device.whiteBalanceMode == .locked { locked.insert(.whiteBalance) }
        return locked
    }

    // MARK: - Manual controls

    static let whiteBalanceTemperatureRange = ControlRange(min: 2500, max: 9000)
    static let whiteBalanceTintRange = ControlRange(min: -150, max: 150)

    func apply(_ request: CameraControlRequest) async -> ControlResult {
        await withCheckedContinuation { continuation in
            sessionQueue.async { continuation.resume(returning: self.applyOnQueue(request)) }
        }
    }

    private func applyOnQueue(_ request: CameraControlRequest) -> ControlResult {
        var rejected: [String: String] = [:]
        guard let device else {
            return ControlResult(rejected: ["camera": configurationError ?? "camera not configured"], settings: CameraSettings())
        }
        do {
            try device.lockForConfiguration()
        } catch {
            return ControlResult(rejected: ["camera": "lockForConfiguration failed: \(error.localizedDescription)"], settings: snapshotSettings())
        }
        defer { device.unlockForConfiguration() }
        let format = device.activeFormat

        // 1. Release first, so a request can unlock and re-set in one go.
        var exposureUnlocked = false
        for property in request.unlock.sorted(by: { $0.rawValue < $1.rawValue }) {
            switch property {
            case .exposure, .iso, .shutter:
                guard !exposureUnlocked else { continue }
                if device.isExposureModeSupported(.continuousAutoExposure) {
                    device.exposureMode = .continuousAutoExposure
                    exposureUnlocked = true
                } else {
                    rejected[property.rawValue] = "continuous auto exposure not supported"
                }
            case .focus:
                if device.isFocusModeSupported(.continuousAutoFocus) {
                    device.focusMode = .continuousAutoFocus
                } else {
                    rejected[property.rawValue] = "continuous autofocus not supported"
                }
            case .whiteBalance:
                if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
                    device.whiteBalanceMode = .continuousAutoWhiteBalance
                } else {
                    rejected[property.rawValue] = "continuous auto white balance not supported"
                }
            }
        }

        // 2. Numeric values (each implies a lock of that property).
        let setsExposure = request.iso != nil || request.shutterSeconds != nil
        if setsExposure {
            if device.isExposureModeSupported(.custom) {
                let isoRange = ControlRange(min: Double(format.minISO), max: Double(format.maxISO))
                let shutterRange = ControlRange(min: format.minExposureDuration.seconds, max: format.maxExposureDuration.seconds)
                let iso = isoRange.clamp(request.iso ?? Double(device.iso))
                let seconds = shutterRange.clamp(request.shutterSeconds ?? device.exposureDuration.seconds)
                device.setExposureModeCustom(
                    duration: CMTime(seconds: seconds, preferredTimescale: 1_000_000_000),
                    iso: Float(iso), completionHandler: nil
                )
            } else {
                if request.iso != nil { rejected[CameraProperty.iso.rawValue] = "custom exposure not supported" }
                if request.shutterSeconds != nil { rejected[CameraProperty.shutter.rawValue] = "custom exposure not supported" }
            }
        }

        if let bias = request.exposureBias {
            if device.exposureMode == .custom && !request.unlock.contains(.exposure) {
                rejected["exposureBias"] = "no effect while exposure is manual (custom ISO/shutter)"
            } else {
                let range = ControlRange(min: Double(device.minExposureTargetBias), max: Double(device.maxExposureTargetBias))
                device.setExposureTargetBias(Float(range.clamp(bias)), completionHandler: nil)
            }
        }

        if let lens = request.lensPosition {
            if device.isLockingFocusWithCustomLensPositionSupported && device.isFocusModeSupported(.locked) {
                device.setFocusModeLocked(lensPosition: Float(ControlRange(min: 0, max: 1).clamp(lens)), completionHandler: nil)
            } else {
                rejected["lensPosition"] = "locking focus at a custom lens position not supported"
            }
        }

        let setsWhiteBalance = request.whiteBalanceTemperature != nil || request.whiteBalanceTint != nil
        if setsWhiteBalance {
            if device.isLockingWhiteBalanceWithCustomDeviceGainsSupported {
                let current = device.temperatureAndTintValues(for: device.deviceWhiteBalanceGains)
                let values = AVCaptureDevice.WhiteBalanceTemperatureAndTintValues(
                    temperature: Float(Self.whiteBalanceTemperatureRange.clamp(request.whiteBalanceTemperature ?? Double(current.temperature))),
                    tint: Float(Self.whiteBalanceTintRange.clamp(request.whiteBalanceTint ?? Double(current.tint)))
                )
                let gains = Self.clamp(device.deviceWhiteBalanceGains(for: values), max: device.maxWhiteBalanceGain)
                device.setWhiteBalanceModeLocked(with: gains, completionHandler: nil)
            } else {
                rejected["whiteBalance"] = "custom white balance gains not supported"
            }
        }

        // 3. Freeze-at-current locks for properties not set numerically above.
        var exposureLocked = setsExposure
        for property in request.lock.sorted(by: { $0.rawValue < $1.rawValue }) {
            switch property {
            case .exposure, .iso, .shutter:
                guard !exposureLocked else { continue }
                if device.isExposureModeSupported(.custom) {
                    device.setExposureModeCustom(duration: AVCaptureDevice.currentExposureDuration,
                                                 iso: AVCaptureDevice.currentISO, completionHandler: nil)
                    exposureLocked = true
                } else if device.isExposureModeSupported(.locked) {
                    device.exposureMode = .locked
                    exposureLocked = true
                } else {
                    rejected[property.rawValue] = "exposure lock not supported"
                }
            case .focus:
                guard request.lensPosition == nil else { continue }
                if device.isFocusModeSupported(.locked) {
                    device.focusMode = .locked
                } else {
                    rejected[property.rawValue] = "focus lock not supported"
                }
            case .whiteBalance:
                guard !setsWhiteBalance else { continue }
                if device.isWhiteBalanceModeSupported(.locked) {
                    device.whiteBalanceMode = .locked
                } else {
                    rejected[property.rawValue] = "white balance lock not supported"
                }
            }
        }

        settingsDirty.withLock { $0 = true }
        return ControlResult(rejected: rejected, settings: snapshotSettings())
    }

    private static func clamp(_ gains: AVCaptureDevice.WhiteBalanceGains, max: Float) -> AVCaptureDevice.WhiteBalanceGains {
        var g = gains
        g.redGain = Swift.min(Swift.max(g.redGain, 1), max)
        g.greenGain = Swift.min(Swift.max(g.greenGain, 1), max)
        g.blueGain = Swift.min(Swift.max(g.blueGain, 1), max)
        return g
    }

    // MARK: - Capture

    func capture(_ request: CaptureRequest) async throws -> CapturedStill {
        try await withCheckedThrowingContinuation { continuation in
            sessionQueue.async {
                self.startCapture(request) { continuation.resume(with: $0) }
            }
        }
    }

    private func startCapture(_ request: CaptureRequest, completion: @escaping @Sendable (Result<CapturedStill, Error>) -> Void) {
        guard isConfigured, let device, session.isRunning else {
            completion(.failure(CameraControllerError.notRunning))
            return
        }
        let settings: AVCapturePhotoSettings
        switch request.format {
        case .heic:
            guard photoOutput.availablePhotoCodecTypes.contains(.hevc) else {
                completion(.failure(CameraControllerError.unsupported("HEIC (HEVC photo codec)")))
                return
            }
            settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.hevc])
        case .jpeg:
            settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.jpeg])
        case .proRAW:
            guard photoOutput.isAppleProRAWSupported else {
                completion(.failure(CameraControllerError.unsupported("Apple ProRAW")))
                return
            }
            if !photoOutput.isAppleProRAWEnabled {
                // Enabled lazily: HEIC is the default and ProRAW reconfigures the pipeline.
                let maxDims = photoOutput.maxPhotoDimensions
                session.beginConfiguration()
                photoOutput.isAppleProRAWEnabled = true
                session.commitConfiguration()
                photoOutput.maxPhotoDimensions = maxDims
            }
            guard let raw = photoOutput.availableRawPhotoPixelFormatTypes.first(where: { AVCapturePhotoOutput.isAppleProRAWPixelFormat($0) }) else {
                completion(.failure(CameraControllerError.unsupported("no ProRAW pixel format available")))
                return
            }
            settings = AVCapturePhotoSettings(rawPixelFormatType: raw)
        }

        let dims = chooseDimensions(request.maxDimensions, format: device.activeFormat)
        settings.maxPhotoDimensions = dims
        // .speed avoids multi-frame fusion (anti-flicker). Full-sensor 48 MP and RAW captures are not
        // guaranteed to accept .speed, and an invalid combination raises an exception, so those use
        // .balanced, clamped to what the output allows.
        let isLargeOrRaw = request.format == .proRAW || Int(dims.width) * Int(dims.height) > 24_000_000
        var priority: AVCapturePhotoOutput.QualityPrioritization = isLargeOrRaw ? .balanced : .speed
        if priority.rawValue > photoOutput.maxPhotoQualityPrioritization.rawValue {
            priority = photoOutput.maxPhotoQualityPrioritization
        }
        settings.photoQualityPrioritization = priority
        if photoOutput.supportedFlashModes.contains(.off) { settings.flashMode = .off }

        let processor = PhotoCaptureProcessor(
            request: request, settings: snapshotSettings(), capturedAt: Date()
        ) { [weak self] uniqueID, result in
            if let self {
                self.sessionQueue.async { self.inFlight.removeValue(forKey: uniqueID) }
            }
            completion(result)
        }
        inFlight[settings.uniqueID] = processor
        photoOutput.capturePhoto(with: settings, delegate: processor)
    }

    /// Largest supported size that fits inside `requested`; the maximum when nil.
    private func chooseDimensions(_ requested: PixelSize?, format: AVCaptureDevice.Format) -> CMVideoDimensions {
        let supported = format.supportedMaxPhotoDimensions.filter {
            Int($0.width) * Int($0.height) <= Int(photoOutput.maxPhotoDimensions.width) * Int(photoOutput.maxPhotoDimensions.height)
        }
        guard let requested else { return Self.largest(supported) ?? photoOutput.maxPhotoDimensions }
        let fitting = supported.filter { Int($0.width) <= requested.width && Int($0.height) <= requested.height }
        if let best = Self.largest(fitting) { return best }
        return supported.min { Int($0.width) * Int($0.height) < Int($1.width) * Int($1.height) } ?? photoOutput.maxPhotoDimensions
    }

    // MARK: - Capability probe

    private func makeReport(device: AVCaptureDevice) -> CapabilityReport {
        let format = device.activeFormat
        var probes: [String: String] = [:]
        func put(_ key: String, _ value: Any) { probes[key] = "\(value)" }
        func dims(_ d: CMVideoDimensions) -> String { "\(d.width)x\(d.height)" }

        put("device.localizedName", device.localizedName)
        put("device.modelID", device.modelID)
        put("device.deviceType", device.deviceType.rawValue)
        put("device.position", device.position == .back ? "back" : "other")
        put("device.lensAperture", device.lensAperture)
        put("device.activeColorSpace", device.activeColorSpace.rawValue)

        put("activeFormat", format.description)
        put("activeFormat.videoDimensions", dims(CMVideoFormatDescriptionGetDimensions(format.formatDescription)))
        put("activeFormat.supportedMaxPhotoDimensions", format.supportedMaxPhotoDimensions.map(dims).joined(separator: ", "))
        put("activeFormat.frameRateRanges", format.videoSupportedFrameRateRanges.map { "\($0.minFrameRate)-\($0.maxFrameRate)" }.joined(separator: ", "))
        put("activeFormat.minISO", format.minISO)
        put("activeFormat.maxISO", format.maxISO)
        put("activeFormat.minExposureDuration", format.minExposureDuration.seconds)
        put("activeFormat.maxExposureDuration", format.maxExposureDuration.seconds)
        put("activeFormat.isVideoHDRSupported", format.isVideoHDRSupported)
        put("activeFormat.isGlobalToneMappingSupported", format.isGlobalToneMappingSupported)
        put("activeFormat.isHighPhotoQualitySupported", format.isHighPhotoQualitySupported)
        put("activeFormat.isVideoBinned", format.isVideoBinned)
        put("activeFormat.videoFieldOfView", format.videoFieldOfView)
        put("activeFormat.geometricDistortionCorrectedVideoFieldOfView", format.geometricDistortionCorrectedVideoFieldOfView)
        put("activeFormat.supportedColorSpaces", format.supportedColorSpaces.map { "\($0.rawValue)" }.joined(separator: ", "))
        put("activeFormat.autoFocusSystem", format.autoFocusSystem.rawValue)
        put("device.formatCount", device.formats.count)
        for (index, f) in device.formats.enumerated() {
            let key = String(format: "formats[%02d]", index)
            put(key, "\(f.description) photo=\(f.supportedMaxPhotoDimensions.map(dims).joined(separator: "/"))")
        }

        let exposureModes: [(String, AVCaptureDevice.ExposureMode)] = [("locked", .locked), ("autoExpose", .autoExpose), ("continuousAutoExposure", .continuousAutoExposure), ("custom", .custom)]
        for (name, mode) in exposureModes { put("isExposureModeSupported(.\(name))", device.isExposureModeSupported(mode)) }
        let focusModes: [(String, AVCaptureDevice.FocusMode)] = [("locked", .locked), ("autoFocus", .autoFocus), ("continuousAutoFocus", .continuousAutoFocus)]
        for (name, mode) in focusModes { put("isFocusModeSupported(.\(name))", device.isFocusModeSupported(mode)) }
        let wbModes: [(String, AVCaptureDevice.WhiteBalanceMode)] = [("locked", .locked), ("autoWhiteBalance", .autoWhiteBalance), ("continuousAutoWhiteBalance", .continuousAutoWhiteBalance)]
        for (name, mode) in wbModes { put("isWhiteBalanceModeSupported(.\(name))", device.isWhiteBalanceModeSupported(mode)) }

        put("isLockingFocusWithCustomLensPositionSupported", device.isLockingFocusWithCustomLensPositionSupported)
        put("isLockingWhiteBalanceWithCustomDeviceGainsSupported", device.isLockingWhiteBalanceWithCustomDeviceGainsSupported)
        put("maxWhiteBalanceGain", device.maxWhiteBalanceGain)
        put("minExposureTargetBias", device.minExposureTargetBias)
        put("maxExposureTargetBias", device.maxExposureTargetBias)
        put("isGeometricDistortionCorrectionSupported", device.isGeometricDistortionCorrectionSupported)
        put("isLowLightBoostSupported", device.isLowLightBoostSupported)
        put("isFocusPointOfInterestSupported", device.isFocusPointOfInterestSupported)
        put("isExposurePointOfInterestSupported", device.isExposurePointOfInterestSupported)
        put("isSmoothAutoFocusSupported", device.isSmoothAutoFocusSupported)
        put("minimumFocusDistance", device.minimumFocusDistance)

        put("photoOutput.isAppleProRAWSupported", photoOutput.isAppleProRAWSupported)
        put("photoOutput.availablePhotoCodecTypes", photoOutput.availablePhotoCodecTypes.map(\.rawValue).joined(separator: ", "))
        put("photoOutput.availableRawPhotoPixelFormatTypes", photoOutput.availableRawPhotoPixelFormatTypes.map { "\($0)" }.joined(separator: ", "))
        put("photoOutput.maxPhotoDimensions", dims(photoOutput.maxPhotoDimensions))
        put("photoOutput.maxPhotoQualityPrioritization", photoOutput.maxPhotoQualityPrioritization.rawValue)
        put("photoOutput.isZeroShutterLagSupported", photoOutput.isZeroShutterLagSupported)
        put("photoOutput.isZeroShutterLagEnabled", photoOutput.isZeroShutterLagEnabled)
        put("photoOutput.isResponsiveCaptureSupported", photoOutput.isResponsiveCaptureSupported)
        put("photoOutput.isFastCapturePrioritizationSupported", photoOutput.isFastCapturePrioritizationSupported)
        put("photoOutput.isAutoDeferredPhotoDeliverySupported", photoOutput.isAutoDeferredPhotoDeliverySupported)
        put("photoOutput.isContentAwareDistortionCorrectionSupported", photoOutput.isContentAwareDistortionCorrectionSupported)
        put("photoOutput.isVirtualDeviceConstituentPhotoDeliverySupported", photoOutput.isVirtualDeviceConstituentPhotoDeliverySupported)
        put("photoOutput.isDepthDataDeliverySupported", photoOutput.isDepthDataDeliverySupported)
        put("photoOutput.supportedFlashModes", photoOutput.supportedFlashModes.map { "\($0.rawValue)" }.joined(separator: ", "))

        put("applied.photoQualityPrioritization", "speed")
        put("applied.videoHDR", format.isVideoHDRSupported ? "off" : "unsupported")
        put("applied.automaticallyAdjustsVideoHDREnabled", device.automaticallyAdjustsVideoHDREnabled)
        put("applied.geometricDistortionCorrection", device.isGeometricDistortionCorrectionSupported ? "off" : "unsupported")
        put("applied.globalToneMapping", format.isGlobalToneMappingSupported ? "off" : "unsupported")
        put("applied.lowLightBoost", device.isLowLightBoostSupported ? "off" : "unsupported")
        put("applied.faceDrivenAutoExposure", device.isFaceDrivenAutoExposureEnabled ? "on" : "off")
        put("applied.videoStabilization", "off")
        put("applied.rotationAngle", "0 (sensor native landscape, preview and photo)")
        put("applied.activeVideoMinFrameDuration", device.activeVideoMinFrameDuration.seconds)
        put("applied.activeVideoMaxFrameDuration", device.activeVideoMaxFrameDuration.seconds)

        var formats: [StillFormat] = []
        if photoOutput.availablePhotoCodecTypes.contains(.hevc) { formats.append(.heic) }
        if photoOutput.availablePhotoCodecTypes.contains(.jpeg) { formats.append(.jpeg) }
        if photoOutput.isAppleProRAWSupported { formats.append(.proRAW) }

        var lockable = Set<CameraProperty>()
        if device.isExposureModeSupported(.custom) || device.isExposureModeSupported(.locked) {
            lockable.formUnion([.exposure, .iso, .shutter])
        }
        if device.isFocusModeSupported(.locked) { lockable.insert(.focus) }
        if device.isWhiteBalanceModeSupported(.locked) { lockable.insert(.whiteBalance) }

        let custom = device.isExposureModeSupported(.custom)
        let capabilities = CameraCapabilities(
            maxPhotoDimensions: Self.largest(format.supportedMaxPhotoDimensions).map { PixelSize(width: Int($0.width), height: Int($0.height)) },
            supportedPhotoDimensions: format.supportedMaxPhotoDimensions.map { PixelSize(width: Int($0.width), height: Int($0.height)) },
            supportedStillFormats: formats,
            supportsProRAW: photoOutput.isAppleProRAWSupported,
            isoRange: custom ? ControlRange(min: Double(format.minISO), max: Double(format.maxISO)) : nil,
            shutterRange: custom ? ControlRange(min: format.minExposureDuration.seconds, max: format.maxExposureDuration.seconds) : nil,
            lensPositionRange: device.isLockingFocusWithCustomLensPositionSupported ? ControlRange(min: 0, max: 1) : nil,
            whiteBalanceTemperatureRange: device.isLockingWhiteBalanceWithCustomDeviceGainsSupported ? Self.whiteBalanceTemperatureRange : nil,
            exposureBiasRange: ControlRange(min: Double(device.minExposureTargetBias), max: Double(device.maxExposureTargetBias)),
            lockableProperties: lockable
        )
        return CapabilityReport(
            sourceKind: "companion", deviceName: identity.name, deviceModel: identity.model,
            osVersion: identity.osVersion, capabilities: capabilities, probes: probes
        )
    }
}

// MARK: - Video samples

extension CameraController: AVCaptureVideoDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        onVideoSample?(sampleBuffer)
    }
}

// MARK: - Photo delegate

/// One per capture; retained by `CameraController.inFlight` until the capture finishes.
private final class PhotoCaptureProcessor: NSObject, AVCapturePhotoCaptureDelegate, @unchecked Sendable {
    private let request: CaptureRequest
    private let settings: CameraSettings
    private let capturedAt: Date
    private let completion: @Sendable (Int64, Result<CapturedStill, Error>) -> Void
    private var data: Data?
    private var metadata: [String: Any] = [:]
    private var resolvedDimensions: CMVideoDimensions?
    private var processingError: Error?

    init(request: CaptureRequest, settings: CameraSettings, capturedAt: Date,
         completion: @escaping @Sendable (Int64, Result<CapturedStill, Error>) -> Void) {
        self.request = request
        self.settings = settings
        self.capturedAt = capturedAt
        self.completion = completion
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        if let error { processingError = error; return }
        if request.format == .proRAW && !photo.isRawPhoto { return }
        data = photo.fileDataRepresentation()
        metadata = photo.metadata
        resolvedDimensions = photo.isRawPhoto ? photo.resolvedSettings.rawPhotoDimensions : photo.resolvedSettings.photoDimensions
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
        let uniqueID = resolvedSettings.uniqueID
        if let error = error ?? processingError {
            completion(uniqueID, .failure(CameraControllerError.captureFailed(error.localizedDescription)))
            return
        }
        guard let data, !data.isEmpty else {
            completion(uniqueID, .failure(CameraControllerError.captureFailed("no photo data")))
            return
        }
        // Dimensions as stored in the file (the M1 check), falling back to the resolved settings.
        var dimensions = resolvedDimensions.map { PixelSize(width: Int($0.width), height: Int($0.height)) } ?? PixelSize(width: 0, height: 0)
        if let source = CGImageSourceCreateWithData(data as CFData, nil),
           let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let width = props[kCGImagePropertyPixelWidth] as? Int,
           let height = props[kCGImagePropertyPixelHeight] as? Int {
            dimensions = PixelSize(width: width, height: height)
        }
        // Exposure actually used, from EXIF when present.
        var settings = self.settings
        if let exif = metadata[kCGImagePropertyExifDictionary as String] as? [String: Any] {
            if let iso = (exif[kCGImagePropertyExifISOSpeedRatings as String] as? [NSNumber])?.first { settings.iso = iso.doubleValue }
            if let time = exif[kCGImagePropertyExifExposureTime as String] as? NSNumber { settings.shutterSeconds = time.doubleValue }
        }
        completion(uniqueID, .success(CapturedStill(
            id: request.id, format: request.format, data: data, dimensions: dimensions,
            capturedAt: capturedAt, settings: settings
        )))
    }
}
