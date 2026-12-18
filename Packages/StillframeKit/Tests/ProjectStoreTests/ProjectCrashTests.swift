import Foundation
import LinkProtocol
import XCTest
@testable import ProjectStore

/// Simulates a crash after every step of a project operation, reopens with a fresh
/// ProjectDocument and checks the tree is consistent and in either the old or the new state,
/// with every frame's bytes where they belong.
@MainActor
final class ProjectCrashTests: XCTestCase {
    @MainActor
    struct Outcome {
        var step: Int
        var completed: Bool
        var before: [SceneRecord]
        var beforeBytes: [UUID: [Data]]
        var beforeFrameIDs: [UUID: [UUID]]
        var after: ProjectDocument
        var afterBytes: [UUID: [Data]]
        var afterFrameIDs: [UUID: [UUID]]
        var env: ProjectEnv

        var isUnchanged: Bool { after.scenes == before }
    }

    /// Frame bytes and ids of every take, by take id.
    func contents(_ doc: ProjectDocument) throws -> (bytes: [UUID: [Data]], ids: [UUID: [UUID]]) {
        var bytes: [UUID: [Data]] = [:]
        var ids: [UUID: [UUID]] = [:]
        for scene in doc.scenes {
            for take in scene.takes {
                let store = try doc.takeStore(for: TakeLocation(sceneID: scene.id, takeID: take.id))
                bytes[take.id] = frameBytes(store)
                ids[take.id] = store.frames.map(\.id)
            }
        }
        return (bytes, ids)
    }

    /// A project with "Scene 1" (two takes, 3 + 2 frames) and "Second" (one take, 2 frames).
    func makeProject(_ doc: ProjectDocument) throws {
        let first = doc.scenes[0].id
        try doc.apply(.createTake(in: first))
        try doc.apply(.createScene(name: "Second"))
        try populate(doc, location(doc, scene: 0, take: 0), count: 3)
        try populate(doc, location(doc, scene: 0, take: 1), count: 2, seedBase: 10)
        try populate(doc, location(doc, scene: 1, take: 0), count: 2, seedBase: 20)
    }

    /// Runs `operation` with `crashAfterStep = 0, 1, 2, …` until it completes without crashing.
    func crashMatrix(minimumSteps: Int = 3,
                     prepare: (ProjectDocument) throws -> Void = { _ in },
                     operation: (ProjectDocument) throws -> ProjectOperation,
                     verify: (Outcome) throws -> Void) throws {
        var step = 0
        while true {
            let env = try ProjectEnv()
            defer { env.cleanup() }
            var completed = false
            let before: [SceneRecord]
            let beforeContents: (bytes: [UUID: [Data]], ids: [UUID: [UUID]])
            do {
                let doc = try env.openUnretained()
                try makeProject(doc)
                try prepare(doc)
                before = doc.scenes
                beforeContents = try contents(doc)
                let op = try operation(doc)
                doc.crashAfterStep = step
                do {
                    try doc.apply(op)
                    completed = true
                } catch let crash as InjectedCrash {
                    XCTAssertEqual(crash.step, step)
                }
                env.absorb(doc)
                // The crashed document is dropped here without close(): a stale session lock.
            }

            let reopened = try env.open()
            assertProjectConsistent(reopened)
            if completed {
                XCTAssertTrue(isCleanIgnoringSession(reopened.reconciliation), "step \(step): \(reopened.reconciliation)")
            } else {
                XCTAssertTrue(reopened.reconciliation.recoveredJournal, "step \(step): \(reopened.reconciliation)")
                XCTAssertTrue(reopened.reconciliation.previousSessionCrashed, "step \(step)")
            }
            let afterContents = try contents(reopened)
            let outcome = Outcome(step: step, completed: completed, before: before, beforeBytes: beforeContents.bytes,
                                  beforeFrameIDs: beforeContents.ids, after: reopened, afterBytes: afterContents.bytes,
                                  afterFrameIDs: afterContents.ids, env: env)
            // Takes that existed before keep their frames, bytes and ids.
            for (takeID, data) in afterContents.bytes {
                if let old = beforeContents.bytes[takeID] {
                    XCTAssertEqual(data, old, "bytes of take \(takeID) at step \(step)")
                    XCTAssertEqual(afterContents.ids[takeID], beforeContents.ids[takeID], "frame ids at step \(step)")
                }
            }
            try verify(outcome)

            // A third open is clean: recovery left nothing half-done.
            reopened.close()
            let third = try env.open()
            XCTAssertTrue(third.reconciliation.isClean, "step \(step): \(third.reconciliation)")
            XCTAssertEqual(third.scenes, reopened.scenes)

            if completed { break }
            step += 1
            if step >= 100 {
                XCTFail("operation never completed")
                break
            }
        }
        XCTAssertGreaterThanOrEqual(step, minimumSteps, "the matrix exercised several steps")
    }

