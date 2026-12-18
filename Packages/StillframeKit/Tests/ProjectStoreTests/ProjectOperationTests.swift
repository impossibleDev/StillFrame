import Foundation
import LinkProtocol
import XCTest
@testable import ProjectStore

/// Every project operation, its undo (the inverse) and redo (the inverse of the inverse), with
/// ids, folders and frame bytes verified.
@MainActor
final class ProjectOperationTests: XCTestCase {
    /// Applies op, undo (inverse), redo (inverse of the inverse), undo, redo; checks consistency at
    /// every stage, that undo restores `scenes` exactly and redo restores the post-op `scenes`
    /// exactly (same ids). Leaves the project in the post-op state.
    @discardableResult
    func roundTrip(_ doc: ProjectDocument, _ op: ProjectOperation, file: StaticString = #filePath, line: UInt = #line,
                   afterApply: (ProjectDocument) throws -> Void = { _ in }) throws -> [SceneRecord] {
        let before = doc.scenes
        let applied = try doc.apply(op)
        assertProjectConsistent(doc, file: file, line: line)
        XCTAssertTrue(ProjectDocument.isValid(applied.selection, in: doc.scenes), "selection valid", file: file, line: line)
        try afterApply(doc)
        let after = doc.scenes
        XCTAssertEqual(applied.inverse.actionName, op.actionName, file: file, line: line)

        var inverse = applied.inverse
        for round in 0..<2 {
            let undone = try doc.apply(inverse)
            assertProjectConsistent(doc, file: file, line: line)
            XCTAssertEqual(doc.scenes, before, "undo \(round) restores scenes and ids", file: file, line: line)
            XCTAssertEqual(undone.inverse.actionName, op.actionName, file: file, line: line)
            XCTAssertTrue(ProjectDocument.isValid(undone.selection, in: doc.scenes), "undo selection valid", file: file, line: line)

            let redone = try doc.apply(undone.inverse)
            assertProjectConsistent(doc, file: file, line: line)
            XCTAssertEqual(doc.scenes, after, "redo \(round) restores the same ids", file: file, line: line)
            inverse = redone.inverse
        }
        return after
    }

    func testCreateScene() throws {
        let env = try ProjectEnv()
        defer { env.cleanup() }
        let doc = try env.open()
        let first = doc.scenes[0]

        let applied = try doc.apply(.createScene(name: nil))
        XCTAssertEqual(applied.inverse.actionName, "New Scene")
        XCTAssertEqual(doc.scenes.map(\.name), ["Scene 1", "Scene 2"])
        XCTAssertEqual(doc.scenes[1].takes.map(\.name), ["Take 1"])
        XCTAssertEqual(applied.selection, location(doc, scene: 1))
        XCTAssertEqual(doc.current, location(doc, scene: 0), "apply does not switch the current take")
        let created = doc.scenes[1]

        // Undo trashes the folder, redo restores it with the same ids.
        let undo = try doc.apply(applied.inverse)
        XCTAssertEqual(doc.scenes, [first])
        XCTAssertFalse(FS.exists(env.url("Scenes/Scene 2")))
        XCTAssertEqual(undo.selection, location(doc, scene: 0))
        try doc.apply(undo.inverse)
        XCTAssertEqual(doc.scenes, [first, created])
        XCTAssertTrue(FS.isDirectory(env.url("Scenes/Scene 2/takes/take_01")))
        assertProjectConsistent(doc)

        // Named, at an index; duplicate names get unique folders.
        try doc.apply(.createScene(name: "Intro", at: 0))
        try doc.apply(.createScene(name: "intro", at: 1))
        try doc.apply(.createScene(name: "A/B: .x"))
        XCTAssertEqual(doc.scenes.map(\.name), ["Intro", "intro", "Scene 1", "Scene 2", "A/B: .x"])
        XCTAssertEqual(doc.scenes.map(\.folderName), ["Intro", "intro 2", "Scene 1", "Scene 2", "A-B- .x"])
        try doc.apply(.createScene(name: "   "))
        XCTAssertEqual(doc.scenes.last?.name, "Scene 6", "blank name = default name")
        XCTAssertThrowsError(try doc.apply(.createScene(name: "X", at: 99))) {
            XCTAssertEqual($0 as? ProjectError, .indexOutOfRange(99, count: 6))
        }
        assertProjectConsistent(doc)

        // Undo of a create after frames were captured into it keeps the frames in the Trash.
        let withFrames = try doc.apply(.createScene(name: "Shots"))
        try populate(doc, try XCTUnwrap(withFrames.selection), count: 2)
        let undoShots = try doc.apply(withFrames.inverse)
        try doc.apply(undoShots.inverse)
        XCTAssertEqual(try bytes(doc, try XCTUnwrap(withFrames.selection)).count, 2)
    }

