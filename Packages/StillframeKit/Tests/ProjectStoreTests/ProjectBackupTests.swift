import Foundation
import LinkProtocol
import XCTest
@testable import ProjectStore

/// Session lock, metadata snapshots and restore, the capture mirror, and open performance.
@MainActor
final class ProjectBackupTests: XCTestCase {
    func readLock(_ env: ProjectEnv) throws -> SessionLock {
        try ProjectCoding.decoder().decode(SessionLock.self, from: Data(contentsOf: env.url(".stillframe/session.lock")))
    }

    func writeLock(_ env: ProjectEnv, pid: Int32) throws {
        let lock = SessionLock(pid: pid, openedAt: Date(), sessionID: UUID())
        try ProjectCoding.encoder().encode(lock).write(to: env.url(".stillframe/session.lock"))
    }

    // MARK: Session lock

    func testSessionLockDetectsCrashedSession() throws {
        let env = try ProjectEnv()
        defer { env.cleanup() }
        do {
            let doc = try env.openUnretained()
            XCTAssertFalse(doc.reconciliation.previousSessionCrashed)
            XCTAssertEqual(try readLock(env).pid, getpid())
            env.absorb(doc)
            // Dropped without close(): our own pid, no live document -> stale.
        }
        let reopened = try env.open()
        XCTAssertTrue(reopened.reconciliation.previousSessionCrashed)
        XCTAssertFalse(reopened.reconciliation.openElsewhere)
        XCTAssertFalse(reopened.reconciliation.isClean)
        try reopened.reload()
        XCTAssertTrue(reopened.reconciliation.previousSessionCrashed, "kept by reloads")
        reopened.close()
        XCTAssertFalse(FS.exists(env.url(".stillframe/session.lock")), "close() removes the lock")

        let clean = try env.open()
        XCTAssertFalse(clean.reconciliation.previousSessionCrashed)
        XCTAssertTrue(clean.reconciliation.isClean, "\(clean.reconciliation)")
    }

    func testSessionLockOfDeadProcess() throws {
        let env = try ProjectEnv()
        defer { env.cleanup() }
        try env.open().close()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try process.run()
        process.waitUntilExit()
        let pid = process.processIdentifier
        guard kill(pid, 0) != 0, errno == ESRCH else { throw XCTSkip("pid \(pid) was reused") }
        try writeLock(env, pid: pid)
        let doc = try env.open()
        XCTAssertTrue(doc.reconciliation.previousSessionCrashed)
        XCTAssertFalse(doc.reconciliation.openElsewhere)
        XCTAssertEqual(try readLock(env).pid, getpid(), "our lock replaces the stale one")

        // An unreadable lock counts as stale too.
        doc.close()
        try Data("garbage".utf8).write(to: env.url(".stillframe/session.lock"))
        XCTAssertTrue(try env.open().reconciliation.previousSessionCrashed)
    }

    func testSessionLockOfLiveProcessIsReported() throws {
        let env = try ProjectEnv()
        defer { env.cleanup() }
        try env.open().close()
        try writeLock(env, pid: 1)   // launchd: alive, owned by root (EPERM)
        let doc = try env.open()
        XCTAssertTrue(doc.reconciliation.openElsewhere)
        XCTAssertFalse(doc.reconciliation.previousSessionCrashed)
        XCTAssertFalse(doc.reconciliation.isClean)
        XCTAssertEqual(doc.scenes.count, 1, "opened anyway")
        doc.close()

        // Two documents of this process on the same project.
        let first = try env.open()
        let second = try env.open()
        XCTAssertFalse(first.reconciliation.openElsewhere)
        XCTAssertTrue(second.reconciliation.openElsewhere)
        XCTAssertFalse(second.reconciliation.previousSessionCrashed)
        first.close()
        XCTAssertTrue(FS.exists(env.url(".stillframe/session.lock")), "the lock now belongs to the second document")
        second.close()
        XCTAssertFalse(FS.exists(env.url(".stillframe/session.lock")))
    }

    // MARK: Snapshots

