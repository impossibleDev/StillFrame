import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import FrameCache

/// Holds the first decode of chosen URLs on the decode thread until released.
private final class DecodeHold: @unchecked Sendable {
    private let lock = NSLock()
    private let release = DispatchSemaphore(value: 0)
    private var held: Set<URL>
    private var enteredURLs: [URL] = []

    init(_ urls: Set<URL>) { held = urls }

    func hook(_ url: URL) {
        lock.lock()
        let hold = held.remove(url) != nil
        if hold { enteredURLs.append(url) }
        lock.unlock()
        if hold { release.wait() }
    }

    var enteredCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return enteredURLs.count
    }

    func releaseOne() { release.signal() }
}

@MainActor
final class FrameCacheM3Tests: XCTestCase {
    private var directory: URL!

    override func setUp() async throws {
        directory = try TestImages.makeTempDirectory(name)
    }

    override func tearDown() async throws {
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    private func makeCache(
        thumbnailMaxPixel: Int = 320, displayMaxPixel: Int = 2560, thumbnailCountLimit: Int = 4000,
        maxConcurrentDecodes: Int = 4
    ) -> FrameImageCache {
        FrameImageCache(
            thumbnailMaxPixel: thumbnailMaxPixel, displayMaxPixel: displayMaxPixel, memoryLimitBytes: 1_500_000_000,
            thumbnailCountLimit: thumbnailCountLimit, thumbnailMemoryLimitBytes: .max,
            maxConcurrentDecodes: maxConcurrentDecodes, respondsToMemoryPressure: false
        )
    }

    private func frameURL(_ number: Int) -> URL {
        directory.appendingPathComponent(String(format: "frame_%04d.png", number))
    }

    /// Frame content `id` is 400 px wide and 100 + 20·id tall, so its thumbnail height identifies it.
    private func writeFrame(content id: Int, to url: URL) throws {
        try TestImages.write(
            TestImages.splitImage(width: 400, height: 100 + 20 * id, left: TestImages.red, right: TestImages.blue),
            to: url, type: .png)
    }

    private func thumbnailHeight(forContent id: Int) -> Int { (100 + 20 * id) * 320 / 400 }

    private func waitUntil(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !condition() {
            if Date() > deadline { XCTFail("timed out", file: file, line: line); return }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
    }

    // MARK: Exact keys and renumbering

    /// Six frames (frame N holds content N, version N).
    private func writeSixFrames() throws -> [FrameImageKey] {
        for number in 1...6 { try writeFrame(content: number, to: frameURL(number)) }
        return (1...6).map { FrameImageKey(url: frameURL($0), version: $0) }
    }

    /// A frame inserted at position 3 (content 7, version 7): files from 3 on are renamed one up and
    /// keep their unique versions, so every URL from 3 on now holds a different version than before.
    /// Returns the keys after the insert, in order.
    private func insertFrameAtThree() throws -> [FrameImageKey] {
        for number in stride(from: 6, through: 3, by: -1) {
            try FileManager.default.moveItem(at: frameURL(number), to: frameURL(number + 1))
        }
        try writeFrame(content: 7, to: frameURL(3))
        return [(1, 1), (2, 2), (3, 7), (4, 3), (5, 4), (6, 5), (7, 6)].map { FrameImageKey(url: frameURL($0.0), version: $0.1) }
    }

    private let contentsAfterInsert = [1, 2, 7, 3, 4, 5, 6]

    func testInsertRenumberingNeedsNoRedecodeOfUnaffectedFrames() async throws {
        let cache = makeCache()
        for key in try writeSixFrames() { _ = await cache.thumbnail(key) }
        XCTAssertEqual(cache.decodesPerformed, 6)

        let after = try insertFrameAtThree()
        for key in after.prefix(2) {
            let image = await cache.thumbnail(key)
            XCTAssertNotNil(image)
        }
        XCTAssertEqual(cache.decodesPerformed, 6, "frames before the insert point are not re-decoded")

        for (offset, key) in after.enumerated() {
            let imageResult = await cache.thumbnail(key)
            let image = try XCTUnwrap(imageResult)
            XCTAssertEqual(image.height, thumbnailHeight(forContent: contentsAfterInsert[offset]), "position \(offset + 1)")
        }
        XCTAssertEqual(cache.decodesPerformed, 6 + 5, "the new frame and the four renamed ones decode once")

        // Every new key is cached: no version ordering refuses (frame_0004, 3) after (frame_0004, 4).
        for key in after { XCTAssertNotNil(cache.cachedThumbnail(key)) }
        for key in after { _ = await cache.thumbnail(key) }
        XCTAssertEqual(cache.decodesPerformed, 6 + 5, "second pass: zero decodes")

        // Undo (delete the inserted frame, rename back): the original keys are all still cached.
        try FileManager.default.removeItem(at: frameURL(3))
        for number in 4...7 { try FileManager.default.moveItem(at: frameURL(number), to: frameURL(number - 1)) }
        for number in 1...6 {
            let image = await cache.thumbnail(FrameImageKey(url: frameURL(number), version: number))
            XCTAssertEqual(image?.height, thumbnailHeight(forContent: number))
        }
        XCTAssertEqual(cache.decodesPerformed, 6 + 5, "undo: zero decodes")
    }

    func testApplyMovesNeedsNoDecodeForRenamedFrames() async throws {
        let cache = makeCache()
        for key in try writeSixFrames() {
            _ = await cache.thumbnail(key)
            _ = await cache.displayImage(key)
        }
        XCTAssertEqual(cache.decodesPerformed, 12)
        let after = try insertFrameAtThree()
        let moves = (3...6).map { FrameImageMove(from: FrameImageKey(url: frameURL($0), version: $0), to: frameURL($0 + 1)) }
        cache.applyMoves(moves)

        for (offset, key) in after.enumerated() {
            let imageResult = await cache.thumbnail(key)
            let image = try XCTUnwrap(imageResult)
            XCTAssertEqual(image.height, thumbnailHeight(forContent: contentsAfterInsert[offset]))
            let display = await cache.displayImage(key)
            XCTAssertNotNil(display)
        }
        XCTAssertEqual(cache.decodesPerformed, 14, "only the inserted frame decodes (thumbnail + display)")
        // The pre-move keys of renamed frames are gone (their URL now holds other pixels).
        XCTAssertNil(cache.cachedThumbnail(FrameImageKey(url: frameURL(6), version: 6)))
        XCTAssertEqual(cache.thumbnailCount, 7)
        XCTAssertEqual(cache.indexedURLCount, 7)

        // Invalidating a destination URL drops its moved entry.
        cache.invalidate(url: frameURL(7))
        XCTAssertNil(cache.cachedThumbnail(after[6]))
        XCTAssertNil(cache.cachedDisplayImage(after[6]))
    }

    func testIndexDoesNotOutgrowCaches() async throws {
        let cache = makeCache(thumbnailCountLimit: 2)
        for number in 1...5 {
            try writeFrame(content: number, to: frameURL(number))
            _ = await cache.thumbnail(FrameImageKey(url: frameURL(number), version: number))
        }
        XCTAssertEqual(cache.thumbnailCount, 2)
        XCTAssertEqual(cache.indexedURLCount, 2)
    }

    // MARK: Invalidation while decoding

    func testInvalidateDuringDecodeNeverInsertsResult() async throws {
        let url = frameURL(1)
        try writeFrame(content: 1, to: url)
        let key = FrameImageKey(url: url, version: 1)
        let cache = makeCache()
        let hold = DecodeHold([url])
        cache.decodeHookForTesting = { hold.hook($0) }

        let first = Task { await cache.displayImage(key) }
        try await waitUntil { hold.enteredCount == 1 }
        cache.invalidate(url: url)
        hold.releaseOne()
        let firstImage = await first.value
        XCTAssertNotNil(firstImage, "the caller still gets its image")
        await cache.waitForPendingLoads()
        XCTAssertNil(cache.cachedDisplayImage(key), "a decode started before invalidate is never cached")
        XCTAssertEqual(cache.indexedURLCount, 0)
    }

    func testStaleDecodeFinishingLastDoesNotOverwriteFreshOne() async throws {
        let url = frameURL(1)
        try writeFrame(content: 1, to: url)
        let key = FrameImageKey(url: url, version: 1)
        let cache = makeCache()
        let hold = DecodeHold([url])
        cache.decodeHookForTesting = { hold.hook($0) }

        let stale = Task { await cache.thumbnail(key) }
        try await waitUntil { hold.enteredCount == 1 }
        // The file changes on disk without a version bump (external edit) → invalidate, ask again.
        cache.invalidate(url: url)
        try writeFrame(content: 4, to: url)
        let freshResult = await cache.thumbnail(key)
        let fresh = try XCTUnwrap(freshResult)
        XCTAssertEqual(fresh.height, thumbnailHeight(forContent: 4))
        XCTAssertTrue(cache.cachedThumbnail(key) === fresh)

        hold.releaseOne()
        _ = await stale.value
        await cache.waitForPendingLoads()
        XCTAssertTrue(cache.cachedThumbnail(key) === fresh, "the stale decode finished last but did not replace it")
        XCTAssertEqual(cache.loadsStarted, 2)
    }

    func testParameterChangeDuringDecodeNeverInsertsResult() async throws {
        let url = frameURL(1)
        try writeFrame(content: 1, to: url)
        let key = FrameImageKey(url: url, version: 1)
        let cache = makeCache()
        let hold = DecodeHold([url])
        cache.decodeHookForTesting = { hold.hook($0) }

        let pending = Task { await cache.displayImage(key) }
        try await waitUntil { hold.enteredCount == 1 }
        cache.targetColorSpace = CGColorSpace(name: CGColorSpace.displayP3)
        hold.releaseOne()
        _ = await pending.value
        await cache.waitForPendingLoads()
        XCTAssertNil(cache.cachedDisplayImage(key), "rendered for the old colour space: not cached")
    }

    // MARK: Target colour space

    func testTargetColorSpaceRendersDisplayImagesAndThumbnails() async throws {
        let url = frameURL(1)
        try writeFrame(content: 1, to: url)
        let key = FrameImageKey(url: url, version: 1)
        let cache = makeCache()
        let p3 = try XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3))
        cache.targetColorSpace = p3

        let displayResult = await cache.displayImage(key)
        let display = try XCTUnwrap(displayResult)
        let thumbResult = await cache.thumbnail(key)
        let thumb = try XCTUnwrap(thumbResult)
        for image in [display, thumb] {
            let space = try XCTUnwrap(image.colorSpace)
            XCTAssertTrue(CFEqual(space, p3), "\(String(describing: space.name))")
            XCTAssertEqual(image.byteOrderInfo, .order32Little)
            XCTAssertEqual(image.alphaInfo, .premultipliedFirst)
            XCTAssertEqual(image.bitsPerPixel, 32)
        }
        XCTAssertTrue(TestImages.isReddish(TestImages.pixel(of: display, x: 20, y: 20)))

        // The same space again (a different instance) keeps the caches.
        cache.targetColorSpace = CGColorSpace(name: CGColorSpace.displayP3)
        XCTAssertEqual(cache.displayImageCount, 1)
        XCTAssertEqual(cache.thumbnailCount, 1)

        // A different space clears both caches; new images come out in it.
        let linear = try XCTUnwrap(CGColorSpace(name: CGColorSpace.linearSRGB))
        cache.targetColorSpace = linear
        XCTAssertEqual(cache.displayImageCount, 0)
        XCTAssertEqual(cache.thumbnailCount, 0)
        XCTAssertEqual(cache.indexedURLCount, 0)
        let againResult = await cache.displayImage(key)
        let again = try XCTUnwrap(againResult)
        XCTAssertTrue(CFEqual(try XCTUnwrap(again.colorSpace), linear))

        // nil: display images keep the file's own space (sRGB here).
        cache.targetColorSpace = nil
        let ownResult = await cache.displayImage(key)
        let own = try XCTUnwrap(ownResult)
        XCTAssertEqual(own.colorSpace?.name, CGColorSpace.sRGB)
    }