    func testRenameScene() throws {
        let env = try ProjectEnv()
        defer { env.cleanup() }
        let doc = try env.open()
        let loc = location(doc, scene: 0)
        try populate(doc, loc, count: 3)
        let frames = try bytes(doc, loc)
        let frameIDs = try doc.takeStore(for: loc).frames.map(\.id)

        try roundTrip(doc, .renameScene(loc.sceneID, to: "Opening")) { doc in
            XCTAssertEqual(doc.scenes[0].name, "Opening")
            XCTAssertEqual(doc.scenes[0].folderName, "Opening")
            XCTAssertFalse(FS.exists(env.url("Scenes/Scene 1")))
            XCTAssertEqual(try self.bytes(doc, loc), frames)
            XCTAssertEqual(try doc.takeStore(for: loc).frames.map(\.id), frameIDs)
        }
        XCTAssertEqual(try bytes(doc, loc), frames)
        try doc.apply(.renameScene(loc.sceneID, to: "Scene 1"))

        // Case-only / same-folder renames are metadata-only.
        try doc.apply(.renameScene(loc.sceneID, to: "scene 1"))
        XCTAssertEqual(doc.scenes[0].name, "scene 1")
        XCTAssertEqual(doc.scenes[0].folderName, "Scene 1")
        try doc.apply(.renameScene(loc.sceneID, to: "Scene 1"))

        // Collisions get a suffix; renaming back into the suffix folder keeps it.
        try doc.apply(.createScene(name: "Opening"))
        try doc.apply(.renameScene(loc.sceneID, to: "OPENING"))
        XCTAssertEqual(doc.scenes[0].folderName, "OPENING 2")
        try doc.apply(.renameScene(loc.sceneID, to: "Opening"))
        XCTAssertEqual(doc.scenes[0].folderName, "OPENING 2", "same folder: metadata only")
        XCTAssertEqual(doc.scenes[0].name, "Opening")
        XCTAssertEqual(try bytes(doc, loc), frames)
        assertProjectConsistent(doc)

        XCTAssertThrowsError(try doc.apply(.renameScene(loc.sceneID, to: "  "))) {
            XCTAssertEqual($0 as? ProjectError, .invalidName)
        }
        let bogus = UUID()
        XCTAssertThrowsError(try doc.apply(.renameScene(bogus, to: "X"))) {
            XCTAssertEqual($0 as? ProjectError, .sceneNotFound(bogus))
        }
    }

