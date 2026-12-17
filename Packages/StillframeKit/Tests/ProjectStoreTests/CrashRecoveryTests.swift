import Foundation
import LinkProtocol
import XCTest
@testable import ProjectStore

/// Simulates a crash after every step of an operation, reopens with a fresh TakeStore and checks
/// that no file is lost, numbering is contiguous, every frame's bytes exist exactly once (except
/// deliberately trashed ones, which are in the Trash) and metadata is consistent.
@MainActor
final class CrashRecoveryTests: XCTestCase {
    struct Outcome {
        var step: Int
        var completed: Bool
        var before: [FrameRecord]
        var beforeBytes: [Data]
        var after: TakeStore
        var afterBytes: [Data]
        var trashedBytes: [Data]
        var historyBytes: [Data]
    }

    /// Runs `operation` with `crashAfterStep = 0, 1, 2, …` until it completes without crashing.
    func crashMatrix(frameCount: Int = 5,
                     prepare: (TakeStore) throws -> Void = { _ in },
                     operation: (TakeStore) throws -> FrameOperation,
                     verify: (Outcome) throws -> Void) throws {
        var step = 0
        while true {
            let env = TestEnv()
            defer { env.cleanup() }
            let dir = try env.makeTakeDirectory()
            let store = try env.open(dir)
            try populate(store, count: frameCount)
            try prepare(store)
            let before = store.frames
            let beforeBytes = frameBytes(store)
            let op = try operation(store)

            store.crashAfterStep = step
            var completed = false
            do {
                try store.apply(op)
                completed = true
            } catch let crash as InjectedCrash {
                XCTAssertEqual(crash.step, step)
            }

            let reopened = try env.open(dir)
            assertConsistent(reopened)
            if !completed {
                XCTAssertTrue(reopened.reconciliation.recoveredJournal || !reopened.reconciliation.recoveredFiles.isEmpty
                              || reopened.reconciliation.isClean, "step \(step): \(reopened.reconciliation)")
            } else {
                XCTAssertTrue(reopened.reconciliation.isClean, "completed op leaves a clean take")
            }
            let fm = FileManager.default
            let trashedBytes = env.trashed.filter { fm.fileExists(atPath: $0.path) }.compactMap { try? Data(contentsOf: $0) }
            let historyNames = (try? fm.contentsOfDirectory(atPath: reopened.historyDirectory.path)) ?? []
            let historyBytes = historyNames.compactMap { try? Data(contentsOf: reopened.historyDirectory.appendingPathComponent($0)) }
            let outcome = Outcome(step: step, completed: completed, before: before, beforeBytes: beforeBytes,
                                  after: reopened, afterBytes: frameBytes(reopened),
                                  trashedBytes: trashedBytes, historyBytes: historyBytes)
            try verify(outcome)

            // A third open is clean: recovery left nothing half-done.
            let third = try env.open(dir)
            XCTAssertTrue(third.reconciliation.isClean, "step \(step): \(third.reconciliation)")
            XCTAssertEqual(third.frames, reopened.frames)

            if completed { break }
            step += 1
            XCTAssertLessThan(step, 200, "operation never completed")
            if step >= 200 { break }
        }
        XCTAssertGreaterThan(step, 3, "the matrix exercised several steps")
    }

    /// Old frames keep their ids and relative order.
    func assertOldFramesPreserved(_ o: Outcome, except removed: Set<Int> = [], file: StaticString = #filePath, line: UInt = #line) {
        let expected = o.before.enumerated().filter { !removed.contains($0.offset) }.map(\.element.id)
        let survivingOld = o.after.frames.map(\.id).filter { id in o.before.contains { $0.id == id } }
        XCTAssertEqual(survivingOld, expected, "step \(o.step)", file: file, line: line)
        for frame in o.after.frames {
            if let old = o.before.first(where: { $0.id == frame.id }) {
                XCTAssertEqual(try? Data(contentsOf: o.after.url(of: frame)),
                               o.beforeBytes[o.before.firstIndex(of: old)!], "bytes follow id at step \(o.step)",
                               file: file, line: line)
            }
        }
    }

    func testCrashDuringInsertCapture() throws {
        let newData = TestImages.incoming(seed: 100).data
        try crashMatrix(operation: { _ in .capture(TestImages.incoming(seed: 100), at: 1) }) { o in
            // Step 0 = the bytes are staged; from then on the capture is never lost.
            var expected = o.beforeBytes
            if o.after.frames.count == 6, o.afterBytes[1] == newData {
                expected.insert(newData, at: 1)                 // journaled: at its position, with metadata
                XCTAssertEqual(o.after.frames[1].settings?.iso, 100, "metadata from the journal, step \(o.step)")
                XCTAssertTrue(o.after.reconciliation.addedFromDisk.isEmpty, "step \(o.step)")
            } else {
                expected.append(newData)                        // crashed before the journal: adopted at the end
                XCTAssertEqual(o.step, 0)
            }
            XCTAssertEqual(o.afterBytes, expected, "step \(o.step)")
            assertOldFramesPreserved(o)
        }
    }

    func testCrashDuringAppendCapture() throws {
        let newData = TestImages.incoming(seed: 100).data
        try crashMatrix(frameCount: 3, operation: { _ in .capture(TestImages.incoming(seed: 100)) }) { o in
            XCTAssertEqual(o.afterBytes, o.beforeBytes + [newData], "step \(o.step)")
            assertOldFramesPreserved(o)
        }
    }

