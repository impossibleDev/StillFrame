import XCTest
@testable import LinkProtocol

final class LinkCodecTests: XCTestCase {
    // Millisecond-exact dates survive the ISO 8601 (fractional) encoding.
    private let date = Date(timeIntervalSince1970: 1_797_500_000.125)
    private let photoID = UUID(uuidString: "0F1E2D3C-4B5A-6978-8796-A5B4C3D2E1F0")!

    private var settings: CameraSettings {
        CameraSettings(iso: 100, shutterSeconds: 1.0 / 50, lensPosition: 0.42, whiteBalanceTemperature: 5200,
                       whiteBalanceTint: -3.5, exposureBias: 0.3, locked: [.iso, .focus], isAdjusting: false)
    }

    /// One sample per message type; the switch keeps this exhaustive when types are added.
    private func sample(_ type: LinkMessageType) -> LinkMessage {
        switch type {
        case .hello:
            return .hello(Hello(role: .camera, deviceName: "Ana’s iPhone 15 Pro", deviceModel: "iPhone16,1",
                                osVersion: "27.0", appVersion: "1.0 (7)"))
        case .capabilities:
            let caps = CameraCapabilities(
                maxPhotoDimensions: PixelSize(width: 8064, height: 6048),
                supportedPhotoDimensions: [PixelSize(width: 4032, height: 3024), PixelSize(width: 8064, height: 6048)],
                supportedStillFormats: [.heic, .jpeg, .proRAW], supportsProRAW: true,
                isoRange: ControlRange(min: 25, max: 6400), shutterRange: ControlRange(min: 1.0 / 8000, max: 1),
                lensPositionRange: ControlRange(min: 0, max: 1),
                whiteBalanceTemperatureRange: ControlRange(min: 2000, max: 10000),
                exposureBiasRange: ControlRange(min: -8, max: 8),
                lockableProperties: [.exposure, .focus, .whiteBalance])
            return .capabilities(CapabilityReport(sourceKind: "companion", deviceName: "iPhone", deviceModel: "iPhone16,1",
                                                  osVersion: "27.0", generatedAt: date, capabilities: caps,
                                                  probes: ["isExposureModeSupported(.custom)": "true"]))
        case .settings:
            return .settings(settings)
        case .setControls:
            return .setControls(CameraControlRequest(iso: 200, shutterSeconds: 1.0 / 100, lock: [.whiteBalance], unlock: [.focus]))
        case .captureRequest:
            return .captureRequest(CaptureRequest(id: photoID, format: .heic, maxDimensions: PixelSize(width: 4032, height: 3024)))
        case .photoHeader:
            return .photoHeader(PhotoHeader(id: photoID, format: .heic, byteCount: 5_000_000,
                                            sha256: String(repeating: "ab", count: 32),
                                            dimensions: PixelSize(width: 4032, height: 3024), capturedAt: date, settings: settings))
        case .photoChunk:
            return .photoChunk(PhotoChunk(id: photoID, offset: 3 * 262_144, data: Data((0..<1000).map { UInt8($0 % 251) })))
        case .photoAck:
            return .photoAck(PhotoAck(id: photoID, accepted: true))
        case .captureFailed:
            return .captureFailed(CaptureFailed(id: photoID, reason: "Camera busy"))
        case .videoFormat:
            return .videoFormat(VideoFormat(codec: .hevc, dimensions: PixelSize(width: 1280, height: 720),
                                            parameterSets: [Data([0x40, 0x01, 0x0C]), Data([0x42, 0x01]), Data([0x44])]))
        case .videoFrame:
            return .videoFrame(VideoFrame(presentationTime: 12345.678901, isKeyframe: true, data: Data(repeating: 0x5A, count: 4096)))
        case .heartbeat:
            return .heartbeat(Heartbeat(sentAt: date))
        case .deviceStatus:
            return .deviceStatus(DeviceStatus(batteryLevel: 0.55, isCharging: true, thermal: .fair))
        case .controlResult:
            return .controlResult(ControlResult(rejected: ["iso": "out of range"], settings: settings))
        }
    }

    private var allTypes: [LinkMessageType] { (0...UInt8.max).compactMap(LinkMessageType.init(rawValue:)) }
    private var allSamples: [LinkMessage] { allTypes.map(sample) }