    /// Trash items (folders) of this run that still exist.
    func liveTrash(_ o: Outcome) -> [URL] {
        let fm = FileManager.default
        return Set(o.env.trashed + o.after.allTrashed).filter { fm.fileExists(atPath: $0.path) }.sorted { $0.path < $1.path }
    }

    func testCrashDuringCreateScene() throws {
        try crashMatrix(operation: { _ in .createScene(name: "New", at: 1) }) { o in
            if o.isUnchanged {
                XCTAssertFalse(FS.exists(o.env.url("Scenes/New")), "step \(o.step)")
                return
            }
            XCTAssertEqual(o.after.scenes.map(\.name), ["Scene 1", "New", "Second"], "step \(o.step)")
            XCTAssertEqual(o.after.scenes[1].takes.map(\.name), ["Take 1"])
            XCTAssertEqual(Array(o.after.scenes[0...0]) + Array(o.after.scenes[2...]), o.before)
        }
    }

    func testCrashDuringRenameScene() throws {
        try crashMatrix(operation: { doc in .renameScene(doc.scenes[0].id, to: "Opening") }) { o in
            if o.isUnchanged { return }
            var expected = o.before
            expected[0].name = "Opening"
            expected[0].folderName = "Opening"
            XCTAssertEqual(o.after.scenes, expected, "step \(o.step)")
            XCTAssertFalse(FS.exists(o.env.url("Scenes/Scene 1")))
        }
    }

    func testCrashDuringMoveScene() throws {
        try crashMatrix(minimumSteps: 1, operation: { doc in .moveScene(doc.scenes[0].id, to: 1) }) { o in
            if o.isUnchanged { return }
            XCTAssertEqual(o.after.scenes, [o.before[1], o.before[0]], "step \(o.step)")
        }
    }

    func testCrashDuringDuplicateScene() throws {
        try crashMatrix(minimumSteps: 5, operation: { doc in .duplicateScene(doc.scenes[0].id) }) { o in
            if o.isUnchanged {
                XCTAssertFalse(FS.exists(o.env.url("Scenes/Scene 1 copy")), "step \(o.step)")
                return
            }
            XCTAssertEqual(o.after.scenes.map(\.name), ["Scene 1", "Scene 1 copy", "Second"], "step \(o.step)")
            let copy = o.after.scenes[1]
            let source = o.before[0]
            XCTAssertEqual(copy.takes.map(\.name), source.takes.map(\.name))
            let oldFrameIDs = Set(o.beforeFrameIDs.values.flatMap { $0 })
            for (copyTake, sourceTake) in zip(copy.takes, source.takes) {
                XCTAssertEqual(o.afterBytes[copyTake.id], o.beforeBytes[sourceTake.id], "copied bytes, step \(o.step)")
                XCTAssertTrue(Set(o.afterFrameIDs[copyTake.id] ?? []).isDisjoint(with: oldFrameIDs), "fresh frame ids, step \(o.step)")
            }
        }
    }

    func testCrashDuringDeleteScene() throws {
        try crashMatrix(minimumSteps: 2, operation: { doc in .deleteScene(doc.scenes[1].id) }) { o in
            let trash = liveTrash(o)
            if o.isUnchanged {
                XCTAssertTrue(trash.isEmpty, "step \(o.step)")
                return
            }
            XCTAssertEqual(o.after.scenes, [o.before[0]], "step \(o.step)")
            XCTAssertEqual(trash.count, 1, "the folder is in the Trash exactly once, step \(o.step)")
            let take = try XCTUnwrap(trash.first).appendingPathComponent("takes/take_01")
            XCTAssertEqual(frameBytes(try TakeStore(directory: take)), o.beforeBytes[o.before[1].takes[0].id])
        }
    }

    func testCrashDuringRestoreScene() throws {
        var inverse: ProjectOperation?
        try crashMatrix(minimumSteps: 2, prepare: { doc in
            inverse = try doc.apply(.deleteScene(doc.scenes[0].id)).inverse
        }, operation: { _ in try XCTUnwrap(inverse) }) { o in
            if o.isUnchanged {
                XCTAssertEqual(liveTrash(o).count, 1, "still in the Trash, step \(o.step)")
                return
            }
            XCTAssertEqual(o.after.scenes.map(\.name), ["Scene 1", "Second"], "step \(o.step)")
            XCTAssertTrue(liveTrash(o).isEmpty, "step \(o.step)")
            for take in o.after.scenes[0].takes {
                XCTAssertEqual(o.afterBytes[take.id]?.count, take.folderName == "take_01" ? 3 : 2)
            }
        }
    }

