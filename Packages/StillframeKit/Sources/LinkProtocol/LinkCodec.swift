import Foundation

// MARK: - Frame and body layouts
//
// Frame (every message):
//   offset 0   UInt32 BE   length = 1 + body.count   (1 ... LinkCodec.maxFrameLength)
//   offset 4   UInt8       LinkMessageType raw value
//   offset 5   body        `length - 1` bytes
//
// JSON bodies (.hello, .capabilities, .settings, .setControls, .captureRequest, .photoHeader,
// .photoAck, .captureFailed, .heartbeat, .deviceStatus, .controlResult):
//   UTF-8 JSON of the associated Codable value. Dates are ISO 8601 strings in UTC with
//   millisecond fractional seconds ("2026-12-17T10:15:30.125Z"); the decoder also accepts
//   ISO 8601 without fractional seconds.
//
// Binary bodies (all integers big-endian):
//   .photoChunk
//     0   16 bytes   photo id, UUID bytes in RFC 4122 order (uuid_t)
//     16  UInt64     byte offset of this chunk within the photo file
//     24  ...        chunk bytes (rest of the body, may be empty)
//
//   .videoFormat
//     0   UInt8      VideoCodec raw value (1 = H.264, 2 = HEVC)
//     1   UInt32     width in pixels
//     5   UInt32     height in pixels
//     9   UInt8      parameter-set count N (0 ... 255)
//     10  N times:   UInt32 length L, then L bytes (one parameter set, no start code)
//     No trailing bytes allowed.
//
//   .videoFrame
//     0   UInt64     presentation time, seconds, IEEE 754 binary64 bit pattern
//     8   UInt8      flags: bit 0 = keyframe; other bits reserved, sent as 0, ignored on read
//     9   ...        AVCC sample data (rest of the body)

/// Errors raised while encoding or decoding link frames. LinkTransport maps these onto
/// `LinkTransportError` (`.frameTooLarge` / `.malformedFrame`).
public enum LinkCodecError: Error, Sendable, Equatable, CustomStringConvertible {
    /// A frame's length field (type + body) exceeds `LinkCodec.maxFrameLength`.
    case frameTooLarge(Int)
    /// A frame's length field is 0, so it has no type byte.
    case emptyFrame
    case unknownMessageType(UInt8)
    /// The body could not be encoded or decoded for the given message type.
    case malformedBody(LinkMessageType, String)

    public var description: String {
        switch self {
        case .frameTooLarge(let n): "frame too large (\(n) bytes, max \(LinkCodec.maxFrameLength))"
        case .emptyFrame: "empty frame (length 0)"
        case .unknownMessageType(let t): "unknown message type \(t)"
        case .malformedBody(let t, let why): "malformed \(t) body: \(why)"
        }
    }
}

public enum LinkCodec {
    /// Largest allowed value of the frame length field (type byte + body): 16 MiB.
    public static let maxFrameLength = 16 * 1024 * 1024
    /// Size of the length prefix.
    public static let lengthPrefixSize = 4

    /// Encodes `m` as one complete frame: `[UInt32 BE length][UInt8 type][body]`.
    public static func encode(_ m: LinkMessage) throws -> Data {
        var out = Data()
        out.reserveCapacity(lengthPrefixSize + 1 + estimatedBodySize(m))
        out.append(contentsOf: [0, 0, 0, 0])
        out.append(m.type.rawValue)
        try appendBody(of: m, to: &out)
        let length = out.count - lengthPrefixSize
        guard length <= maxFrameLength else { throw LinkCodecError.frameTooLarge(length) }
        let be = UInt32(length).bigEndian
        withUnsafeBytes(of: be) { out.replaceSubrange(0..<4, with: $0) }
        return out
    }

    /// Encodes only the body of `m` (no length prefix, no type byte).
    public static func encodeBody(_ m: LinkMessage) throws -> Data {
        var out = Data()
        try appendBody(of: m, to: &out)
        return out
    }

    /// Decodes a message from its type byte and body.
    public static func decodeBody(type rawType: UInt8, body: Data) throws -> LinkMessage {
        guard let type = LinkMessageType(rawValue: rawType) else {
            throw LinkCodecError.unknownMessageType(rawType)
        }
        do {
            switch type {
            case .hello: return .hello(try json(Hello.self, body))
            case .capabilities: return .capabilities(try json(CapabilityReport.self, body))
            case .settings: return .settings(try json(CameraSettings.self, body))
            case .setControls: return .setControls(try json(CameraControlRequest.self, body))
            case .captureRequest: return .captureRequest(try json(CaptureRequest.self, body))
            case .photoHeader: return .photoHeader(try json(PhotoHeader.self, body))
            case .photoAck: return .photoAck(try json(PhotoAck.self, body))
            case .captureFailed: return .captureFailed(try json(CaptureFailed.self, body))
            case .heartbeat: return .heartbeat(try json(Heartbeat.self, body))
            case .deviceStatus: return .deviceStatus(try json(DeviceStatus.self, body))
            case .controlResult: return .controlResult(try json(ControlResult.self, body))
            case .photoChunk: return .photoChunk(try decodePhotoChunk(body))
            case .videoFormat: return .videoFormat(try decodeVideoFormat(body))
            case .videoFrame: return .videoFrame(try decodeVideoFrame(body))
            }
        } catch let error as LinkCodecError {
            throw error
        } catch {
            throw LinkCodecError.malformedBody(type, String(describing: error))
        }
    }