    func testEveryTypeIsCovered() {
        XCTAssertEqual(allTypes.count, 14)
    }

    func testRoundTripEveryMessage() throws {
        for message in allSamples {
            let frame = try LinkCodec.encode(message)
            let length = Int(frame[0]) << 24 | Int(frame[1]) << 16 | Int(frame[2]) << 8 | Int(frame[3])
            XCTAssertEqual(length, frame.count - 4, "\(message.type)")
            XCTAssertEqual(frame[4], message.type.rawValue)
            var decoder = LinkFrameDecoder()
            let decoded = try decoder.append(frame)
            XCTAssertEqual(decoded, [message], "\(message.type)")
            XCTAssertEqual(decoder.bufferedByteCount, 0)
        }
    }

    func testVideoFrameNotKeyframeAndEmptyPayloads() throws {
        let messages: [LinkMessage] = [
            .videoFrame(VideoFrame(presentationTime: -0.5, isKeyframe: false, data: Data())),
            .photoChunk(PhotoChunk(id: photoID, offset: 0, data: Data())),
            .videoFormat(VideoFormat(codec: .h264, dimensions: PixelSize(width: 1, height: 1), parameterSets: [])),
        ]
        var decoder = LinkFrameDecoder()
        let stream = try messages.reduce(into: Data()) { $0.append(try LinkCodec.encode($1)) }
        XCTAssertEqual(try decoder.append(stream), messages)
    }

    func testByteByByteFeeding() throws {
        let stream = try allSamples.reduce(into: Data()) { $0.append(try LinkCodec.encode($1)) }
        var decoder = LinkFrameDecoder()
        var decoded: [LinkMessage] = []
        for byte in stream {
            decoded += try decoder.append(Data([byte]))
        }
        XCTAssertEqual(decoded, allSamples)
        XCTAssertEqual(decoder.bufferedByteCount, 0)
    }

    func testManyFramesInOneChunkAndOddSplits() throws {
        var expected: [LinkMessage] = []
        for i in 0..<300 {
            expected.append(sample(allTypes[i % allTypes.count]))
        }
        let stream = try expected.reduce(into: Data()) { $0.append(try LinkCodec.encode($1)) }

        var one = LinkFrameDecoder()
        XCTAssertEqual(try one.append(stream), expected)

        // Uneven chunk sizes straddling frame boundaries.
        var split = LinkFrameDecoder()
        var decoded: [LinkMessage] = []
        var index = stream.startIndex
        var size = 1
        while index < stream.endIndex {
            let end = min(index + size, stream.endIndex)
            decoded += try split.append(stream.subdata(in: index..<end))
            index = end
            size = size * 7 % 1013 + 1
        }
        XCTAssertEqual(decoded, expected)
    }

    func testDecoderAcceptsSlicedInput() throws {
        // Data slices with a non-zero startIndex must work.
        let frame = try LinkCodec.encode(sample(.photoChunk))
        let padded = Data([9, 9, 9]) + frame
        var decoder = LinkFrameDecoder()
        XCTAssertEqual(try decoder.append(padded[3...]), [sample(.photoChunk)])
    }

    func testOversizeFrameRejectedFromHeaderAlone() {
        let length = UInt32(LinkCodec.maxFrameLength + 1)
        let header = Data([UInt8(length >> 24), UInt8(length >> 16 & 0xFF), UInt8(length >> 8 & 0xFF), UInt8(length & 0xFF)])
        var decoder = LinkFrameDecoder()
        XCTAssertThrowsError(try decoder.append(header)) { error in
            XCTAssertEqual(error as? LinkCodecError, .frameTooLarge(LinkCodec.maxFrameLength + 1))
        }
    }

    func testMaximumSizeFrameAccepted() throws {
        let payload = Data(count: LinkCodec.maxFrameLength - 1 - 24)
        let message = LinkMessage.photoChunk(PhotoChunk(id: photoID, offset: 0, data: payload))
        let frame = try LinkCodec.encode(message)
        XCTAssertEqual(frame.count, LinkCodec.maxFrameLength + 4)
        var decoder = LinkFrameDecoder()
        XCTAssertEqual(try decoder.append(frame), [message])
    }