    func testDuplicateSceneIsIndependent() throws {
        let env = try ProjectEnv()
        defer { env.cleanup() }
        let doc = try env.open()
        let sceneID = doc.scenes[0].id
        try doc.apply(.createTake(in: sceneID))
        try doc.apply(.renameTake(doc.scenes[0].takes[1].id, in: sceneID, to: "Close-up"))
        let take1 = location(doc, scene: 0, take: 0)
        let take2 = location(doc, scene: 0, take: 1)
        try populate(doc, take1, count: 3)
        try populate(doc, take2, count: 2, seedBase: 50)
        try doc.takeStore(for: take1).apply(.retake(at: 1, with: TestImages.incoming(seed: 99)))   // has .history
        let original1 = try bytes(doc, take1)
        let original2 = try bytes(doc, take2)
        let originalIDs = try doc.takeStore(for: take1).frames.map(\.id) + doc.takeStore(for: take2).frames.map(\.id)
        doc.current = take2

        let after = try roundTrip(doc, .duplicateScene(sceneID)) { doc in
            XCTAssertEqual(doc.scenes.map(\.name), ["Scene 1", "Scene 1 copy"])
        }
        XCTAssertEqual(doc.scenes, after)
        let copy = doc.scenes[1]
        XCTAssertNotEqual(copy.id, sceneID)
        XCTAssertEqual(copy.folderName, "Scene 1 copy")
        XCTAssertEqual(copy.takes.map(\.name), ["Take 1", "Close-up"])
        XCTAssertEqual(copy.takes.map(\.folderName), ["take_01", "take_02"])
        XCTAssertTrue(Set(copy.takes.map(\.id)).isDisjoint(with: doc.scenes[0].takes.map(\.id)))

        let copy1 = TakeLocation(sceneID: copy.id, takeID: copy.takes[0].id)
        let copy2 = TakeLocation(sceneID: copy.id, takeID: copy.takes[1].id)
        XCTAssertEqual(try bytes(doc, copy1), original1)
        XCTAssertEqual(try bytes(doc, copy2), original2)
        let copyIDs = try doc.takeStore(for: copy1).frames.map(\.id) + doc.takeStore(for: copy2).frames.map(\.id)
        XCTAssertTrue(Set(copyIDs).isDisjoint(with: originalIDs), "fresh frame ids in the copy")
        XCTAssertEqual(Set(copyIDs).count, copyIDs.count)
        XCTAssertTrue(try doc.takeStore(for: copy1).reconciliation.isClean, "copied take.json is consistent")
        XCTAssertEqual(FS.names(in: env.url("Scenes/Scene 1 copy/takes/take_01/.history")).count, 1, "history copied")

        // Independence: retaking a frame of the copy leaves the original unchanged.
        try doc.takeStore(for: copy1).apply(.retake(at: 0, with: TestImages.incoming(seed: 500)))
        try doc.takeStore(for: copy1).apply(.delete(at: IndexSet([2])))
        XCTAssertEqual(try bytes(doc, take1), original1)
        XCTAssertEqual(try TakeStore(directory: env.url("Scenes/Scene 1/takes/take_01")).frames.count, 3)
        XCTAssertNotEqual(try bytes(doc, copy1).first, original1.first)

        // Second duplicate gets a unique name.
        try doc.apply(.duplicateScene(sceneID))
        XCTAssertEqual(doc.scenes.map(\.name), ["Scene 1", "Scene 1 copy 2", "Scene 1 copy"])
        assertProjectConsistent(doc)
    }

