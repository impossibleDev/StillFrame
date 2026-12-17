import AVFoundation
import CoreMedia
import Foundation
import LinkTransport
import VideoToolbox
import XCTest
@testable import CameraKit

@MainActor
final class CompanionCameraSourceTests: XCTestCase {
    private let camera = DiscoveredCamera(id: "usb:TEST-UDID", name: "iPhone (USB)", transport: .usb)

    private func makeSource(_ phone: FakePhone, configure: (inout CompanionCameraSource.Timing) -> Void = { _ in })
        -> CompanionCameraSource {
        var timing = CompanionCameraSource.Timing()
        timing.connectTimeout = .seconds(2)
        timing.heartbeatTimeout = .seconds(60) // tests that need it shorten it
        timing.deadLinkTimeout = .seconds(120)
        timing.backoffBase = .milliseconds(20)
        timing.backoffMax = .milliseconds(100)
        configure(&timing)
        return CompanionCameraSource(camera: camera, timing: timing) { phone.makeConnection($0) }
    }

    /// First photo on `orphanedPhotos`, or nil if none arrives in time.
    private func firstOrphan(of source: CompanionCameraSource, within limit: Duration = .seconds(3)) async -> CapturedPhoto? {
        let stream = source.orphanedPhotos
        let reader = Task { () -> CapturedPhoto? in
            var iterator = stream.makeAsyncIterator()
            return await iterator.next()
        }
        let timer = Task {
            try? await Task.sleep(for: limit)
            reader.cancel()
        }
        let photo = await reader.value
        timer.cancel()
        return photo
    }

    private func acks(_ conn: FakeLinkConnection?) -> [PhotoAck] {
        (conn?.sent ?? []).compactMap { if case .photoAck(let a) = $0 { a } else { nil } }
    }

    func testHandshakePublishesCapabilitiesSettingsAndStatus() async throws {
        let phone = FakePhone()
        let source = makeSource(phone)
        try await source.start()

        XCTAssertEqual(source.connectionState, .connected(detail: "USB"))
        XCTAssertEqual(source.transport, .usb)
        XCTAssertEqual(source.id, "companion:usb:TEST-UDID")
        XCTAssertEqual(source.displayName, "Test iPhone 15 Pro")
        let sentHello = phone.connection?.sent.first
        guard case .hello(let hello)? = sentHello else { return XCTFail("first message must be Hello, got \(String(describing: sentHello))") }
        XCTAssertEqual(hello.role, .mac)
        XCTAssertEqual(hello.protocolVersion, linkProtocolVersion)

        await waitUntil("capabilities") { source.capabilityReport != nil && source.deviceStatus != nil }
        XCTAssertEqual(source.capabilities.maxPhotoDimensions, PixelSize(width: 8064, height: 6048))
        XCTAssertEqual(source.settings.iso, 100)
        XCTAssertEqual(source.deviceStatus?.thermal, .nominal)
        await source.stop()
        XCTAssertEqual(source.connectionState, .disconnected)
        XCTAssertTrue(phone.connection?.isClosed ?? false)
    }

    func testCaptureSuccessVerifiesAndAcknowledges() async throws {
        let phone = FakePhone()
        let source = makeSource(phone)
        try await source.start()

        let photo = try await source.capturePhoto(format: .heic)
        let request = try XCTUnwrap(phone.captureRequests.first)
        XCTAssertEqual(photo.id, request.id)
        XCTAssertEqual(photo.format, .heic)
        XCTAssertEqual(photo.data, FakePhone.photoData(count: phone.photoByteCount, seed: 1))
        XCTAssertEqual(photo.dimensions, PixelSize(width: 8064, height: 6048))
        XCTAssertEqual(photo.settings.iso, 100)

        await waitUntil("ack") { phone.acks.count == 1 }
        XCTAssertEqual(phone.acks, [PhotoAck(id: request.id, accepted: true)])
        XCTAssertTrue(phone.unacknowledged.isEmpty)
        await source.stop()
    }

    func testChecksumMismatchRejectsThenAcceptsResend() async throws {
        let phone = FakePhone()
        phone.corruptNextTransmissions = 1
        let source = makeSource(phone)
        try await source.start()

        let photo = try await source.capturePhoto(format: .heic)
        XCTAssertEqual(photo.data, FakePhone.photoData(count: phone.photoByteCount, seed: 1))
        await waitUntil("second ack") { phone.acks.count == 2 }
        XCTAssertEqual(phone.acks.map(\.accepted), [false, true])
        XCTAssertEqual(phone.transmissions, 2)
        XCTAssertEqual(source.checksumFailureCount, 1)
        await source.stop()
    }

