import Foundation
import LinkProtocol
import XCTest
@testable import ProjectStore

@MainActor
final class TakeSettingsTests: XCTestCase {
    private var custom: TakeSettings {
        TakeSettings(
            playback: PlaybackSettings(fps: 24, loop: true, stopBehavior: .stayOnCurrent,
                                       liveStart: .fromFirstFrame, liveStartFrameCount: 48),
            onionSkin: OnionSkinSettings(enabled: false, framesBefore: 4, framesAfter: 3, opacity: 0.6, falloff: 0.25)
        )
    }

    private func rawIndex(_ store: TakeStore) throws -> [String: Any] {
        let data = try Data(contentsOf: store.indexURL)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func writeRawIndex(_ object: [String: Any], to store: TakeStore) throws {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: store.indexURL)
    }

    // MARK: Defaults

    func testDefaults() {
        let settings = TakeSettings()
        XCTAssertEqual(settings.playback.fps, 12)
        XCTAssertFalse(settings.playback.loop)
        XCTAssertEqual(settings.playback.stopBehavior, .returnToStart)
        XCTAssertEqual(settings.playback.liveStart, .lastFrames)
        XCTAssertEqual(settings.playback.liveStartFrameCount, 24)
        XCTAssertTrue(settings.onionSkin.enabled)
        XCTAssertEqual(settings.onionSkin.framesBefore, 2)
        XCTAssertEqual(settings.onionSkin.framesAfter, 0)
        XCTAssertEqual(settings.onionSkin.opacity, 0.35)
        XCTAssertEqual(settings.onionSkin.falloff, 0.5)
    }

    func testDefaultsWhenAbsent() throws {
        let env = TestEnv()
        defer { env.cleanup() }
        let dir = try env.makeTakeDirectory()
        let store = try env.open(dir)
        try populate(store, count: 3)
        XCTAssertEqual(store.settings, TakeSettings())

        // An M2 take.json: no "settings" key at all.
        var raw = try rawIndex(store)
        raw["settings"] = nil
        try writeRawIndex(raw, to: store)
        let reopened = try env.open(dir)
        XCTAssertEqual(reopened.settings, TakeSettings())
        XCTAssertTrue(reopened.reconciliation.isClean, "\(reopened.reconciliation)")
        XCTAssertEqual(reopened.frames, store.frames)
        assertConsistent(reopened)
    }

    func testPartialAndMalformedSettingsFallBackPerField() throws {
        let env = TestEnv()
        defer { env.cleanup() }
        let dir = try env.makeTakeDirectory()
        let store = try env.open(dir)
        try populate(store, count: 2)

        var raw = try rawIndex(store)
        raw["settings"] = [
            "playback": ["fps": 500, "loop": "yes", "stopBehavior": "somethingNew", "liveStartFrameCount": 6],
            "onionSkin": ["framesBefore": -3, "opacity": 0.8],
        ] as [String: Any]
        try writeRawIndex(raw, to: store)
        let reopened = try env.open(dir)
        XCTAssertTrue(reopened.reconciliation.isClean, "a bad setting must not make the index unreadable")
        let settings = reopened.settings
        XCTAssertEqual(settings.playback.fps, 60, "clamped")
        XCTAssertFalse(settings.playback.loop, "wrong type -> default")
        XCTAssertEqual(settings.playback.stopBehavior, .returnToStart, "unknown case -> default")
        XCTAssertEqual(settings.playback.liveStart, .lastFrames, "absent -> default")
        XCTAssertEqual(settings.playback.liveStartFrameCount, 6)
        XCTAssertEqual(settings.onionSkin.framesBefore, 0, "clamped")
        XCTAssertEqual(settings.onionSkin.opacity, 0.8)
        XCTAssertEqual(settings.onionSkin.falloff, 0.5)

        // "settings" of the wrong type entirely: defaults, frames still read.
        raw["settings"] = 7
        try writeRawIndex(raw, to: store)
        let again = try env.open(dir)
        XCTAssertTrue(again.reconciliation.isClean)
        XCTAssertEqual(again.settings, TakeSettings())
        XCTAssertEqual(again.frames.map(\.id), store.frames.map(\.id))
    }

    // MARK: Round trip

