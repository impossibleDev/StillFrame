import Foundation
import Network
import LinkProtocol

extension NWParameters {
    /// TCP with Nagle off (small control messages must not wait) and peer-to-peer Wi-Fi allowed.
    static func stillframeLink(connectionTimeout: Int? = nil) -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        if let connectionTimeout { tcp.connectionTimeout = connectionTimeout }
        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.includePeerToPeer = true
        return parameters
    }
}

/// `LinkConnection` over a Network.framework `NWConnection` (Wi-Fi / peer-to-peer, or the
/// loopback leg of the USB path on the phone).
///
/// Lifecycle: create, call `start()`, read `messages` / `states`, `close()` when done.
/// `send` may be called before the connection is ready; it waits for `.ready` (or throws
/// `.notConnected` if the connection ends first). `close()` is idempotent; both streams finish
/// on close or failure. Dropping the last reference also closes the connection.
public final class NWLinkConnection: LinkConnection, @unchecked Sendable {
    public let id = UUID()
    public let transport: LinkTransportKind
    public let remoteName: String
    public var messages: AsyncStream<LinkMessage> { core.messages }
    public var states: AsyncStream<LinkConnectionState> { core.states }

    private let connection: NWConnection
    private let queue: DispatchQueue
    private let core = LinkConnectionCore()
    private let lock = NSLock()
    private var started = false

    /// Wraps an existing connection (e.g. one accepted by an `NWListener`). It must not be started yet.
    init(connection: NWConnection, transport: LinkTransportKind, remoteName: String) {
        self.connection = connection
        self.transport = transport
        self.remoteName = remoteName
        self.queue = DispatchQueue(label: "stillframe.link.nw-connection")
    }

    /// Client connection to `endpoint` (a Bonjour service or host/port), TCP with no-delay and
    /// peer-to-peer enabled, 10 s connect timeout.
    public convenience init(endpoint: NWEndpoint, remoteName: String, transport: LinkTransportKind = .network) {
        let connection = NWConnection(to: endpoint, using: .stillframeLink(connectionTimeout: 10))
        self.init(connection: connection, transport: transport, remoteName: remoteName)
    }

    deinit {
        core.finish(.closed)
        connection.cancel()
    }

    public func start() {
        let first = lock.withLock { () -> Bool in
            defer { started = true }
            return !started
        }
        guard first, !core.isTerminal else { return }
        connection.stateUpdateHandler = { [weak self] state in self?.handle(state) }
        connection.start(queue: queue)
    }

    public func send(_ message: LinkMessage) async throws {
        let frame = try LinkConnectionCore.encodeFrame(message)
        try await core.waitUntilReady()
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, any Error>) in
            connection.send(content: frame, completion: .contentProcessed { error in
                if let error {
                    c.resume(throwing: LinkTransportError.io(String(describing: error)))
                } else {
                    c.resume()
                }
            })
        }
    }

    public func close() {
        core.finish(.closed)
        connection.cancel()
    }

    // MARK: Private

    private func handle(_ state: NWConnection.State) {
        switch state {
        case .ready:
            core.markReady()
            receiveNext()
        case .waiting(let error):
            // Unreachable for now (refused, no route...). Fail fast; callers own the retry policy.
            fail("waiting: \(error)")
        case .failed(let error):
            fail(String(describing: error))
        case .cancelled:
            core.finish(.closed)
        case .setup, .preparing:
            break
        @unknown default:
            break
        }
    }

    private func fail(_ reason: String) {
        core.finish(.failed(reason))
        connection.cancel()
    }

    private func receiveNext() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                guard self.core.ingest(data) else {
                    self.connection.cancel()
                    return
                }
            }
            if let error {
                self.fail(String(describing: error))
            } else if isComplete {
                self.core.finish(.closed)
                self.connection.cancel()
            } else if !self.core.isTerminal {
                self.receiveNext()
            }
        }
    }
}

extension NWEndpoint {
    /// True for 127.0.0.0/8 and ::1 (and IPv4-mapped loopback). On the phone, connections
    /// forwarded by usbmuxd arrive from loopback.
    var isLoopback: Bool {
        guard case let .hostPort(host, _) = self else { return false }
        switch host {
        case .ipv4(let a): return a.isLoopback
        case .ipv6(let a): return a.isLoopback || (a.asIPv4?.isLoopback ?? false)
        case .name(let n, _): return n == "localhost"
        @unknown default: return false
        }
    }
}
