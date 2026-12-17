@preconcurrency import AVFoundation
import VideoToolbox
import LinkProtocol
import os

/// Encodes camera samples into a real-time H.264 preview stream.
///
/// Output fits inside 1920×1080 keeping the camera's aspect ratio (so a 4:3 still and its live
/// preview line up: 1440×1080), dropping to a 1280×720 box when the phone is hot or the
/// encoder refuses the larger size. 30 fps, keyframe every second, no B-frames, ~8 Mbps.
/// `encode` is called on the camera's video queue; output handlers run on VideoToolbox's thread.
final class PreviewEncoder: @unchecked Sendable {
    struct Box { var width: Int32; var height: Int32 }
    static let primaryBox = Box(width: 1920, height: 1080)
    static let fallbackBox = Box(width: 1280, height: 720)
    static let bitRate = 8_000_000
    static let frameRate = 30

    private struct Control {
        var enabled = false
        var forceKeyframe = true
        var resendFormat = true
        var rebuild = false
        var lastParameterSets: [Data] = []
    }

    private let control = OSAllocatedUnfairLock(initialState: Control())

    /// Called with parameter sets before the first frame and whenever they change.
    var onFormat: (@Sendable (VideoFormat) -> Void)?
    var onFrame: (@Sendable (VideoFrame) -> Void)?

    // Video-queue state.
    private var session: VTCompressionSession?
    private var transfer: VTPixelTransferSession?
    private var sourceSize: (Int32, Int32) = (0, 0)
    private var outputSize: (Int32, Int32) = (0, 0)
    private var useFallbackBox = false
    private var thermalToken: NSObjectProtocol?