    func testDeleteSceneAndRestore() throws {
        let env = try ProjectEnv()
        defer { env.cleanup() }
        let doc = try env.open()
        try doc.apply(.createScene(name: "Middle"))
        try doc.apply(.createScene(name: "End"))
        let middle = location(doc, scene: 1)
        try populate(doc, middle, count: 3)
        let frames = try bytes(doc, middle)
        let frameIDs = try doc.takeStore(for: middle).frames.map(\.id)
        doc.current = middle

        let applied = try doc.apply(.deleteScene(middle.sceneID))
        XCTAssertEqual(applied.inverse.actionName, "Move Scene to Trash")
        XCTAssertEqual(doc.scenes.map(\.name), ["Scene 1", "End"])
        XCTAssertEqual(applied.selection, location(doc, scene: 1), "the next scene")
        XCTAssertEqual(doc.current, location(doc, scene: 1), "current moved off the deleted scene")
        let trashed = try XCTUnwrap(doc.trashLog.last)
        XCTAssertTrue(FS.isDirectory(trashed.appendingPathComponent("takes/take_01")), "whole folder in the Trash")
        assertProjectConsistent(doc)

        let restored = try doc.apply(applied.inverse)
        XCTAssertEqual(doc.scenes.map(\.name), ["Scene 1", "Middle", "End"])
        XCTAssertEqual(doc.scenes[1].id, middle.sceneID)
        XCTAssertEqual(restored.selection, middle)
        XCTAssertEqual(try bytes(doc, middle), frames)
        XCTAssertEqual(try doc.takeStore(for: middle).frames.map(\.id), frameIDs)
        XCTAssertFalse(FS.exists(trashed))
        assertProjectConsistent(doc)

        // Redo, then the Trash item disappears: undo fails with a clear error.
        let redo = try doc.apply(restored.inverse)
        let item = try XCTUnwrap(doc.trashLog.last)
        try FileManager.default.removeItem(at: item)
        XCTAssertThrowsError(try doc.apply(redo.inverse)) {
            XCTAssertEqual($0 as? ProjectError, .trashItemMissing("Middle"))
        }
        assertProjectConsistent(doc)

        // Restore into a taken folder name: a unique folder, same ids.
        try doc.apply(.createScene(name: "Spare"))
        try roundTrip(doc, .deleteScene(try XCTUnwrap(doc.scenes.last).id))
        let end = try XCTUnwrap(doc.scenes.first { $0.name == "End" })
        let del = try doc.apply(.deleteScene(end.id))
        try doc.apply(.createScene(name: "End"))
        let back = try doc.apply(del.inverse)
        XCTAssertEqual(doc.scene(end.id)?.folderName, "End 2")
        XCTAssertEqual(doc.scene(end.id)?.takes, end.takes)
        XCTAssertEqual(back.selection, Self.first(end))
        assertProjectConsistent(doc)

        // The last scene cannot be deleted.
        while doc.scenes.count > 1 { try doc.apply(.deleteScene(doc.scenes[0].id)) }
        XCTAssertThrowsError(try doc.apply(.deleteScene(doc.scenes[0].id))) {
            XCTAssertEqual($0 as? ProjectError, .lastScene)
        }
    }

    static func first(_ scene: SceneRecord) -> TakeLocation {
        TakeLocation(sceneID: scene.id, takeID: scene.takes[0].id)
    }

    func testMoveScene() throws {
        let env = try ProjectEnv()
        defer { env.cleanup() }
        let doc = try env.open()
        try doc.apply(.createScene(name: "B"))
        try doc.apply(.createScene(name: "C"))
        let a = doc.scenes[0].id
        try roundTrip(doc, .moveScene(a, to: 2)) { doc in
            XCTAssertEqual(doc.scenes.map(\.name), ["B", "C", "Scene 1"])
        }
        try doc.apply(.moveScene(doc.scenes[1].id, to: 0))
        XCTAssertEqual(doc.scenes.map(\.name), ["C", "B", "Scene 1"])
        XCTAssertThrowsError(try doc.apply(.moveScene(a, to: 3))) {
            XCTAssertEqual($0 as? ProjectError, .indexOutOfRange(3, count: 3))
        }
        doc.close()
        XCTAssertEqual(try env.open().scenes.map(\.name), ["C", "B", "Scene 1"], "order persisted")
    }

    func testCreateTake() throws {
        let env = try ProjectEnv()
        defer { env.cleanup() }
        let doc = try env.open()
        let sceneID = doc.scenes[0].id
        let loc = location(doc, scene: 0)
        try populate(doc, loc, count: 2)
        let frames = try bytes(doc, loc)

        let applied = try doc.apply(.createTake(in: sceneID))
        XCTAssertEqual(doc.scenes[0].takes.map(\.name), ["Take 1", "Take 2"])
        XCTAssertEqual(doc.scenes[0].takes.map(\.folderName), ["take_01", "take_02"])
        XCTAssertEqual(applied.selection, location(doc, scene: 0, take: 1))
        XCTAssertEqual(try bytes(doc, try XCTUnwrap(applied.selection)), [])
        XCTAssertEqual(try bytes(doc, loc), frames, "existing take untouched")
        let undo = try doc.apply(applied.inverse)
        XCTAssertEqual(doc.scenes[0].takes.count, 1)
        XCTAssertEqual(undo.selection, loc)
        try doc.apply(undo.inverse)
        XCTAssertEqual(doc.scenes[0].takes.map(\.id), [loc.takeID, try XCTUnwrap(applied.selection).takeID])

        try roundTrip(doc, .createTake(in: sceneID, name: "Wide")) { doc in
            XCTAssertEqual(doc.scenes[0].takes.last?.name, "Wide")
            XCTAssertEqual(doc.scenes[0].takes.last?.folderName, "take_03")
        }
        // Numbers are never reused while a higher folder exists.
        try FileManager.default.createDirectory(at: env.url("Scenes/Scene 1/takes/take_09"), withIntermediateDirectories: true)
        try doc.reload()
        try doc.apply(.createTake(in: sceneID))
        XCTAssertEqual(doc.scenes[0].takes.last?.folderName, "take_10")
        XCTAssertEqual(doc.scenes[0].takes.last?.name, "Take 10")
        assertProjectConsistent(doc)
    }