    func testDisplayMaxPixelChangeClearsOnlyDisplayImages() async throws {
        let url = directory.appendingPathComponent("big.png")
        try TestImages.write(TestImages.splitImage(width: 2000, height: 1000, left: TestImages.red, right: TestImages.blue),
                             to: url, type: .png)
        let key = FrameImageKey(url: url, version: 0)
        let cache = makeCache(displayMaxPixel: 1600)
        let firstResult = await cache.displayImage(key)
        XCTAssertEqual(firstResult?.width, 1600)
        _ = await cache.thumbnail(key)

        cache.displayMaxPixel = 1600
        XCTAssertEqual(cache.displayImageCount, 1, "same value: nothing dropped")
        cache.displayMaxPixel = 800
        XCTAssertEqual(cache.displayImageCount, 0)
        XCTAssertEqual(cache.thumbnailCount, 1)
        let secondResult = await cache.displayImage(key)
        XCTAssertEqual(secondResult?.width, 800)
        XCTAssertEqual(secondResult?.height, 400)
        cache.displayMaxPixel = 0
        XCTAssertEqual(cache.displayMaxPixel, 1, "clamped")
    }

    // MARK: Embedded thumbnails

    private func heicWithEmbeddedThumbnail(_ name: String, width: Int, height: Int, orientation: Int? = nil) throws -> (URL, Int) {
        guard TestImages.canEncodeHEIC else { throw XCTSkip("HEIC encoding unavailable") }
        let url = directory.appendingPathComponent("\(name).heic")
        try TestImages.write(TestImages.busyImage(width: width, height: height), to: url, type: .heic,
                             orientation: orientation, quality: 0.8, embedThumbnail: true)
        guard let size = FrameDecoder.embeddedThumbnailSize(at: url) else {
            throw XCTSkip("ImageIO wrote no embedded HEIC thumbnail")
        }
        return (url, max(size.width, size.height))
    }

