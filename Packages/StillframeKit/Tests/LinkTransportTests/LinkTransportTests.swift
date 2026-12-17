import Foundation
import Network
import XCTest
import LinkProtocol
@testable import LinkTransport

final class LinkTransportTests: XCTestCase {
    private static let photoSize = 5 * 1024 * 1024
    private static let chunkSize = 256 * 1024
    private static let photo = makePayload(count: photoSize)
    private static let photoID = UUID()

    private func makeServer() async throws -> (LinkServer, UInt16) {
        let server = LinkServer(port: 0, serviceName: nil, advertise: false)
        try server.start()
        let port = try await server.waitUntilListening()
        XCTAssertEqual(server.listeningPort, port)
        return (server, port)
    }

    /// Camera side (server) and Mac side (client) exchange Hello, then the camera streams a 5 MB
    /// photo in 256 KB chunks; the Mac verifies order and bytes and acks. Returns the transport the
    /// server saw for the accepted connection.
    private static func exchange(server: LinkServer, client: any LinkConnection) async throws -> LinkTransportKind {
        let cameraSide = Task { () throws -> LinkTransportKind in
            var accepted = server.connections.makeAsyncIterator()
            guard let conn = await accepted.next() else { throw TestFailure("no connection accepted") }
            conn.start()
            var incoming = conn.messages.makeAsyncIterator()
            guard case .hello(let hello)? = await incoming.next(), hello.role == .mac else {
                throw TestFailure("camera expected a mac hello")
            }
            try await conn.send(.hello(Hello(role: .camera, deviceName: "Test iPhone", deviceModel: "iPhone12,1",
                                             osVersion: "27.0", appVersion: "1")))
            try await conn.send(.photoHeader(PhotoHeader(id: photoID, format: .heic, byteCount: photo.count, sha256: "",
                                                         dimensions: PixelSize(width: 4032, height: 3024),
                                                         capturedAt: Date(), settings: CameraSettings())))
            var offset = 0
            while offset < photo.count {
                let end = min(offset + chunkSize, photo.count)
                try await conn.send(.photoChunk(PhotoChunk(id: photoID, offset: offset, data: photo.subdata(in: offset..<end))))
                offset = end
            }
            guard case .photoAck(let ack)? = await incoming.next(), ack.id == photoID, ack.accepted else {
                throw TestFailure("camera expected an ack")
            }
            // The Mac closes next: the stream must finish and the state end at .closed.
            while await incoming.next() != nil {}
            var lastState: LinkConnectionState?
            for await s in conn.states { lastState = s }
            guard lastState == .closed else { throw TestFailure("camera side ended in \(String(describing: lastState))") }
            return conn.transport
        }

        client.start()
        try await client.send(.hello(Hello(role: .mac, deviceName: "Test Mac", deviceModel: "Mac15,3",
                                           osVersion: "27.0", appVersion: "1")))
        var incoming = client.messages.makeAsyncIterator()
        guard case .hello(let hello)? = await incoming.next(), hello.deviceName == "Test iPhone" else {
            throw TestFailure("mac expected a camera hello")
        }
        guard case .photoHeader(let header)? = await incoming.next() else { throw TestFailure("expected header") }
        var received = Data()
        received.reserveCapacity(header.byteCount)
        var chunks = 0
        while received.count < header.byteCount {
            guard case .photoChunk(let chunk)? = await incoming.next() else { throw TestFailure("expected chunk") }
            guard chunk.id == header.id, chunk.offset == received.count else {
                throw TestFailure("out of order chunk at \(chunk.offset), have \(received.count)")
            }
            received.append(chunk.data)
            chunks += 1
        }
        guard received == photo else { throw TestFailure("photo bytes differ") }
        guard chunks == (photo.count + chunkSize - 1) / chunkSize else { throw TestFailure("chunk count \(chunks)") }
        try await client.send(.photoAck(PhotoAck(id: header.id, accepted: true)))
        // Give the ack time to leave before closing.
        try await Task.sleep(nanoseconds: 100_000_000)
        client.close()
        client.close()   // idempotent
        while await incoming.next() != nil {}
        return try await cameraSide.value
    }