    init() {
        thermalToken = NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: nil
        ) { [weak self] _ in
            self?.control.withLock { $0.rebuild = true }
        }
    }

    deinit {
        if let thermalToken { NotificationCenter.default.removeObserver(thermalToken) }
    }

    /// Encoding runs only while a Mac is connected.
    func setEnabled(_ enabled: Bool) {
        control.withLock { $0.enabled = enabled }
    }

    /// Start a fresh stream for a new connection: resend the format, begin with a keyframe.
    func restartStream() {
        control.withLock {
            $0.forceKeyframe = true
            $0.resendFormat = true
        }
    }

    /// Ask for a keyframe as soon as possible (after frames were dropped).
    func requestKeyframe() {
        control.withLock { $0.forceKeyframe = true }
    }

    /// Current encoded size, for display. Video-queue state, read loosely.
    var currentOutputSize: PixelSize { PixelSize(width: Int(outputSize.0), height: Int(outputSize.1)) }

    func encode(_ sampleBuffer: CMSampleBuffer) {
        let (enabled, forceKeyframe, rebuild) = control.withLock { state -> (Bool, Bool, Bool) in
            defer { state.rebuild = false }
            return (state.enabled, state.forceKeyframe, state.rebuild)
        }
        guard enabled, let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let width = Int32(CVPixelBufferGetWidth(pixelBuffer))
        let height = Int32(CVPixelBufferGetHeight(pixelBuffer))

        if rebuild || session == nil || sourceSize != (width, height) {
            if !makeSession(sourceWidth: width, sourceHeight: height) { return }
        }
        guard let session else { return }

        var input: CVPixelBuffer = pixelBuffer
        if outputSize != sourceSize {
            guard let pool = VTCompressionSessionGetPixelBufferPool(session) else { return }
            var scaled: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &scaled) == kCVReturnSuccess,
                  let scaled, let transfer,
                  VTPixelTransferSessionTransferImage(transfer, from: pixelBuffer, to: scaled) == noErr else { return }
            input = scaled
        }

        var properties: CFDictionary?
        if forceKeyframe {
            properties = [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary
        }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let duration = CMSampleBufferGetDuration(sampleBuffer)
        let status = VTCompressionSessionEncodeFrame(
            session, imageBuffer: input, presentationTimeStamp: pts, duration: duration,
            frameProperties: properties, infoFlagsOut: nil
        ) { [weak self] status, _, sample in
            self?.handleOutput(status: status, sample: sample)
        }
        if status == kVTInvalidSessionErr {
            // Invalidated by the system (e.g. after backgrounding); rebuild on the next frame.
            teardown()
        }
    }

    // MARK: - Session

    private func makeSession(sourceWidth: Int32, sourceHeight: Int32) -> Bool {
        teardown()
        let hot = ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
        let boxes = (hot || useFallbackBox) ? [Self.fallbackBox] : [Self.primaryBox, Self.fallbackBox]
        for box in boxes {
            let size = Self.fit(width: sourceWidth, height: sourceHeight, in: box)
            if let created = Self.createSession(width: size.0, height: size.1) {
                session = created
                sourceSize = (sourceWidth, sourceHeight)
                outputSize = size
                if size != sourceSize {
                    var t: VTPixelTransferSession?
                    VTPixelTransferSessionCreate(allocator: kCFAllocatorDefault, pixelTransferSessionOut: &t)
                    if let t {
                        VTSessionSetProperty(t, key: kVTPixelTransferPropertyKey_ScalingMode, value: kVTScalingMode_Normal)
                        VTSessionSetProperty(t, key: kVTPixelTransferPropertyKey_RealTime, value: kCFBooleanTrue)
                    }
                    transfer = t
                    if t == nil { teardown(); continue }
                }
                control.withLock { $0.forceKeyframe = true; $0.resendFormat = true }
                return true
            }
            useFallbackBox = true
        }
        return false
    }

    private func teardown() {
        if let session {
            VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
            VTCompressionSessionInvalidate(session)
        }
        if let transfer { VTPixelTransferSessionInvalidate(transfer) }
        session = nil
        transfer = nil
        sourceSize = (0, 0)
    }

    /// Fits a source size inside a box, preserving aspect ratio, with even dimensions.
    static func fit(width: Int32, height: Int32, in box: Box) -> (Int32, Int32) {
        let landscape = width >= height
        let boxW = landscape ? box.width : box.height
        let boxH = landscape ? box.height : box.width
        let scale = min(1, min(Double(boxW) / Double(width), Double(boxH) / Double(height)))
        let w = Int32((Double(width) * scale / 2).rounded()) * 2
        let h = Int32((Double(height) * scale / 2).rounded()) * 2
        return (w, h)
    }

    private static func createSession(width: Int32, height: Int32) -> VTCompressionSession? {
        // Low-latency rate control first (no frame reordering by design); plain real-time as fallback.
        let specs: [CFDictionary?] = [
            [kVTVideoEncoderSpecification_EnableLowLatencyRateControl: kCFBooleanTrue] as CFDictionary,
            nil,
        ]
        for (index, spec) in specs.enumerated() {
            var session: VTCompressionSession?
            let status = VTCompressionSessionCreate(
                allocator: kCFAllocatorDefault, width: width, height: height,
                codecType: kCMVideoCodecType_H264, encoderSpecification: spec,
                imageBufferAttributes: nil, compressedDataAllocator: nil,
                outputCallback: nil, refcon: nil, compressionSessionOut: &session
            )
            guard status == noErr, let session else { continue }
            let lowLatency = index == 0
            let profile = lowLatency ? kVTProfileLevel_H264_ConstrainedHigh_AutoLevel : kVTProfileLevel_H264_High_AutoLevel
            let properties: [CFString: CFTypeRef] = [
                kVTCompressionPropertyKey_RealTime: kCFBooleanTrue,
                kVTCompressionPropertyKey_ProfileLevel: profile,
                kVTCompressionPropertyKey_AllowFrameReordering: kCFBooleanFalse,
                kVTCompressionPropertyKey_MaxKeyFrameInterval: NSNumber(value: frameRate),
                kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration: NSNumber(value: 1.0),
                kVTCompressionPropertyKey_ExpectedFrameRate: NSNumber(value: frameRate),
                kVTCompressionPropertyKey_AverageBitRate: NSNumber(value: bitRate),
                // Hard cap: 1.5× the average over one second, in bytes.
                kVTCompressionPropertyKey_DataRateLimits: [NSNumber(value: bitRate * 3 / 16), NSNumber(value: 1)] as CFArray,
            ]
            for (key, value) in properties {
                VTSessionSetProperty(session, key: key, value: value)
            }
            VTCompressionSessionPrepareToEncodeFrames(session)
            return session
        }
        return nil
    }

    // MARK: - Output

    private func handleOutput(status: OSStatus, sample: CMSampleBuffer?) {
        guard status == noErr, let sample, CMSampleBufferDataIsReady(sample),
              let formatDescription = CMSampleBufferGetFormatDescription(sample),
              let dataBuffer = CMSampleBufferGetDataBuffer(sample) else { return }

        var parameterSetCount = 0
        var nalLengthSize: Int32 = 0
        CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            formatDescription, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil,
            parameterSetCountOut: &parameterSetCount, nalUnitHeaderLengthOut: &nalLengthSize
        )
        var parameterSets: [Data] = []
        for index in 0..<parameterSetCount {
            var pointer: UnsafePointer<UInt8>?
            var size = 0
            let result = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                formatDescription, parameterSetIndex: index, parameterSetPointerOut: &pointer,
                parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil
            )
            if result == noErr, let pointer { parameterSets.append(Data(bytes: pointer, count: size)) }
        }

        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
        let notSync = attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false
        let isKeyframe = !notSync

        let length = CMBlockBufferGetDataLength(dataBuffer)
        var data = Data(count: length)
        let copied = data.withUnsafeMutableBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return -1 }
            return CMBlockBufferCopyDataBytes(dataBuffer, atOffset: 0, dataLength: length, destination: base)
        }
        guard copied == kCMBlockBufferNoErr else { return }
        if nalLengthSize != 4 {
            guard let converted = Self.toFourByteLengths(data, lengthSize: Int(nalLengthSize)) else { return }
            data = converted
        }

        let parameterSetsCopy = parameterSets
        let sendFormat = control.withLock { state -> Bool in
            let changed = state.resendFormat || state.lastParameterSets != parameterSetsCopy
            if changed {
                state.resendFormat = false
                state.lastParameterSets = parameterSetsCopy
            }
            if isKeyframe { state.forceKeyframe = false }
            return changed
        }
        if sendFormat {
            let dims = CMVideoFormatDescriptionGetDimensions(formatDescription)
            onFormat?(VideoFormat(codec: .h264, dimensions: PixelSize(width: Int(dims.width), height: Int(dims.height)),
                                  parameterSets: parameterSets))
        }
        let pts = CMSampleBufferGetPresentationTimeStamp(sample)
        onFrame?(VideoFrame(presentationTime: pts.seconds, isKeyframe: isKeyframe, data: data))
    }

    /// Rewrites NAL length prefixes of 1/2/3 bytes as 4-byte big-endian (AVCC as the protocol expects).
    static func toFourByteLengths(_ data: Data, lengthSize: Int) -> Data? {
        guard (1...4).contains(lengthSize) else { return nil }
        var out = Data(capacity: data.count + data.count / 100)
        var offset = data.startIndex
        while offset < data.endIndex {
            guard offset + lengthSize <= data.endIndex else { return nil }
            var length = 0
            for i in 0..<lengthSize { length = (length << 8) | Int(data[offset + i]) }
            offset += lengthSize
            guard offset + length <= data.endIndex else { return nil }
            var be = UInt32(length).bigEndian
            withUnsafeBytes(of: &be) { out.append(contentsOf: $0) }
            out.append(data[offset..<(offset + length)])
            offset += length
        }
        return out
    }
}
