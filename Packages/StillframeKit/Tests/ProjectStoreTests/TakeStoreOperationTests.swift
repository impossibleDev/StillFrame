import Foundation
import LinkProtocol
import UniformTypeIdentifiers
import XCTest
@testable import ProjectStore

@MainActor
final class TakeStoreOperationTests: XCTestCase {
    func testNewTakeCreatesFolderAndIndex() throws {
        let env = TestEnv()
        defer { env.cleanup() }
        let dir = try env.makeTakeDirectory()
        let store = try env.open(dir)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.path))
        XCTAssertTrue(store.frames.isEmpty)
        XCTAssertTrue(store.reconciliation.isClean)
        assertConsistent(store)
    }

    func testCaptureAppendAndInsert() throws {
        let env = TestEnv()
        defer { env.cleanup() }
        let dir = try env.makeTakeDirectory()
        let store = try env.open(dir)

        let a = try store.apply(.capture(TestImages.incoming(seed: 1)))
        XCTAssertNil(a.selection, "append selects the live slot")
        XCTAssertEqual(a.inverse.actionName, "Capture")
        try store.apply(.capture(TestImages.incoming(seed: 2)))
        XCTAssertEqual(store.frames.map(\.fileName), ["frame_0001.jpg", "frame_0002.jpg"])

        let ids = store.frames.map(\.id)
        let inserted = try store.apply(.capture(TestImages.incoming(seed: 3), at: 1))
        XCTAssertEqual(inserted.selection, 1)
        XCTAssertEqual(store.frames.count, 3)
        XCTAssertEqual(store.frames[0].id, ids[0])
        XCTAssertEqual(store.frames[2].id, ids[1], "tail keeps its id after renumbering")
        XCTAssertEqual(frameBytes(store), [1, 3, 2].map { TestImages.incoming(seed: $0).data })
        XCTAssertEqual(store.frames[1].settings?.iso, 100)
        XCTAssertEqual(store.frames[1].dimensions, PixelSize(width: 4, height: 3))
        XCTAssertEqual(store.frames[1].format, .jpeg)
        assertConsistent(store)

        // Insert at 0 and at the end (== append).
        try store.apply(.capture(TestImages.incoming(seed: 4), at: 0))
        try store.apply(.capture(TestImages.incoming(seed: 5), at: store.frames.count))
        XCTAssertEqual(frameBytes(store), [4, 1, 3, 2, 5].map { TestImages.incoming(seed: $0).data })
        XCTAssertEqual(Set(store.frames.map(\.contentVersion)).count, 5, "content versions unique")
        assertConsistent(store)

        // Metadata survives a reopen.
        let reopened = try env.open(dir)
        XCTAssertEqual(reopened.frames, store.frames)
        XCTAssertTrue(reopened.reconciliation.isClean)

        XCTAssertThrowsError(try store.apply(.capture(TestImages.incoming(seed: 9), at: 99))) { error in
            XCTAssertEqual(error as? ProjectStoreError, .indexOutOfRange(99, count: 5))
        }
        assertConsistent(store)
    }

    func testCaptureReadsDimensionsWhenUnknownAndWritesHEIC() throws {
        let env = TestEnv()
        defer { env.cleanup() }
        let store = try env.open(try env.makeTakeDirectory())
        let heic = TestImages.data(seed: 7, type: .heic, width: 64, height: 48)
        try store.apply(.capture(IncomingFrame(data: heic, format: .heic, dimensions: nil, capturedAt: Date(), settings: nil)))
        XCTAssertEqual(store.frames[0].fileName, "frame_0001.heic")
        XCTAssertEqual(store.frames[0].dimensions, PixelSize(width: 64, height: 48))
        XCTAssertEqual(try Data(contentsOf: store.url(of: store.frames[0])), heic)
    }

    func testCaptureUndoMovesToTrashAndRedoRestoresSameID() throws {
        let env = TestEnv()
        defer { env.cleanup() }
        let store = try env.open(try env.makeTakeDirectory())
        try populate(store, count: 2)
        let applied = try store.apply(.capture(TestImages.incoming(seed: 50), at: 1))
        let newID = store.frames[1].id

        let undo = try store.apply(applied.inverse)
        XCTAssertEqual(store.frames.count, 2)
        XCTAssertEqual(store.trashLog.count, 1)
        XCTAssertEqual(try Data(contentsOf: store.trashLog[0]), TestImages.incoming(seed: 50).data, "in the Trash, not deleted")
        XCTAssertEqual(undo.inverse.actionName, "Capture")
        assertConsistent(store)

        let redo = try store.apply(undo.inverse)
        XCTAssertEqual(store.frames[1].id, newID)
        XCTAssertEqual(redo.selection, 1)
        XCTAssertEqual(frameBytes(store), [1, 50, 2].map { TestImages.incoming(seed: $0).data })
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.trashLog[0].path))
        assertConsistent(store)
    }

    func testDuplicateIsIndependentCopy() throws {
        let env = TestEnv()
        defer { env.cleanup() }
        let store = try env.open(try env.makeTakeDirectory())
        try populate(store, count: 3)
        let original = store.frames[1]
        let applied = try store.apply(.duplicate(at: 1))
        XCTAssertEqual(applied.selection, 2)
        XCTAssertEqual(store.frames.count, 4)
        let copy = store.frames[2]
        XCTAssertNotEqual(copy.id, original.id)
        XCTAssertNotEqual(copy.contentVersion, original.contentVersion)
        XCTAssertEqual(copy.capturedAt, original.capturedAt)
        XCTAssertEqual(copy.settings, original.settings)
        XCTAssertEqual(try Data(contentsOf: store.url(of: copy)), try Data(contentsOf: store.url(of: store.frames[1])))
        assertConsistent(store)

        // Modify the copy: the original must not change.
        let modified = TestImages.data(seed: 999)
        try modified.write(to: store.url(of: copy))
        XCTAssertEqual(try Data(contentsOf: store.url(of: store.frames[1])), TestImages.incoming(seed: 2).data)

        // The edit is noticed on reload (disk wins): new contentVersion, same id.
        try store.reload()
        XCTAssertEqual(store.frames[2].id, copy.id)
        XCTAssertGreaterThan(store.frames[2].contentVersion, copy.contentVersion)
        XCTAssertEqual(store.frames[1].contentVersion, original.contentVersion)

        // Undo duplicate -> copy to Trash; redo -> back.
        let undo = try store.apply(applied.inverse)
        XCTAssertEqual(store.frames.map(\.id), [store.frames[0].id, original.id, store.frames[2].id])
        XCTAssertEqual(store.trashLog.count, 1)
        try store.apply(undo.inverse)
        XCTAssertEqual(store.frames[2].id, copy.id)
        assertConsistent(store)
    }

    func testDeleteMovesToTrashAndUndoRestoresPositions() throws {
        let env = TestEnv()
        defer { env.cleanup() }
        let store = try env.open(try env.makeTakeDirectory())
        try populate(store, count: 6)
        let before = store.frames
        let beforeBytes = frameBytes(store)

        let op = FrameOperation.delete(at: IndexSet([1, 3, 4]))
        XCTAssertEqual(op.actionName, "Delete 3 Frames")
        XCTAssertEqual(FrameOperation.delete(at: IndexSet([0])).actionName, "Delete Frame")
        let applied = try store.apply(op)
        XCTAssertEqual(applied.selection, 1)
        XCTAssertEqual(store.frames.map(\.id), [before[0], before[2], before[5]].map(\.id))
        XCTAssertEqual(store.frames.map(\.fileName), ["frame_0001.jpg", "frame_0002.jpg", "frame_0003.jpg"])
        XCTAssertEqual(store.trashLog.count, 3)
        for url in store.trashLog { XCTAssertTrue(FileManager.default.fileExists(atPath: url.path)) }
        assertConsistent(store)

        let undo = try store.apply(applied.inverse)
        XCTAssertEqual(undo.selection, 1)
        XCTAssertEqual(store.frames.map(\.id), before.map(\.id), "restored at original positions, same ids")
        XCTAssertEqual(store.frames.map(\.contentVersion), before.map(\.contentVersion))
        XCTAssertEqual(frameBytes(store), beforeBytes)
        assertConsistent(store)

        // Redo deletes again (fresh Trash URLs), undo again restores.
        let redo = try store.apply(undo.inverse)
        XCTAssertEqual(store.frames.count, 3)
        try store.apply(redo.inverse)
        XCTAssertEqual(store.frames.map(\.id), before.map(\.id))
        assertConsistent(store)

        // Deleting the tail suggests the live slot.
        let tail = try store.apply(.delete(at: IndexSet([4, 5])))
        XCTAssertNil(tail.selection)
        XCTAssertThrowsError(try store.apply(.delete(at: IndexSet()))) { XCTAssertEqual($0 as? ProjectStoreError, .emptySelection) }
        XCTAssertThrowsError(try store.apply(.delete(at: IndexSet([10])))) {
            XCTAssertEqual($0 as? ProjectStoreError, .indexOutOfRange(10, count: 4))
        }
    }

    func testRestoreFailsClearlyWhenTrashItemIsGone() throws {
        let env = TestEnv()
        defer { env.cleanup() }
        let store = try env.open(try env.makeTakeDirectory())
        try populate(store, count: 3)
        let applied = try store.apply(.delete(at: IndexSet([1])))
        let trashedURL = try XCTUnwrap(store.trashLog.first)
        try FileManager.default.removeItem(at: trashedURL)   // user emptied the Trash
        let framesBefore = store.frames
        XCTAssertThrowsError(try store.apply(applied.inverse)) { error in
            XCTAssertEqual(error as? ProjectStoreError, .trashItemMissing("frame_0002.jpg"))
            XCTAssertNotNil((error as? LocalizedError)?.errorDescription)
        }
        XCTAssertEqual(store.frames, framesBefore, "nothing changed")
        assertConsistent(store)
    }

    func testRetakeKeepsHistoryAndUndoRedo() throws {
        let env = TestEnv()
        defer { env.cleanup() }
        let store = try env.open(try env.makeTakeDirectory())
        try populate(store, count: 3)
        let original = store.frames[1]

        let retake = try store.apply(.retake(at: 1, with: TestImages.incoming(seed: 77, iso: 400)))
        XCTAssertEqual(retake.selection, 1)
        XCTAssertEqual(retake.inverse.actionName, "Retake Frame")
        let retaken = store.frames[1]
        XCTAssertEqual(retaken.id, original.id, "retake keeps the id")
        XCTAssertGreaterThan(retaken.contentVersion, original.contentVersion)
        XCTAssertEqual(retaken.settings?.iso, 400)
        XCTAssertEqual(try Data(contentsOf: store.url(of: retaken)), TestImages.incoming(seed: 77).data)
        let history = try FileManager.default.contentsOfDirectory(atPath: store.historyDirectory.path)
        XCTAssertEqual(history.count, 1)
        XCTAssertTrue(history[0].hasPrefix("frame_0002__"), history[0])
        XCTAssertEqual(try Data(contentsOf: store.historyDirectory.appendingPathComponent(history[0])),
                       TestImages.incoming(seed: 2).data)
        assertConsistent(store)

        // Undo (revert): old bytes back, new bytes to history, version still increases.
        let revert = try store.apply(retake.inverse)
        XCTAssertEqual(store.frames[1].id, original.id)
        XCTAssertEqual(store.frames[1].settings, original.settings)
        XCTAssertEqual(store.frames[1].capturedAt, original.capturedAt)
        XCTAssertGreaterThan(store.frames[1].contentVersion, retaken.contentVersion)
        XCTAssertEqual(try Data(contentsOf: store.url(of: store.frames[1])), TestImages.incoming(seed: 2).data)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: store.historyDirectory.path).count, 1)
        assertConsistent(store)

        // Redo: the retake comes back.
        let redo = try store.apply(revert.inverse)
        XCTAssertEqual(store.frames[1].settings?.iso, 400)
        XCTAssertEqual(try Data(contentsOf: store.url(of: store.frames[1])), TestImages.incoming(seed: 77).data)
        // Undo again.
        try store.apply(redo.inverse)
        XCTAssertEqual(try Data(contentsOf: store.url(of: store.frames[1])), TestImages.incoming(seed: 2).data)
        let versions = store.frames.map(\.contentVersion)
        XCTAssertEqual(Set(versions).count, versions.count)
        assertConsistent(store)
    }

    func testRetakeWithDifferentFormatAndMissingHistory() throws {
        let env = TestEnv()
        defer { env.cleanup() }
        let store = try env.open(try env.makeTakeDirectory())
        try populate(store, count: 2)
        let heic = IncomingFrame(data: TestImages.data(seed: 5, type: .heic, width: 16, height: 16), format: .heic,
                                 dimensions: nil, capturedAt: Date(), settings: nil)
        let retake = try store.apply(.retake(at: 0, with: heic))
        XCTAssertEqual(store.frames.map(\.fileName), ["frame_0001.heic", "frame_0002.jpg"])
        XCTAssertEqual(store.frames[0].format, .heic)
        let revert = try store.apply(retake.inverse)
        XCTAssertEqual(store.frames.map(\.fileName), ["frame_0001.jpg", "frame_0002.jpg"])
        assertConsistent(store)

        // History emptied by the user -> clear error, nothing changed.
        try FileManager.default.removeItem(at: store.historyDirectory)
        XCTAssertThrowsError(try store.apply(revert.inverse)) { error in
            guard case .historyFileMissing = error as? ProjectStoreError else { return XCTFail("\(error)") }
        }
        assertConsistent(store)
    }

    /// A mixed chain driven like an UndoManager: undo everything, then redo everything.
    func testUndoRedoChain() throws {
        let env = TestEnv()
        defer { env.cleanup() }
        let dir = try env.makeTakeDirectory()
        let store = try env.open(dir)

        var undoStack: [FrameOperation] = []
        var snapshots: [[UUID]] = [store.frames.map(\.id)]
        var bytes: [[Data]] = [frameBytes(store)]
        func perform(_ op: FrameOperation) throws {
            undoStack.append(try store.apply(op).inverse)
            snapshots.append(store.frames.map(\.id))
            bytes.append(frameBytes(store))
            assertConsistent(store)
        }

        try perform(.capture(TestImages.incoming(seed: 1)))
        try perform(.capture(TestImages.incoming(seed: 2)))
        try perform(.capture(TestImages.incoming(seed: 3)))
        try perform(.duplicate(at: 0))
        try perform(.capture(TestImages.incoming(seed: 4), at: 2))
        try perform(.retake(at: 3, with: TestImages.incoming(seed: 5)))
        try perform(.delete(at: IndexSet([0, 2])))
        try perform(.duplicate(at: 1))
        try perform(.delete(at: IndexSet([3])))
        try perform(.retake(at: 0, with: TestImages.incoming(seed: 6)))

        var redoStack: [FrameOperation] = []
        for step in stride(from: undoStack.count - 1, through: 0, by: -1) {
            redoStack.append(try store.apply(undoStack.removeLast()).inverse)
            XCTAssertEqual(store.frames.map(\.id), snapshots[step], "undo to state \(step)")
            XCTAssertEqual(frameBytes(store), bytes[step], "bytes at state \(step)")
            assertConsistent(store)
        }
        XCTAssertTrue(store.frames.isEmpty)
        for step in 1..<snapshots.count {
            undoStack.append(try store.apply(redoStack.removeLast()).inverse)
            XCTAssertEqual(store.frames.map(\.id), snapshots[step], "redo to state \(step)")
            XCTAssertEqual(frameBytes(store), bytes[step], "bytes at state \(step)")
            assertConsistent(store)
        }

        // Half-way undo, then a fresh reopen sees exactly the same take.
        for _ in 0..<4 { _ = try store.apply(undoStack.removeLast()) }
        let reopened = try env.open(dir)
        XCTAssertEqual(reopened.frames, store.frames)
        XCTAssertTrue(reopened.reconciliation.isClean)
    }

    func testTakeJSONFormat() throws {
        let env = TestEnv()
        defer { env.cleanup() }
        let store = try env.open(try env.makeTakeDirectory())
        try populate(store, count: 2)
        let text = try String(contentsOf: store.indexURL, encoding: .utf8)
        XCTAssertTrue(text.contains("\"schemaVersion\" : 1"), text)
        XCTAssertTrue(text.contains("\"frame_0001.jpg\""))
        XCTAssertTrue(text.contains("\"capturedAt\" : \"2027-01-15T08:00:01"), text)
        XCTAssertTrue(text.contains("\"contentVersion\""))
        XCTAssertLessThan(try XCTUnwrap(text.range(of: "frame_0001.jpg")).lowerBound,
                          try XCTUnwrap(text.range(of: "frame_0002.jpg")).lowerBound, "sorted keys")
    }
}
