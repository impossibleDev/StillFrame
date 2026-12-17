import CoreGraphics
import Foundation
import UniformTypeIdentifiers
import XCTest
@testable import FrameCache

/// Micro-benchmark: thumbnails for 200 full-resolution (4032x3024) HEIC frames. The source files are
/// generated once into a fixed temp folder and reused across runs (one encode, 200 file copies).
@MainActor
final class FrameCacheBenchmarkTests: XCTestCase {
    private static let fileCount = 200
    private static let width = 4032
    private static let height = 3024

    private func benchmarkFiles() throws -> [URL] {
        guard TestImages.canEncodeHEIC else { throw XCTSkip("HEIC encoding unavailable") }
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent("StillframeFrameCacheBenchmark-v1", isDirectory: true)
        let urls = (1...Self.fileCount).map { folder.appendingPathComponent(String(format: "frame_%04d.heic", $0)) }
        if urls.allSatisfy({ fm.fileExists(atPath: $0.path) }) { return urls }

        try? fm.removeItem(at: folder)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let start = Date()
        let master = folder.appendingPathComponent("master.heic.tmp")
        try TestImages.write(TestImages.busyImage(width: Self.width, height: Self.height), to: master, type: .heic, quality: 0.8)
        for url in urls { try fm.copyItem(at: master, to: url) }
        try fm.removeItem(at: master)
        let size = (try? fm.attributesOfItem(atPath: urls[0].path)[.size] as? Int) ?? 0
        print("[FrameCacheBenchmark] generated \(Self.fileCount) HEIC \(Self.width)x\(Self.height) files "
              + "(\(size / 1024) KB each) in \(ms(Date().timeIntervalSince(start)))")
        return urls
    }

    func testBenchmarkThumbnails200HEIC() async throws {
        let urls = try benchmarkFiles()

        // Single decode, cold, for a per-file reference.
        let single = Date()
        let one = try XCTUnwrap(FrameDecoder.thumbnail(at: urls[0], maxPixel: 320))
        let singleTime = Date().timeIntervalSince(single)
        XCTAssertEqual(one.width, 320)
        XCTAssertEqual(one.height, 240)

        let cache = FrameImageCache(respondsToMemoryPressureForTesting: false)
        let keys = urls.map { FrameImageKey(url: $0, version: 0) }
        let start = Date()
        let count = await withTaskGroup(of: Bool.self, returning: Int.self) { group in
            for key in keys { group.addTask { await cache.thumbnail(key) != nil } }
            var ok = 0
            for await success in group where success { ok += 1 }
            return ok
        }
        let total = Date().timeIntervalSince(start)
        XCTAssertEqual(count, Self.fileCount)
        XCTAssertEqual(cache.thumbnailCount, Self.fileCount)
        print("[FrameCacheBenchmark] single thumbnail decode: \(ms(singleTime))")
        print("[FrameCacheBenchmark] \(Self.fileCount) thumbnails (320 px, 4 concurrent): \(ms(total)) total, "
              + "\(ms(total / Double(Self.fileCount))) per frame, \(Int(Double(Self.fileCount) / total)) frames/s, "
              + "\(cache.thumbnailBytes / 1024) KB cached")

        // Display images (2560 px, force-decoded) for one second of 24 fps playback, via prefetch.
        let displayKeys = Array(keys.prefix(24))
        let displayStart = Date()
        cache.prefetchDisplayImages(displayKeys)
        await cache.waitForPendingLoads()
        let displayTime = Date().timeIntervalSince(displayStart)
        XCTAssertEqual(displayKeys.filter { cache.cachedDisplayImage($0) != nil }.count, 24)
        let sample = try XCTUnwrap(cache.cachedDisplayImage(displayKeys[0]))
        print("[FrameCacheBenchmark] 24 display images (\(sample.width)x\(sample.height), force-decoded): "
              + "\(ms(displayTime)) total, \(ms(displayTime / 24)) per frame, "
              + "\(cache.displayImageBytes / 1_048_576) MB cached")

        // Cost of the force-decode redraw alone, on an already-downsampled image.
        let downsampled = try XCTUnwrap(FrameDecoder.thumbnail(at: urls[1], maxPixel: 2560))
        let redrawStart = Date()
        _ = FrameDecoder.render(downsampled, in: nil)
        print("[FrameCacheBenchmark] force-decode redraw of \(downsampled.width)x\(downsampled.height): "
              + "\(ms(Date().timeIntervalSince(redrawStart)))")

        // Cache hits.
        let hitStart = Date()
        for key in keys { XCTAssertNotNil(cache.cachedThumbnail(key)) }
        print("[FrameCacheBenchmark] 200 cachedThumbnail hits: \(ms(Date().timeIntervalSince(hitStart)))")
    }

    private func ms(_ seconds: TimeInterval) -> String { String(format: "%.1f ms", seconds * 1000) }
}

extension FrameImageCache {
    convenience init(respondsToMemoryPressureForTesting responds: Bool) {
        self.init(thumbnailCountLimit: 4000, thumbnailMemoryLimitBytes: 400_000_000,
                  maxConcurrentDecodes: 4, respondsToMemoryPressure: responds)
    }
}