    // MARK: Network.framework loopback

    func testLoopbackHelloAndFiveMegabytePhoto() async throws {
        let (server, port) = try await makeServer()
        defer { server.stop() }
        let client = NWLinkConnection(endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!),
                                      remoteName: "loopback")
        let serverTransport = try await withTimeout(60) { try await Self.exchange(server: server, client: client) }
        // Loopback is how usbmuxd-forwarded connections arrive on the phone.
        XCTAssertEqual(serverTransport, .usb)
        XCTAssertEqual(client.transport, .network)
    }

    func testConnectionToClosedPortFailsAndStreamsFinish() async throws {
        let (server, port) = try await makeServer()
        server.stop()   // port is now closed
        let client = NWLinkConnection(endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!),
                                      remoteName: "nobody")
        client.start()
        let states = try await withTimeout(15) { () -> [LinkConnectionState] in
            var all: [LinkConnectionState] = []
            for await s in client.states { all.append(s) }
            return all
        }
        XCTAssertEqual(states.first, .connecting)
        guard case .failed? = states.last else { return XCTFail("\(states)") }
        do {
            try await client.send(.heartbeat(Heartbeat()))
            XCTFail("send after failure must throw")
        } catch {
            XCTAssertEqual(error as? LinkTransportError, .notConnected)
        }
        client.close()
        client.close()
        let messageCount = try await withTimeout(5) { await client.messages.reduce(0) { n, _ in n + 1 } }
        XCTAssertEqual(messageCount, 0)
    }

    func testCloseBeforeStartFinishesStreams() async throws {
        let client = NWLinkConnection(endpoint: .hostPort(host: "127.0.0.1", port: 9), remoteName: "never")
        client.close()
        client.start()   // no-op after close
        let states = try await withTimeout(5) { () -> [LinkConnectionState] in
            var all: [LinkConnectionState] = []
            for await s in client.states { all.append(s) }
            return all
        }
        XCTAssertEqual(states, [.connecting, .closed])
    }

    func testServerStopFinishesConnectionsAndCannotRestart() async throws {
        let (server, _) = try await makeServer()
        server.stop()
        server.stop()
        let count = try await withTimeout(5) { await server.connections.reduce(0) { n, _ in n + 1 } }
        XCTAssertEqual(count, 0)
        XCTAssertThrowsError(try server.start())
    }

    func testMalformedInputFailsConnection() async throws {
        let (server, port) = try await makeServer()
        defer { server.stop() }
        let raw = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        raw.start(queue: .global())
        // Unknown message type 99.
        raw.send(content: Data([0, 0, 0, 1, 99]), completion: .idempotent)
        let last = try await withTimeout(10) { () -> LinkConnectionState? in
            var it = server.connections.makeAsyncIterator()
            guard let conn = await it.next() else { return nil }
            conn.start()
            var last: LinkConnectionState?
            for await s in conn.states { last = s }
            return last
        }
        raw.cancel()
        guard case .failed(let reason)? = last else { return XCTFail("\(String(describing: last))") }
        XCTAssertTrue(reason.contains("99"), reason)
    }

    // MARK: USB through a fake usbmuxd

    func testUSBPathThroughFakeUsbmuxd() async throws {
        let (server, port) = try await makeServer()
        defer { server.stop() }
        let mux = try FakeUSBMuxd(devices: [
            .init(id: 7, serial: "00008030-001A2B3C4D5EAB12", connectionType: "USB"),
            .init(id: 8, serial: "00008101-FFFFFFFFFFFF0000", connectionType: "Network"),   // Wi-Fi sync: ignored
        ])
        defer { mux.stop() }
        let browser = LinkBrowser(port: port, usbmuxSocketPath: mux.path, enableBonjour: false)
        let cameras = browser.cameras
        browser.start()
        defer { browser.stop() }

        let list = try await withTimeout(10) { () -> [DiscoveredCamera] in
            for await list in cameras where !list.isEmpty { return list }
            return []
        }
        XCTAssertEqual(list, [DiscoveredCamera(id: "usb:00008030-001A2B3C4D5EAB12", name: "iPhone (USB) …AB12", transport: .usb)])

        let connection = browser.connect(to: list[0])
        XCTAssertEqual(connection.transport, .usb)
        let serverTransport = try await withTimeout(60) { try await Self.exchange(server: server, client: connection) }
        XCTAssertEqual(serverTransport, .usb)
        XCTAssertEqual(mux.connectRequests.map(\.deviceID), [7])
        XCTAssertEqual(mux.connectRequests.map(\.port), [port])

        // Unplug: the list empties.
        let afterDetach = browser.cameras
        try mux.detach(deviceID: 7)
        let emptied = try await withTimeout(10) { () -> Bool in
            for await list in afterDetach where list.isEmpty { return true }
            return false
        }
        XCTAssertTrue(emptied)
    }

    func testUSBConnectRefusedWhenAppNotListening() async throws {
        let mux = try FakeUSBMuxd(devices: [.init(id: 3, serial: "SERIAL0003", connectionType: "USB")])
        defer { mux.stop() }
        // Port 1 on loopback has no listener, so the fake usbmuxd answers Result 3.
        let browser = LinkBrowser(port: 1, usbmuxSocketPath: mux.path, enableBonjour: false)
        let cameras = browser.cameras
        browser.start()
        defer { browser.stop() }
        let list = try await withTimeout(10) { () -> [DiscoveredCamera] in
            for await list in cameras where !list.isEmpty { return list }
            return []
        }
        let connection = browser.connect(to: try XCTUnwrap(list.first))
        connection.start()
        let last = try await withTimeout(10) { () -> LinkConnectionState? in
            var last: LinkConnectionState?
            for await s in connection.states { last = s }
            return last
        }
        guard case .failed(let reason)? = last else { return XCTFail("\(String(describing: last))") }
        XCTAssertTrue(reason.contains("usbmuxRefused(code: 3)"), reason)
    }

    func testNoUsbmuxdMeansNoUSBDevicesAndNoCrash() async throws {
        let browser = LinkBrowser(port: linkTCPPort, usbmuxSocketPath: "/tmp/does-not-exist-\(UUID().uuidString.prefix(8))",
                                  enableBonjour: false)
        let cameras = browser.cameras
        browser.start()
        let first = try await withTimeout(5) { () -> [DiscoveredCamera]? in
            var it = cameras.makeAsyncIterator()
            return await it.next()
        }
        XCTAssertEqual(first, [])

        // Connecting to a USB camera that is not attached fails cleanly.
        let connection = browser.connect(to: DiscoveredCamera(id: "usb:GONE", name: "Gone", transport: .usb))
        connection.start()
        let last = try await withTimeout(5) { () -> LinkConnectionState? in
            var last: LinkConnectionState?
            for await s in connection.states { last = s }
            return last
        }
        guard case .failed? = last else { return XCTFail("\(String(describing: last))") }

        browser.stop()
        let finished = try await withTimeout(5) { () -> Bool in
            for await _ in cameras {}
            return true
        }
        XCTAssertTrue(finished)
    }
    /// Talks to this Mac's real usbmuxd (if present): Listen must work and never crash.
    /// Any attached iPhone shows up as a USB camera; none is required.
    func testRealUsbmuxdListen() async throws {
        guard FileManager.default.fileExists(atPath: USBMux.defaultSocketPath) else {
            throw XCTSkip("no usbmuxd on this machine")
        }
        let browser = LinkBrowser()
        let cameras = browser.cameras
        browser.start()
        try await Task.sleep(nanoseconds: 1_500_000_000)
        browser.stop()
        let lists = try await withTimeout(5) { () -> [[DiscoveredCamera]] in
            var all: [[DiscoveredCamera]] = []
            for await l in cameras { all.append(l) }
            return all
        }
        print("real usbmuxd/Bonjour cameras:", lists.dropLast().last ?? [])
        XCTAssertEqual(lists.last, [])
    }
}