    func testOversizeEncodeRejected() {
        let payload = Data(count: LinkCodec.maxFrameLength)
        XCTAssertThrowsError(try LinkCodec.encode(.photoChunk(PhotoChunk(id: photoID, offset: 0, data: payload)))) { error in
            XCTAssertEqual(error as? LinkCodecError, .frameTooLarge(LinkCodec.maxFrameLength + 25))
        }
    }

    func testUnknownTypeRejected() {
        var decoder = LinkFrameDecoder()
        XCTAssertThrowsError(try decoder.append(Data([0, 0, 0, 3, 200, 1, 2]))) { error in
            XCTAssertEqual(error as? LinkCodecError, .unknownMessageType(200))
        }
    }

    func testEmptyFrameRejected() {
        var decoder = LinkFrameDecoder()
        XCTAssertThrowsError(try decoder.append(Data([0, 0, 0, 0]))) { error in
            XCTAssertEqual(error as? LinkCodecError, .emptyFrame)
        }
    }

    func testMalformedBodies() {
        // photoChunk shorter than its 24-byte header.
        XCTAssertThrowsError(try LinkCodec.decodeBody(type: LinkMessageType.photoChunk.rawValue, body: Data(count: 10))) {
            guard case .malformedBody(.photoChunk, _)? = $0 as? LinkCodecError else { return XCTFail("\($0)") }
        }
        // videoFormat with an unknown codec.
        XCTAssertThrowsError(try LinkCodec.decodeBody(type: LinkMessageType.videoFormat.rawValue, body: Data([9, 0, 0, 0, 1, 0, 0, 0, 1, 0]))) {
            guard case .malformedBody(.videoFormat, _)? = $0 as? LinkCodecError else { return XCTFail("\($0)") }
        }
        // Invalid JSON.
        XCTAssertThrowsError(try LinkCodec.decodeBody(type: LinkMessageType.hello.rawValue, body: Data("{".utf8))) {
            guard case .malformedBody(.hello, _)? = $0 as? LinkCodecError else { return XCTFail("\($0)") }
        }
    }

    func testBinaryLayouts() throws {
        let chunk = try LinkCodec.encodeBody(.photoChunk(PhotoChunk(id: photoID, offset: 0x0102_0304_0506, data: Data([0xAA, 0xBB]))))
        XCTAssertEqual(Array(chunk.prefix(16)), [0x0F, 0x1E, 0x2D, 0x3C, 0x4B, 0x5A, 0x69, 0x78, 0x87, 0x96, 0xA5, 0xB4, 0xC3, 0xD2, 0xE1, 0xF0])
        XCTAssertEqual(Array(chunk[16..<24]), [0, 0, 1, 2, 3, 4, 5, 6])
        XCTAssertEqual(Array(chunk[24...]), [0xAA, 0xBB])

        let frame = try LinkCodec.encodeBody(.videoFrame(VideoFrame(presentationTime: 1.0, isKeyframe: true, data: Data([7]))))
        XCTAssertEqual(Array(frame), [0x3F, 0xF0, 0, 0, 0, 0, 0, 0, 0x01, 0x07])

        let format = try LinkCodec.encodeBody(.videoFormat(VideoFormat(codec: .h264, dimensions: PixelSize(width: 1920, height: 1080),
                                                                       parameterSets: [Data([0x67, 0x42]), Data([0x68])])))
        XCTAssertEqual(Array(format), [1, 0, 0, 0x07, 0x80, 0, 0, 0x04, 0x38, 2, 0, 0, 0, 2, 0x67, 0x42, 0, 0, 0, 1, 0x68])
    }

    func testDatesAreISO8601AndPlainISOIsAccepted() throws {
        let body = try LinkCodec.encodeBody(.heartbeat(Heartbeat(sentAt: date)))
        let json = try XCTUnwrap(String(data: body, encoding: .utf8))
        XCTAssertTrue(json.contains("Z\""), json)
        XCTAssertTrue(json.contains(".125Z"), json)

        let plain = Data(#"{"sentAt":"2026-12-17T10:15:30Z"}"#.utf8)
        let decoded = try LinkCodec.decodeBody(type: LinkMessageType.heartbeat.rawValue, body: plain)
        guard case .heartbeat(let hb) = decoded else { return XCTFail() }
        XCTAssertEqual(hb.sentAt.timeIntervalSince1970, 1_797_502_530, accuracy: 0.001)
    }
}