    func testSnapshotsRotateAndSkipUnchangedMetadata() throws {
        let env = try ProjectEnv()
        defer { env.cleanup() }
        let doc = try env.open()
        try populate(doc, location(doc, scene: 0), count: 2)
        XCTAssertEqual(doc.listSnapshots().count, 1, "taken on open")

        // The interval gates snapshots even when metadata changed.
        doc.snapshotIfNeeded()
        XCTAssertEqual(doc.listSnapshots().count, 1)

        try doc.updateBackup(BackupSettings(snapshotsToKeep: 3, snapshotInterval: 0))
        doc.snapshotIfNeeded()
        XCTAssertEqual(doc.listSnapshots().count, 2)
        doc.snapshotIfNeeded()
        XCTAssertEqual(doc.listSnapshots().count, 2, "nothing changed: no snapshot")

        for i in 0..<5 {
            try doc.apply(.renameScene(doc.scenes[0].id, to: "Name \(i)"))
            doc.snapshotIfNeeded()
        }
        let snapshots = doc.listSnapshots()
        XCTAssertEqual(snapshots.count, 3, "only the newest snapshotsToKeep are kept")
        let newest = try XCTUnwrap(snapshots.first)
        let scene = try ProjectCoding.decoder().decode(SceneFile.self, from: Data(contentsOf: newest.appendingPathComponent("Scenes/Name 4/scene.json")))
        XCTAssertEqual(scene.name, "Name 4", "newest first")

        // Metadata only: project.json, scene.json, take.json.
        let files = ProjectDocument.readSnapshot(newest).map(\.path)
        XCTAssertEqual(files, ["Scenes/Name 4/scene.json", "Scenes/Name 4/takes/take_01/take.json", "project.json"])
        let all = FileManager.default.enumerator(atPath: newest.path)?.allObjects as? [String] ?? []
        XCTAssertFalse(all.contains { FrameNaming.isRecognizedImage($0) }, "no image files: \(all)")

        // Reopening with unchanged metadata does not add a snapshot.
        doc.close()
        let count = doc.listSnapshots().count
        let again = try env.open()
        XCTAssertEqual(again.listSnapshots().count, count)
    }

    func testRestoreMetadataFromSnapshot() throws {
        let env = try ProjectEnv()
        defer { env.cleanup() }
        let doc = try env.open()
        try doc.updateBackup(BackupSettings(snapshotInterval: 0))
        let sceneID = doc.scenes[0].id
        let loc = location(doc, scene: 0)
        let store = try doc.takeStore(for: loc)
        try populate(store, count: 2)
        try doc.apply(.renameTake(loc.takeID, in: sceneID, to: "Hero"))
        try store.updateSettings(TakeSettings(playback: PlaybackSettings(fps: 8)))
        doc.snapshotIfNeeded()
        let snapshot = try XCTUnwrap(doc.listSnapshots().first)

        // Later changes: names, settings, a new take, a renamed scene folder, one more frame.
        try doc.apply(.renameTake(loc.takeID, in: sceneID, to: "Villain"))
        try store.updateSettings(TakeSettings(playback: PlaybackSettings(fps: 20)))
        try doc.apply(.createTake(in: sceneID))
        try doc.apply(.renameScene(sceneID, to: "Opening"))
        let liveStore = try doc.takeStore(for: loc)
        try liveStore.apply(.capture(TestImages.incoming(seed: 9)))
        let frames = frameBytes(liveStore)
        let countBefore = doc.listSnapshots().count

        try doc.restoreMetadata(from: snapshot)
        XCTAssertEqual(doc.listSnapshots().count, countBefore + 1, "the state before the restore was snapshotted")
        XCTAssertEqual(doc.scenes[0].id, sceneID)
        XCTAssertEqual(doc.scenes[0].takes[0].name, "Hero", "scene.json restored (matched by id)")
        XCTAssertEqual(doc.scenes[0].name, "Opening", "the folder wins over the restored name")
        XCTAssertEqual(doc.scenes[0].takes.map(\.folderName), ["take_01", "take_02"], "the newer take folder is adopted")
        XCTAssertEqual(doc.reconciliation.adoptedTakes, ["Scenes/Opening/takes/take_02"])
        let reloaded = try doc.takeStore(for: loc)
        XCTAssertTrue(reloaded === liveStore, "cached store kept and reloaded")
        XCTAssertEqual(reloaded.settings.playback.fps, 8, "take.json restored")
        XCTAssertEqual(frameBytes(reloaded), frames, "frames on disk win")
        assertProjectConsistent(doc)

        XCTAssertThrowsError(try doc.restoreMetadata(from: env.container)) {
            guard case .invalidSnapshot = $0 as? ProjectError else { return XCTFail("\($0)") }
        }
    }

    // MARK: Mirror