    func testDuplicateTakeIsIndependent() throws {
        let env = try ProjectEnv()
        defer { env.cleanup() }
        let doc = try env.open()
        let sceneID = doc.scenes[0].id
        try doc.apply(.createTake(in: sceneID))
        let loc = location(doc, scene: 0, take: 0)
        try populate(doc, loc, count: 4)
        let store = try doc.takeStore(for: loc)
        try store.updateSettings(TakeSettings(playback: PlaybackSettings(fps: 8)))
        let frames = frameBytes(store)
        let ids = store.frames.map(\.id)

        let after = try roundTrip(doc, .duplicateTake(loc.takeID, in: sceneID)) { doc in
            XCTAssertEqual(doc.scenes[0].takes.map(\.name), ["Take 1", "Take 1 copy", "Take 2"])
            XCTAssertEqual(doc.scenes[0].takes[1].folderName, "take_03")
        }
        XCTAssertEqual(doc.scenes, after)
        let copy = location(doc, scene: 0, take: 1)
        let copyStore = try doc.takeStore(for: copy)
        XCTAssertEqual(frameBytes(copyStore), frames)
        XCTAssertTrue(Set(copyStore.frames.map(\.id)).isDisjoint(with: ids), "fresh frame ids")
        XCTAssertEqual(copyStore.settings.playback.fps, 8, "take settings copied")
        XCTAssertTrue(copyStore.reconciliation.isClean, "\(copyStore.reconciliation)")

        try copyStore.apply(.retake(at: 0, with: TestImages.incoming(seed: 777)))
        try copyStore.apply(.delete(at: IndexSet([3])))
        XCTAssertEqual(frameBytes(try TakeStore(directory: store.directory)), frames, "original unchanged")
        XCTAssertEqual(store.frames.map(\.id), ids)
    }

    func testRenameTake() throws {
        let env = try ProjectEnv()
        defer { env.cleanup() }
        let doc = try env.open()
        let loc = location(doc, scene: 0)
        try roundTrip(doc, .renameTake(loc.takeID, in: loc.sceneID, to: "Hero")) { doc in
            XCTAssertEqual(doc.scenes[0].takes[0].name, "Hero")
            XCTAssertEqual(doc.scenes[0].takes[0].folderName, "take_01", "take folders are never renamed")
        }
        XCTAssertThrowsError(try doc.apply(.renameTake(loc.takeID, in: loc.sceneID, to: ""))) {
            XCTAssertEqual($0 as? ProjectError, .invalidName)
        }
    }