    private func fastest(_ runs: Int = 5, _ body: () -> Void) -> TimeInterval {
        (0..<runs).map { _ in
            let start = Date()
            body()
            return Date().timeIntervalSince(start)
        }.min() ?? 0
    }

    func testEmbeddedThumbnailFastPathAndFallback() throws {
        // Like an iPhone HEIC: 4032x3024 with an embedded thumbnail (ImageIO writes 320x240).
        let (url, embeddedSize) = try heicWithEmbeddedThumbnail("embedded", width: 4032, height: 3024)

        let fast = try XCTUnwrap(FrameDecoder.thumbnailDecode(at: url, maxPixel: embeddedSize))
        XCTAssertFalse(fast.fellBack)
        XCTAssertEqual(max(fast.image.width, fast.image.height), embeddedSize)
        XCTAssertEqual(fast.image.width * 3, fast.image.height * 4)

        let smaller = try XCTUnwrap(FrameDecoder.thumbnailDecode(at: url, maxPixel: embeddedSize / 2))
        XCTAssertFalse(smaller.fellBack, "an embedded thumbnail larger than needed is scaled down")
        XCTAssertEqual(smaller.image.width, embeddedSize / 2)

        let larger = try XCTUnwrap(FrameDecoder.thumbnailDecode(at: url, maxPixel: embeddedSize * 2))
        XCTAssertTrue(larger.fellBack, "embedded thumbnail smaller than thumbnailMaxPixel: full decode")
        XCTAssertEqual(larger.image.width, embeddedSize * 2)

        // The fast path really skips the full-image decode.
        let embeddedTime = fastest { _ = FrameDecoder.thumbnail(at: url, maxPixel: embeddedSize) }
        let fullTime = fastest { _ = FrameDecoder.displayImage(at: url, maxPixel: embeddedSize) }
        print("[FrameCache] 4032x3024 HEIC thumbnail: embedded \(Int(embeddedTime * 1000)) ms, full decode \(Int(fullTime * 1000)) ms")
        XCTAssertLessThan(embeddedTime, fullTime / 2)
    }