    func testMirrorCopiesFrames() throws {
        let env = try ProjectEnv()
        defer { env.cleanup() }
        let doc = try env.open()
        let store = try doc.takeStore(for: location(doc, scene: 0))
        try populate(store, count: 2)
        XCTAssertNil(doc.mirror(frameURL: store.url(of: store.frames[0])), "no mirror set: nothing to do")

        let mirror = try env.makeFolder("Backup Drive")
        XCTAssertThrowsError(try doc.updateBackup(BackupSettings(mirrorFolder: "relative/path")))
        XCTAssertThrowsError(try doc.updateBackup(BackupSettings(mirrorFolder: env.url("Scenes").path)), "inside the project")
        XCTAssertThrowsError(try doc.updateBackup(BackupSettings(mirrorFolder: env.container.path)), "contains the project")
        try doc.updateBackup(BackupSettings(mirrorFolder: mirror.path))
        XCTAssertEqual(doc.backup.mirrorFolder, mirror.path)

        for frame in store.frames {
            XCTAssertNil(doc.mirror(frameURL: store.url(of: frame)))
        }
        let copy = mirror.appendingPathComponent("Scenes/Scene 1/takes/take_01/frame_0002.jpg")
        XCTAssertEqual(try Data(contentsOf: copy), try Data(contentsOf: store.url(of: store.frames[1])))

        // A retake replaces the mirrored copy.
        try store.apply(.retake(at: 1, with: TestImages.incoming(seed: 42)))
        XCTAssertNil(doc.mirror(frameURL: store.url(of: store.frames[1])))
        XCTAssertEqual(try Data(contentsOf: copy), TestImages.incoming(seed: 42).data)
        XCTAssertTrue(FS.names(in: copy.deletingLastPathComponent()).allSatisfy { !$0.hasPrefix(".") }, "no temp files")

        // Persisted.
        doc.close()
        XCTAssertEqual(try env.open().backup.mirrorFolder, mirror.path)

        // Failures are returned, not thrown.
        let other = try env.makeFolder("Elsewhere").appendingPathComponent("x.jpg")
        try Data([1]).write(to: other)
        guard case .notInProject = doc.mirror(frameURL: other) as? ProjectError else { return XCTFail("outside the project") }
        try FileManager.default.removeItem(at: mirror)
        guard case .mirrorUnavailable = doc.mirror(frameURL: store.url(of: store.frames[0])) as? ProjectError else {
            return XCTFail("missing mirror folder")
        }
        XCTAssertFalse(FS.exists(mirror), "the mirror folder itself is never created")
    }

    // MARK: Performance

    func testOpening50ScenesWith5TakesIsFast() throws {
        let env = try ProjectEnv()
        defer { env.cleanup() }
        // A realistic take.json in every take (frames themselves are irrelevant: no take is opened).
        let sample = try env.makeFolder("sample")
        let sampleStore = try TakeStore(directory: sample)
        try populate(sampleStore, count: 20)
        let takeJSON = try Data(contentsOf: sample.appendingPathComponent("take.json"))
        let fm = FileManager.default
        for s in 1...50 {
            for t in 1...5 {
                let dir = env.url("Scenes/Scene \(s)/takes/\(ProjectNaming.takeFolder(t))")
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                try takeJSON.write(to: dir.appendingPathComponent("take.json"))
            }
        }

        var start = Date()
        let first = try env.open()
        let adoptTime = Date().timeIntervalSince(start)
        XCTAssertEqual(first.scenes.count, 50)
        XCTAssertEqual(first.scenes.map(\.takes.count), Array(repeating: 5, count: 50))
        XCTAssertEqual(first.reconciliation.adoptedScenes.count, 50)
        first.close()

        start = Date()
        let second = try env.open()
        let openTime = Date().timeIntervalSince(start)
        XCTAssertTrue(second.reconciliation.isClean, "\(second.reconciliation)")
        XCTAssertTrue(second.takeStores.isEmpty, "no TakeStore is opened on init")

        start = Date()
        try second.apply(.renameScene(second.scenes[25].id, to: "Middle"))
        try second.apply(.createScene(name: "New", at: 10))
        try second.apply(.moveScene(second.scenes[0].id, to: 40))
        let opsTime = Date().timeIntervalSince(start)

        print(String(format: "[ProjectStore perf] 50x5 first open (adopt) %.1f ms, open %.1f ms, 3 ops %.1f ms",
                     adoptTime * 1000, openTime * 1000, opsTime * 1000))
        XCTAssertLessThan(adoptTime, 2.0)
        XCTAssertLessThan(openTime, 0.5)
        XCTAssertLessThan(opsTime, 0.5)
        assertProjectConsistent(second)
    }
}
