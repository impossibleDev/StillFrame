import Foundation
import LinkProtocol
import UniformTypeIdentifiers
import XCTest
@testable import ProjectStore

@MainActor
final class ReconciliationTests: XCTestCase {
    func testRebuildsFromFilesWithoutIndex() throws {
        let env = TestEnv()
        defer { env.cleanup() }
        let dir = try env.makeTakeDirectory()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try TestImages.data(seed: 1, width: 8, height: 6).write(to: dir.appendingPathComponent("frame_0001.png"))
        try TestImages.data(seed: 2, type: .heic, width: 16, height: 12).write(to: dir.appendingPathComponent("frame_0002.heic"))
        try TestImages.data(seed: 3, type: .tiff).write(to: dir.appendingPathComponent("frame_0003.tif"))

        let store = try env.open(dir)
        XCTAssertEqual(store.frames.map(\.fileName), ["frame_0001.png", "frame_0002.heic", "frame_0003.tif"])
        XCTAssertEqual(store.reconciliation.addedFromDisk, ["frame_0001.png", "frame_0002.heic", "frame_0003.tif"])
        XCTAssertTrue(store.reconciliation.renamed.isEmpty)
        XCTAssertEqual(store.frames[0].dimensions, PixelSize(width: 8, height: 6))
        XCTAssertEqual(store.frames[1].dimensions, PixelSize(width: 16, height: 12))
        XCTAssertEqual(store.frames[1].format, .heic)
        XCTAssertFalse(store.reconciliation.isClean)
        assertConsistent(store)

        // Second open: index exists and matches -> clean, ids stable.
        let again = try env.open(dir)
        XCTAssertTrue(again.reconciliation.isClean, "\(again.reconciliation)")
        XCTAssertEqual(again.frames, store.frames)
    }

    func testAddedMissingGapsAndWrongNames() throws {
        let env = TestEnv()
        defer { env.cleanup() }
        let dir = try env.makeTakeDirectory()
        let store = try env.open(dir)
        try populate(store, count: 5)
        let ids = store.frames.map(\.id)
        let fm = FileManager.default

        // Outside the app: frame 2 removed (missing), frame 4 renamed to a gap number,
        // a new file with a non-canonical name, an uppercase extension, and noise to ignore.
        try fm.removeItem(at: dir.appendingPathComponent("frame_0002.jpg"))
        try fm.moveItem(at: dir.appendingPathComponent("frame_0004.jpg"), to: dir.appendingPathComponent("frame_0009.jpg"))
        try fm.moveItem(at: dir.appendingPathComponent("frame_0005.jpg"), to: dir.appendingPathComponent("frame_0012.JPG"))
        try TestImages.data(seed: 40).write(to: dir.appendingPathComponent("IMG_0040.png"))
        try TestImages.data(seed: 41).write(to: dir.appendingPathComponent("frame_7.png"))
        try Data("notes".utf8).write(to: dir.appendingPathComponent("notes.txt"))
        try Data("x".utf8).write(to: dir.appendingPathComponent(".DS_Store"))
        try fm.createDirectory(at: dir.appendingPathComponent(".history"), withIntermediateDirectories: true)
        try TestImages.data(seed: 42).write(to: dir.appendingPathComponent(".history/frame_0001__old.png"))
        try fm.createDirectory(at: dir.appendingPathComponent("frame_0099.png"), withIntermediateDirectories: true) // a folder

        try store.reload()
        let report = store.reconciliation
        XCTAssertEqual(report.missingOnDisk, ["frame_0002.jpg", "frame_0004.jpg", "frame_0005.jpg"])
        XCTAssertEqual(Set(report.addedFromDisk), ["IMG_0040.png", "frame_7.png", "frame_0009.jpg", "frame_0012.JPG"])
        XCTAssertEqual(report.renamed, [
            "frame_0003.jpg": "frame_0002.jpg",
            "frame_7.png": "frame_0003.png",
            "frame_0009.jpg": "frame_0004.jpg",
            "frame_0012.JPG": "frame_0005.jpg",
            "IMG_0040.png": "frame_0006.png",
        ])
        XCTAssertFalse(report.isClean)
        // Order: by number (1, 3, 7, 9, 12), then other names.
        XCTAssertEqual(store.frames[0].id, ids[0])
        XCTAssertEqual(store.frames[1].id, ids[2])
        XCTAssertEqual(frameBytes(store)[2], TestImages.data(seed: 41))
        XCTAssertEqual(frameBytes(store)[3], TestImages.incoming(seed: 4).data)
        XCTAssertEqual(frameBytes(store)[4], TestImages.incoming(seed: 5).data)
        XCTAssertEqual(frameBytes(store)[5], TestImages.data(seed: 40))
        XCTAssertTrue(fm.fileExists(atPath: dir.appendingPathComponent("notes.txt").path))
        XCTAssertTrue(fm.fileExists(atPath: dir.appendingPathComponent(".history/frame_0001__old.png").path))
        try fm.removeItem(at: dir.appendingPathComponent("frame_0099.png"))
        assertConsistent(store)

        let again = try env.open(dir)
        XCTAssertTrue(again.reconciliation.isClean, "\(again.reconciliation)")
        XCTAssertEqual(again.frames, store.frames)
    }

    func testUnreadableIndexIsRebuilt() throws {
        let env = TestEnv()
        defer { env.cleanup() }
        let dir = try env.makeTakeDirectory()
        let store = try env.open(dir)
        try populate(store, count: 2)
        try Data("{ not json".utf8).write(to: store.indexURL)
        try store.reload()
        XCTAssertTrue(store.reconciliation.indexWasUnreadable)
        XCTAssertEqual(store.reconciliation.addedFromDisk, ["frame_0001.jpg", "frame_0002.jpg"])
        XCTAssertEqual(store.frames.count, 2)
        assertConsistent(store)
    }

    func testDuplicateIDsInIndexAreSplit() throws {
        let env = TestEnv()
        defer { env.cleanup() }
        let dir = try env.makeTakeDirectory()
        let store = try env.open(dir)
        try populate(store, count: 2)
        // Hand-edited index: both entries carry the same id.
        var index = try StoreCoding.decoder().decode(TakeIndex.self, from: Data(contentsOf: store.indexURL))
        let firstID = index.frames["frame_0001.jpg"]!.id
        index.frames["frame_0002.jpg"]?.id = firstID
        try StoreCoding.encoder().encode(index).write(to: store.indexURL)
        try store.reload()
        XCTAssertEqual(Set(store.frames.map(\.id)).count, 2)
        assertConsistent(store)
    }

    func testCapturedFramesKeepMetadataAcrossExternalRenumbering() throws {
        // Metadata is keyed by file name; the id follows the file only while its name is unchanged.
        // After the app renumbers, the ids move with the files.
        let env = TestEnv()
        defer { env.cleanup() }
        let dir = try env.makeTakeDirectory()
        let store = try env.open(dir)
        try populate(store, count: 3)
        try store.apply(.delete(at: IndexSet([0])))
        let reopened = try env.open(dir)
        XCTAssertEqual(reopened.frames, store.frames)
        XCTAssertTrue(reopened.reconciliation.isClean)
    }
}