    // MARK: Body encoding

    private static func estimatedBodySize(_ m: LinkMessage) -> Int {
        switch m {
        case .photoChunk(let c): 24 + c.data.count
        case .videoFrame(let f): 9 + f.data.count
        case .videoFormat(let f): 10 + f.parameterSets.reduce(0) { $0 + 4 + $1.count }
        default: 256
        }
    }

    private static func appendBody(of m: LinkMessage, to out: inout Data) throws {
        do {
            switch m {
            case .hello(let v): out.append(try jsonData(v))
            case .capabilities(let v): out.append(try jsonData(v))
            case .settings(let v): out.append(try jsonData(v))
            case .setControls(let v): out.append(try jsonData(v))
            case .captureRequest(let v): out.append(try jsonData(v))
            case .photoHeader(let v): out.append(try jsonData(v))
            case .photoAck(let v): out.append(try jsonData(v))
            case .captureFailed(let v): out.append(try jsonData(v))
            case .heartbeat(let v): out.append(try jsonData(v))
            case .deviceStatus(let v): out.append(try jsonData(v))
            case .controlResult(let v): out.append(try jsonData(v))

            case .photoChunk(let c):
                guard c.offset >= 0 else { throw BodyError("negative offset \(c.offset)") }
                withUnsafeBytes(of: c.id.uuid) { out.append(contentsOf: $0) }
                out.appendBigEndian(UInt64(c.offset))
                out.append(c.data)

            case .videoFormat(let f):
                guard f.parameterSets.count <= Int(UInt8.max) else {
                    throw BodyError("too many parameter sets (\(f.parameterSets.count))")
                }
                guard let w = UInt32(exactly: f.dimensions.width), let h = UInt32(exactly: f.dimensions.height) else {
                    throw BodyError("dimensions out of range \(f.dimensions)")
                }
                out.append(f.codec.rawValue)
                out.appendBigEndian(w)
                out.appendBigEndian(h)
                out.append(UInt8(f.parameterSets.count))
                for ps in f.parameterSets {
                    guard let len = UInt32(exactly: ps.count) else { throw BodyError("parameter set too large") }
                    out.appendBigEndian(len)
                    out.append(ps)
                }

            case .videoFrame(let f):
                out.appendBigEndian(f.presentationTime.bitPattern)
                out.append(f.isKeyframe ? 1 : 0)
                out.append(f.data)
            }
        } catch let error as BodyError {
            throw LinkCodecError.malformedBody(m.type, error.message)
        } catch let error as LinkCodecError {
            throw error
        } catch {
            throw LinkCodecError.malformedBody(m.type, String(describing: error))
        }
    }

    // MARK: Binary decoding

    private static func decodePhotoChunk(_ body: Data) throws -> PhotoChunk {
        var r = ByteReader(body, type: .photoChunk)
        let idBytes = try r.bytes(16)
        var raw: uuid_t = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
        withUnsafeMutableBytes(of: &raw) { $0.copyBytes(from: idBytes) }
        let offset = try r.u64()
        guard let off = Int(exactly: offset) else { throw r.error("offset out of range") }
        return PhotoChunk(id: UUID(uuid: raw), offset: off, data: r.rest())
    }

    private static func decodeVideoFormat(_ body: Data) throws -> VideoFormat {
        var r = ByteReader(body, type: .videoFormat)
        let codecRaw = try r.u8()
        guard let codec = VideoCodec(rawValue: codecRaw) else { throw r.error("unknown codec \(codecRaw)") }
        let w = try r.u32()
        let h = try r.u32()
        let count = try r.u8()
        var sets: [Data] = []
        sets.reserveCapacity(Int(count))
        for _ in 0..<count {
            let len = try r.u32()
            sets.append(try r.bytes(Int(len)))
        }
        guard r.remaining == 0 else { throw r.error("\(r.remaining) trailing bytes") }
        return VideoFormat(codec: codec, dimensions: PixelSize(width: Int(w), height: Int(h)), parameterSets: sets)
    }

