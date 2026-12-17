import Foundation

// usbmuxd plist protocol (as spoken by Xcode/Finder/libusbmuxd over /var/run/usbmuxd).
//
// Packet:
//   offset 0   UInt32 LE   total length, header included
//   offset 4   UInt32 LE   version = 1
//   offset 8   UInt32 LE   message = 8 (plist)
//   offset 12  UInt32 LE   tag (echoed in the matching "Result")
//   offset 16  XML plist dictionary
//
// Requests used here:
//   Listen  -> Result {Number}, then Attached {DeviceID, Properties{ConnectionType, SerialNumber, ...}}
//              and Detached {DeviceID} events on the same socket, forever.
//   Connect {DeviceID, PortNumber = htons(port)} on a fresh socket -> Result {Number};
//              Number 0 turns the socket into a raw byte pipe to the device's TCP port.
// Result numbers: 0 OK, 1 bad command, 2 bad device, 3 connection refused, 6 bad version.

/// Framing and message parsing. Pure data, no I/O; available on every platform so it is testable.
enum USBMux {
    static let defaultSocketPath = "/var/run/usbmuxd"
    static let headerLength = 16
    static let version: UInt32 = 1
    static let plistMessageType: UInt32 = 8
    /// Sanity bound for a control packet.
    static let maxPacketLength = 4 * 1024 * 1024
    static let progName = "Stillframe"

    static func encodePacket(tag: UInt32, plist: [String: Any]) throws -> Data {
        let body: Data
        do {
            body = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        } catch {
            throw LinkTransportError.malformedFrame("usbmux plist encode: \(error)")
        }
        var out = Data(capacity: headerLength + body.count)
        out.appendLittleEndian(UInt32(headerLength + body.count))
        out.appendLittleEndian(version)
        out.appendLittleEndian(plistMessageType)
        out.appendLittleEndian(tag)
        out.append(body)
        return out
    }

    struct Header: Equatable {
        var length: Int
        var version: UInt32
        var message: UInt32
        var tag: UInt32
    }

    static func decodeHeader(_ data: Data) throws -> Header {
        guard data.count >= headerLength else { throw LinkTransportError.malformedFrame("usbmux header truncated") }
        let s = data.startIndex
        let h = Header(length: Int(data.readLittleEndianUInt32(at: s)),
                       version: data.readLittleEndianUInt32(at: s + 4),
                       message: data.readLittleEndianUInt32(at: s + 8),
                       tag: data.readLittleEndianUInt32(at: s + 12))
        guard h.length >= headerLength, h.length <= maxPacketLength else {
            throw LinkTransportError.malformedFrame("usbmux packet length \(h.length)")
        }
        guard h.message == plistMessageType else {
            throw LinkTransportError.malformedFrame("usbmux message type \(h.message) (only plist = 8 supported)")
        }
        return h
    }

    static func decodePlist(_ data: Data) throws -> [String: Any] {
        let object: Any
        do {
            object = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        } catch {
            throw LinkTransportError.malformedFrame("usbmux plist decode: \(error)")
        }
        guard let dict = object as? [String: Any] else {
            throw LinkTransportError.malformedFrame("usbmux plist is not a dictionary")
        }
        return dict
    }

    static func parseMessage(_ plist: [String: Any]) -> USBMuxMessage {
        let type = plist["MessageType"] as? String ?? ""
        switch type {
        case "Result":
            return .result(plist["Number"] as? Int ?? -1)
        case "Attached":
            guard let deviceID = plist["DeviceID"] as? Int else { return .other(type) }
            let properties = plist["Properties"] as? [String: Any] ?? [:]
            let serial = properties["SerialNumber"] as? String ?? "\(deviceID)"
            let connectionType = properties["ConnectionType"] as? String ?? ""
            return .attached(USBMuxDevice(deviceID: deviceID, serial: serial, connectionType: connectionType))
        case "Detached":
            guard let deviceID = plist["DeviceID"] as? Int else { return .other(type) }
            return .detached(deviceID: deviceID)
        default:
            return .other(type)
        }
    }

    private static let clientVersion = "Stillframe-link-1"

    static func listenRequest() -> [String: Any] {
        ["MessageType": "Listen", "ProgName": progName, "ClientVersionString": clientVersion, "kLibUSBMuxVersion": 3]
    }

    static func connectRequest(deviceID: Int, port: UInt16) -> [String: Any] {
        ["MessageType": "Connect", "ProgName": progName, "ClientVersionString": clientVersion,
         "kLibUSBMuxVersion": 3, "DeviceID": deviceID, "PortNumber": networkOrderPort(port)]
    }

    /// `htons(port)` as an integer, which is what usbmuxd expects in `PortNumber`.
    static func networkOrderPort(_ port: UInt16) -> Int { Int(port.bigEndian) }
}

enum USBMuxMessage: Sendable, Equatable {
    case result(Int)
    case attached(USBMuxDevice)
    case detached(deviceID: Int)
    case other(String)
}

struct USBMuxDevice: Sendable, Hashable {
    var deviceID: Int
    var serial: String
    /// "USB" or "Network" (Wi-Fi sync). Only USB devices are used.
    var connectionType: String
    var isUSB: Bool { connectionType == "USB" }
}

struct USBMuxPacket: Sendable, Equatable {
    var tag: UInt32
    var message: USBMuxMessage
}

/// Reassembles usbmux packets from a byte stream.
struct USBMuxPacketDecoder {
    private var buffer = Data()

    mutating func append(_ data: Data) throws -> [USBMuxPacket] {
        buffer.append(data)
        var packets: [USBMuxPacket] = []
        var cursor = buffer.startIndex
        defer { if cursor > buffer.startIndex { buffer.removeSubrange(buffer.startIndex..<cursor) } }
        while buffer.endIndex - cursor >= USBMux.headerLength {
            let header = try USBMux.decodeHeader(buffer[cursor..<(cursor + USBMux.headerLength)])
            let end = cursor + header.length
            guard end <= buffer.endIndex else { break }
            let plist = try USBMux.decodePlist(Data(buffer[(cursor + USBMux.headerLength)..<end]))
            packets.append(USBMuxPacket(tag: header.tag, message: USBMux.parseMessage(plist)))
            cursor = end
        }
        return packets
    }
}

extension Data {
    fileprivate mutating func appendLittleEndian(_ value: UInt32) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }

    fileprivate func readLittleEndianUInt32(at i: Int) -> UInt32 {
        UInt32(self[i]) | UInt32(self[i + 1]) << 8 | UInt32(self[i + 2]) << 16 | UInt32(self[i + 3]) << 24
    }
}