    func testRoundTripAndClamping() throws {
        let env = TestEnv()
        defer { env.cleanup() }
        let dir = try env.makeTakeDirectory()
        let store = try env.open(dir)
        try populate(store, count: 2)
        try store.updateSettings(custom)
        XCTAssertEqual(store.settings, custom)
        let reopened = try env.open(dir)
        XCTAssertEqual(reopened.settings, custom)
        XCTAssertEqual(reopened.frames, store.frames, "frames untouched")
        XCTAssertTrue(reopened.reconciliation.isClean)
        assertConsistent(reopened)

        var wild = custom
        wild.playback.fps = 0
        wild.onionSkin.framesAfter = 99
        wild.onionSkin.opacity = 2
        wild.onionSkin.falloff = -1
        try store.updateSettings(wild)
        XCTAssertEqual(store.settings.playback.fps, 1)
        XCTAssertEqual(store.settings.onionSkin.framesAfter, 10)
        XCTAssertEqual(store.settings.onionSkin.opacity, 1)
        XCTAssertEqual(store.settings.onionSkin.falloff, 0)
        XCTAssertEqual(try env.open(dir).settings, store.settings)
    }

    func testEmptyTakeRoundTrip() throws {
        let env = TestEnv()
        defer { env.cleanup() }
        let dir = try env.makeTakeDirectory()
        let store = try env.open(dir)
        try store.updateSettings(custom)
        XCTAssertEqual(try env.open(dir).settings, custom)
    }

    func testSchemaVersionUnchanged() throws {
        let env = TestEnv()
        defer { env.cleanup() }
        let store = try env.open(try env.makeTakeDirectory())
        try populate(store, count: 1)
        try store.updateSettings(custom)
        XCTAssertEqual(try rawIndex(store)["schemaVersion"] as? Int, 1)
        XCTAssertEqual(TakeIndex.currentSchemaVersion, 1)
    }

    func testOnionOpacityFalloff() {
        let onion = OnionSkinSettings(opacity: 0.4, falloff: 0.5)
        XCTAssertEqual(onion.opacity(atDistance: 1), 0.4, accuracy: 1e-12)
        XCTAssertEqual(onion.opacity(atDistance: 2), 0.2, accuracy: 1e-12)
        XCTAssertEqual(onion.opacity(atDistance: 3), 0.1, accuracy: 1e-12)
        XCTAssertEqual(onion.opacity(atDistance: 0), 0)
    }

    // MARK: Unknown keys

    func testUnknownKeysSurviveRewrites() throws {
        let env = TestEnv()
        defer { env.cleanup() }
        let dir = try env.makeTakeDirectory()
        let store = try env.open(dir)
        try populate(store, count: 3)
        let secondID = store.frames[1].id

        var raw = try rawIndex(store)
        raw["futureTopLevel"] = ["a": 1, "b": ["c", "d"]] as [String: Any]
        var settings = try XCTUnwrap(raw["settings"] as? [String: Any])
        var playback = try XCTUnwrap(settings["playback"] as? [String: Any])
        playback["futurePlaybackField"] = "keep me"
        playback["fps"] = 18
        settings["playback"] = playback
        settings["futureSection"] = ["x": true]
        raw["settings"] = settings
        var frames = try XCTUnwrap(raw["frames"] as? [String: Any])
        var entry = try XCTUnwrap(frames["frame_0002.jpg"] as? [String: Any])
        entry["futureNote"] = "hello"
        frames["frame_0002.jpg"] = entry
        raw["frames"] = frames
        try writeRawIndex(raw, to: store)

        let reopened = try env.open(dir)
        XCTAssertTrue(reopened.reconciliation.isClean, "\(reopened.reconciliation)")
        XCTAssertEqual(reopened.settings.playback.fps, 18)

        func check(_ label: String, noteFile: String) throws {
            let raw = try rawIndex(reopened)
            let top = try XCTUnwrap(raw["futureTopLevel"] as? [String: Any], label)
            XCTAssertEqual(top["a"] as? Int, 1, label)
            XCTAssertEqual(top["b"] as? [String], ["c", "d"], label)
            let settings = try XCTUnwrap(raw["settings"] as? [String: Any], label)
            XCTAssertEqual((settings["futureSection"] as? [String: Any])?["x"] as? Bool, true, label)
            let playback = try XCTUnwrap(settings["playback"] as? [String: Any], label)
            XCTAssertEqual(playback["futurePlaybackField"] as? String, "keep me", label)
            XCTAssertEqual(playback["fps"] as? Double, reopened.settings.playback.fps, "known keys win: \(label)")
            let frames = try XCTUnwrap(raw["frames"] as? [String: Any], label)
            let entry = try XCTUnwrap(frames[noteFile] as? [String: Any], label)
            XCTAssertEqual(entry["id"] as? String, secondID.uuidString, label)
            XCTAssertEqual(entry["futureNote"] as? String, "hello", label)
            let others = frames.filter { $0.key != noteFile }.values.compactMap { $0 as? [String: Any] }
            XCTAssertTrue(others.allSatisfy { $0["futureNote"] == nil }, "extras stay with their frame: \(label)")
        }

        var changed = reopened.settings
        changed.onionSkin.framesBefore = 5
        try reopened.updateSettings(changed)
        try check("after updateSettings", noteFile: "frame_0002.jpg")

        try reopened.apply(.capture(TestImages.incoming(seed: 50)))
        try check("after capture", noteFile: "frame_0002.jpg")

        // Deleting frame 1 renumbers: the note follows its frame to frame_0001.
        let delete = try reopened.apply(.delete(at: [0]))
        try check("after delete (renumbered)", noteFile: "frame_0001.jpg")
        try reopened.apply(delete.inverse)
        try check("after undo", noteFile: "frame_0002.jpg")

        try reopened.reload()
        try check("after reload", noteFile: "frame_0002.jpg")
        XCTAssertEqual(try env.open(dir).settings, changed)
        assertConsistent(reopened)
    }

