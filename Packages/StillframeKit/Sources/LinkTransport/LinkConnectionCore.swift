import Foundation
import LinkProtocol

extension LinkTransportError {
    /// Maps a codec (or any other) error onto the transport error vocabulary.
    init(wrapping error: any Error) {
        switch error {
        case let e as LinkTransportError: self = e
        case LinkCodecError.frameTooLarge(let n): self = .frameTooLarge(n)
        case let e as LinkCodecError: self = .malformedFrame(e.description)
        default: self = .io(String(describing: error))
        }
    }
}

/// Shared bookkeeping for every `LinkConnection` implementation: the two output streams,
/// the state machine (connecting -> ready -> closed/failed, terminal states are final),
/// waiters for readiness, and frame decoding.
///
/// Thread-safety: state and waiters are guarded by `lock`. `ingest` must only be called from the
/// owning connection's serial I/O queue (the decoder is not locked).
final class LinkConnectionCore: @unchecked Sendable {
    let messages: AsyncStream<LinkMessage>
    let states: AsyncStream<LinkConnectionState>
    private let messageContinuation: AsyncStream<LinkMessage>.Continuation
    private let stateContinuation: AsyncStream<LinkConnectionState>.Continuation

    private let lock = NSLock()
    private var _state: LinkConnectionState = .connecting
    private var readyWaiters: [CheckedContinuation<Void, any Error>] = []
    private var decoder = LinkFrameDecoder()

    init() {
        (messages, messageContinuation) = AsyncStream.makeStream(of: LinkMessage.self, bufferingPolicy: .unbounded)
        (states, stateContinuation) = AsyncStream.makeStream(of: LinkConnectionState.self, bufferingPolicy: .unbounded)
        stateContinuation.yield(.connecting)
    }

    var state: LinkConnectionState { lock.withLock { _state } }

    var isTerminal: Bool { lock.withLock { Self.isTerminal(_state) } }

    private static func isTerminal(_ s: LinkConnectionState) -> Bool {
        switch s {
        case .closed, .failed: true
        case .connecting, .ready: false
        }
    }

    /// connecting -> ready. No-op in any other state.
    func markReady() {
        let waiters: [CheckedContinuation<Void, any Error>]? = lock.withLock {
            guard _state == .connecting else { return nil }
            _state = .ready
            stateContinuation.yield(.ready)   // yield under the lock keeps state order intact
            let w = readyWaiters
            readyWaiters = []
            return w
        }
        waiters?.forEach { $0.resume() }
    }

    /// Moves to a terminal state, finishes both streams and fails pending waiters.
    /// Returns true if this call performed the transition (false if already terminal).
    @discardableResult
    func finish(_ terminal: LinkConnectionState) -> Bool {
        precondition(Self.isTerminal(terminal), "finish requires .closed or .failed")
        let waiters: [CheckedContinuation<Void, any Error>]? = lock.withLock {
            guard !Self.isTerminal(_state) else { return nil }
            _state = terminal
            stateContinuation.yield(terminal)
            stateContinuation.finish()
            messageContinuation.finish()
            let w = readyWaiters
            readyWaiters = []
            return w
        }
        guard let waiters else { return false }
        waiters.forEach { $0.resume(throwing: LinkTransportError.notConnected) }
        return true
    }

    /// Returns once the connection is ready; throws `.notConnected` if it closes or fails first.
    func waitUntilReady() async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, any Error>) in
            let immediate: Result<Void, any Error>? = lock.withLock {
                switch _state {
                case .ready: return .success(())
                case .closed, .failed: return .failure(LinkTransportError.notConnected)
                case .connecting:
                    readyWaiters.append(c)
                    return nil
                }
            }
            if let immediate { c.resume(with: immediate) }
        }
    }

    /// Decodes incoming bytes and yields complete messages. On a protocol error the core moves to
    /// `.failed` and this returns false; the caller must then tear down its I/O.
    func ingest(_ data: Data) -> Bool {
        do {
            for message in try decoder.append(data) {
                messageContinuation.yield(message)
            }
            return true
        } catch {
            finish(.failed(String(describing: LinkTransportError(wrapping: error))))
            return false
        }
    }

    static func encodeFrame(_ message: LinkMessage) throws -> Data {
        do {
            return try LinkCodec.encode(message)
        } catch {
            throw LinkTransportError(wrapping: error)
        }
    }
}
