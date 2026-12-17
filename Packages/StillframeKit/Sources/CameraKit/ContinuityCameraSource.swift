@preconcurrency import AVFoundation
import Foundation
import Observation
import QuartzCore

/// An iPhone used as a native macOS camera (Continuity Camera), through AVFoundation.
///
/// On macOS only mode-level locks exist (`.locked` focus / exposure / white balance, each where
/// `isXModeSupported` says so). ISO, shutter, lens position, white-balance gains and exposure bias
/// are `API_UNAVAILABLE(macos)`, so `apply()` rejects every numeric field with a reason.
///
/// The host app needs `NSCameraUsageDescription` and `NSCameraUseContinuityCameraDeviceType`
/// in its Info.plist.
@MainActor
@Observable
public final class ContinuityCameraSource: CameraSource {
    public let id: String
    /// `AVCaptureDevice.uniqueID`; stays the same when the phone reconnects.
    public let uniqueID: String
    public private(set) var displayName: String
    public let kind: CameraSourceKind = .continuity

    public private(set) var connectionState: CameraConnectionState = .disconnected
    public private(set) var capabilities: CameraCapabilities = .none
    public private(set) var settings = CameraSettings()
    public private(set) var capabilityReport: CapabilityReport?
    public let previewLayer: CALayer

    /// How long `capturePhoto` waits for AVFoundation before failing with `.timeout`.
    public var captureTimeout: TimeInterval = 20
    /// Last capture-session runtime error, for diagnostics.
    public private(set) var lastError: String?

    @ObservationIgnored private let engine: ContinuityCaptureEngine
    @ObservationIgnored private var isRunning = false
    @ObservationIgnored private var reconnectTask: Task<Void, Never>?
    @ObservationIgnored private nonisolated(unsafe) var observers: [NSObjectProtocol] = []

    public convenience init(device: AVCaptureDevice) {
        self.init(uniqueID: device.uniqueID, name: device.localizedName)
    }

    public init(uniqueID: String, name: String) {
        self.uniqueID = uniqueID
        id = "continuity:" + uniqueID
        displayName = name
        let engine = ContinuityCaptureEngine()
        self.engine = engine
        let layer = AVCaptureVideoPreviewLayer(session: engine.session)
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = CGColor(gray: 0, alpha: 1)
        previewLayer = layer
    }

    deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
    }

    // MARK: Discovery

    /// Device types searched. `.builtInWideAngleCamera` is always searched because without
    /// `NSCameraUseContinuityCameraDeviceType` a Continuity Camera reports that type;
    /// `isOffered(_:includeBuiltIn:)` then filters out the Mac's own cameras.
    public nonisolated static func deviceTypes(includeBuiltIn: Bool) -> [AVCaptureDevice.DeviceType] {
        [.continuityCamera, .external, .builtInWideAngleCamera]
    }

    /// Continuity and external cameras always; the Mac's built-in camera only with `includeBuiltIn`
    /// (development only).
    public nonisolated static func isOffered(_ device: AVCaptureDevice, includeBuiltIn: Bool) -> Bool {
        if device.isContinuityCamera || device.deviceType == .continuityCamera || device.deviceType == .external {
            return true
        }
        return includeBuiltIn
    }

    public nonisolated static func makeDiscoverySession(includeBuiltIn: Bool) -> AVCaptureDevice.DiscoverySession {
        AVCaptureDevice.DiscoverySession(deviceTypes: deviceTypes(includeBuiltIn: includeBuiltIn),
                                         mediaType: .video, position: .unspecified)
    }

    /// Video devices that should be offered as Continuity sources.
    public nonisolated static func discoverDevices(includeBuiltIn: Bool = false) -> [AVCaptureDevice] {
        makeDiscoverySession(includeBuiltIn: includeBuiltIn).devices.filter {
            isOffered($0, includeBuiltIn: includeBuiltIn)
        }
    }

    // MARK: CameraSource

    public func start() async throws {
        if isRunning, connectionState.isConnected { return }
        isRunning = true
        installObservers()
        connectionState = .connecting
        guard await Self.requestPermission() else {
            connectionState = .failed("Camera access denied")
            isRunning = false
            throw CameraError.permissionDenied
        }
        do {
            try await attach()
        } catch {
            if AVCaptureDevice(uniqueID: uniqueID) == nil {
                beginReconnecting()
                throw CameraError.notConnected
            }
            connectionState = .failed(error.localizedDescription)
            isRunning = false
            throw error
        }
    }

    public func stop() async {
        isRunning = false
        reconnectTask?.cancel()
        reconnectTask = nil
        removeObservers()
        await engine.stop()
        connectionState = .disconnected
    }

    private var usesBalancedPrioritization = false

    public func capturePhoto(format: StillFormat) async throws -> CapturedPhoto {
        guard connectionState.isConnected else { throw CameraError.notConnected }
        guard format != .proRAW else { throw CameraError.unsupported("ProRAW is not available on macOS") }
        let settingsAtCapture = settings
        var result = try await engine.capture(format: format, timeout: captureTimeout)
        // Continuity Camera may return a still at video size when prioritising speed. If the photo is
        // smaller than the advertised maximum, switch to .balanced for this session and reshoot once.
        if let expected = capabilities.maxPhotoDimensions,
           result.dimensions.width * result.dimensions.height < expected.width * expected.height,
           !usesBalancedPrioritization {
            usesBalancedPrioritization = true
            await engine.useBalancedPrioritization()
            capabilityReport?.probes["capture.speedDeliveredDimensions"] = result.dimensions.description
            capabilityReport?.probes["capture.prioritization"] = "balanced (speed delivered \(result.dimensions), expected \(expected))"
            result = try await engine.capture(format: format, timeout: captureTimeout)
            capabilityReport?.probes["capture.balancedDeliveredDimensions"] = result.dimensions.description
        }
        return CapturedPhoto(id: UUID(), format: result.format, data: result.data, dimensions: result.dimensions,
                             capturedAt: Date(), settings: settingsAtCapture)
    }

    @discardableResult
    public func apply(_ request: CameraControlRequest) async throws -> [String: String] {
        guard connectionState.isConnected else { throw CameraError.notConnected }
        var rejected: [String: String] = [:]
        let unavailable = "Not available on macOS (Continuity Camera supports mode-level locks only)"
        if request.iso != nil { rejected["iso"] = unavailable }
        if request.shutterSeconds != nil { rejected["shutterSeconds"] = unavailable }
        if request.lensPosition != nil { rejected["lensPosition"] = unavailable }
        if request.whiteBalanceTemperature != nil { rejected["whiteBalanceTemperature"] = unavailable }
        if request.whiteBalanceTint != nil { rejected["whiteBalanceTint"] = unavailable }
        if request.exposureBias != nil { rejected["exposureBias"] = unavailable }
        let result = try await engine.applyLocks(lock: request.lock, unlock: request.unlock)
        rejected.merge(result.rejected) { a, _ in a }
        settings = result.settings
        return rejected
    }

    /// Re-reads lock and adjusting state from the device.
    public func refreshSettings() async {
        if let s = await engine.currentSettings() { settings = s }
    }

    // MARK: Attach / reconnect

    private func attach() async throws {
        let probe = try await engine.attach(uniqueID: uniqueID)
        displayName = probe.deviceName
        capabilities = probe.capabilities
        settings = probe.settings
        capabilityReport = CapabilityReport(sourceKind: kind.rawValue, deviceName: probe.deviceName,
                                            deviceModel: probe.deviceModel, osVersion: HostInfo.osVersion,
                                            capabilities: probe.capabilities, probes: probe.probes)
        reconnectTask?.cancel()
        reconnectTask = nil
        connectionState = .connected(detail: "Continuity")
    }

    private func beginReconnecting() {
        guard isRunning else { return }
        if case .reconnecting = connectionState, reconnectTask != nil { return }
        connectionState = .reconnecting(attempt: 1)
        reconnectTask?.cancel()
        // Notifications bring the device back immediately; this poll is the safety net.
        reconnectTask = Task { [weak self] in
            var attempt = 1
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard let self, self.isRunning, !Task.isCancelled else { return }
                if AVCaptureDevice(uniqueID: self.uniqueID) != nil, (try? await self.attach()) != nil { return }
                attempt += 1
                self.connectionState = .reconnecting(attempt: attempt)
            }
        }
    }

    private func deviceDisconnected(_ uid: String?) {
        guard isRunning, uid == uniqueID else { return }
        Task { await engine.detachInput() }
        beginReconnecting()
    }

    private func deviceConnected(_ uid: String?) {
        guard isRunning, uid == uniqueID, !connectionState.isConnected else { return }
        Task {
            do { try await attach() } catch { beginReconnecting() }
        }
    }

    private func sessionProblem(_ reason: String) {
        guard isRunning else { return }
        lastError = reason
        connectionState = .reconnecting(attempt: 1)
        Task {
            do { try await attach() } catch { beginReconnecting() }
        }
    }

    private func sessionInterruptionEnded() {
        guard isRunning else { return }
        Task {
            do { try await attach() } catch { beginReconnecting() }
        }
    }

    private func installObservers() {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: AVCaptureDevice.wasDisconnectedNotification,
                                            object: nil, queue: .main) { [weak self] note in
            let uid = (note.object as? AVCaptureDevice)?.uniqueID
            MainActor.assumeIsolated { self?.deviceDisconnected(uid) }
        })
        observers.append(center.addObserver(forName: AVCaptureDevice.wasConnectedNotification,
                                            object: nil, queue: .main) { [weak self] note in
            let uid = (note.object as? AVCaptureDevice)?.uniqueID
            MainActor.assumeIsolated { self?.deviceConnected(uid) }
        })
        let session = engine.session
        observers.append(center.addObserver(forName: AVCaptureSession.runtimeErrorNotification,
                                            object: session, queue: .main) { [weak self] note in
            let reason = (note.userInfo?[AVCaptureSessionErrorKey] as? Error)?.localizedDescription ?? "runtime error"
            MainActor.assumeIsolated { self?.sessionProblem(reason) }
        })
        observers.append(center.addObserver(forName: AVCaptureSession.wasInterruptedNotification,
                                            object: session, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isRunning else { return }
                self.connectionState = .reconnecting(attempt: 1)
            }
        })
        observers.append(center.addObserver(forName: AVCaptureSession.interruptionEndedNotification,
                                            object: session, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.sessionInterruptionEnded() }
        })
    }

    private func removeObservers() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
    }

    // MARK: Permission

    public static func requestPermission() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .video)
        default: return false
        }
    }
}

