import CoreGraphics
import Foundation

/// Lower raw value = served first.
enum DecodePriority: Int, Comparable, Sendable {
    case display = 0      // on-demand display image (what the canvas shows right now)
    case thumbnail = 1    // on-demand thumbnail (visible strip cells)
    case prefetch = 2     // speculative display images around the playhead

    static func < (lhs: DecodePriority, rhs: DecodePriority) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// An async counting semaphore with priorities, promotion and cancellation. Bounds how many
/// decodes run at once; waiters are served by (priority, ticket id), so requests made earlier win ties.
actor DecodeGate {
    private struct Waiter {
        let id: UInt64
        var priority: DecodePriority
        let continuation: CheckedContinuation<Void, Error>
    }

    let limit: Int
    private var active = 0
    private var waiters: [Waiter] = []

    init(limit: Int) {
        self.limit = max(1, limit)
    }

    /// Waits for a slot. Throws `CancellationError` if the calling task is cancelled while waiting;
    /// in that case no slot is held. On success the caller must call `release()` exactly once.
    func acquire(id: UInt64, priority: DecodePriority) async throws {
        try Task.checkCancellation()
        if active < limit {
            active += 1
            return
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                waiters.append(Waiter(id: id, priority: priority, continuation: continuation))
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: id) }
        }
    }

    func release() {
        guard let index = nextWaiterIndex() else {
            active -= 1
            return
        }
        // The slot passes straight to the next waiter; `active` is unchanged.
        waiters.remove(at: index).continuation.resume()
    }

    /// Raises a waiting ticket's priority (no-op if it already runs or never waited).
    func promote(id: UInt64, to priority: DecodePriority) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        if priority < waiters[index].priority { waiters[index].priority = priority }
    }

    var waitingCount: Int { waiters.count }
    var activeCount: Int { active }

    private func cancelWaiter(id: UInt64) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: index).continuation.resume(throwing: CancellationError())
    }

    private func nextWaiterIndex() -> Int? {
        guard !waiters.isEmpty else { return nil }
        var best = 0
        for index in waiters.indices.dropFirst() {
            let candidate = waiters[index], current = waiters[best]
            if candidate.priority < current.priority
                || (candidate.priority == current.priority && candidate.id < current.id) {
                best = index
            }
        }
        return best
    }
}

/// Result of one load: the image (nil if missing/undecodable/cancelled) and whether a decode actually ran.
struct DecodeOutcome: Sendable {
    var image: CGImage?
    var didDecode: Bool

    static let cancelled = DecodeOutcome(image: nil, didDecode: false)
}

enum DecodePipeline {
    /// Acquires a gate slot, runs `work`, releases. Runs on whatever (non-main) executor the caller uses.
    static func run(
        gate: DecodeGate, id: UInt64, priority: DecodePriority,
        work: @Sendable () -> CGImage?
    ) async -> DecodeOutcome {
        do {
            try await gate.acquire(id: id, priority: priority)
        } catch {
            return .cancelled
        }
        if Task.isCancelled {
            await gate.release()
            return .cancelled
        }
        let image = work()
        await gate.release()
        return DecodeOutcome(image: image, didDecode: true)
    }
}
