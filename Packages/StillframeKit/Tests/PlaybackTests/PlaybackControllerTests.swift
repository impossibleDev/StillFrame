import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import FrameCache
@testable import Playback

/// Display refreshes on demand: refresh k is at `origin + k * interval` (computed, never accumulated).
@MainActor final class ManualTickDriver: PlaybackTickDriver {
    private var handler: (@MainActor (PlaybackTick) -> Void)?
    private(set) var startCount = 0
    private(set) var stopCount = 0
    private(set) var tickCount = 0
    let interval: Double
    let origin: Double

    init(hz: Double, origin: Double = 1000) {
        interval = 1 / hz
        self.origin = origin
    }

    var isRunning: Bool { handler != nil }

    func start(_ handler: @escaping @MainActor (PlaybackTick) -> Void) {
        self.handler = handler
        startCount += 1
    }

    func stop() {
        handler = nil
        stopCount += 1
    }

    /// Delivers the next refresh; `jitter` shifts both timestamps (seconds).
    func tick(jitter: Double = 0) {
        tickCount += 1
        let target = origin + Double(tickCount) * interval + jitter
        handler?(PlaybackTick(timestamp: target - interval, targetTimestamp: target))
    }

    func tick(_ count: Int) {
        for _ in 0..<count { tick() }
    }
}

/// Holds the first decode of chosen URLs on the decode thread until released.
final class DecodeHold: @unchecked Sendable {
    private let lock = NSLock()
    private let semaphore = DispatchSemaphore(value: 0)
    private var held: Set<URL>
    private var entered = 0

    init(_ urls: Set<URL>) { held = urls }

    func hook(_ url: URL) {
        lock.lock()
        let hold = held.remove(url) != nil
        if hold { entered += 1 }
        lock.unlock()
        if hold { semaphore.wait() }
    }

    var enteredCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return entered
    }

    func release() { semaphore.signal() }
}

@MainActor
final class PlaybackControllerTests: XCTestCase {
    private var directory: URL!

