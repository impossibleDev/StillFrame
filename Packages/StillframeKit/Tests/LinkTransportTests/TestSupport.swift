import Darwin
import Foundation
import XCTest
import LinkProtocol
@testable import LinkTransport

struct TestTimeout: Error, CustomStringConvertible {
    let seconds: Double
    var description: String { "timed out after \(seconds) s" }
}

struct TestFailure: Error, CustomStringConvertible {
    let description: String
    init(_ d: String) { description = d }
}

private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func claim() -> Bool { lock.withLock { defer { done = true }; return !done } }
}

/// Runs `op`, failing with `TestTimeout` if it takes longer than `seconds` (without waiting for it).
func withTimeout<T: Sendable>(_ seconds: Double, _ op: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { (c: CheckedContinuation<T, any Error>) in
        let once = Once()
        let task = Task {
            do {
                let v = try await op()
                if once.claim() { c.resume(returning: v) }
            } catch {
                if once.claim() { c.resume(throwing: error) }
            }
        }
        Task {
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            if once.claim() {
                task.cancel()
                c.resume(throwing: TestTimeout(seconds: seconds))
            }
        }
    }
}

/// Deterministic test payload.
func makePayload(count: Int) -> Data {
    var bytes = [UInt8](repeating: 0, count: count)
    var x: UInt32 = 0x1234_5678
    for i in 0..<count {
        x = x &* 1_664_525 &+ 1_013_904_223
        bytes[i] = UInt8(truncatingIfNeeded: x >> 24)
    }
    return Data(bytes)
}

// MARK: - Fake usbmuxd

/// A minimal usbmuxd on a temporary unix socket: answers Listen with Result 0 + Attached events,
/// and Connect by bridging to 127.0.0.1:<htons-decoded port> (Result 3 if that TCP connect fails).
final class FakeUSBMuxd: @unchecked Sendable {
    struct Device { var id: Int; var serial: String; var connectionType: String }

    let path: String
    private let listenFD: Int32
    private let devices: [Device]
    private let lock = NSLock()
    private var listenClients: [Int32] = []
    private var _connectRequests: [(deviceID: Int, port: UInt16)] = []
    private var stopped = false

    var connectRequests: [(deviceID: Int, port: UInt16)] { lock.withLock { _connectRequests } }

    init(devices: [Device]) throws {
        self.devices = devices
        path = "/tmp/sfmux-\(UUID().uuidString.prefix(8)).sock"
        unlink(path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw TestFailure("socket") }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, listen(fd, 8) == 0 else {
            close(fd)
            throw TestFailure("bind/listen \(path): \(String(cString: strerror(errno)))")
        }
        listenFD = fd
        Thread.detachNewThread { [self] in acceptLoop() }
    }

    func stop() {
        let clients: [Int32] = lock.withLock {
            stopped = true
            return listenClients
        }
        shutdown(listenFD, SHUT_RDWR)
        close(listenFD)
        for c in clients { shutdown(c, SHUT_RDWR) }
        unlink(path)
    }

    /// Sends a Detached event to every Listen client.
    func detach(deviceID: Int) throws {
        let packet = try USBMux.encodePacket(tag: 0, plist: ["MessageType": "Detached", "DeviceID": deviceID])
        for c in lock.withLock({ listenClients }) { try? USBMuxSocket.writeAll(c, packet) }
    }

    private func acceptLoop() {
        while true {
            let client = accept(listenFD, nil, nil)
            if client < 0 {
                if lock.withLock({ stopped }) { return }
                if errno == EINTR { continue }
                return
            }
            var one: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            Thread.detachNewThread { [self] in handle(client) }
        }
    }

    private func handle(_ fd: Int32) {
        guard let header = try? USBMuxSocket.readExactly(fd, count: USBMux.headerLength),
              let h = try? USBMux.decodeHeader(header),
              let body = try? USBMuxSocket.readExactly(fd, count: h.length - USBMux.headerLength),
              let plist = try? USBMux.decodePlist(body)
        else { close(fd); return }

        func reply(_ number: Int) {
            if let p = try? USBMux.encodePacket(tag: h.tag, plist: ["MessageType": "Result", "Number": number]) {
                try? USBMuxSocket.writeAll(fd, p)
            }
        }

        switch plist["MessageType"] as? String {
        case "Listen":
            lock.withLock { listenClients.append(fd) }
            reply(0)
            for d in devices {
                let attached: [String: Any] = [
                    "MessageType": "Attached", "DeviceID": d.id,
                    "Properties": ["ConnectionType": d.connectionType, "DeviceID": d.id, "SerialNumber": d.serial],
                ]
                if let p = try? USBMux.encodePacket(tag: 0, plist: attached) { try? USBMuxSocket.writeAll(fd, p) }
            }
            var sink = [UInt8](repeating: 0, count: 256)
            while read(fd, &sink, sink.count) > 0 {}
            lock.withLock { listenClients.removeAll { $0 == fd } }
            close(fd)

        case "Connect":
            let deviceID = plist["DeviceID"] as? Int ?? -1
            let wirePort = plist["PortNumber"] as? Int ?? 0
            let port = UInt16(bigEndian: UInt16(truncatingIfNeeded: wirePort))   // ntohs
            lock.withLock { _connectRequests.append((deviceID, port)) }
            guard devices.contains(where: { $0.id == deviceID && $0.connectionType == "USB" }) else {
                reply(2)
                close(fd)
                return
            }
            guard let tcp = Self.connectTCP(port: port) else {
                reply(3)
                close(fd)
                return
            }
            reply(0)
            bridge(fd, tcp)

        default:
            reply(1)
            close(fd)
        }
    }

    private func bridge(_ a: Int32, _ b: Int32) {
        let group = DispatchGroup()
        for (src, dst) in [(a, b), (b, a)] {
            group.enter()
            Thread.detachNewThread {
                var buf = [UInt8](repeating: 0, count: 64 * 1024)
                while true {
                    let n = read(src, &buf, buf.count)
                    if n <= 0 { break }
                    var sent = 0
                    while sent < n {
                        let w = buf.withUnsafeBytes { write(dst, $0.baseAddress! + sent, n - sent) }
                        if w <= 0 { break }
                        sent += w
                    }
                    if sent < n { break }
                }
                shutdown(dst, SHUT_WR)
                group.leave()
            }
        }
        group.wait()
        close(a)
        close(b)
    }

    private static func connectTCP(port: UInt16) -> Int32? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let r = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard r == 0 else {
            close(fd)
            return nil
        }
        return fd
    }
}