// MARK: - Capture engine

/// Owns the AVCaptureSession. Every AVFoundation call happens on `queue`, which serialises all
/// mutable state; that is what makes the `@unchecked Sendable` sound.
final class ContinuityCaptureEngine: @unchecked Sendable {
    let session = AVCaptureSession()
    private let photoOutput = AVCapturePhotoOutput()
    private let queue = DispatchQueue(label: "stillframe.continuity.session", qos: .userInitiated)
    private var input: AVCaptureDeviceInput?
    private var device: AVCaptureDevice?
    private var inFlight: [Int64: PhotoCaptureProcessor] = [:]

    struct Probe: Sendable {
        var deviceName: String
        var deviceModel: String
        var capabilities: CameraCapabilities
        var settings: CameraSettings
        var probes: [String: String]
    }

    struct Still: Sendable {
        var data: Data
        var dimensions: PixelSize
        var format: StillFormat
    }

    private func onQueue<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { cont in
            queue.async { cont.resume(with: Result { try work() }) }
        }
    }

    // MARK: Attach

    func attach(uniqueID: String) async throws -> Probe {
        try await onQueue { try self.attachOnQueue(uniqueID: uniqueID) }
    }

    private func attachOnQueue(uniqueID: String) throws -> Probe {
        guard let device = AVCaptureDevice(uniqueID: uniqueID) else { throw CameraError.notConnected }
        if session.isRunning, self.device?.uniqueID == uniqueID, input != nil, device.isConnected {
            return probe(device)
        }
        if session.isRunning { session.stopRunning() }

        let newInput: AVCaptureDeviceInput
        do { newInput = try AVCaptureDeviceInput(device: device) } catch {
            throw CameraError.captureFailed("Could not open \(device.localizedName): \(error.localizedDescription)")
        }

        session.beginConfiguration()
        if let input { session.removeInput(input) }
        input = nil
        guard session.canAddInput(newInput) else {
            session.commitConfiguration()
            throw CameraError.captureFailed("The capture session refused \(device.localizedName)")
        }
        session.addInput(newInput)
        input = newInput
        self.device = device
        if !session.outputs.contains(photoOutput) {
            guard session.canAddOutput(photoOutput) else {
                session.commitConfiguration()
                throw CameraError.captureFailed("The capture session refused the photo output")
            }
            session.addOutput(photoOutput)
        }
        photoOutput.maxPhotoQualityPrioritization = .quality

        // Choose the format with the largest still size. On macOS the session keeps a format set
        // while the device is locked for configuration across startRunning.
        let best = Self.bestPhotoFormat(of: device)
        let locked = (try? device.lockForConfiguration()) != nil
        if locked, let best, device.activeFormat != best { device.activeFormat = best }
        session.commitConfiguration()
        session.startRunning()
        if locked { device.unlockForConfiguration() }

        if let largest = Self.largest(device.activeFormat.supportedMaxPhotoDimensions) {
            photoOutput.maxPhotoDimensions = largest
        }
        return probe(device)
    }

    func detachInput() async {
        _ = try? await onQueue {
            if self.session.isRunning { self.session.stopRunning() }
            self.session.beginConfiguration()
            if let input = self.input { self.session.removeInput(input) }
            self.session.commitConfiguration()
            self.input = nil
            self.device = nil
        }
    }

    func stop() async {
        await detachInput()
    }

    // MARK: Capture

    /// Queue-confined. Starts at .speed (anti-flicker); see ContinuityCameraSource.capturePhoto.
    private var prioritization: AVCapturePhotoOutput.QualityPrioritization = .speed

    func useBalancedPrioritization() async {
        _ = try? await onQueue { self.prioritization = .balanced }
    }

    func capture(format: StillFormat, timeout: TimeInterval) async throws -> Still {
        let once = OnceContinuation<Still>()
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Still, Error>) in
            once.set(cont)
            queue.async { self.startCapture(format: format, once: once) }
            queue.asyncAfter(deadline: .now() + timeout) { once.resume(throwing: CameraError.timeout) }
        }
    }

    private func startCapture(format: StillFormat, once: OnceContinuation<Still>) {
        guard session.isRunning, input != nil,
              let connection = photoOutput.connection(with: .video), connection.isActive else {
            once.resume(throwing: CameraError.notConnected)
            return
        }
        let codecs = photoOutput.availablePhotoCodecTypes
        let codec: AVVideoCodecType
        let actualFormat: StillFormat
        if format == .heic, codecs.contains(.hevc) {
            codec = .hevc; actualFormat = .heic
        } else if codecs.contains(.jpeg) {
            // HEVC stills are unavailable on this device: fall back to JPEG, reported in `format`.
            codec = .jpeg; actualFormat = .jpeg
        } else {
            once.resume(throwing: CameraError.unsupported("No HEVC or JPEG photo codec available"))
            return
        }
        let settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: codec])
        settings.maxPhotoDimensions = photoOutput.maxPhotoDimensions
        // Speed avoids multi-frame fusion, whose tone varies from shot to shot (anti-flicker).
        // Falls back to .balanced if the device delivers stills at video size with .speed.
        settings.photoQualityPrioritization = prioritization
        let processor = PhotoCaptureProcessor(format: actualFormat, once: once) { [weak self] id in
            guard let self else { return }
            self.queue.async { self.inFlight[id] = nil }
        }
        inFlight[settings.uniqueID] = processor
        photoOutput.capturePhoto(with: settings, delegate: processor)
    }

    // MARK: Locks

    func applyLocks(lock: Set<CameraProperty>, unlock: Set<CameraProperty>) async throws
        -> (rejected: [String: String], settings: CameraSettings) {
        try await onQueue {
            guard let device = self.device else { throw CameraError.notConnected }
            var rejected: [String: String] = [:]
            do { try device.lockForConfiguration() } catch {
                throw CameraError.captureFailed("Could not configure the camera: \(error.localizedDescription)")
            }
            defer { device.unlockForConfiguration() }
            for p in lock.union(unlock) {
                let wantLock = lock.contains(p) && !unlock.contains(p)
                if let reason = Self.setLock(p, locked: wantLock, on: device) { rejected[p.rawValue] = reason }
            }
            return (rejected, Self.settings(of: device))
        }
    }

    func currentSettings() async -> CameraSettings? {
        try? await onQueue { self.device.map(Self.settings(of:)) }
    }

    /// Returns a reason when the change is not possible. Device must be locked for configuration.
    private static func setLock(_ p: CameraProperty, locked: Bool, on d: AVCaptureDevice) -> String? {
        switch p {
        case .iso, .shutter:
            return "Continuity Camera can only lock exposure as a whole; use .exposure"
        case .exposure:
            let mode: AVCaptureDevice.ExposureMode = locked ? .locked
                : (d.isExposureModeSupported(.continuousAutoExposure) ? .continuousAutoExposure : .autoExpose)
            guard d.isExposureModeSupported(mode) else { return "Exposure mode \(mode.name) not supported" }
            d.exposureMode = mode
        case .focus:
            let mode: AVCaptureDevice.FocusMode = locked ? .locked
                : (d.isFocusModeSupported(.continuousAutoFocus) ? .continuousAutoFocus : .autoFocus)
            guard d.isFocusModeSupported(mode) else { return "Focus mode \(mode.name) not supported" }
            d.focusMode = mode
        case .whiteBalance:
            let mode: AVCaptureDevice.WhiteBalanceMode = locked ? .locked
                : (d.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) ? .continuousAutoWhiteBalance : .autoWhiteBalance)
            guard d.isWhiteBalanceModeSupported(mode) else { return "White balance mode \(mode.name) not supported" }
            d.whiteBalanceMode = mode
        }
        return nil
    }

    private static func settings(of d: AVCaptureDevice) -> CameraSettings {
        var locked: Set<CameraProperty> = []
        if d.exposureMode == .locked { locked.insert(.exposure) }
        if d.focusMode == .locked { locked.insert(.focus) }
        if d.whiteBalanceMode == .locked { locked.insert(.whiteBalance) }
        return CameraSettings(locked: locked,
                              isAdjusting: d.isAdjustingExposure || d.isAdjustingFocus || d.isAdjustingWhiteBalance)
    }

    // MARK: Probe

    private func probe(_ d: AVCaptureDevice) -> Probe {
        var p: [String: String] = [:]
        p["device.uniqueID"] = d.uniqueID
        p["device.modelID"] = d.modelID
        p["device.manufacturer"] = d.manufacturer
        p["device.deviceType"] = d.deviceType.rawValue
        p["device.isContinuityCamera"] = String(d.isContinuityCamera)
        p["device.isConnected"] = String(d.isConnected)
        p["device.transportType"] = Self.fourCC(UInt32(bitPattern: d.transportType))

        for m in [AVCaptureDevice.FocusMode.locked, .autoFocus, .continuousAutoFocus] {
            p["isFocusModeSupported(.\(m.name))"] = String(d.isFocusModeSupported(m))
        }
        for m in [AVCaptureDevice.ExposureMode.locked, .autoExpose, .continuousAutoExposure, .custom] {
            p["isExposureModeSupported(.\(m.name))"] = String(d.isExposureModeSupported(m))
        }
        for m in [AVCaptureDevice.WhiteBalanceMode.locked, .autoWhiteBalance, .continuousAutoWhiteBalance] {
            p["isWhiteBalanceModeSupported(.\(m.name))"] = String(d.isWhiteBalanceModeSupported(m))
        }
        p["isFocusPointOfInterestSupported"] = String(d.isFocusPointOfInterestSupported)
        p["isExposurePointOfInterestSupported"] = String(d.isExposurePointOfInterestSupported)
        p["focusMode"] = d.focusMode.name
        p["exposureMode"] = d.exposureMode.name
        p["whiteBalanceMode"] = d.whiteBalanceMode.name
        p["manualISO/shutter/lensPosition/WBgains/exposureBias"] = "API_UNAVAILABLE(macos)"
        p["proRAW"] = "API_UNAVAILABLE(macos)"

        // System video effects vary the image between frames; record whether they are on.
        p["system.centerStageEnabled"] = String(AVCaptureDevice.isCenterStageEnabled)
        p["system.portraitEffectEnabled"] = String(AVCaptureDevice.isPortraitEffectEnabled)
        p["system.studioLightEnabled"] = String(AVCaptureDevice.isStudioLightEnabled)
        p["system.reactionEffectsEnabled"] = String(AVCaptureDevice.reactionEffectsEnabled)

        let active = d.activeFormat
        p["activeFormat"] = Self.describe(active)
        p["formats"] = d.formats.map(Self.describe).joined(separator: "\n")
        p["formats.count"] = String(d.formats.count)
        let supported = active.supportedMaxPhotoDimensions.map { PixelSize(width: Int($0.width), height: Int($0.height)) }
        p["supportedMaxPhotoDimensions"] = supported.map(\.description).joined(separator: ", ")
        p["photoOutput.maxPhotoDimensions"] = Self.size(photoOutput.maxPhotoDimensions).description
        p["photoOutput.maxPhotoQualityPrioritization"] = Self.name(photoOutput.maxPhotoQualityPrioritization)
        p["photoOutput.availablePhotoCodecTypes"] = photoOutput.availablePhotoCodecTypes.map(\.rawValue).joined(separator: ", ")
        p["photoOutput.availablePhotoFileTypes"] = photoOutput.availablePhotoFileTypes.map(\.rawValue).joined(separator: ", ")

        var lockable: Set<CameraProperty> = []
        if d.isExposureModeSupported(.locked) { lockable.insert(.exposure) }
        if d.isFocusModeSupported(.locked) { lockable.insert(.focus) }
        if d.isWhiteBalanceModeSupported(.locked) { lockable.insert(.whiteBalance) }

        var formats: [StillFormat] = []
        let codecs = photoOutput.availablePhotoCodecTypes
        if codecs.contains(.hevc) { formats.append(.heic) }
        if codecs.contains(.jpeg) { formats.append(.jpeg) }

        let sorted = supported.sorted { $0.width * $0.height > $1.width * $1.height }
        let caps = CameraCapabilities(
            maxPhotoDimensions: Self.size(photoOutput.maxPhotoDimensions).width > 0
                ? Self.size(photoOutput.maxPhotoDimensions) : sorted.first,
            supportedPhotoDimensions: sorted,
            supportedStillFormats: formats,
            supportsProRAW: false,
            lockableProperties: lockable)
        return Probe(deviceName: d.localizedName, deviceModel: d.modelID, capabilities: caps,
                     settings: Self.settings(of: d), probes: p)
    }

    static func bestPhotoFormat(of device: AVCaptureDevice) -> AVCaptureDevice.Format? {
        func photoArea(_ f: AVCaptureDevice.Format) -> Int {
            f.supportedMaxPhotoDimensions.map { Int($0.width) * Int($0.height) }.max() ?? 0
        }
        func videoArea(_ f: AVCaptureDevice.Format) -> Int {
            let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            return Int(d.width) * Int(d.height)
        }
        return device.formats.max { a, b in
            (photoArea(a), videoArea(a)) < (photoArea(b), videoArea(b))
        }
    }

    static func largest(_ dims: [CMVideoDimensions]) -> CMVideoDimensions? {
        dims.max { Int($0.width) * Int($0.height) < Int($1.width) * Int($1.height) }
    }

    private static func size(_ d: CMVideoDimensions) -> PixelSize { PixelSize(width: Int(d.width), height: Int(d.height)) }

    private static func describe(_ f: AVCaptureDevice.Format) -> String {
        let dims = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
        let sub = fourCC(CMFormatDescriptionGetMediaSubType(f.formatDescription))
        let fps = f.videoSupportedFrameRateRanges.map { "\($0.minFrameRate)-\($0.maxFrameRate)" }.joined(separator: ",")
        let photo = f.supportedMaxPhotoDimensions.map { "\($0.width)×\($0.height)" }.joined(separator: ",")
        return "\(dims.width)×\(dims.height) \(sub) fps[\(fps)] photo[\(photo)]"
    }

    private static func fourCC(_ v: UInt32) -> String {
        let bytes = [24, 16, 8, 0].map { UInt8((v >> UInt32($0)) & 0xFF) }
        if bytes.allSatisfy({ $0 >= 0x20 && $0 < 0x7F }) { return String(decoding: bytes, as: UTF8.self) }
        return String(v)
    }

    private static func name(_ q: AVCapturePhotoOutput.QualityPrioritization) -> String {
        switch q {
        case .speed: "speed"
        case .balanced: "balanced"
        case .quality: "quality"
        @unknown default: "unknown(\(q.rawValue))"
        }
    }
}