    func testDeleteTakeAndRestore() throws {
        let env = try ProjectEnv()
        defer { env.cleanup() }
        let doc = try env.open()
        let sceneID = doc.scenes[0].id
        try doc.apply(.createTake(in: sceneID))
        try doc.apply(.createTake(in: sceneID))
        let middle = location(doc, scene: 0, take: 1)
        try populate(doc, middle, count: 3)
        let frames = try bytes(doc, middle)
        let frameIDs = try doc.takeStore(for: middle).frames.map(\.id)
        doc.current = middle

        let applied = try doc.apply(.deleteTake(middle.takeID, in: sceneID))
        XCTAssertEqual(applied.inverse.actionName, "Move Take to Trash")
        XCTAssertEqual(doc.scenes[0].takes.map(\.folderName), ["take_01", "take_03"])
        XCTAssertEqual(applied.selection, location(doc, scene: 0, take: 1), "the next take")
        XCTAssertEqual(doc.current, applied.selection)
        XCTAssertFalse(FS.exists(env.url("Scenes/Scene 1/takes/take_02")))
        assertProjectConsistent(doc)

        let restored = try doc.apply(applied.inverse)
        XCTAssertEqual(doc.scenes[0].takes.map(\.folderName), ["take_01", "take_02", "take_03"])
        XCTAssertEqual(restored.selection, middle)
        XCTAssertEqual(try bytes(doc, middle), frames)
        XCTAssertEqual(try doc.takeStore(for: middle).frames.map(\.id), frameIDs)
        let redo = try doc.apply(restored.inverse)
        XCTAssertNil(doc.take(at: middle))
        let undoAgain = try doc.apply(redo.inverse)
        XCTAssertEqual(undoAgain.selection, middle)
        XCTAssertEqual(try bytes(doc, middle), frames)
        XCTAssertEqual(try doc.takeStore(for: middle).frames.map(\.id), frameIDs)

        // Restoring into a taken folder number picks a new number, same id.
        let del = try doc.apply(.deleteTake(doc.scenes[0].takes[2].id, in: sceneID))   // take_03
        try doc.apply(.createTake(in: sceneID))                                         // take_03 again
        let back = try doc.apply(del.inverse)
        XCTAssertEqual(doc.scenes[0].takes.map(\.folderName), ["take_01", "take_02", "take_04", "take_03"])
        XCTAssertEqual(back.selection?.takeID, doc.scenes[0].takes[2].id)
        assertProjectConsistent(doc)

        // Trash item gone: clear error. Applying the same restore twice: already in project.
        let delAgain = try doc.apply(.deleteTake(middle.takeID, in: sceneID))
        let undo = try doc.apply(delAgain.inverse)
        XCTAssertThrowsError(try doc.apply(delAgain.inverse)) {
            XCTAssertEqual($0 as? ProjectError, .alreadyInProject("Take 2"))
        }
        try doc.apply(undo.inverse)
        try FileManager.default.removeItem(at: try XCTUnwrap(doc.trashLog.last))
        XCTAssertThrowsError(try doc.apply(delAgain.inverse)) {
            XCTAssertEqual($0 as? ProjectError, .trashItemMissing("Take 2"))
        }
    }

    func testDeletingTheLastTakeThrows() throws {
        let env = try ProjectEnv()
        defer { env.cleanup() }
        let doc = try env.open()
        let loc = location(doc, scene: 0)
        XCTAssertThrowsError(try doc.apply(.deleteTake(loc.takeID, in: loc.sceneID))) {
            XCTAssertEqual($0 as? ProjectError, .lastTake)
        }
        XCTAssertTrue(FS.isDirectory(env.url("Scenes/Scene 1/takes/take_01")))
        XCTAssertFalse(FS.exists(doc.journalURL))
        assertProjectConsistent(doc)
    }

    func testRealFailureResyncs() throws {
        let env = try ProjectEnv()
        defer { env.cleanup() }
        let doc = try env.open()
        let sceneID = doc.scenes[0].id
        // A folder removed behind our back: a clear error, nothing half-done.
        try doc.apply(.createTake(in: sceneID))
        try FileManager.default.removeItem(at: env.url("Scenes/Scene 1/takes/take_02"))
        XCTAssertThrowsError(try doc.apply(.duplicateTake(doc.scenes[0].takes[1].id, in: sceneID))) {
            XCTAssertEqual($0 as? ProjectError, .folderMissing("Scenes/Scene 1/takes/take_02"))
        }
        try doc.reload()
        // The copy fails part-way (takes/ is read-only): rolled back, error thrown, nothing left.
        let takes = env.url("Scenes/Scene 1/takes")
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: takes.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: takes.path) }
        let before = doc.scenes
        XCTAssertThrowsError(try doc.apply(.duplicateTake(doc.scenes[0].takes[0].id, in: sceneID))) {
            guard case .io = $0 as? ProjectError else { return XCTFail("\($0)") }
        }
        XCTAssertFalse(FS.exists(doc.journalURL))
        XCTAssertEqual(doc.scenes, before)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: takes.path)
        assertProjectConsistent(doc)
    }
}
