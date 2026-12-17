import CoreGraphics
import Foundation
import ImageIO
import LinkProtocol
import UniformTypeIdentifiers
import XCTest
@testable import ProjectStore

/// Temp folders + Trash bookkeeping for one test. Call `cleanup()` in a `defer`.
@MainActor
final class TestEnv {
    private(set) var roots: [URL] = []
    private var stores: [TakeStore] = []
    var extraTrashed: [URL] = []

    func makeTakeDirectory(_ name: String = "take_01") throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ProjectStoreTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        roots.append(root)
        return root.appendingPathComponent(name, isDirectory: true)
    }

    func open(_ directory: URL) throws -> TakeStore {
        let store = try TakeStore(directory: directory)
        stores.append(store)
        return store
    }

    /// Every Trash item any store of this test created.
    var trashed: [URL] { stores.flatMap(\.trashLog) + extraTrashed }

    func cleanup() {
        let fm = FileManager.default
        for url in trashed where fm.fileExists(atPath: url.path) {
            do {
                try fm.removeItem(at: url)
            } catch {
                XCTFail("could not remove test item from the Trash: \(url.path): \(error)")
            }
        }
        for root in roots { try? fm.removeItem(at: root) }
    }
}

enum TestImages {
    /// A tiny unique image; `seed` picks the colour so every seed yields different bytes.
    static func data(seed: Int, type: UTType = .png, width: Int = 4, height: Int = 3) -> Data {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let r = CGFloat(seed % 256) / 255
        let g = CGFloat((seed / 256) % 256) / 255
        let b = CGFloat((seed / 65536) % 256) / 255
        context.setFillColor(red: r, green: g, blue: b, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        // One distinct pixel so PNG bytes differ even when compression would merge colours.
        context.setFillColor(red: 1 - r, green: 0.5, blue: 1 - b, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 1, height: 1))
        let image = context.makeImage()!
        let out = NSMutableData()
        let destination = CGImageDestinationCreateWithData(out, type.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, image, nil)
        precondition(CGImageDestinationFinalize(destination))
        return out as Data
    }

    /// A capture with unique bytes and a capture date derived from the seed.
    static func incoming(seed: Int, at date: Date = Date(timeIntervalSince1970: 1_800_000_000),
                         iso: Double = 100) -> IncomingFrame {
        // PNG bytes stored with format .jpeg -> ".jpg" file; ImageIO sniffs the content anyway.
        IncomingFrame(data: data(seed: seed), format: .jpeg, dimensions: PixelSize(width: 4, height: 3),
                      capturedAt: date.addingTimeInterval(Double(seed)),
                      settings: CameraSettings(iso: iso))
    }
}

@MainActor
extension XCTestCase {
    /// Bytes of every frame, in order.
    func frameBytes(_ store: TakeStore, file: StaticString = #filePath, line: UInt = #line) -> [Data] {
        store.frames.map { frame in
            guard let data = try? Data(contentsOf: store.url(of: frame)) else {
                XCTFail("missing file \(frame.fileName)", file: file, line: line)
                return Data()
            }
            return data
        }
    }

    /// Disk and memory agree: contiguous canonical names, exactly the frame files on disk,
    /// take.json matches, unique ids, no journal or temp files left behind.
    func assertConsistent(_ store: TakeStore, file: StaticString = #filePath, line: UInt = #line) {
        let fm = FileManager.default
        let names = (try? fm.contentsOfDirectory(atPath: store.directory.path)) ?? []
        let imageNames = names.filter { !$0.hasPrefix(".") && FrameNaming.isRecognizedImage($0) }.sorted()
        XCTAssertEqual(imageNames, store.frames.map(\.fileName).sorted(), "files on disk", file: file, line: line)
        for (i, frame) in store.frames.enumerated() {
            XCTAssertEqual(frame.fileName, FrameNaming.canonicalName(position: i + 1, ext: frame.fileExtension),
                           "canonical name at \(i)", file: file, line: line)
        }
        XCTAssertEqual(Set(store.frames.map(\.id)).count, store.frames.count, "unique ids", file: file, line: line)
        XCTAssertFalse(names.contains(TakeStore.journalName), "journal left behind", file: file, line: line)
        XCTAssertTrue(names.filter { $0.hasPrefix(".sf-") }.isEmpty, "temp files left: \(names)", file: file, line: line)
        guard let data = try? Data(contentsOf: store.indexURL),
              let index = try? StoreCoding.decoder().decode(TakeIndex.self, from: data) else {
            XCTFail("take.json unreadable", file: file, line: line)
            return
        }
        XCTAssertEqual(index.schemaVersion, TakeIndex.currentSchemaVersion, file: file, line: line)
        XCTAssertEqual(Set(index.frames.keys), Set(store.frames.map(\.fileName)), "index keys", file: file, line: line)
        for frame in store.frames {
            XCTAssertEqual(index.frames[frame.fileName]?.id, frame.id, "index id for \(frame.fileName)", file: file, line: line)
            XCTAssertEqual(index.frames[frame.fileName]?.contentVersion, frame.contentVersion, file: file, line: line)
        }
        XCTAssertGreaterThan(index.nextContentVersion, store.frames.map(\.contentVersion).max() ?? 0, file: file, line: line)
    }

    /// Appends `count` captures with seeds `seedBase…`.
    func populate(_ store: TakeStore, count: Int, seedBase: Int = 1) throws {
        for i in 0..<count {
            try store.apply(.capture(TestImages.incoming(seed: seedBase + i)))
        }
    }
}