    private static func decodeVideoFrame(_ body: Data) throws -> VideoFrame {
        var r = ByteReader(body, type: .videoFrame)
        let pts = Double(bitPattern: try r.u64())
        let flags = try r.u8()
        return VideoFrame(presentationTime: pts, isKeyframe: flags & 1 != 0, data: r.rest())
    }

    // MARK: JSON

    private static let fractionalISO = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    private static let plainISO = Date.ISO8601FormatStyle()

    private static func jsonData<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, enc in
            var c = enc.singleValueContainer()
            try c.encode(date.formatted(fractionalISO))
        }
        return try encoder.encode(value)
    }

    private static func json<T: Decodable>(_ type: T.Type, _ body: Data) throws -> T {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { dec in
            let c = try dec.singleValueContainer()
            let s = try c.decode(String.self)
            if let d = try? fractionalISO.parse(s) { return d }
            if let d = try? plainISO.parse(s) { return d }
            throw DecodingError.dataCorruptedError(in: c, debugDescription: "not an ISO 8601 date: \(s)")
        }
        return try decoder.decode(T.self, from: body)
    }
}

// MARK: - Streaming decoder

/// Reassembles frames from a byte stream. Feed it whatever chunks the transport delivers
/// (split or merged arbitrarily); it returns every message completed by that chunk, in order.
/// After it throws, the stream is unrecoverable and the connection should be closed.
public struct LinkFrameDecoder: Sendable {
    private var buffer = Data()

    public init() {}

    /// Bytes received but not yet part of a complete frame.
    public var bufferedByteCount: Int { buffer.count }

    public mutating func append(_ data: Data) throws -> [LinkMessage] {
        buffer.append(data)
        var messages: [LinkMessage] = []
        var cursor = buffer.startIndex
        defer {
            if cursor > buffer.startIndex {
                buffer.removeSubrange(buffer.startIndex..<cursor)
            }
        }
        while buffer.endIndex - cursor >= LinkCodec.lengthPrefixSize {
            let length = Int(buffer.readBigEndianUInt32(at: cursor))
            guard length >= 1 else { throw LinkCodecError.emptyFrame }
            guard length <= LinkCodec.maxFrameLength else { throw LinkCodecError.frameTooLarge(length) }
            let frameEnd = cursor + LinkCodec.lengthPrefixSize + length
            guard frameEnd <= buffer.endIndex else { break }
            let typeIndex = cursor + LinkCodec.lengthPrefixSize
            let rawType = buffer[typeIndex]
            // Reject unknown types before touching the body.
            guard LinkMessageType(rawValue: rawType) != nil else {
                throw LinkCodecError.unknownMessageType(rawType)
            }
            let body = buffer[(typeIndex + 1)..<frameEnd]
            messages.append(try LinkCodec.decodeBody(type: rawType, body: body))
            cursor = frameEnd
        }
        // A header announcing an oversize frame is rejected as soon as its 4 bytes arrive (above);
        // nothing more is buffered for it.
        return messages
    }
}

// MARK: - Helpers

private struct BodyError: Error {
    let message: String
    init(_ message: String) { self.message = message }
}

private struct ByteReader {
    let data: Data
    let type: LinkMessageType
    var position: Int

    init(_ data: Data, type: LinkMessageType) {
        self.data = data
        self.type = type
        self.position = data.startIndex
    }

    var remaining: Int { data.endIndex - position }

    func error(_ why: String) -> LinkCodecError { .malformedBody(type, why) }

    private mutating func take(_ n: Int) throws -> Range<Int> {
        guard n >= 0, remaining >= n else { throw error("truncated (need \(n), have \(remaining))") }
        let range = position..<(position + n)
        position += n
        return range
    }

    mutating func u8() throws -> UInt8 { data[try take(1).lowerBound] }

    mutating func u32() throws -> UInt32 {
        let r = try take(4)
        return data.readBigEndianUInt32(at: r.lowerBound)
    }

    mutating func u64() throws -> UInt64 {
        let r = try take(8)
        var v: UInt64 = 0
        for i in r { v = (v << 8) | UInt64(data[i]) }
        return v
    }

    mutating func bytes(_ n: Int) throws -> Data { Data(data[try take(n)]) }

    mutating func rest() -> Data {
        let d = Data(data[position..<data.endIndex])
        position = data.endIndex
        return d
    }
}

extension Data {
    fileprivate mutating func appendBigEndian<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.bigEndian) { append(contentsOf: $0) }
    }

    fileprivate func readBigEndianUInt32(at i: Int) -> UInt32 {
        UInt32(self[i]) << 24 | UInt32(self[i + 1]) << 16 | UInt32(self[i + 2]) << 8 | UInt32(self[i + 3])
    }
}