    override func setUp() async throws {
        let safe = name.replacingOccurrences(of: "[^A-Za-z0-9]", with: "", options: .regularExpression)
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PlaybackTests-\(safe)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    private func makeCache(maxConcurrentDecodes: Int = 4) -> FrameImageCache {
        FrameImageCache(thumbnailMaxPixel: 64, displayMaxPixel: 256, memoryLimitBytes: 1_500_000_000,
                        maxConcurrentDecodes: maxConcurrentDecodes, respondsToMemoryPressure: false)
    }

    private func writePNG(_ name: String, width: Int = 64, height: Int = 48) throws -> URL {
        let url = directory.appendingPathComponent("\(name).png")
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.8, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return url
    }

    /// `count` keys. Exact keys make one file under many versions a valid take of distinct frames.
    private func makeKeys(_ count: Int, files: Int = 1) throws -> [FrameImageKey] {
        let urls = try (0..<files).map { try writePNG("f\($0)") }
        return (0..<count).map { FrameImageKey(url: urls[$0 % files], version: $0) }
    }

    private func decodeAll(_ keys: [FrameImageKey], in cache: FrameImageCache) async {
        for key in keys { _ = await cache.displayImage(key) }
    }

    private final class Recorder {
        var frames: [(index: Int, hasImage: Bool)] = []
        var finished: [Int] = []
        var shownIndices: [Int] { frames.map(\.index) }
    }

    private func attach(_ controller: PlaybackController) -> Recorder {
        let recorder = Recorder()
        controller.onFrame = { recorder.frames.append(($0, $1 != nil)) }
        controller.onFinish = { recorder.finished.append($0) }
        return recorder
    }

    private func waitUntil(timeout: TimeInterval = 5, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { XCTFail("timed out"); return }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
    }

    // MARK: Cadence

    func testTwentyFourFPSOn120HzHoldsEveryFrameFiveRefreshesWithJitter() async throws {
        let cache = makeCache()
        let keys = try makeKeys(600)
        await decodeAll(keys, in: cache)
        let controller = PlaybackController(cache: cache, prebufferTimeout: 0.3)
        let recorder = attach(controller)
        let driver = ManualTickDriver(hz: 120)
        controller.play(keys: keys, from: 0, options: PlaybackOptions(fps: 24), driver: driver)
        XCTAssertEqual(driver.startCount, 1, "all cached: starts without waiting")

        var refreshesPerIndex = [Int](repeating: 0, count: keys.count)
        var seed: UInt64 = 42
        while controller.isPlaying {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            let jitter = (Double(seed >> 40) / Double(1 << 24) - 0.5) * 0.001   // ±0.5 ms
            driver.tick(jitter: jitter)
            if let index = controller.currentIndex { refreshesPerIndex[index] += 1 }
            XCTAssertLessThan(driver.tickCount, 4000)
        }
        XCTAssertEqual(Set(refreshesPerIndex), [5])
        XCTAssertEqual(driver.tickCount, 600 * 5 + 1, "finishes on the refresh after the last frame's 5")
        XCTAssertEqual(recorder.shownIndices, Array(0..<600))
        XCTAssertTrue(recorder.frames.allSatisfy(\.hasImage))
        XCTAssertEqual(controller.stats, PlaybackStats(framesShown: 600, framesLate: 0, maxLatenessMs: 0, framesSkipped: 0))
        XCTAssertEqual(recorder.finished, [0])
        XCTAssertEqual(driver.stopCount, 1)
    }

    func testTwentyFourFPSOn60HzAlternatesThreeTwo() async throws {
        let cache = makeCache()
        let keys = try makeKeys(48)
        await decodeAll(keys, in: cache)
        let controller = PlaybackController(cache: cache, prebufferTimeout: 0.3)
        let driver = ManualTickDriver(hz: 60)
        controller.play(keys: keys, from: 0, options: PlaybackOptions(fps: 24), driver: driver)
        var counts = [Int](repeating: 0, count: keys.count)
        while controller.isPlaying {
            driver.tick()
            if let index = controller.currentIndex { counts[index] += 1 }
        }
        XCTAssertEqual(counts, (0..<48).map { $0.isMultiple(of: 2) ? 3 : 2 })
    }

    func testFPSAboveRefreshRateCountsSkippedFramesNotLate() async throws {
        let cache = makeCache()
        let keys = try makeKeys(60)
        await decodeAll(keys, in: cache)
        let controller = PlaybackController(cache: cache, prebufferTimeout: 0.3)
        let recorder = attach(controller)
        let driver = ManualTickDriver(hz: 30)
        controller.play(keys: keys, from: 0, options: PlaybackOptions(fps: 60), driver: driver)
        while controller.isPlaying { driver.tick() }
        XCTAssertEqual(recorder.shownIndices, Array(stride(from: 0, to: 60, by: 2)))
        XCTAssertEqual(controller.stats.framesSkipped, 29)
        XCTAssertEqual(controller.stats.framesLate, 0)
    }

    // MARK: End, loop, stop

    func testNonLoopingEndCallsOnFinishPerStopBehavior() async throws {
        let cache = makeCache()
        let keys = try makeKeys(10)
        await decodeAll(keys, in: cache)
        for (behavior, expected) in [(PlaybackStopBehavior.returnToStart, 6), (.stayOnCurrent, 9)] {
            let controller = PlaybackController(cache: cache, prebufferTimeout: 0.3)
            let recorder = attach(controller)
            let driver = ManualTickDriver(hz: 120)
            controller.play(keys: keys, from: 6, options: PlaybackOptions(fps: 12, stopBehavior: behavior), driver: driver)
            XCTAssertEqual(controller.startIndex, 6)
            XCTAssertEqual(controller.currentIndex, 6)
            driver.tick(40)   // 4 frames x 10 refreshes
            XCTAssertTrue(controller.isPlaying, "the last frame gets its full duration")
            XCTAssertEqual(controller.currentIndex, 9)
            XCTAssertTrue(recorder.finished.isEmpty)
            driver.tick()
            XCTAssertFalse(controller.isPlaying)
            XCTAssertEqual(recorder.finished, [expected])
            XCTAssertEqual(recorder.shownIndices, [6, 7, 8, 9])
            XCTAssertNil(controller.currentIndex)
            XCTAssertNil(controller.startIndex)
            XCTAssertFalse(driver.isRunning)
            XCTAssertNil(controller.stop(), "already stopped")
            driver.tick(10)
            XCTAssertEqual(recorder.finished.count, 1, "onFinish once")
        }
    }

    func testLoopWrapsToFrameZeroAndStopReturnsPerBehavior() async throws {
        let cache = makeCache()
        let keys = try makeKeys(5)
        await decodeAll(keys, in: cache)
        let controller = PlaybackController(cache: cache, prebufferTimeout: 0.3)
        let recorder = attach(controller)
        let driver = ManualTickDriver(hz: 120)
        controller.play(keys: keys, from: 3, options: PlaybackOptions(fps: 12, loop: true), driver: driver)
        driver.tick(10 * 12 + 1)
        XCTAssertEqual(recorder.shownIndices, [3, 4, 0, 1, 2, 3, 4, 0, 1, 2, 3, 4, 0])
        XCTAssertTrue(controller.isPlaying)
        XCTAssertTrue(recorder.finished.isEmpty)
        XCTAssertEqual(controller.stop(), 3, "returnToStart")
        XCTAssertFalse(controller.isPlaying)
        XCTAssertFalse(driver.isRunning)
        XCTAssertTrue(recorder.finished.isEmpty, "stop() does not call onFinish")

        let second = ManualTickDriver(hz: 120)
        controller.play(keys: keys, from: 3, options: PlaybackOptions(fps: 12, loop: true, stopBehavior: .stayOnCurrent), driver: second)
        second.tick(31)   // steps 0,1,2,3 → indices 3,4,0,1
        XCTAssertEqual(controller.currentIndex, 1)
        XCTAssertEqual(controller.stop(), 1, "stayOnCurrent")
    }

    func testPlayWhilePlayingRestartsWithoutFinish() async throws {
        let cache = makeCache()
        let keys = try makeKeys(6)
        await decodeAll(keys, in: cache)
        let controller = PlaybackController(cache: cache, prebufferTimeout: 0.3)
        let recorder = attach(controller)
        let first = ManualTickDriver(hz: 60)
        controller.play(keys: keys, from: 0, options: PlaybackOptions(fps: 12), driver: first)
        first.tick(6)
        let second = ManualTickDriver(hz: 60)
        controller.play(keys: keys, from: 4, options: PlaybackOptions(fps: 12), driver: second)
        XCTAssertFalse(first.isRunning)
        first.tick(100)
        second.tick()
        XCTAssertEqual(controller.currentIndex, 4)
        XCTAssertTrue(recorder.finished.isEmpty)
    }

    func testEmptyKeysDoNothing() {
        let controller = PlaybackController(cache: makeCache(), prebufferTimeout: 0.3)
        let driver = ManualTickDriver(hz: 60)
        controller.play(keys: [], from: 0, options: PlaybackOptions(), driver: driver)
        XCTAssertFalse(controller.isPlaying)
        XCTAssertEqual(driver.startCount, 0)
        XCTAssertNil(controller.stop())
    }

    // MARK: Live option changes

    func testFPSChangeMidPlayReanchorsOnCurrentFrame() async throws {
        let cache = makeCache()
        let keys = try makeKeys(40)
        await decodeAll(keys, in: cache)
        let controller = PlaybackController(cache: cache, prebufferTimeout: 0.3)
        let driver = ManualTickDriver(hz: 120)
        controller.play(keys: keys, from: 0, options: PlaybackOptions(fps: 24), driver: driver)
        driver.tick(12)                         // refreshes 1-12: frames 0,0,0,0,0,1,1,1,1,1,2,2
        XCTAssertEqual(controller.currentIndex, 2)
        controller.update(options: PlaybackOptions(fps: 12))
        // Frame 2 keeps its onset (refresh 11) and now lasts 10 refreshes: 11...20.
        var trace: [Int] = []
        for _ in 0..<30 {
            driver.tick()
            trace.append(controller.currentIndex ?? -1)
        }
        XCTAssertEqual(trace, [Int](repeating: 2, count: 8) + [Int](repeating: 3, count: 10)
                       + [Int](repeating: 4, count: 10) + [5, 5])
        XCTAssertEqual(controller.options.fps, 12)
        XCTAssertEqual(controller.startIndex, 0, "the start frame is unchanged")
        XCTAssertEqual(controller.stop(), 0)
    }

    func testLoopToggledLive() async throws {
        let cache = makeCache()
        let keys = try makeKeys(4)
        await decodeAll(keys, in: cache)
        let controller = PlaybackController(cache: cache, prebufferTimeout: 0.3)
        let recorder = attach(controller)
        let driver = ManualTickDriver(hz: 120)
        controller.play(keys: keys, from: 0, options: PlaybackOptions(fps: 12), driver: driver)
        driver.tick(25)                        // index 2
        controller.update(options: PlaybackOptions(fps: 12, loop: true))
        driver.tick(40)
        XCTAssertTrue(controller.isPlaying, "looping now: no end")
        XCTAssertEqual(recorder.shownIndices, [0, 1, 2, 3, 0, 1, 2])
        controller.update(options: PlaybackOptions(fps: 12, loop: false))
        driver.tick(40)
        XCTAssertFalse(controller.isPlaying)
        XCTAssertEqual(recorder.shownIndices, [0, 1, 2, 3, 0, 1, 2, 3])
        XCTAssertEqual(recorder.finished, [0])
    }

    // MARK: Late frames

    func testLateFrameHoldsPreviousImageKeepsClockAndArrivesLate() async throws {
        let cache = makeCache()
        let urls = try (0..<10).map { try writePNG("late\($0)") }
        let keys = urls.map { FrameImageKey(url: $0, version: 1) }
        let hold = DecodeHold([urls[3]])
        addTeardownBlock { hold.release() }    // never leave a decode thread blocked
        cache.decodeHookForTesting = { hold.hook($0) }
        for (offset, key) in keys.enumerated() where offset != 3 { _ = await cache.displayImage(key) }

        let controller = PlaybackController(cache: cache, prebufferTimeout: 0.05)
        let recorder = attach(controller)
        let driver = ManualTickDriver(hz: 120)
        controller.play(keys: keys, from: 0, options: PlaybackOptions(fps: 12), driver: driver)
        XCTAssertEqual(driver.startCount, 0, "pre-buffering: frame 3 is not decoded")
        await controller.waitForPrebuffer()
        XCTAssertEqual(driver.startCount, 1, "the pre-buffer wait is bounded")
        try await waitUntil { hold.enteredCount == 1 }

        driver.tick(30)                        // frames 0, 1, 2
        driver.tick()                          // frame 3 due: not decoded
        XCTAssertEqual(controller.currentIndex, 3)
        XCTAssertEqual(recorder.frames.last?.index, 3)
        XCTAssertEqual(recorder.frames.last?.hasImage, false, "nil image: keep the previous one up")
        XCTAssertEqual(controller.stats.framesLate, 1)
        driver.tick(3)
        XCTAssertEqual(recorder.frames.count, 4, "no repeated callbacks while waiting")

        hold.release()
        try await waitUntil { cache.cachedDisplayImage(keys[3]) != nil }
        driver.tick()                          // 5th refresh of frame 3
        XCTAssertEqual(recorder.frames.last?.index, 3)
        XCTAssertEqual(recorder.frames.last?.hasImage, true, "the late image is delivered while still current")
        XCTAssertEqual(controller.stats.maxLatenessMs, 4000.0 / 120, accuracy: 0.01)

        driver.tick(10)
        XCTAssertEqual(controller.currentIndex, 4, "the clock never stalled")
        XCTAssertEqual(controller.stats.framesLate, 1)
        XCTAssertEqual(controller.stats.framesShown, 5)
        controller.stop()
    }

    func testMissingFrameIsSkippedWithoutStalling() async throws {
        let cache = makeCache()
        var keys = try makeKeys(6)
        keys[2] = FrameImageKey(url: directory.appendingPathComponent("missing.heic"), version: 99)
        await decodeAll(keys, in: cache)
        let controller = PlaybackController(cache: cache, prebufferTimeout: 0.3)
        let recorder = attach(controller)
        let driver = ManualTickDriver(hz: 60)
        controller.play(keys: keys, from: 0, options: PlaybackOptions(fps: 12), driver: driver)
        await controller.waitForPrebuffer()
        while controller.isPlaying { driver.tick() }
        XCTAssertEqual(recorder.shownIndices, [0, 1, 2, 3, 4, 5])
        XCTAssertEqual(recorder.frames.map(\.hasImage), [true, true, false, true, true, true])
        XCTAssertEqual(controller.stats.framesLate, 1)
        XCTAssertEqual(controller.stats.framesShown, 5)
        XCTAssertEqual(controller.stats.maxLatenessMs, 1000.0 / 12, accuracy: 0.01, "held for its whole duration")
        XCTAssertEqual(driver.tickCount, 31)
    }

    // MARK: Pre-buffer and look-ahead

    func testPrebufferDecodesFirstFramesBeforeStarting() async throws {
        let cache = makeCache()
        let keys = try makeKeys(100, files: 4)
        let controller = PlaybackController(cache: cache, prebufferTimeout: 5)
        let driver = ManualTickDriver(hz: 120)
        controller.play(keys: keys, from: 10, options: PlaybackOptions(fps: 12), driver: driver)
        XCTAssertTrue(controller.isPlaying)
        XCTAssertEqual(driver.startCount, 0)
        await controller.waitForPrebuffer()
        XCTAssertEqual(driver.startCount, 1)
        let window = PlaybackController.windowLength(fps: 12, frameCount: 100)
        XCTAssertEqual(window, 18)
        for key in keys[10..<(10 + window)] { XCTAssertNotNil(cache.cachedDisplayImage(key)) }
        driver.tick(10 * window)
        XCTAssertEqual(controller.stats.framesLate, 0)
        controller.stop()
    }

    func testStopDuringPrebufferNeverStartsTheClock() async throws {
        let cache = makeCache()
        let keys = try makeKeys(30, files: 2)
        let controller = PlaybackController(cache: cache, prebufferTimeout: 5)
        let recorder = attach(controller)
        let driver = ManualTickDriver(hz: 120)
        controller.play(keys: keys, from: 5, options: PlaybackOptions(fps: 12), driver: driver)
        XCTAssertEqual(controller.stop(), 5)
        await controller.waitForPrebuffer()
        XCTAssertEqual(driver.startCount, 0)
        XCTAssertTrue(recorder.frames.isEmpty)
        XCTAssertFalse(controller.isPlaying)
    }

    func testLookAheadWindowSlidesWithPlayhead() async throws {
        let cache = makeCache()
        let keys = try makeKeys(120, files: 3)
        let controller = PlaybackController(cache: cache, prebufferTimeout: 5)
        let driver = ManualTickDriver(hz: 120)
        controller.play(keys: keys, from: 0, options: PlaybackOptions(fps: 12, loop: true), driver: driver)
        await controller.waitForPrebuffer()
        let window = PlaybackController.windowLength(fps: 12, frameCount: keys.count)
        XCTAssertNil(cache.cachedDisplayImage(keys[window]), "nothing beyond the window yet")

        // One frame at a time, letting the look-ahead decodes land in between (as in real time).
        driver.tick()                          // step 0
        for _ in 0..<40 {
            await cache.waitForPendingLoads()
            driver.tick(10)
        }
        XCTAssertEqual(controller.currentIndex, 40)
        await cache.waitForPendingLoads()
        for key in keys[40..<(40 + window)] { XCTAssertNotNil(cache.cachedDisplayImage(key)) }
        XCTAssertNil(cache.cachedDisplayImage(keys[40 + window + 1]))
        XCTAssertEqual(controller.stats.framesLate, 0)

        // Near the end of a loop the window wraps to the start.
        for _ in 0..<70 {                      // to step 110
            driver.tick(10)
            await cache.waitForPendingLoads()
        }
        XCTAssertEqual(controller.currentIndex, 110)
        for index in [115, 119, 0, 1, 2] { XCTAssertNotNil(cache.cachedDisplayImage(keys[index]), "index \(index)") }
        controller.stop()
        XCTAssertEqual(cache.pendingPrefetchCount, 0, "stop cancels the look-ahead")
    }

    func testWindowLength() {
        XCTAssertEqual(PlaybackController.windowLength(fps: 1, frameCount: 100), 8)
        XCTAssertEqual(PlaybackController.windowLength(fps: 12, frameCount: 100), 18)
        XCTAssertEqual(PlaybackController.windowLength(fps: 24, frameCount: 100), 36)
        XCTAssertEqual(PlaybackController.windowLength(fps: 60, frameCount: 100), 90)
        XCTAssertEqual(PlaybackController.windowLength(fps: 24, frameCount: 5), 5)
    }
}
