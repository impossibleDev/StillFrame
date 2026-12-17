import Foundation
import LinkProtocol

/// Streams one pending capture as `PhotoHeader` followed by `PhotoChunk`s read lazily from disk.
/// Only the connection's writer task touches it. A new instance restarts from the header.
final class PhotoTransfer: @unchecked Sendable {
    static let chunkSize = 512 * 1024

    let pending: PendingCapture
    var id: UUID { pending.id }
    private var sentHeader = false
    private var offset = 0
    private var handle: FileHandle?

    init(_ pending: PendingCapture) { self.pending = pending }

    deinit { try? handle?.close() }

    var isFinished: Bool { sentHeader && offset >= pending.header.byteCount }

    /// The next message to send, or nil when everything has been produced.
    func nextMessage() throws -> LinkMessage? {
        if !sentHeader {
            sentHeader = true
            return .photoHeader(pending.header)
        }
        guard offset < pending.header.byteCount else {
            try? handle?.close()
            handle = nil
            return nil
        }
        if handle == nil { handle = try FileHandle(forReadingFrom: pending.fileURL) }
        guard let handle else { return nil }
        try handle.seek(toOffset: UInt64(offset))
        let count = min(Self.chunkSize, pending.header.byteCount - offset)
        guard let data = try handle.read(upToCount: count), !data.isEmpty else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let chunk = PhotoChunk(id: pending.id, offset: offset, data: data)
        offset += data.count
        return .photoChunk(chunk)
    }
}

/// Outgoing message scheduler for the current connection.
///
/// Priorities: control messages first (in order), then video and photo data alternating so a
/// photo upload never freezes the preview and the preview never starves an upload.
/// Periodic messages (heartbeat, settings, device status) are coalesced to the latest value.
/// Video keeps at most `maxQueuedFrames` encoded frames waiting; beyond that frames are dropped
/// and the stream resumes at the next keyframe (one is requested via `onKeyframeNeeded`).
///
/// Each connection gets a generation number from `reset`; a writer for an older generation
/// receives nil and stops. During the handshake only control messages flow, and periodic
/// messages are dropped, so Hello and the capability report are always sent first.
final class Outbox: @unchecked Sendable {
    enum Item {
        case message(LinkMessage)
        case transfer(PhotoTransfer)
    }

    enum Phase { case closed, handshaking, open }

    static let maxQueuedFrames = 2

    private let lock = NSLock()
    private var phase: Phase = .closed
    private var generation = 0
    private var control: [LinkMessage] = []
    private var video: [LinkMessage] = []
    private var transfers: [PhotoTransfer] = []
    private var waiter: (generation: Int, continuation: CheckedContinuation<Item?, Never>)?
    private var preferPhoto = false
    private var needsKeyframe = true
    private(set) var droppedFrames = 0

    /// Called (outside the lock) when frames were dropped and the encoder should emit a keyframe.
    var onKeyframeNeeded: (@Sendable () -> Void)?

    /// Starts a new generation. `open == false` closes the outbox (no connection).
    @discardableResult
    func reset(open: Bool, initial: [LinkMessage] = []) -> Int {
        let (gen, stale) = lock.withLock { () -> (Int, CheckedContinuation<Item?, Never>?) in
            generation += 1
            phase = open ? .handshaking : .closed
            control = initial
            video = []
            transfers = []
            needsKeyframe = true
            preferPhoto = false
            let stale = waiter?.continuation
            waiter = nil
            return (generation, stale)
        }
        stale?.resume(returning: nil)
        return gen
    }

    /// Ends the handshake: queues these control messages and lets everything else flow.
    func completeHandshake(generation gen: Int, with messages: [LinkMessage]) {
        enqueue { () -> Bool in
            guard gen == generation, phase == .handshaking else { return false }
            control.append(contentsOf: messages)
            phase = .open
            return true
        }
    }

    func enqueueControl(_ message: LinkMessage) {
        enqueue { () -> Bool in
            guard phase != .closed else { return false }
            switch message {
            case .heartbeat, .settings, .deviceStatus:
                guard phase == .open else { return false }
                // Replace in place: keeps queue order (e.g. capabilities before settings), newest value wins.
                if let index = control.firstIndex(where: { $0.type == message.type }) {
                    control[index] = message
                    return true
                }
            default:
                break
            }
            control.append(message)
            return true
        }
    }

    func enqueueVideo(_ message: LinkMessage) {
        var wantKeyframe = false
        enqueue { () -> Bool in
            guard phase == .open else { return false }
            switch message {
            case .videoFormat:
                video.append(message)
                return true
            case .videoFrame(let frame):
                if needsKeyframe && !frame.isKeyframe {
                    wantKeyframe = true
                    return false
                }
                let queuedFrames = video.reduce(0) { count, m in if case .videoFrame = m { count + 1 } else { count } }
                if queuedFrames >= Self.maxQueuedFrames {
                    // Backpressure: drop what is waiting (keep formats) and resync on a keyframe.
                    video.removeAll { if case .videoFrame = $0 { true } else { false } }
                    droppedFrames += queuedFrames
                    if !frame.isKeyframe {
                        droppedFrames += 1
                        needsKeyframe = true
                        wantKeyframe = true
                        return false
                    }
                }
                needsKeyframe = false
                video.append(message)
                return true
            default:
                control.append(message)
                return true
            }
        }
        if wantKeyframe { onKeyframeNeeded?() }
    }

    func enqueueTransfer(_ pending: PendingCapture) {
        enqueue { () -> Bool in
            guard phase != .closed, !transfers.contains(where: { $0.id == pending.id }) else { return false }
            transfers.append(PhotoTransfer(pending))
            return true
        }
    }

    /// Called by the writer once a transfer has produced all its messages (or failed).
    func finishTransfer(_ transfer: PhotoTransfer, generation gen: Int) {
        lock.withLock {
            guard gen == generation else { return }
            transfers.removeAll { $0 === transfer }
        }
    }

    /// The next item for the writer of generation `gen`; nil when that generation is over.
    func next(generation gen: Int) async -> Item? {
        await withCheckedContinuation { (continuation: CheckedContinuation<Item?, Never>) in
            lock.lock()
            guard gen == generation, phase != .closed else {
                lock.unlock()
                continuation.resume(returning: nil)
                return
            }
            if let item = popLocked() {
                lock.unlock()
                continuation.resume(returning: item)
                return
            }
            let stale = waiter?.continuation
            waiter = (gen, continuation)
            lock.unlock()
            stale?.resume(returning: nil)
        }
    }

    // MARK: - Private

    /// Runs `mutate` under the lock; if it changed something, hands the next item to a waiting writer.
    private func enqueue(_ mutate: () -> Bool) {
        lock.lock()
        guard mutate(), let waiting = waiter, waiting.generation == generation, let item = popLocked() else {
            lock.unlock()
            return
        }
        waiter = nil
        lock.unlock()
        waiting.continuation.resume(returning: item)
    }

    private func popLocked() -> Item? {
        if !control.isEmpty { return .message(control.removeFirst()) }
        guard phase == .open else { return nil }
        let hasPhoto = !transfers.isEmpty
        if !video.isEmpty && (!hasPhoto || !preferPhoto) {
            preferPhoto = true
            return .message(video.removeFirst())
        }
        if let transfer = transfers.first {
            preferPhoto = false
            return .transfer(transfer)
        }
        return nil
    }
}
