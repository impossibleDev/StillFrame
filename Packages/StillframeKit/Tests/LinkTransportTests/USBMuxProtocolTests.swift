import XCTest
@testable import LinkTransport

final class USBMuxProtocolTests: XCTestCase {
    func testPacketHeaderIsLittleEndianPlistVersion1() throws {
        let packet = try USBMux.encodePacket(tag: 0x0102_0304, plist: USBMux.listenRequest())
        let header = Array(packet.prefix(16))
        let length = UInt32(packet.count)
        XCTAssertEqual(Array(header[0..<4]), [UInt8(length & 0xFF), UInt8(length >> 8 & 0xFF), UInt8(length >> 16 & 0xFF), UInt8(length >> 24)])
        XCTAssertEqual(Array(header[4..<8]), [1, 0, 0, 0])     // version 1
        XCTAssertEqual(Array(header[8..<12]), [8, 0, 0, 0])    // plist
        XCTAssertEqual(Array(header[12..<16]), [4, 3, 2, 1])   // tag
        let body = String(decoding: packet.dropFirst(16), as: UTF8.self)
        XCTAssertTrue(body.hasPrefix("<?xml"), body)

        let decoded = try USBMux.decodeHeader(packet)
        XCTAssertEqual(decoded, USBMux.Header(length: packet.count, version: 1, message: 8, tag: 0x0102_0304))
        let plist = try USBMux.decodePlist(packet.subdata(in: 16..<packet.count))
        XCTAssertEqual(plist["MessageType"] as? String, "Listen")
        XCTAssertEqual(plist["ProgName"] as? String, "Stillframe")
    }

    func testConnectRequestUsesNetworkOrderPort() throws {
        XCTAssertEqual(USBMux.networkOrderPort(47_210), 0x6AB8)   // 47210 = 0xB86A, byte-swapped
        XCTAssertEqual(USBMux.networkOrderPort(0x1234), 0x3412)
        let packet = try USBMux.encodePacket(tag: 2, plist: USBMux.connectRequest(deviceID: 42, port: 47_210))
        let plist = try USBMux.decodePlist(packet.subdata(in: 16..<packet.count))
        XCTAssertEqual(plist["MessageType"] as? String, "Connect")
        XCTAssertEqual(plist["DeviceID"] as? Int, 42)
        XCTAssertEqual(plist["PortNumber"] as? Int, 0x6AB8)
    }

    func testDecoderParsesEventsAcrossSplitsAndMerges() throws {
        let attachedUSB: [String: Any] = [
            "MessageType": "Attached", "DeviceID": 5,
            "Properties": ["ConnectionType": "USB", "DeviceID": 5, "SerialNumber": "00008030-001122334455667A", "ProductID": 4776],
        ]
        let attachedWiFi: [String: Any] = [
            "MessageType": "Attached", "DeviceID": 6,
            "Properties": ["ConnectionType": "Network", "DeviceID": 6, "SerialNumber": "00008030-AAAA"],
        ]
        var stream = Data()
        stream.append(try USBMux.encodePacket(tag: 1, plist: ["MessageType": "Result", "Number": 0]))
        stream.append(try USBMux.encodePacket(tag: 0, plist: attachedUSB))
        stream.append(try USBMux.encodePacket(tag: 0, plist: attachedWiFi))
        stream.append(try USBMux.encodePacket(tag: 0, plist: ["MessageType": "Paired", "DeviceID": 5]))
        stream.append(try USBMux.encodePacket(tag: 0, plist: ["MessageType": "Detached", "DeviceID": 5]))

        let expected: [USBMuxPacket] = [
            USBMuxPacket(tag: 1, message: .result(0)),
            USBMuxPacket(tag: 0, message: .attached(USBMuxDevice(deviceID: 5, serial: "00008030-001122334455667A", connectionType: "USB"))),
            USBMuxPacket(tag: 0, message: .attached(USBMuxDevice(deviceID: 6, serial: "00008030-AAAA", connectionType: "Network"))),
            USBMuxPacket(tag: 0, message: .other("Paired")),
            USBMuxPacket(tag: 0, message: .detached(deviceID: 5)),
        ]

        var whole = USBMuxPacketDecoder()
        XCTAssertEqual(try whole.append(stream), expected)

        var bytewise = USBMuxPacketDecoder()
        var got: [USBMuxPacket] = []
        for b in stream { got += try bytewise.append(Data([b])) }
        XCTAssertEqual(got, expected)
        XCTAssertTrue(got[1].message.isUSBAttach)
        XCTAssertFalse(got[2].message.isUSBAttach)
    }

    func testRejectsBadHeaders() {
        var tooSmall = Data([8, 0, 0, 0, 1, 0, 0, 0, 8, 0, 0, 0, 0, 0, 0, 0])   // length 8 < 16
        XCTAssertThrowsError(try USBMux.decodeHeader(tooSmall))
        tooSmall[0] = 16
        tooSmall[8] = 1   // binary (legacy) message type is unsupported
        XCTAssertThrowsError(try USBMux.decodeHeader(tooSmall))
        var decoder = USBMuxPacketDecoder()
        XCTAssertThrowsError(try decoder.append(Data([0xFF, 0xFF, 0xFF, 0x7F, 1, 0, 0, 0, 8, 0, 0, 0, 0, 0, 0, 0])))
    }
}

private extension USBMuxMessage {
    var isUSBAttach: Bool {
        if case .attached(let d) = self { return d.isUSB }
        return false
    }
}