    func testEmbeddedThumbnailIsUsedByCacheAndOriented() async throws {
        guard TestImages.canEncodeHEIC else { throw XCTSkip("HEIC encoding unavailable") }
        let url = directory.appendingPathComponent("rotated.heic")
        try TestImages.write(TestImages.splitImage(width: 1600, height: 800, left: TestImages.red, right: TestImages.blue),
                             to: url, type: .heic, orientation: 6, quality: 0.9, embedThumbnail: true)
        let size = try XCTUnwrap(FrameDecoder.embeddedThumbnailSize(at: url), "no embedded thumbnail written")
        let embeddedSize = max(size.width, size.height)
        XCTAssertFalse(try XCTUnwrap(FrameDecoder.thumbnailDecode(at: url, maxPixel: embeddedSize)).fellBack)
        let cache = makeCache(thumbnailMaxPixel: embeddedSize)
        let imageResult = await cache.thumbnail(FrameImageKey(url: url, version: 0))
        let image = try XCTUnwrap(imageResult)
        // Orientation 6: displayed portrait, stored left half on top.
        XCTAssertEqual(image.height, embeddedSize)
        XCTAssertEqual(image.width, embeddedSize / 2)
        XCTAssertTrue(TestImages.isReddish(TestImages.pixel(of: image, x: image.width / 2, y: 5)))
        XCTAssertTrue(TestImages.isBluish(TestImages.pixel(of: image, x: image.width / 2, y: image.height - 5)))
    }

    func testFileWithoutEmbeddedThumbnailDecodesFullImage() throws {
        let url = frameURL(1)
        try writeFrame(content: 1, to: url)
        XCTAssertNil(FrameDecoder.embeddedThumbnailSize(at: url))
        let result = try XCTUnwrap(FrameDecoder.thumbnailDecode(at: url, maxPixel: 320))
        XCTAssertEqual(result.image.width, 320, "IfAbsent decodes from the image in one pass")
        XCTAssertFalse(result.fellBack)
    }

    func testSmallImageWithEmbeddedThumbnailIsNotUpscaled() throws {
        let (url, _) = try heicWithEmbeddedThumbnail("small", width: 200, height: 150)
        let result = try XCTUnwrap(FrameDecoder.thumbnailDecode(at: url, maxPixel: 320))
        XCTAssertEqual(result.image.width, 200, "full size when the image is smaller than maxPixel")
    }
}