    func testCrashDuringDelete() throws {
        try crashMatrix(operation: { _ in .delete(at: IndexSet([1, 3])) }) { o in
            // The journal is the first step, so every crash rolls forward.
            let kept = o.beforeBytes.enumerated().filter { ![1, 3].contains($0.offset) }.map(\.element)
            XCTAssertEqual(o.afterBytes, kept, "step \(o.step)")
            XCTAssertEqual(o.trashedBytes.sorted { $0.count < $1.count || ($0.count == $1.count && $0.lexicographicallyPrecedes($1)) },
                           [o.beforeBytes[1], o.beforeBytes[3]].sorted { $0.count < $1.count || ($0.count == $1.count && $0.lexicographicallyPrecedes($1)) },
                           "deleted frames are in the Trash exactly once, step \(o.step)")
            assertOldFramesPreserved(o, except: [1, 3])
        }
    }

    func testCrashDuringDuplicate() throws {
        try crashMatrix(operation: { _ in .duplicate(at: 2) }) { o in
            var expected = o.beforeBytes
            if o.afterBytes.count == 6, o.afterBytes[3] == o.beforeBytes[2] {
                expected.insert(o.beforeBytes[2], at: 3)
            } else {
                expected.append(o.beforeBytes[2])
                XCTAssertEqual(o.step, 0)
            }
            XCTAssertEqual(o.afterBytes, expected, "step \(o.step)")
            XCTAssertEqual(Set(o.after.frames.map(\.id)).count, 6)
            assertOldFramesPreserved(o)
        }
    }

    func testCrashDuringRestoreFromTrash() throws {
        var inverse: FrameOperation?
        try crashMatrix(prepare: { store in
            inverse = try store.apply(.delete(at: IndexSet([0, 2]))).inverse
        }, operation: { _ in try XCTUnwrap(inverse) }) { o in
            // Restored files return to positions 0 and 2 with their old ids.
            XCTAssertEqual(o.after.frames.count, 5, "step \(o.step)")
            XCTAssertEqual(o.afterBytes, (1...5).map { TestImages.incoming(seed: $0).data }, "step \(o.step)")
            XCTAssertTrue(o.trashedBytes.isEmpty, "nothing left in the Trash, step \(o.step)")
            assertOldFramesPreserved(o)
        }
    }

    func testCrashDuringRetake() throws {
        let newData = TestImages.incoming(seed: 100).data
        try crashMatrix(operation: { _ in .retake(at: 2, with: TestImages.incoming(seed: 100)) }) { o in
            if o.afterBytes.count == 5 {
                var expected = o.beforeBytes
                expected[2] = newData
                XCTAssertEqual(o.afterBytes, expected, "step \(o.step)")
                XCTAssertEqual(o.historyBytes, [o.beforeBytes[2]], "old version kept once in .history, step \(o.step)")
                XCTAssertEqual(o.after.frames[2].id, o.before[2].id)
                XCTAssertGreaterThan(o.after.frames[2].contentVersion, o.before[2].contentVersion)
            } else {
                XCTAssertEqual(o.step, 0)
                XCTAssertEqual(o.afterBytes, o.beforeBytes + [newData])
            }
        }
    }

    func testRollbackWhenTrashItemVanishesMidRestore() throws {
        let env = TestEnv()
        defer { env.cleanup() }
        let dir = try env.makeTakeDirectory()
        let store = try env.open(dir)
        try populate(store, count: 4)
        let inverse = try store.apply(.delete(at: IndexSet([1, 2]))).inverse
        let afterDelete = store.frames

        // Crash right after the journal is written, then the user empties one item from the Trash.
        store.crashAfterStep = 0
        XCTAssertThrowsError(try store.apply(inverse)) { XCTAssertTrue($0 is InjectedCrash) }
        let gone = store.trashLog[0]
        try FileManager.default.removeItem(at: gone)

        let reopened = try env.open(dir)
        XCTAssertTrue(reopened.reconciliation.recoveredJournal)
        XCTAssertEqual(reopened.frames.map(\.id), afterDelete.map(\.id), "rolled back to the state before restore")
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.trashLog[1].path), "the other item is back in the Trash")
        assertConsistent(reopened)
    }

    func testRealFailureMidOperationResyncs() throws {
        // A target name is taken by something unexpected between planning and phase 2.
        let env = TestEnv()
        defer { env.cleanup() }
        let dir = try env.makeTakeDirectory()
        let store = try env.open(dir)
        try populate(store, count: 3)
        // Crash after phase 1 of an insert, plant a file at a final name, then finish via reload.
        store.crashAfterStep = 5
        XCTAssertThrowsError(try store.apply(.capture(TestImages.incoming(seed: 9), at: 0)))
        try TestImages.data(seed: 77).write(to: dir.appendingPathComponent("frame_0004.jpg"))
        try store.reload()
        XCTAssertTrue(store.reconciliation.recoveredJournal)
        XCTAssertEqual(store.frames.count, 5, "planted file kept as a frame, nothing overwritten")
        let all = frameBytes(store)
        for seed in [1, 2, 3, 9] { XCTAssertTrue(all.contains(TestImages.incoming(seed: seed).data), "seed \(seed)") }
        XCTAssertTrue(all.contains(TestImages.data(seed: 77)))
        assertConsistent(store)
    }
}
