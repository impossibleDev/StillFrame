import Foundation
import LinkProtocol
import XCTest
@testable import ProjectStore

/// Opening, adoption, reconciliation, unknown keys, `current` and the TakeStore cache.
@MainActor
final class ProjectDocumentTests: XCTestCase {
    func testNewProjectDefaults() throws {
        let env = try ProjectEnv(name: "My Film")
        defer { env.cleanup() }
        let doc = try env.open()

        XCTAssertEqual(doc.name, "My Film")
        XCTAssertEqual(doc.scenes.count, 1)
        XCTAssertEqual(doc.scenes[0].name, "Scene 1")
        XCTAssertEqual(doc.scenes[0].folderName, "Scene 1")
        XCTAssertEqual(doc.scenes[0].takes.map(\.name), ["Take 1"])
        XCTAssertEqual(doc.scenes[0].takes.map(\.folderName), ["take_01"])
        XCTAssertEqual(doc.current, location(doc, scene: 0))
        XCTAssertEqual(doc.backup, BackupSettings())
        XCTAssertEqual(doc.backup.snapshotsToKeep, 20)
        XCTAssertEqual(doc.backup.snapshotInterval, 300)
        XCTAssertNil(doc.backup.mirrorFolder)
        XCTAssertTrue(doc.reconciliation.isClean, "\(doc.reconciliation)")
        XCTAssertTrue(doc.reconciliation.builtNewIndex)

        let fm = FileManager.default
        XCTAssertTrue(fm.fileExists(atPath: env.url("project.json").path))
        XCTAssertTrue(fm.fileExists(atPath: env.url("Scenes/Scene 1/scene.json").path))
        XCTAssertTrue(FS.isDirectory(env.url("Scenes/Scene 1/takes/take_01")))
        XCTAssertTrue(fm.fileExists(atPath: env.url(".stillframe/session.lock").path))
        XCTAssertEqual(doc.listSnapshots().count, 1, "a snapshot is taken on open")
        XCTAssertEqual(doc.directory(of: location(doc, scene: 0))?.standardizedFileURL,
                       env.url("Scenes/Scene 1/takes/take_01").standardizedFileURL)
        assertProjectConsistent(doc)

        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: env.url("project.json"))) as? [String: Any]
        XCTAssertEqual(json?["name"] as? String, "My Film")
        XCTAssertEqual(json?["schemaVersion"] as? Int, 1)
        XCTAssertNotNil(json?["current"] as? [String: Any])
        XCTAssertNotNil(json?["backup"] as? [String: Any])

        // Reopen: same ids, clean, nothing rewritten.
        doc.close()
        let projectBytes = try Data(contentsOf: env.url("project.json"))
        let again = try env.open()
        XCTAssertEqual(again.id, doc.id)
        XCTAssertEqual(again.scenes, doc.scenes)
        XCTAssertEqual(again.current, doc.current)
        XCTAssertTrue(again.reconciliation.isClean, "\(again.reconciliation)")
        XCTAssertFalse(again.reconciliation.builtNewIndex)
        XCTAssertEqual(try Data(contentsOf: env.url("project.json")), projectBytes)
        XCTAssertEqual(again.listSnapshots().count, 1, "no new snapshot when nothing changed")
    }

    func testAdoptsM2ProjectTree() throws {
        let env = try ProjectEnv()
        defer { env.cleanup() }
        // An M2/M3 project: Scenes/Scene 1/takes/take_01 with frames, no project.json or scene.json.
        let takeDir = env.url("Scenes/Scene 1/takes/take_01")
        let store = try TakeStore(directory: takeDir)
        try populate(store, count: 3)
        let frameIDs = store.frames.map(\.id)
        let bytesBefore = frameBytes(store)

        let doc = try env.open()
        XCTAssertEqual(doc.scenes.count, 1)
        XCTAssertEqual(doc.scenes[0].name, "Scene 1")
        XCTAssertEqual(doc.scenes[0].takes.map(\.name), ["Take 1"])
        XCTAssertEqual(doc.reconciliation.adoptedScenes, ["Scenes/Scene 1"])
        XCTAssertEqual(doc.reconciliation.adoptedTakes, ["Scenes/Scene 1/takes/take_01"])
        XCTAssertTrue(doc.reconciliation.builtNewIndex)
        XCTAssertFalse(doc.reconciliation.isClean)
        let opened = try doc.takeStore(for: location(doc, scene: 0))
        XCTAssertEqual(opened.frames.map(\.id), frameIDs, "take.json untouched; frame ids kept")
        XCTAssertEqual(frameBytes(opened), bytesBefore)
        assertProjectConsistent(doc)

        doc.close()
        let again = try env.open()
        XCTAssertTrue(again.reconciliation.isClean, "\(again.reconciliation)")
        XCTAssertEqual(again.scenes, doc.scenes, "adopted ids persisted")
    }

    func testAdoptsStraySceneAndTakeFolders() throws {
        let env = try ProjectEnv()
        defer { env.cleanup() }
        let doc = try env.open()
        let original = doc.scenes[0]
        let fm = FileManager.default
        // Added in Finder: a take folder in Scene 1 and a whole scene without scene.json.
        try fm.createDirectory(at: env.url("Scenes/Scene 1/takes/take_07"), withIntermediateDirectories: true)
        try fm.createDirectory(at: env.url("Scenes/Scene 1/takes/Alt"), withIntermediateDirectories: true)
        try fm.createDirectory(at: env.url("Scenes/Extra/takes/take_01"), withIntermediateDirectories: true)
        try fm.createDirectory(at: env.url("Scenes/Empty"), withIntermediateDirectories: true)
        try "x".write(to: env.url("Scenes/notes.txt"), atomically: true, encoding: .utf8)   // not a folder
        try fm.createDirectory(at: env.url("Scenes/.hidden"), withIntermediateDirectories: true)

        try doc.reload()
        let r = doc.reconciliation
        XCTAssertEqual(Set(r.adoptedScenes), ["Scenes/Extra", "Scenes/Empty"])
        XCTAssertEqual(Set(r.adoptedTakes), ["Scenes/Scene 1/takes/take_07", "Scenes/Scene 1/takes/Alt", "Scenes/Extra/takes/take_01"])
        XCTAssertEqual(doc.scenes.map(\.name), ["Scene 1", "Empty", "Extra"], "listed scenes first, then folders in Finder order")
        XCTAssertEqual(doc.scenes[0].id, original.id)
        XCTAssertEqual(doc.scenes[0].takes.map(\.name), ["Take 1", "Take 7", "Alt"])
        XCTAssertEqual(doc.scenes[0].takes[0].id, original.takes[0].id)
        XCTAssertEqual(doc.scenes[1].takes.map(\.folderName), ["take_01"], "an empty scene folder gets a take")
        XCTAssertEqual(doc.scenes[2].takes.map(\.name), ["Take 1"])
        assertProjectConsistent(doc)

        try doc.reload()
        XCTAssertTrue(isCleanIgnoringSession(doc.reconciliation), "\(doc.reconciliation)")
    }

    func testMissingFoldersAreDroppedAndReported() throws {
        let env = try ProjectEnv()
        defer { env.cleanup() }
        let doc = try env.open()
        try doc.apply(.createScene(name: "Opening"))
        try doc.apply(.createTake(in: doc.scenes[0].id))
        try doc.apply(.createTake(in: doc.scenes[0].id))
        doc.current = location(doc, scene: 0, take: 1)
        let fm = FileManager.default
        try fm.removeItem(at: env.url("Scenes/Opening"))
        try fm.removeItem(at: env.url("Scenes/Scene 1/takes/take_02"))

        try doc.reload()
        let r = doc.reconciliation
        XCTAssertEqual(r.missingScenes, ["Scenes/Opening"])
        XCTAssertEqual(r.missingTakes, ["Scenes/Scene 1/takes/take_02"])
        XCTAssertEqual(doc.scenes.map(\.name), ["Scene 1"])
        XCTAssertEqual(doc.scenes[0].takes.map(\.folderName), ["take_01", "take_03"])
        XCTAssertEqual(doc.current, location(doc, scene: 0), "current fell back to the first take")
        assertProjectConsistent(doc)

        // Every scene gone: a new Scene 1 is created so the project stays usable.
        try fm.removeItem(at: env.url("Scenes/Scene 1"))
        try doc.reload()
        XCTAssertEqual(doc.scenes.map(\.name), ["Scene 1"])
        XCTAssertEqual(doc.reconciliation.missingScenes, ["Scenes/Scene 1"])
        assertProjectConsistent(doc)
    }

    func testCorruptJSONIsMovedAsideAndRebuilt() throws {
        let env = try ProjectEnv()
        defer { env.cleanup() }
        let doc = try env.open()
        try doc.apply(.createTake(in: doc.scenes[0].id))
        doc.close()

        try Data("{ not json".utf8).write(to: env.url("project.json"))
        try Data("[1, 2".utf8).write(to: env.url("Scenes/Scene 1/scene.json"))
        let again = try env.open()
        XCTAssertEqual(Set(again.reconciliation.corruptFilesRebuilt), ["project.json", "Scenes/Scene 1/scene.json"])
        XCTAssertEqual(Set(again.reconciliation.adoptedTakes), ["Scenes/Scene 1/takes/take_01", "Scenes/Scene 1/takes/take_02"])
        XCTAssertEqual(again.scenes.map(\.name), ["Scene 1"])
        XCTAssertEqual(again.scenes[0].takes.map(\.name), ["Take 1", "Take 2"])
        let rootNames = FS.names(in: env.root)
        XCTAssertTrue(rootNames.contains { $0.hasPrefix("project.json.corrupt-") }, "\(rootNames)")
        XCTAssertTrue(FS.names(in: env.url("Scenes/Scene 1")).contains { $0.hasPrefix("scene.json.corrupt-") })
        assertProjectConsistent(again)

        // A scene.json without an id is broken too; one bad take entry is just skipped.
        let sceneID = again.scenes[0].id
        let goodTake = again.scenes[0].takes[0]
        again.close()
        let lenient: [String: Any] = [
            "id": sceneID.uuidString, "name": "Scene 1", "schemaVersion": 1,
            "takes": [["id": goodTake.id.uuidString, "folder": "take_01", "name": "Hero"], ["folder": 7]],
        ]
        try JSONSerialization.data(withJSONObject: lenient).write(to: env.url("Scenes/Scene 1/scene.json"))
        let third = try env.open()
        XCTAssertTrue(third.reconciliation.corruptFilesRebuilt.isEmpty)
        XCTAssertEqual(third.scenes[0].id, sceneID)
        XCTAssertEqual(third.scenes[0].takes.map(\.name), ["Hero", "Take 2"])
        XCTAssertEqual(third.scenes[0].takes[0].id, goodTake.id)
        XCTAssertEqual(third.reconciliation.adoptedTakes, ["Scenes/Scene 1/takes/take_02"])
    }

    func testFinderRenamesAndCopies() throws {
        let env = try ProjectEnv()
        defer { env.cleanup() }
        let doc = try env.open()
        try doc.apply(.renameScene(doc.scenes[0].id, to: "Intro"))
        let id = doc.scenes[0].id
        doc.close()
        let fm = FileManager.default
        // Renamed in Finder: id kept, name follows the folder.
        try fm.moveItem(at: env.url("Scenes/Intro"), to: env.url("Scenes/Opening"))
        // Copied in Finder: same scene.json id twice -> the copy gets a new id (and new take ids).
        try fm.copyItem(at: env.url("Scenes/Opening"), to: env.url("Scenes/Opening copy"))
        let again = try env.open()
        XCTAssertEqual(again.scenes.count, 2)
        XCTAssertEqual(again.scenes[0].id, id)
        XCTAssertEqual(again.scenes[0].name, "Opening")
        XCTAssertNotEqual(again.scenes[1].id, id)
        XCTAssertEqual(again.scenes[1].name, "Opening copy")
        XCTAssertNotEqual(again.scenes[1].takes[0].id, again.scenes[0].takes[0].id)
        assertProjectConsistent(again)
    }

    func testUnknownKeysSurviveRewrites() throws {
        let env = try ProjectEnv()
        defer { env.cleanup() }
        let doc = try env.open()
        let sceneID = doc.scenes[0].id
        let takeID = doc.scenes[0].takes[0].id
        doc.close()

        // A future version adds keys (e.g. `sequences`) at every level.
        var project = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: env.url("project.json"))) as? [String: Any])
        project["sequences"] = [["id": UUID().uuidString, "name": "Cut 1", "items": [["sceneID": sceneID.uuidString, "takeID": takeID.uuidString]]]]
        var backup = try XCTUnwrap(project["backup"] as? [String: Any])
        backup["cloud"] = ["enabled": true]
        project["backup"] = backup
        try JSONSerialization.data(withJSONObject: project).write(to: env.url("project.json"))
        var scene = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: env.url("Scenes/Scene 1/scene.json"))) as? [String: Any])
        scene["color"] = "red"
        var takes = try XCTUnwrap(scene["takes"] as? [[String: Any]])
        takes[0]["rating"] = 5
        scene["takes"] = takes
        try JSONSerialization.data(withJSONObject: scene).write(to: env.url("Scenes/Scene 1/scene.json"))

        let again = try env.open()
        XCTAssertTrue(again.reconciliation.isClean, "\(again.reconciliation)")
        // Rewrites: rename + new take (scene.json), new scene + move (project.json), backup, current.
        try again.apply(.renameScene(sceneID, to: "Opening"))
        try again.apply(.createTake(in: sceneID))
        try again.apply(.renameTake(takeID, in: sceneID, to: "Hero"))
        try again.apply(.createScene(name: "Ending"))
        try again.apply(.moveScene(sceneID, to: 1))
        try again.updateBackup(BackupSettings(snapshotsToKeep: 5))
        again.current = location(again, scene: 0)
        again.close()

        let projectAfter = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: env.url("project.json"))) as? [String: Any])
        let sequences = try XCTUnwrap(projectAfter["sequences"] as? [[String: Any]])
        XCTAssertEqual(sequences.first?["name"] as? String, "Cut 1")
        let backupAfter = try XCTUnwrap(projectAfter["backup"] as? [String: Any])
        XCTAssertEqual((backupAfter["cloud"] as? [String: Any])?["enabled"] as? Bool, true)
        XCTAssertEqual(backupAfter["snapshotsToKeep"] as? Int, 5)
        let sceneAfter = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: env.url("Scenes/Opening/scene.json"))) as? [String: Any])
        XCTAssertEqual(sceneAfter["color"] as? String, "red")
        XCTAssertEqual(sceneAfter["name"] as? String, "Opening")
        let takesAfter = try XCTUnwrap(sceneAfter["takes"] as? [[String: Any]])
        XCTAssertEqual(takesAfter.count, 2)
        XCTAssertEqual(takesAfter[0]["rating"] as? Int, 5)
        XCTAssertEqual(takesAfter[0]["name"] as? String, "Hero")
        XCTAssertNil(takesAfter[1]["rating"])

        let third = try env.open()
        XCTAssertTrue(third.reconciliation.isClean, "\(third.reconciliation)")
        XCTAssertEqual(third.scenes.map(\.name), ["Ending", "Opening"])
    }

    func testCurrentIsPersistedDebouncedAndOnClose() async throws {
        let env = try ProjectEnv()
        defer { env.cleanup() }
        let doc = try env.open()
        try doc.apply(.createTake(in: doc.scenes[0].id))
        let second = location(doc, scene: 0, take: 1)
        func storedCurrent() throws -> TakeLocation? {
            try ProjectCoding.decoder().decode(ProjectFile.self, from: Data(contentsOf: env.url("project.json"))).current
        }
        XCTAssertEqual(try storedCurrent(), location(doc, scene: 0))

        doc.current = second
        XCTAssertNotEqual(try storedCurrent(), second, "not written synchronously")
        try await Task.sleep(for: .milliseconds(900))
        XCTAssertEqual(try storedCurrent(), second, "written after the debounce")

        doc.current = location(doc, scene: 0)
        doc.close()
        XCTAssertEqual(try storedCurrent(), location(doc, scene: 0), "flushed on close")
        XCTAssertFalse(FileManager.default.fileExists(atPath: env.url(".stillframe/session.lock").path))

        // An invalid stored current falls back to the first take.
        var file = try ProjectCoding.decoder().decode(ProjectFile.self, from: Data(contentsOf: env.url("project.json")))
        file.current = TakeLocation(sceneID: UUID(), takeID: UUID())
        try ProjectCoding.encoder().encode(file).write(to: env.url("project.json"))
        let again = try env.open()
        XCTAssertEqual(again.current, location(again, scene: 0))
    }

    func testTakeStoreCacheFollowsFolderMoves() throws {
        let env = try ProjectEnv()
        defer { env.cleanup() }
        let doc = try env.open()
        let loc = location(doc, scene: 0)
        let store = try doc.takeStore(for: loc)
        try populate(store, count: 2)
        XCTAssertTrue(try doc.takeStore(for: loc) === store, "cached per take id")

        let inverse = try doc.apply(.renameScene(loc.sceneID, to: "Opening")).inverse
        let moved = try doc.takeStore(for: loc)
        XCTAssertFalse(moved === store, "a fresh store after the folder moved")
        XCTAssertEqual(moved.directory, env.url("Scenes/Opening/takes/take_01").standardizedFileURL)
        XCTAssertEqual(moved.frames.map(\.id), store.frames.map(\.id))

        // Metadata-only rename keeps the store.
        try doc.apply(.renameScene(loc.sceneID, to: "opening"))
        XCTAssertTrue(try doc.takeStore(for: loc) === moved)
        XCTAssertEqual(doc.scenes[0].folderName, "Opening")

        try doc.apply(inverse)   // back to "Scene 1"
        XCTAssertEqual(try doc.takeStore(for: loc).directory, env.url("Scenes/Scene 1/takes/take_01").standardizedFileURL)

        let bogus = UUID()
        XCTAssertThrowsError(try doc.takeStore(for: TakeLocation(sceneID: loc.sceneID, takeID: bogus))) {
            XCTAssertEqual($0 as? ProjectError, .takeNotFound(bogus))
        }
        try FileManager.default.removeItem(at: env.url("Scenes/Scene 1/takes/take_01"))
        doc.retireStore(loc.takeID)
        XCTAssertThrowsError(try doc.takeStore(for: loc)) {
            XCTAssertEqual($0 as? ProjectError, .folderMissing("Scenes/Scene 1/takes/take_01"))
        }
    }

    func testFolderNaming() {
        XCTAssertEqual(ProjectNaming.sanitize("A/B:C"), "A-B-C")
        XCTAssertEqual(ProjectNaming.sanitize("..hidden"), "hidden")
        XCTAssertEqual(ProjectNaming.sanitize(" . "), "Scene")
        XCTAssertEqual(ProjectNaming.sanitize("Line\nBreak\tTab"), "Line Break Tab")
        XCTAssertEqual(ProjectNaming.sanitize(String(repeating: "é", count: 300)).utf8.count, 200)
        XCTAssertEqual(ProjectNaming.unique("Intro", taken: ["intro", "intro 2"]), "Intro 3")
        XCTAssertEqual(ProjectNaming.unique("Intro", taken: ["outro"]), "Intro")
        XCTAssertTrue(ProjectNaming.folder("Intro 2", fits: "intro"))
        XCTAssertTrue(ProjectNaming.folder("A-B", fits: "A/B"))
        XCTAssertFalse(ProjectNaming.folder("Outro", fits: "Intro"))
        XCTAssertFalse(ProjectNaming.folder("Intro 1", fits: "Intro"))
        XCTAssertEqual(ProjectNaming.takeFolder(3), "take_03")
        XCTAssertEqual(ProjectNaming.takeFolder(123), "take_123")
        XCTAssertEqual(ProjectNaming.takeNumber("take_007"), 7)
        XCTAssertNil(ProjectNaming.takeNumber("take_"))
        XCTAssertNil(ProjectNaming.takeNumber("Alt"))
    }
}
