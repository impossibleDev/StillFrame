import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import FrameCache

@MainActor
final class FrameImageCacheTests: XCTestCase {
    private var directory: URL!

    override func setUp() async throws {
        directory = try TestImages.makeTempDirectory(name)
    }

    override func tearDown() async throws {
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    private func png(_ name: String, width: Int = 400, height: Int = 300) throws -> URL {
        let url = directory.appendingPathComponent("\(name).png")
        try TestImages.write(TestImages.splitImage(width: width, height: height, left: TestImages.red, right: TestImages.blue),
                             to: url, type: .png)
        return url
    }

    private func heic(_ name: String, width: Int = 400, height: Int = 300, orientation: Int? = nil) throws -> URL {
        guard TestImages.canEncodeHEIC else { throw XCTSkip("HEIC encoding unavailable") }
        let url = directory.appendingPathComponent("\(name).heic")
        try TestImages.write(TestImages.splitImage(width: width, height: height, left: TestImages.red, right: TestImages.blue),
                             to: url, type: .heic, orientation: orientation, quality: 0.9)
        return url
    }

    private func makeCache(
        thumbnailMaxPixel: Int = 320, displayMaxPixel: Int = 2560, memoryLimitBytes: Int = 1_500_000_000,
        thumbnailCountLimit: Int = 4000, maxConcurrentDecodes: Int = 4
    ) -> FrameImageCache {
        FrameImageCache(
            thumbnailMaxPixel: thumbnailMaxPixel, displayMaxPixel: displayMaxPixel, memoryLimitBytes: memoryLimitBytes,
            thumbnailCountLimit: thumbnailCountLimit, thumbnailMemoryLimitBytes: .max,
            maxConcurrentDecodes: maxConcurrentDecodes, respondsToMemoryPressure: false
        )
    }

    // MARK: Decoding

    func testContractInitializerDefaults() {
        let cache = FrameImageCache()
        XCTAssertEqual(cache.thumbnailMaxPixel, 320)
        XCTAssertEqual(cache.displayMaxPixel, 2560)
        XCTAssertEqual(cache.memoryLimitBytes, 1_500_000_000)
    }

    func testThumbnailIsDownsampledToMaxPixel() async throws {
        let url = try png("a", width: 1600, height: 1200)
        let cache = makeCache(thumbnailMaxPixel: 320)
        let key = FrameImageKey(url: url, version: 0)
        XCTAssertNil(cache.cachedThumbnail(key))
        let imageResult = await cache.thumbnail(key)
        let image = try XCTUnwrap(imageResult)
        XCTAssertEqual(image.width, 320)
        XCTAssertEqual(image.height, 240)
        XCTAssertTrue(cache.cachedThumbnail(key) === image)
    }

    func testThumbnailAppliesOrientation() async throws {
        // Stored 400x200, left red / right blue, EXIF orientation 6 (display rotated 90° clockwise):
        // displayed 200x400 with the stored left half on top.
        let url = try heic("rotated", width: 400, height: 200, orientation: 6)
        let cache = makeCache(thumbnailMaxPixel: 100)
        let imageResult = await cache.thumbnail(FrameImageKey(url: url, version: 0))
        let image = try XCTUnwrap(imageResult)
        XCTAssertEqual(image.width, 50)
        XCTAssertEqual(image.height, 100)
        let top = TestImages.pixel(of: image, x: 25, y: 10)
        let bottom = TestImages.pixel(of: image, x: 25, y: 90)
        XCTAssertTrue(TestImages.isReddish(top), "top \(top)")
        XCTAssertTrue(TestImages.isBluish(bottom), "bottom \(bottom)")
    }

    func testDecodesHEIC() async throws {
        let url = try heic("frame", width: 640, height: 480)
        let cache = makeCache(displayMaxPixel: 2560)
        let key = FrameImageKey(url: url, version: 1)
        let displayResult = await cache.displayImage(key)
        let display = try XCTUnwrap(displayResult)
        XCTAssertEqual(display.width, 640)   // never upscaled
        XCTAssertEqual(display.height, 480)
        XCTAssertTrue(TestImages.isReddish(TestImages.pixel(of: display, x: 50, y: 240)))
        XCTAssertTrue(TestImages.isBluish(TestImages.pixel(of: display, x: 590, y: 240)))
        let thumbResult = await cache.thumbnail(key)
        let thumb = try XCTUnwrap(thumbResult)
        XCTAssertEqual(thumb.width, 320)
        XCTAssertEqual(thumb.height, 240)
    }

    func testDecodesPNGAndDownsamplesDisplayImage() async throws {
        let url = try png("big", width: 2000, height: 1000)
        let cache = makeCache(displayMaxPixel: 1000)
        let key = FrameImageKey(url: url, version: 0)
        let displayResult = await cache.displayImage(key)
        let display = try XCTUnwrap(displayResult)
        XCTAssertEqual(display.width, 1000)
        XCTAssertEqual(display.height, 500)
        // Force-decoded into a 32-bit BGRA bitmap.
        XCTAssertEqual(display.bitsPerPixel, 32)
        XCTAssertEqual(display.bitsPerComponent, 8)
        XCTAssertEqual(display.byteOrderInfo, .order32Little)
        XCTAssertTrue(TestImages.isReddish(TestImages.pixel(of: display, x: 100, y: 250)))
        XCTAssertTrue(TestImages.isBluish(TestImages.pixel(of: display, x: 900, y: 250)))
        XCTAssertTrue(cache.cachedDisplayImage(key) === display)
        XCTAssertEqual(cache.displayImageBytes, display.bytesPerRow * display.height)
    }

    func testMissingFileReturnsNil() async throws {
        let cache = makeCache()
        let key = FrameImageKey(url: directory.appendingPathComponent("nope.heic"), version: 0)
        let thumbnail = await cache.thumbnail(key)
        let display = await cache.displayImage(key)
        XCTAssertNil(thumbnail)
        XCTAssertNil(display)
        XCTAssertNil(cache.cachedThumbnail(key))
        XCTAssertEqual(cache.thumbnailCount, 0)
        XCTAssertEqual(cache.inflightCount, 0)
    }

    func testCorruptFileReturnsNil() async throws {
        let url = directory.appendingPathComponent("junk.heic")
        try Data("not an image".utf8).write(to: url)
        let cache = makeCache()
        let image = await cache.thumbnail(FrameImageKey(url: url, version: 0))
        XCTAssertNil(image)
    }

    // MARK: Coalescing

    func testConcurrentRequestsForSameKeyShareOneDecode() async throws {
        let url = try png("shared", width: 1600, height: 1200)
        let cache = makeCache()
        let key = FrameImageKey(url: url, version: 0)
        let images = await withTaskGroup(of: CGImage?.self, returning: [CGImage?].self) { group in
            for _ in 0..<12 { group.addTask { await cache.thumbnail(key) } }
            for _ in 0..<12 { group.addTask { await cache.displayImage(key) } }
            var all: [CGImage?] = []
            for await image in group { all.append(image) }
            return all
        }
        XCTAssertEqual(images.compactMap { $0 }.count, 24)
        XCTAssertEqual(cache.loadsStarted, 2, "one thumbnail load + one display load")
        XCTAssertEqual(cache.decodesPerformed, 2)
        let thumb = try XCTUnwrap(cache.cachedThumbnail(key))
        let display = try XCTUnwrap(cache.cachedDisplayImage(key))
        XCTAssertEqual(images.filter { $0 === thumb }.count, 12)
        XCTAssertEqual(images.filter { $0 === display }.count, 12)

        // Cached afterwards: no new loads.
        _ = await cache.thumbnail(key)
        XCTAssertEqual(cache.loadsStarted, 2)
    }

    func testCancelledSoleRequesterCancelsQueuedLoad() async throws {
        let urls = try (0..<6).map { try png("c\($0)", width: 1600, height: 1200) }
        let cache = makeCache(maxConcurrentDecodes: 1)
        // Occupy the single slot, then queue a request and cancel it before it can start.
        let blockers = urls.prefix(5).map { url in Task { await cache.displayImage(FrameImageKey(url: url, version: 0)) } }
        let victim = Task { await cache.thumbnail(FrameImageKey(url: urls[5], version: 0)) }
        await Task.yield()
        victim.cancel()
        let result = await victim.value
        for blocker in blockers { _ = await blocker.value }
        await cache.waitForPendingLoads()
        XCTAssertNil(result)
        XCTAssertNil(cache.cachedThumbnail(FrameImageKey(url: urls[5], version: 0)))
        XCTAssertEqual(cache.decodesPerformed, 5)
    }

    // MARK: Versions & invalidation

    func testExactKeysCacheEveryVersionIndependently() async throws {
        let url = try png("v")
        let cache = makeCache()
        let v1 = FrameImageKey(url: url, version: 1)
        let v2 = FrameImageKey(url: url, version: 2)
        let oldResult = await cache.thumbnail(v1)
        let old = try XCTUnwrap(oldResult)

        // Retake: same URL, new content, new version. The old key is not evicted by the new one; it
        // is simply never asked for again and ages out of the LRU.
        try TestImages.write(TestImages.splitImage(width: 400, height: 300, left: TestImages.blue, right: TestImages.red),
                             to: url, type: .png)
        let newResult = await cache.thumbnail(v2)
        let new = try XCTUnwrap(newResult)
        XCTAssertFalse(old === new)
        XCTAssertTrue(cache.cachedThumbnail(v1) === old)
        XCTAssertTrue(cache.cachedThumbnail(v2) === new)
        XCTAssertTrue(TestImages.isBluish(TestImages.pixel(of: new, x: 10, y: 10)))

        // A lower version for a URL is cached like any other key (no ordering between versions).
        let v0 = FrameImageKey(url: url, version: 0)
        _ = await cache.thumbnail(v0)
        XCTAssertNotNil(cache.cachedThumbnail(v0))
        let decodes = cache.decodesPerformed
        _ = await cache.thumbnail(v0)
        XCTAssertEqual(cache.decodesPerformed, decodes)
    }

    func testInvalidateDropsAllVersionsAndInflightResults() async throws {
        let url = try png("inv")
        let other = try png("other")
        let cache = makeCache()
        _ = await cache.thumbnail(FrameImageKey(url: url, version: 3))
        _ = await cache.displayImage(FrameImageKey(url: url, version: 3))
        _ = await cache.thumbnail(FrameImageKey(url: other, version: 0))
        XCTAssertEqual(cache.thumbnailCount, 2)

        cache.invalidate(url: url)
        XCTAssertNil(cache.cachedThumbnail(FrameImageKey(url: url, version: 3)))
        XCTAssertNil(cache.cachedDisplayImage(FrameImageKey(url: url, version: 3)))
        XCTAssertNotNil(cache.cachedThumbnail(FrameImageKey(url: other, version: 0)))
        XCTAssertEqual(cache.displayImageCount, 0)

        // After invalidation versions start over (e.g. metadata rebuilt from disk).
        let again = await cache.thumbnail(FrameImageKey(url: url, version: 0))
        XCTAssertNotNil(again)
        XCTAssertNotNil(cache.cachedThumbnail(FrameImageKey(url: url, version: 0)))

        // A load in flight when invalidated still answers its caller but is not cached.
        let pending = Task { await cache.displayImage(FrameImageKey(url: url, version: 0)) }
        await Task.yield()
        cache.invalidate(url: url)
        _ = await pending.value
        await cache.waitForPendingLoads()
        XCTAssertNil(cache.cachedDisplayImage(FrameImageKey(url: url, version: 0)))
    }

    func testRemoveAll() async throws {
        let url = try png("all")
        let cache = makeCache()
        _ = await cache.thumbnail(FrameImageKey(url: url, version: 0))
        _ = await cache.displayImage(FrameImageKey(url: url, version: 0))
        cache.removeAll()
        XCTAssertEqual(cache.thumbnailCount, 0)
        XCTAssertEqual(cache.displayImageCount, 0)
        XCTAssertEqual(cache.displayImageBytes, 0)
    }

    // MARK: LRU

    func testDisplayImagesEvictLeastRecentlyUsedUnderByteLimit() async throws {
        let urls = try (0..<5).map { try png("lru\($0)", width: 200, height: 100) }
        let probe = try XCTUnwrap(FrameDecoder.displayImage(at: urls[0], maxPixel: 2560))
        let cost = probe.bytesPerRow * probe.height
        let cache = makeCache(memoryLimitBytes: cost * 3)
        let keys = urls.map { FrameImageKey(url: $0, version: 0) }

        for key in keys.prefix(3) { _ = await cache.displayImage(key) }
        XCTAssertEqual(cache.displayImageCount, 3)
        _ = cache.cachedDisplayImage(keys[0])                 // touch 0: 1 is now least recent
        _ = await cache.displayImage(keys[3])                  // evicts 1
        XCTAssertNotNil(cache.cachedDisplayImage(keys[0]))
        XCTAssertNil(cache.cachedDisplayImage(keys[1]))
        XCTAssertNotNil(cache.cachedDisplayImage(keys[2]))
        XCTAssertNotNil(cache.cachedDisplayImage(keys[3]))
        // The lookups above touched 0, 2, 3 in that order, so 0 is now least recent.
        _ = await cache.displayImage(keys[4])
        XCTAssertNil(cache.cachedDisplayImage(keys[0]))
        XCTAssertNotNil(cache.cachedDisplayImage(keys[2]))
        XCTAssertEqual(cache.displayImageCount, 3)
        XCTAssertLessThanOrEqual(cache.displayImageBytes, cost * 3)
    }

    func testThumbnailsHaveSeparateCountLimitedLRU() async throws {
        let urls = try (0..<4).map { try png("t\($0)") }
        let cache = makeCache(memoryLimitBytes: 1, thumbnailCountLimit: 2)
        let keys = urls.map { FrameImageKey(url: $0, version: 0) }
        for key in keys { _ = await cache.thumbnail(key) }
        XCTAssertEqual(cache.thumbnailCount, 2)
        XCTAssertNil(cache.cachedThumbnail(keys[0]))
        XCTAssertNil(cache.cachedThumbnail(keys[1]))
        XCTAssertNotNil(cache.cachedThumbnail(keys[2]))
        XCTAssertNotNil(cache.cachedThumbnail(keys[3]))
        // A tiny display limit does not touch thumbnails.
        _ = await cache.displayImage(keys[0])
        _ = await cache.displayImage(keys[1])
        XCTAssertEqual(cache.displayImageCount, 1)
        XCTAssertEqual(cache.thumbnailCount, 2)
    }

    func testLRUCacheUnit() {
        let lru = LRUCache<Int, String>(countLimit: 3, costLimit: 100)
        lru.insert("a", for: 1, cost: 10)
        lru.insert("b", for: 2, cost: 10)
        lru.insert("c", for: 3, cost: 10)
        XCTAssertEqual(lru.keysByRecency, [3, 2, 1])
        _ = lru.value(for: 1)
        XCTAssertEqual(lru.insert("d", for: 4, cost: 10), [2])
        XCTAssertEqual(lru.keysByRecency, [4, 1, 3])
        XCTAssertEqual(lru.insert("big", for: 5, cost: 95), [3, 1, 4])
        XCTAssertEqual(lru.totalCost, 95)
        lru.insert("big2", for: 5, cost: 50)                 // replace adjusts cost
        XCTAssertEqual(lru.totalCost, 50)
        XCTAssertEqual(lru.remove(5), "big2")
        XCTAssertEqual(lru.count, 0)
        XCTAssertEqual(lru.totalCost, 0)
        for i in 0..<3 { lru.insert("\(i)", for: i, cost: 20) }
        XCTAssertEqual(lru.trim(toCost: 30), [0, 1])
        lru.removeAll()
        XCTAssertEqual(lru.count, 0)
        XCTAssertNil(lru.peek(2))
    }

    // MARK: Prefetch

    func testPrefetchCachesDisplayImages() async throws {
        let urls = try (0..<4).map { try png("p\($0)", width: 800, height: 600) }
        let cache = makeCache()
        let keys = urls.map { FrameImageKey(url: $0, version: 0) }
        cache.prefetchDisplayImages(keys)
        XCTAssertEqual(cache.pendingPrefetchCount, 4)
        await cache.waitForPendingLoads()
        XCTAssertEqual(cache.pendingPrefetchCount, 0)
        for key in keys { XCTAssertNotNil(cache.cachedDisplayImage(key)) }
        // Prefetching already-cached keys starts nothing.
        cache.prefetchDisplayImages(keys)
        XCTAssertEqual(cache.loadsStarted, 4)
    }

    func testNewPrefetchCancelsStalePrefetches() async throws {
        let urls = try (0..<32).map { try png("s\($0)", width: 1200, height: 900) }
        let keys = urls.map { FrameImageKey(url: $0, version: 0) }
        let stale = Array(keys.prefix(30))
        let fresh = Array(keys.suffix(2))
        let cache = makeCache(maxConcurrentDecodes: 1)

        cache.prefetchDisplayImages(stale)
        cache.prefetchDisplayImages(fresh)
        XCTAssertEqual(cache.pendingPrefetchCount, 2)
        await cache.waitForPendingLoads()

        for key in fresh { XCTAssertNotNil(cache.cachedDisplayImage(key)) }
        let staleDecoded = stale.filter { cache.cachedDisplayImage($0) != nil }.count
        XCTAssertLessThanOrEqual(staleDecoded, 1, "at most the decode already running may finish")
        XCTAssertLessThanOrEqual(cache.decodesPerformed, 3)
    }

    func testPrefetchKeepsKeysStillWantedAndOnDemandSurvivesCancellation() async throws {
        let urls = try (0..<8).map { try png("k\($0)", width: 1200, height: 900) }
        let keys = urls.map { FrameImageKey(url: $0, version: 0) }
        let cache = makeCache(maxConcurrentDecodes: 1)

        cache.prefetchDisplayImages(Array(keys.prefix(6)))
        // An on-demand request joins prefetch #5 (promoting it), then the window moves away from it.
        let demanded = Task { await cache.displayImage(keys[5]) }
        await Task.yield()
        cache.prefetchDisplayImages([keys[4], keys[6], keys[7]])
        XCTAssertEqual(cache.loadsStarted, 8, "keys[4] was reused, not restarted")
        let image = await demanded.value
        XCTAssertNotNil(image, "an on-demand request is not cancelled by a prefetch change")
        await cache.waitForPendingLoads()
        for index in [4, 5, 6, 7] { XCTAssertNotNil(cache.cachedDisplayImage(keys[index]), "key \(index)") }
    }

    func testOnDemandRequestsOutrankPrefetches() async throws {
        let urls = try (0..<12).map { try png("o\($0)", width: 1600, height: 1200) }
        let keys = urls.map { FrameImageKey(url: $0, version: 0) }
        let cache = makeCache(maxConcurrentDecodes: 1)
        cache.prefetchDisplayImages(Array(keys.prefix(10)))
        let start = Date()
        _ = await cache.displayImage(keys[11])
        let onDemandTime = Date().timeIntervalSince(start)
        let prefetchedSoFar = keys.prefix(10).filter { cache.cachedDisplayImage($0) != nil }.count
        // With one slot, the on-demand load waits for at most the prefetch that was already running.
        XCTAssertLessThanOrEqual(prefetchedSoFar, 2, "on-demand took \(onDemandTime)s")
        await cache.waitForPendingLoads()
    }

    // MARK: Memory pressure

    func testMemoryPressureTrimsDisplayImages() async throws {
        let urls = try (0..<4).map { try png("m\($0)") }
        let cache = makeCache()
        let keys = urls.map { FrameImageKey(url: $0, version: 0) }
        for key in keys {
            _ = await cache.displayImage(key)
            _ = await cache.thumbnail(key)
        }
        XCTAssertEqual(cache.displayImageCount, 4)
        cache.handleMemoryPressure(.warning)
        XCTAssertEqual(cache.displayImageCount, 2)
        XCTAssertNotNil(cache.cachedDisplayImage(keys[3]), "most recent survive")
        XCTAssertEqual(cache.thumbnailCount, 4)
        cache.handleMemoryPressure(.critical)
        XCTAssertEqual(cache.displayImageCount, 0)
        XCTAssertEqual(cache.thumbnailCount, 2)
    }
}