    func testCrashDuringCreateTake() throws {
        try crashMatrix(operation: { doc in .createTake(in: doc.scenes[1].id) }) { o in
            if o.isUnchanged {
                XCTAssertFalse(FS.exists(o.env.url("Scenes/Second/takes/take_02")))
                return
            }
            XCTAssertEqual(o.after.scenes[1].takes.map(\.folderName), ["take_01", "take_02"], "step \(o.step)")
            XCTAssertEqual(o.afterBytes[o.after.scenes[1].takes[1].id], [])
        }
    }

    func testCrashDuringDuplicateTake() throws {
        try crashMatrix(operation: { doc in .duplicateTake(doc.scenes[0].takes[0].id, in: doc.scenes[0].id) }) { o in
            if o.isUnchanged { return }
            let takes = o.after.scenes[0].takes
            XCTAssertEqual(takes.map(\.folderName), ["take_01", "take_03", "take_02"], "step \(o.step)")
            XCTAssertEqual(o.afterBytes[takes[1].id], o.beforeBytes[takes[0].id])
            XCTAssertTrue(Set(o.afterFrameIDs[takes[1].id] ?? []).isDisjoint(with: o.beforeFrameIDs[takes[0].id] ?? []))
        }
    }

    func testCrashDuringDeleteTake() throws {
        try crashMatrix(minimumSteps: 2, operation: { doc in .deleteTake(doc.scenes[0].takes[0].id, in: doc.scenes[0].id) }) { o in
            if o.isUnchanged {
                XCTAssertTrue(liveTrash(o).isEmpty)
                return
            }
            XCTAssertEqual(o.after.scenes[0].takes, [o.before[0].takes[1]], "step \(o.step)")
            XCTAssertEqual(liveTrash(o).count, 1, "step \(o.step)")
        }
    }

    func testCrashDuringRestoreTake() throws {
        var inverse: ProjectOperation?
        try crashMatrix(minimumSteps: 2, prepare: { doc in
            inverse = try doc.apply(.deleteTake(doc.scenes[0].takes[0].id, in: doc.scenes[0].id)).inverse
        }, operation: { _ in try XCTUnwrap(inverse) }) { o in
            if o.isUnchanged { return }
            XCTAssertEqual(o.after.scenes[0].takes.map(\.folderName), ["take_01", "take_02"], "step \(o.step)")
            XCTAssertEqual(o.afterBytes[o.after.scenes[0].takes[0].id]?.count, 3)
            XCTAssertTrue(liveTrash(o).isEmpty)
        }
    }

    func testRestoreRollsBackWhenTrashItemVanishes() throws {
        let env = try ProjectEnv()
        defer { env.cleanup() }
        let doc = try env.openUnretained()
        try makeProject(doc)
        let before = doc.scenes
        let inverse = try doc.apply(.deleteScene(doc.scenes[1].id)).inverse
        doc.crashAfterStep = 0   // journal written, nothing moved
        XCTAssertThrowsError(try doc.apply(inverse)) { XCTAssertTrue($0 is InjectedCrash) }
        let item = try XCTUnwrap(doc.trashLog.last)
        try FileManager.default.removeItem(at: item)   // the user empties the Trash
        env.absorb(doc)

        let reopened = try env.open()
        XCTAssertTrue(reopened.reconciliation.recoveredJournal)
        XCTAssertEqual(reopened.scenes, [before[0]], "the scene stays deleted")
        assertProjectConsistent(reopened)
    }

    func testCrashDuringRestoreMetadata() throws {
        var step = 0
        while true {
            let env = try ProjectEnv()
            defer { env.cleanup() }
            var completed = false
            do {
                let doc = try env.openUnretained()
                try makeProject(doc)
                try doc.updateBackup(BackupSettings(snapshotInterval: 0))
                doc.snapshotIfNeeded()
                let snapshot = try XCTUnwrap(doc.listSnapshots().first)
                try doc.apply(.renameTake(doc.scenes[0].takes[0].id, in: doc.scenes[0].id, to: "Renamed"))
                try doc.apply(.renameScene(doc.scenes[1].id, to: "Other"))
                doc.crashAfterStep = step
                do {
                    try doc.restoreMetadata(from: snapshot)
                    completed = true
                } catch let crash as InjectedCrash {
                    XCTAssertEqual(crash.step, step)
                }
                env.absorb(doc)
            }
            let reopened = try env.open()
            assertProjectConsistent(reopened)
            let takeName = reopened.scenes[0].takes[0].name
            XCTAssertTrue(takeName == "Take 1" || takeName == "Renamed", "step \(step): \(takeName)")
            XCTAssertEqual(reopened.scenes[1].folderName, "Other", "folders are not moved by a metadata restore")
            if completed {
                XCTAssertEqual(takeName, "Take 1")
                break
            }
            step += 1
            if step >= 100 { XCTFail("never completed"); break }
        }
        XCTAssertGreaterThan(step, 2)
    }
}