/// Delegate for one capture. AVFoundation calls it on its own queue.
private final class PhotoCaptureProcessor: NSObject, AVCapturePhotoCaptureDelegate, @unchecked Sendable {
    private let format: StillFormat
    private let once: OnceContinuation<ContinuityCaptureEngine.Still>
    private let done: @Sendable (Int64) -> Void
    private var result: Result<ContinuityCaptureEngine.Still, Error>?

    init(format: StillFormat, once: OnceContinuation<ContinuityCaptureEngine.Still>,
         done: @escaping @Sendable (Int64) -> Void) {
        self.format = format; self.once = once; self.done = done
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        if let error {
            result = .failure(CameraError.captureFailed(error.localizedDescription))
            return
        }
        guard let data = photo.fileDataRepresentation() else {
            result = .failure(CameraError.captureFailed("The camera returned no image data"))
            return
        }
        let d = photo.resolvedSettings.photoDimensions
        let size = StillEncoding.pixelSize(of: data) ?? PixelSize(width: Int(d.width), height: Int(d.height))
        result = .success(.init(data: data, dimensions: size, format: format))
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings,
                     error: Error?) {
        if let error, result == nil {
            result = .failure(CameraError.captureFailed(error.localizedDescription))
        }
        once.resume(with: result ?? .failure(CameraError.captureFailed("The camera returned no photo")))
        done(resolvedSettings.uniqueID)
    }
}