    func testChecksumMismatchFailsAfterRetryLimit() async throws {
        let phone = FakePhone()
        phone.corruptNextTransmissions = 100
        let source = makeSource(phone) { $0.maxChecksumFailures = 3 }
        try await source.start()

        do {
            _ = try await source.capturePhoto(format: .heic)
            XCTFail("expected failure")
        } catch let error as CameraError {
            guard case .captureFailed(let reason) = error else { return XCTFail("got \(error)") }
            XCTAssertTrue(reason.contains("verification"), reason)
        }
        phone.resendOnReject = false
        await waitUntil("three rejections") { phone.acks.count >= 3 }
        XCTAssertEqual(Array(phone.acks.prefix(3)).map(\.accepted), [false, false, false])
        XCTAssertFalse(phone.acks.contains { $0.accepted })
        // The source stays usable.
        phone.corruptNextTransmissions = 0
        let next = try await source.capturePhoto(format: .heic)
        XCTAssertEqual(next.data.count, phone.photoByteCount)
        await source.stop()
    }

    func testTruncatedTransferIsRejected() async throws {
        let phone = FakePhone()
        let source = makeSource(phone) { $0.captureTimeout = .milliseconds(400) }
        phone.transmitCaptures = false
        phone.resendOnReject = false
        try await source.start()

        let capture = Task { try await source.capturePhoto(format: .heic) }
        await waitUntil("request") { phone.captureRequests.count == 1 }
        let (header, data) = try XCTUnwrap(phone.unacknowledged.values.first)
        let conn = try XCTUnwrap(phone.connection)
        conn.deliver(.photoHeader(header))
        conn.deliver(.photoChunk(PhotoChunk(id: header.id, offset: 0, data: data.prefix(1000))))
        // A gap: offset does not follow on from what was received.
        conn.deliver(.photoChunk(PhotoChunk(id: header.id, offset: 5000, data: data.subdata(in: 5000..<6000))))
        await waitUntil("reject") { phone.acks.count == 1 }
        XCTAssertEqual(phone.acks.first?.accepted, false)
        do {
            _ = try await capture.value
            XCTFail("expected timeout")
        } catch {
            XCTAssertEqual(error as? CameraError, .timeout)
        }
        await source.stop()
    }