    // MARK: Survival

    func testSettingsSurviveFrameOperations() throws {
        let env = TestEnv()
        defer { env.cleanup() }
        let dir = try env.makeTakeDirectory()
        let store = try env.open(dir)
        try populate(store, count: 4)
        try store.updateSettings(custom)

        var inverses: [FrameOperation] = []
        inverses.append(try store.apply(.capture(TestImages.incoming(seed: 20), at: 1)).inverse)
        inverses.append(try store.apply(.duplicate(at: 2)).inverse)
        inverses.append(try store.apply(.retake(at: 0, with: TestImages.incoming(seed: 21))).inverse)
        inverses.append(try store.apply(.delete(at: [1, 3])).inverse)
        XCTAssertEqual(store.settings, custom)
        XCTAssertEqual(try env.open(dir).settings, custom)
        for inverse in inverses.reversed() { try store.apply(inverse) }
        XCTAssertEqual(store.settings, custom)
        XCTAssertEqual(try env.open(dir).settings, custom)
        assertConsistent(store)
    }

    func testSettingsSurviveReconciliation() throws {
        let env = TestEnv()
        defer { env.cleanup() }
        let dir = try env.makeTakeDirectory()
        let store = try env.open(dir)
        try populate(store, count: 4)
        try store.updateSettings(custom)

        // Outside the app: a gap, a new file, a modified file.
        let fm = FileManager.default
        try fm.removeItem(at: dir.appendingPathComponent("frame_0002.jpg"))
        try TestImages.data(seed: 60).write(to: dir.appendingPathComponent("IMG_9.png"))
        try TestImages.data(seed: 61).write(to: dir.appendingPathComponent("frame_0004.jpg"))
        try store.reload()
        XCTAssertFalse(store.reconciliation.isClean)
        XCTAssertEqual(store.settings, custom)
        let reopened = try env.open(dir)
        XCTAssertEqual(reopened.settings, custom)
        assertConsistent(reopened)
    }

    func testUnreadableIndexResetsSettings() throws {
        let env = TestEnv()
        defer { env.cleanup() }
        let dir = try env.makeTakeDirectory()
        let store = try env.open(dir)
        try populate(store, count: 2)
        try store.updateSettings(custom)
        try Data("{ not json".utf8).write(to: store.indexURL)
        let reopened = try env.open(dir)
        XCTAssertTrue(reopened.reconciliation.indexWasUnreadable)
        XCTAssertEqual(reopened.settings, TakeSettings())
        XCTAssertEqual(reopened.frames.count, 2)
    }

    /// A crash part-way through a renumbering delete, recovered from the journal on reopen.
    func testSettingsSurviveJournalRecovery() throws {
        for stripJournalSettings in [false, true] {
            var step = 0
            while true {
                let env = TestEnv()
                defer { env.cleanup() }
                let dir = try env.makeTakeDirectory()
                let store = try env.open(dir)
                try populate(store, count: 5)
                try store.updateSettings(custom)
                store.crashAfterStep = step
                var completed = false
                do {
                    try store.apply(.delete(at: [1]))
                    completed = true
                } catch is InjectedCrash {}

                if stripJournalSettings, FileManager.default.fileExists(atPath: store.journalURL.path) {
                    // A journal written by a version without settings: recovery keeps take.json's.
                    let data = try Data(contentsOf: store.journalURL)
                    var journal = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
                    var target = try XCTUnwrap(journal["target"] as? [String: Any])
                    target["settings"] = nil
                    journal["target"] = target
                    try JSONSerialization.data(withJSONObject: journal).write(to: store.journalURL)
                }

                let reopened = try env.open(dir)
                assertConsistent(reopened)
                XCTAssertEqual(reopened.settings, custom, "step \(step), stripped \(stripJournalSettings)")
                if completed { break }
                step += 1
            }
        }
    }
}