/// A continuation that can be resumed from several racing places; only the first wins.
final class OnceContinuation<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?
    private var pending: Result<T, Error>?

    func set(_ c: CheckedContinuation<T, Error>) {
        lock.lock()
        if let pending {
            self.pending = nil
            lock.unlock()
            c.resume(with: pending)
            return
        }
        continuation = c
        lock.unlock()
    }

    func resume(with result: Result<T, Error>) {
        lock.lock()
        if let c = continuation {
            continuation = nil
            lock.unlock()
            c.resume(with: result)
        } else {
            if pending == nil { pending = result }
            lock.unlock()
        }
    }

    func resume(throwing error: Error) { resume(with: .failure(error)) }
}

private extension AVCaptureDevice.FocusMode {
    var name: String {
        switch self {
        case .locked: "locked"
        case .autoFocus: "autoFocus"
        case .continuousAutoFocus: "continuousAutoFocus"
        @unknown default: "unknown(\(rawValue))"
        }
    }
}

private extension AVCaptureDevice.ExposureMode {
    var name: String {
        switch self {
        case .locked: "locked"
        case .autoExpose: "autoExpose"
        case .continuousAutoExposure: "continuousAutoExposure"
        case .custom: "custom"
        @unknown default: "unknown(\(rawValue))"
        }
    }
}

private extension AVCaptureDevice.WhiteBalanceMode {
    var name: String {
        switch self {
        case .locked: "locked"
        case .autoWhiteBalance: "autoWhiteBalance"
        case .continuousAutoWhiteBalance: "continuousAutoWhiteBalance"
        @unknown default: "unknown(\(rawValue))"
        }
    }
}