    func testCaptureTimeout() async throws {
        let phone = FakePhone()
        phone.transmitCaptures = false
        let source = makeSource(phone) { $0.captureTimeout = .milliseconds(300) }
        try await source.start()

        let started = Date()
        do {
            _ = try await source.capturePhoto(format: .heic)
            XCTFail("expected timeout")
        } catch {
            XCTAssertEqual(error as? CameraError, .timeout)
        }
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(started), 0.25)
        await source.stop()
    }

    func testCaptureFailedFromPhone() async throws {
        let phone = FakePhone()
        phone.failCaptureReason = "Camera interrupted"
        let source = makeSource(phone)
        try await source.start()
        do {
            _ = try await source.capturePhoto(format: .heic)
            XCTFail("expected failure")
        } catch {
            XCTAssertEqual(error as? CameraError, .captureFailed("Camera interrupted"))
        }
        await source.stop()
    }

    func testCaptureRequiresConnectionAndSupportedFormat() async throws {
        let phone = FakePhone()
        phone.capabilities.supportedStillFormats = [.heic]
        let source = makeSource(phone)
        do {
            _ = try await source.capturePhoto(format: .heic)
            XCTFail("expected notConnected")
        } catch {
            XCTAssertEqual(error as? CameraError, .notConnected)
        }
        try await source.start()
        await waitUntil("capabilities") { source.capabilityReport != nil }
        do {
            _ = try await source.capturePhoto(format: .proRAW)
            XCTFail("expected unsupported")
        } catch {
            XCTAssertEqual(error as? CameraError, .unsupported("proRAW stills"))
        }
        await source.stop()
    }

    func testDropMidTransferThenResendFulfilsPendingCapture() async throws {
        let phone = FakePhone()
        phone.transmitCaptures = false
        let source = makeSource(phone)
        try await source.start()

        let capture = Task { try await source.capturePhoto(format: .heic) }
        await waitUntil("request") { phone.captureRequests.count == 1 }
        // Half the file arrives, then the cable is pulled.
        let (header, data) = try XCTUnwrap(phone.unacknowledged.values.first)
        let first = try XCTUnwrap(phone.connection)
        first.deliver(.photoHeader(header))
        first.deliver(.photoChunk(PhotoChunk(id: header.id, offset: 0, data: data.prefix(data.count / 2))))
        try await Task.sleep(for: .milliseconds(50))
        first.fail("cable pulled")

        // The source reconnects by itself; the phone re-sends the unacknowledged photo on Hello.
        let photo = try await capture.value
        XCTAssertEqual(photo.id, header.id)
        XCTAssertEqual(photo.data, data)
        XCTAssertGreaterThanOrEqual(phone.connections.count, 2)
        XCTAssertEqual(source.connectionState, .connected(detail: "USB"))
        await waitUntil("ack on new connection") { phone.unacknowledged.isEmpty }
        XCTAssertTrue(acks(phone.connection).contains(PhotoAck(id: header.id, accepted: true)))
        await source.stop()
    }

    func testOrphanedResendAfterReconnectIsPublished() async throws {
        let phone = FakePhone()
        phone.transmitCaptures = false
        let source = makeSource(phone) { $0.captureTimeout = .milliseconds(200) }
        try await source.start()

        do {
            _ = try await source.capturePhoto(format: .heic)
            XCTFail("expected timeout")
        } catch {
            XCTAssertEqual(error as? CameraError, .timeout)
        }
        let heldID = try XCTUnwrap(phone.captureRequests.first?.id)
        XCTAssertNotNil(phone.unacknowledged[heldID])

        // Link drops and comes back; the phone re-sends the photo nobody is waiting for.
        phone.connection?.fail()
        let orphan = await firstOrphan(of: source)
        XCTAssertEqual(orphan?.id, heldID)
        XCTAssertEqual(orphan?.data.count, phone.photoByteCount)
        await waitUntil("acked") { phone.unacknowledged.isEmpty }

        // Normal captures carry on afterwards.
        phone.transmitCaptures = true
        let next = try await source.capturePhoto(format: .heic)
        XCTAssertNotEqual(next.id, heldID)
        await source.stop()
    }

    func testDuplicateResendIsAckedButDeliveredOnce() async throws {
        let phone = FakePhone()
        let source = makeSource(phone)
        try await source.start()
        let photo = try await source.capturePhoto(format: .heic)
        await waitUntil("ack") { phone.acks.count == 1 }

        // Replay the same photo, as if our ack had been lost.
        let data = photo.data
        let header = PhotoHeader(id: photo.id, format: .heic, byteCount: data.count, sha256: data.sha256Hex,
                                 dimensions: photo.dimensions, capturedAt: photo.capturedAt, settings: photo.settings)
        let conn = try XCTUnwrap(phone.connection)
        conn.deliver(.photoHeader(header))
        conn.deliver(.photoChunk(PhotoChunk(id: photo.id, offset: 0, data: data)))
        await waitUntil("second ack") { phone.acks.count == 2 }
        XCTAssertEqual(phone.acks.map(\.accepted), [true, true])

        // Nothing reached the orphan stream.
        let orphan = await firstOrphan(of: source, within: .milliseconds(150))
        XCTAssertNil(orphan)
        await source.stop()
    }

    func testApplySendsControlsAndReturnsRejections() async throws {
        let phone = FakePhone()
        phone.rejectFields = ["shutterSeconds": "Out of range"]
        let source = makeSource(phone)
        try await source.start()

        let rejected = try await source.apply(CameraControlRequest(iso: 400, shutterSeconds: 99, lock: [.focus]))
        XCTAssertEqual(rejected, ["shutterSeconds": "Out of range"])
        XCTAssertEqual(source.settings.iso, 400)
        XCTAssertTrue(source.settings.locked.isSuperset(of: [.iso, .focus]))
        XCTAssertEqual(phone.controlRequests.first?.iso, 400)
        await source.stop()
    }

    func testApplyTimeout() async throws {
        let phone = FakePhone()
        let source = makeSource(phone) { $0.applyTimeout = .milliseconds(200) }
        try await source.start()
        phone.connection?.onSend = nil // phone goes deaf
        do {
            try await source.apply(CameraControlRequest(iso: 200))
            XCTFail("expected timeout")
        } catch {
            XCTAssertEqual(error as? CameraError, .timeout)
        }
        await source.stop()
    }

    func testHeartbeatLossShowsReconnectingThenReconnects() async throws {
        let phone = FakePhone()
        let source = makeSource(phone) {
            $0.heartbeatTimeout = .milliseconds(200)
            $0.deadLinkTimeout = .milliseconds(600)
            $0.watchdogInterval = .milliseconds(20)
        }
        try await source.start()
        XCTAssertTrue(source.connectionState.isConnected)

        // Silence: soft "reconnecting" first.
        await waitUntil("soft reconnecting") {
            if case .reconnecting = source.connectionState { true } else { false }
        }
        XCTAssertEqual(phone.connections.count, 1)
        // A heartbeat brings it straight back without a new connection.
        phone.sendHeartbeat()
        await waitUntil("back") { source.connectionState.isConnected }
        XCTAssertEqual(phone.connections.count, 1)

        // Long silence: the link is dropped and re-opened; the phone answers the new Hello.
        await waitUntil(timeout: 3, "new connection") { phone.connections.count >= 2 }
        XCTAssertTrue(phone.connections[0].isClosed)
        await waitUntil("reconnected") { source.connectionState.isConnected }
        await source.stop()
    }

    func testReconnectWaitsWhileCameraIsNotDiscovered() async throws {
        let phone = FakePhone()
        let source = makeSource(phone)
        try await source.start()
        source.updateDiscovery(nil)
        phone.connection?.fail()
        await waitUntil("reconnecting") {
            if case .reconnecting = source.connectionState { true } else { false }
        }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(phone.connections.count, 1, "must not retry while the camera is not listed")

        source.updateDiscovery(DiscoveredCamera(id: camera.id, name: camera.name, transport: .network))
        await waitUntil("reconnected") { source.connectionState.isConnected }
        XCTAssertEqual(phone.connections.count, 2)
        XCTAssertEqual(source.connectionState, .connected(detail: "Wi-Fi"))
        XCTAssertEqual(source.transport, .network)
        await source.stop()
    }

    func testProtocolVersionMismatchFails() async throws {
        let phone = FakePhone()
        phone.hello.protocolVersion = linkProtocolVersion + 1
        let source = makeSource(phone)
        do {
            try await source.start()
            XCTFail("expected failure")
        } catch {
            guard case .failed(let reason) = source.connectionState else { return XCTFail("\(source.connectionState)") }
            XCTAssertTrue(reason.contains("protocol"), reason)
        }
        await source.stop()
    }

    // MARK: Preview

    func testPreviewFramesBuildAndEnqueue() async throws {
        let (format, frames) = try encodeH264Frames(count: 3)
        XCTAssertTrue(frames.first?.isKeyframe ?? false)

        let description = try VideoSampleBuilder.formatDescription(for: format)
        let dims = CMVideoFormatDescriptionGetDimensions(description)
        XCTAssertEqual(Int(dims.width), 320)
        XCTAssertEqual(Int(dims.height), 240)

        let sample = try VideoSampleBuilder.sampleBuffer(for: frames[0], format: description)
        XCTAssertEqual(CMSampleBufferGetTotalSampleSize(sample), frames[0].data.count)
        let attachments = try XCTUnwrap(CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
            as? [[CFString: Any]])
        XCTAssertEqual(attachments.first?[kCMSampleAttachmentKey_DisplayImmediately] as? Bool, true)

        // Through the source: frames before a keyframe are dropped, the rest are enqueued.
        let phone = FakePhone()
        let source = makeSource(phone)
        try await source.start()
        let conn = try XCTUnwrap(phone.connection)
        conn.deliver(.videoFormat(format))
        if frames.count > 1 { conn.deliver(.videoFrame(frames[1])) } // delta before keyframe
        for frame in frames { conn.deliver(.videoFrame(frame)) }
        await waitUntil("enqueued") { source.preview.framesEnqueued == frames.count }
        XCTAssertEqual(source.preview.framesDropped, frames.count > 1 && !frames[1].isKeyframe ? 1 : 0)
        XCTAssertNil(source.preview.lastError)
        XCTAssertTrue(source.previewLayer is AVSampleBufferDisplayLayer)
        await source.stop()
    }

    func testBadParameterSetsAreReported() {
        XCTAssertThrowsError(try VideoSampleBuilder.formatDescription(
            for: VideoFormat(codec: .h264, dimensions: PixelSize(width: 1, height: 1), parameterSets: [])))
        XCTAssertThrowsError(try VideoSampleBuilder.formatDescription(
            for: VideoFormat(codec: .h264, dimensions: PixelSize(width: 1, height: 1),
                             parameterSets: [Data([0, 1, 2]), Data([3])])))
    }
}

