import Foundation
import Network
import LinkProtocol

/// Accepts link connections (iOS companion app, or a Mac acting as a camera in tests).
///
/// One `NWListener` on `port` (all interfaces) serves both paths:
///   - Wi-Fi / peer-to-peer: advertised over Bonjour as `linkBonjourServiceType` with
///     `includePeerToPeer = true`.
///   - USB: the Mac's usbmuxd tunnels to the phone's TCP port, arriving from loopback.
///     Such connections report `transport == .usb`.
///
/// Accepted connections are yielded un-started on `connections`; the consumer calls `start()`.
/// If the listener fails while running (e.g. mDNSResponder restarts) it is recreated after 1 s.
/// `stop()` cancels the listener and finishes `connections`; already accepted connections are
/// left to their owner. A stopped server cannot be restarted: create a new one.
public final class LinkServer: @unchecked Sendable {
    public let connections: AsyncStream<any LinkConnection>
    private let continuation: AsyncStream<any LinkConnection>.Continuation

    private let requestedPort: UInt16
    private let serviceName: String?
    private let advertise: Bool
    private let queue = DispatchQueue(label: "stillframe.link.server")

    private let lock = NSLock()
    private var listener: NWListener?
    private var running = false
    private var stopped = false
    private var boundPort: UInt16?
    private var lastError: String?

    public convenience init(port: UInt16 = linkTCPPort, serviceName: String) {
        self.init(port: port, serviceName: serviceName, advertise: true)
    }

    /// `port == 0` picks an ephemeral port (see `listeningPort`). `advertise == false` skips Bonjour.
    init(port: UInt16, serviceName: String?, advertise: Bool) {
        self.requestedPort = port
        self.serviceName = serviceName
        self.advertise = advertise
        (connections, continuation) = AsyncStream.makeStream(of: (any LinkConnection).self, bufferingPolicy: .unbounded)
    }

    deinit {
        listener?.cancel()
        continuation.finish()
    }

    /// The port the listener is bound to, once it is ready.
    public var listeningPort: UInt16? { lock.withLock { boundPort } }

    /// Starts listening (and advertising). Throws if the listener cannot be created or the server was stopped.
    /// Calling it again while running does nothing.
    public func start() throws {
        try lock.withLock {
            if stopped { throw LinkTransportError.io("LinkServer was stopped; create a new one") }
            guard !running else { return }
            listener = try makeListener()
            running = true
        }
    }

    public func stop() {
        let l: NWListener? = lock.withLock {
            stopped = true
            running = false
            boundPort = nil
            defer { listener = nil }
            return listener
        }
        l?.cancel()
        continuation.finish()
    }

    /// Waits until the listener is bound and returns its port. Throws on timeout, or if stopped.
    public func waitUntilListening(timeout: TimeInterval = 5) async throws -> UInt16 {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            let (port, isStopped, error) = lock.withLock { (boundPort, stopped, lastError) }
            if let port { return port }
            if isStopped { throw LinkTransportError.notConnected }
            if Date() >= deadline { throw LinkTransportError.io("listener not ready: \(error ?? "timeout")") }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    // MARK: Private

    /// Must be called with `lock` held.
    private func makeListener() throws -> NWListener {
        let parameters = NWParameters.stillframeLink()
        parameters.allowLocalEndpointReuse = true
        let l: NWListener
        do {
            if requestedPort == 0 {
                l = try NWListener(using: parameters)
            } else {
                guard let port = NWEndpoint.Port(rawValue: requestedPort) else {
                    throw LinkTransportError.io("invalid port \(requestedPort)")
                }
                l = try NWListener(using: parameters, on: port)
            }
        } catch let error as LinkTransportError {
            throw error
        } catch {
            throw LinkTransportError.io("cannot create listener: \(error)")
        }
        if advertise, let serviceName {
            let txt = NWTXTRecord(["pv": String(linkProtocolVersion)])
            l.service = NWListener.Service(name: serviceName, type: linkBonjourServiceType, domain: nil, txtRecord: txt)
        }
        l.stateUpdateHandler = { [weak self, weak l] state in
            guard let self, let l else { return }
            self.handle(state, of: l)
        }
        l.newConnectionHandler = { [weak self] connection in
            guard let self else {
                connection.cancel()
                return
            }
            self.accept(connection)
        }
        l.start(queue: queue)
        return l
    }

    private func handle(_ state: NWListener.State, of l: NWListener) {
        switch state {
        case .ready:
            lock.withLock {
                guard listener === l else { return }
                boundPort = l.port?.rawValue
                lastError = nil
            }
        case .failed(let error):
            let shouldRestart = lock.withLock { () -> Bool in
                guard listener === l else { return false }
                listener = nil
                boundPort = nil
                lastError = String(describing: error)
                return running
            }
            l.cancel()
            if shouldRestart { scheduleRestart() }
        case .waiting(let error):
            lock.withLock { lastError = String(describing: error) }
        case .setup, .cancelled:
            break
        @unknown default:
            break
        }
    }

    private func scheduleRestart() {
        queue.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self else { return }
            let failed = self.lock.withLock { () -> Bool in
                guard self.running, self.listener == nil else { return false }
                do {
                    self.listener = try self.makeListener()
                    return false
                } catch {
                    self.lastError = String(describing: error)
                    return true
                }
            }
            if failed { self.scheduleRestart() }
        }
    }

    private func accept(_ connection: NWConnection) {
        let endpoint = connection.endpoint
        let transport: LinkTransportKind = endpoint.isLoopback ? .usb : .network
        let link = NWLinkConnection(connection: connection, transport: transport, remoteName: Self.describe(endpoint))
        if case .terminated = continuation.yield(link) {
            link.close()
        }
    }

    private static func describe(_ endpoint: NWEndpoint) -> String {
        switch endpoint {
        case let .hostPort(host, _): "\(host)"
        case let .service(name, _, _, _): name
        default: "\(endpoint)"
        }
    }
}
