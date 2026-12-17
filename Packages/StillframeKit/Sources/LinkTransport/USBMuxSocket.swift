#if os(macOS)
import Darwin
import Foundation

/// Blocking POSIX helpers for talking to usbmuxd. Used only for short handshakes on private
/// serial queues; steady-state I/O goes through DispatchIO.
enum USBMuxSocket {
    static func errnoString(_ code: Int32 = errno) -> String {
        String(cString: strerror(code)) + " (\(code))"
    }

    /// Opens a stream socket to the usbmuxd unix socket. Throws `.usbmuxUnavailable` if absent.
    static func connect(path: String) throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw LinkTransportError.usbmuxUnavailable("socket: \(errnoString())") }
        var one: Int32 = 1
        // Writing to a socket the peer closed must return EPIPE, not kill the process.
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(path.utf8)
        let capacity = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathBytes.count < capacity else {
            Darwin.close(fd)
            throw LinkTransportError.usbmuxUnavailable("socket path too long: \(path)")
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.copyBytes(from: pathBytes)
            raw[pathBytes.count] = 0
        }
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let result = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else {
            let message = errnoString()
            Darwin.close(fd)
            throw LinkTransportError.usbmuxUnavailable("connect \(path): \(message)")
        }
        return fd
    }

    /// 0 = no timeout.
    static func setReceiveTimeout(_ fd: Int32, seconds: Int) {
        var tv = timeval(tv_sec: seconds, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }

    static func writeAll(_ fd: Int32, _ data: Data) throws {
        try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.baseAddress else { return }
            var sent = 0
            while sent < raw.count {
                let n = Darwin.write(fd, base + sent, raw.count - sent)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw LinkTransportError.io("usbmux write: \(errnoString())")
                }
                sent += n
            }
        }
    }

    static func readExactly(_ fd: Int32, count: Int) throws -> Data {
        var data = Data(count: count)
        var received = 0
        try data.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
            guard let base = raw.baseAddress else { return }
            while received < count {
                let n = Darwin.read(fd, base + received, count - received)
                if n == 0 { throw LinkTransportError.io("usbmuxd closed the socket") }
                if n < 0 {
                    let e = errno
                    if e == EINTR { continue }
                    if e == EAGAIN || e == EWOULDBLOCK { throw LinkTransportError.io("usbmuxd timed out") }
                    throw LinkTransportError.io("usbmux read: \(errnoString(e))")
                }
                received += n
            }
        }
        return data
    }

    /// Reads exactly one packet, consuming nothing beyond it (bytes after a Connect result belong to the device).
    static func readPacket(_ fd: Int32) throws -> USBMuxPacket {
        let headerData = try readExactly(fd, count: USBMux.headerLength)
        let header = try USBMux.decodeHeader(headerData)
        let body = try readExactly(fd, count: header.length - USBMux.headerLength)
        return USBMuxPacket(tag: header.tag, message: USBMux.parseMessage(try USBMux.decodePlist(body)))
    }
}

extension DispatchData {
    /// Copies (possibly discontiguous) dispatch data into one `Data`.
    var asData: Data {
        var out = Data(capacity: count)
        enumerateBytes { buffer, _, _ in out.append(buffer) }
        return out
    }
}
#endif
