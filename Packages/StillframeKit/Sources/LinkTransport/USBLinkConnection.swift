#if os(macOS)
import Darwin
import Foundation
import LinkProtocol

/// `LinkConnection` to the phone over USB: a usbmuxd "Connect" tunnel to the companion app's
/// TCP port, then raw frames over the socket via DispatchIO.
///
/// `start()` performs the usbmux handshake (5 s timeout) on a private queue; the state goes
/// `.ready` when the tunnel is open, or `.failed` (e.g. "usbmux refused (3)" when the app is not
/// listening). `send` waits for `.ready`. `close()` is idempotent and interrupts a handshake.
final class USBLinkConnection: LinkConnection, @unchecked Sendable {
    let id = UUID()
    let transport: LinkTransportKind = .usb
    let remoteName: String
    var messages: AsyncStream<LinkMessage> { core.messages }
    var states: AsyncStream<LinkConnectionState> { core.states }

    private let deviceID: Int?
    private let port: UInt16
    private let socketPath: String
    private let queue = DispatchQueue(label: "stillframe.link.usb-connection")
    private let core = LinkConnectionCore()

    private let lock = NSLock()
    private var started = false
    /// The socket while the handshake owns it (so `close()` can interrupt it), else -1.
    private var handshakeFD: Int32 = -1
    private var io: DispatchIO?

    /// `deviceID == nil` means the device is no longer attached: `start()` fails immediately.
    init(deviceID: Int?, port: UInt16, remoteName: String, socketPath: String = USBMux.defaultSocketPath) {
        self.deviceID = deviceID
        self.port = port
        self.remoteName = remoteName
        self.socketPath = socketPath
    }

    deinit {
        teardown()
        core.finish(.closed)
    }

    func start() {
        let first = lock.withLock { () -> Bool in
            defer { started = true }
            return !started
        }
        guard first, !core.isTerminal else { return }
        queue.async { self.handshake() }
    }

    func send(_ message: LinkMessage) async throws {
        let frame = try LinkConnectionCore.encodeFrame(message)
        try await core.waitUntilReady()
        guard let io = lock.withLock({ self.io }) else { throw LinkTransportError.notConnected }
        let payload = frame.withUnsafeBytes { DispatchData(bytes: $0) }
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, any Error>) in
            io.write(offset: 0, data: payload, queue: queue) { [weak self] done, _, error in
                guard done else { return }
                if error == 0 {
                    c.resume()
                } else {
                    let reason = "usb write: \(USBMuxSocket.errnoString(error))"
                    c.resume(throwing: error == ECANCELED ? LinkTransportError.notConnected : LinkTransportError.io(reason))
                    self?.fail(reason)
                }
            }
        }
    }

    func close() {
        core.finish(.closed)
        teardown()
    }

    // MARK: Private

    private func handshake() {
        guard let deviceID else {
            core.finish(.failed("USB device is not attached"))
            return
        }
        var fd: Int32 = -1
        do {
            fd = try USBMuxSocket.connect(path: socketPath)
            let owned = lock.withLock { () -> Bool in
                guard !core.isTerminal else { return false }
                handshakeFD = fd
                return true
            }
            guard owned else {
                Darwin.close(fd)
                return
            }
            USBMuxSocket.setReceiveTimeout(fd, seconds: 5)
            let request = try USBMux.encodePacket(tag: 1, plist: USBMux.connectRequest(deviceID: deviceID, port: port))
            try USBMuxSocket.writeAll(fd, request)
            let reply = try USBMuxSocket.readPacket(fd)
            guard case .result(let code) = reply.message else {
                throw LinkTransportError.malformedFrame("unexpected usbmux reply \(reply.message)")
            }
            guard code == 0 else { throw LinkTransportError.usbmuxRefused(code: code) }
            USBMuxSocket.setReceiveTimeout(fd, seconds: 0)
        } catch {
            if fd >= 0 {
                lock.withLock { handshakeFD = -1 }
                Darwin.close(fd)
            }
            core.finish(.failed(String(describing: LinkTransportError(wrapping: error))))
            return
        }

        // The socket is now a raw pipe to the phone's port. Hand it to DispatchIO.
        let channelFD = fd
        let channel = DispatchIO(type: .stream, fileDescriptor: channelFD, queue: queue) { _ in
            Darwin.close(channelFD)
        }
        channel.setLimit(lowWater: 1)
        let installed = lock.withLock { () -> Bool in
            handshakeFD = -1
            guard !core.isTerminal else { return false }
            io = channel
            return true
        }
        guard installed else {
            channel.close(flags: .stop)
            return
        }
        core.markReady()
        channel.read(offset: 0, length: Int.max, queue: queue) { [weak self] done, data, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                guard self.core.ingest(data.asData) else {
                    self.teardown()
                    return
                }
            }
            if done {
                if error == 0 || error == ECANCELED {
                    self.core.finish(.closed)
                } else {
                    self.core.finish(.failed("usb read: \(USBMuxSocket.errnoString(error))"))
                }
                self.teardown()
            }
        }
    }

    private func fail(_ reason: String) {
        core.finish(.failed(reason))
        teardown()
    }

    /// Stops I/O and releases the socket. Safe to call repeatedly from any thread.
    private func teardown() {
        let channel: DispatchIO? = lock.withLock {
            // Shut down (not close) under the lock: this unblocks a running handshake, which then
            // closes the fd itself; holding the lock means the fd cannot have been reused yet.
            if handshakeFD >= 0 { _ = shutdown(handshakeFD, SHUT_RDWR) }
            defer { io = nil }
            return io
        }
        channel?.close(flags: .stop)
    }
}
#endif