// MARK: - H.264 test stream

/// Encodes `count` small synthetic frames with VideoToolbox and returns them in the link's
/// wire form (parameter sets + AVCC access units).
func encodeH264Frames(count: Int) throws -> (VideoFormat, [VideoFrame]) {
    let width: Int32 = 320, height: Int32 = 240
    var sessionOut: VTCompressionSession?
    var status = VTCompressionSessionCreate(allocator: nil, width: width, height: height,
                                            codecType: kCMVideoCodecType_H264, encoderSpecification: nil,
                                            imageBufferAttributes: nil, compressedDataAllocator: nil,
                                            outputCallback: nil, refcon: nil, compressionSessionOut: &sessionOut)
    guard status == noErr, let session = sessionOut else { throw XCTSkip("No H.264 encoder (\(status))") }
    defer { VTCompressionSessionInvalidate(session) }
    VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
    VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
    VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: 60 as CFNumber)

    final class Collector: @unchecked Sendable {
        let lock = NSLock()
        var samples: [CMSampleBuffer] = []
    }
    let collector = Collector()
    for i in 0..<count {
        var pixelBuffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, Int(width), Int(height), kCVPixelFormatType_32BGRA, nil, &pixelBuffer)
        guard let pixelBuffer else { throw XCTSkip("No pixel buffer") }
        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        if let base = CVPixelBufferGetBaseAddress(pixelBuffer) {
            memset(base, Int32(40 + i * 60), CVPixelBufferGetDataSize(pixelBuffer))
        }
        CVPixelBufferUnlockBaseAddress(pixelBuffer, [])
        let pts = CMTime(value: CMTimeValue(i), timescale: 30)
        status = VTCompressionSessionEncodeFrame(session, imageBuffer: pixelBuffer, presentationTimeStamp: pts,
                                                 duration: CMTime(value: 1, timescale: 30), frameProperties: nil,
                                                 infoFlagsOut: nil) { status, _, sample in
            guard status == noErr, let sample else { return }
            collector.lock.withLock { collector.samples.append(sample) }
        }
        guard status == noErr else { throw XCTSkip("Encode failed (\(status))") }
    }
    VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
    let samples = collector.lock.withLock { collector.samples }
    guard let first = samples.first, let desc = CMSampleBufferGetFormatDescription(first) else {
        throw XCTSkip("Encoder produced no frames")
    }

    var setCount = 0
    CMVideoFormatDescriptionGetH264ParameterSetAtIndex(desc, parameterSetIndex: 0, parameterSetPointerOut: nil,
                                                       parameterSetSizeOut: nil, parameterSetCountOut: &setCount,
                                                       nalUnitHeaderLengthOut: nil)
    var sets: [Data] = []
    for index in 0..<setCount {
        var pointer: UnsafePointer<UInt8>?
        var size = 0
        CMVideoFormatDescriptionGetH264ParameterSetAtIndex(desc, parameterSetIndex: index, parameterSetPointerOut: &pointer,
                                                           parameterSetSizeOut: &size, parameterSetCountOut: nil,
                                                           nalUnitHeaderLengthOut: nil)
        if let pointer { sets.append(Data(bytes: pointer, count: size)) }
    }
    let format = VideoFormat(codec: .h264, dimensions: PixelSize(width: Int(width), height: Int(height)), parameterSets: sets)

    let frames: [VideoFrame] = samples.compactMap { sample in
        guard let block = CMSampleBufferGetDataBuffer(sample) else { return nil }
        var length = 0
        var pointer: UnsafeMutablePointer<CChar>?
        guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length,
                                          dataPointerOut: &pointer) == noErr, let pointer else { return nil }
        let notSync = (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]])?
            .first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false
        return VideoFrame(presentationTime: CMSampleBufferGetPresentationTimeStamp(sample).seconds,
                          isKeyframe: !notSync, data: Data(bytes: pointer, count: length))
    }
    return (format, frames)
}
