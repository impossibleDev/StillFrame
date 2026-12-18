import XCTest
@testable import Playback

final class PlaybackClockTests: XCTestCase {
    private let fractionalRates: [Double] = [23.976, 29.97, 59.94, 7.5, 12.5]

    func testEveryIntegerFPSBoundaryIsExact() {
        for fps in 1...60 {
            let clock = PlaybackClock(fps: Double(fps), frameCount: 100_000, startIndex: 0, loop: false)
            for step in 0..<(fps * 30) {
                let t = clock.presentationTime(ofStep: step)
                XCTAssertEqual(clock.step(atElapsed: t), step, "fps \(fps) step \(step) at its own time")
                if step > 0 {
                    XCTAssertEqual(clock.step(atElapsed: t.nextDown), step - 1, "fps \(fps) just before step \(step)")
                }
                XCTAssertEqual(clock.step(atElapsed: t + 0.5 / Double(fps)), step, "fps \(fps) mid-frame \(step)")
            }
        }
    }

    func testFractionalRatesBoundaries() {
        for fps in fractionalRates {
            let clock = PlaybackClock(fps: fps, frameCount: 100_000, startIndex: 0, loop: false)
            for step in 0..<Int(fps * 120) {
                let t = clock.presentationTime(ofStep: step)
                XCTAssertEqual(clock.step(atElapsed: t), step)
                if step > 0 { XCTAssertEqual(clock.step(atElapsed: t.nextDown), step - 1) }
            }
        }
    }

    func testPresentationTimeIsIndependentOfTickCounting() {
        let clock = PlaybackClock(fps: 24, frameCount: 20_000, startIndex: 0, loop: false)
        XCTAssertEqual(clock.presentationTime(ofStep: 0), 0)
        XCTAssertEqual(clock.presentationTime(ofStep: 24), 1)
        XCTAssertEqual(clock.presentationTime(ofStep: 14_400), 600)
        // Accumulating 1/24 14 400 times drifts; i / fps does not.
        var accumulated = 0.0
        for _ in 0..<14_400 { accumulated += 1.0 / 24 }
        XCTAssertNotEqual(accumulated, 600)
        XCTAssertEqual(clock.step(atElapsed: 600), 14_400)
    }

    /// 10 minutes of 24 fps sampled on a 120 Hz grid: every frame appears on exactly 5 refreshes.
    func testTenMinutesAt24FPSOn120HzHasNoDriftOrOffByOne() {
        let frames = 24 * 600
        let clock = PlaybackClock(fps: 24, frameCount: frames, startIndex: 0, loop: false)
        var counts = [Int](repeating: 0, count: frames)
        var finishedAtTick: Int?
        var previous = -1
        for tick in 0... {
            // Refresh k is at k/120 (computed, not accumulated); a frame due within 1/4 refresh shows on it.
            let time = Double(tick) / 120 + 0.25 / 120
            guard let index = clock.frameIndex(atElapsed: time) else {
                finishedAtTick = tick
                break
            }
            XCTAssertGreaterThanOrEqual(index, previous)
            XCTAssertLessThanOrEqual(index - previous, 1, "no frame skipped at tick \(tick)")
            previous = index
            counts[index] += 1
        }
        XCTAssertEqual(finishedAtTick, frames * 5)
        XCTAssertEqual(Set(counts), [5])
    }

    func testTwentyFourFPSOn60HzAlternatesThreeTwo() {
        let clock = PlaybackClock(fps: 24, frameCount: 24 * 600, startIndex: 0, loop: false)
        var counts = [Int](repeating: 0, count: 24 * 600)
        for tick in 0..<(60 * 600) {
            counts[clock.frameIndex(atElapsed: Double(tick) / 60 + 0.25 / 60)!] += 1
        }
        for (index, count) in counts.enumerated() {
            XCTAssertEqual(count, index.isMultiple(of: 2) ? 3 : 2, "frame \(index)")
        }
    }

    func testRateHoldPatternsForAllIntegerFPSAt120Hz() {
        // Over 10 s every frame is held floor or ceil of 120/fps refreshes, and the total matches exactly.
        for fps in 1...60 {
            let frameCount = fps * 10
            let clock = PlaybackClock(fps: Double(fps), frameCount: frameCount, startIndex: 0, loop: false)
            var counts = [Int](repeating: 0, count: frameCount)
            var tick = 0
            while let index = clock.frameIndex(atElapsed: Double(tick) / 120 + 0.25 / 120) {
                counts[index] += 1
                tick += 1
            }
            XCTAssertEqual(tick, 1200, "fps \(fps): 10 s = 1200 refreshes")
            let low = 120 / fps, high = (120 + fps - 1) / fps
            XCTAssertTrue(counts.allSatisfy { $0 == low || $0 == high }, "fps \(fps): \(Set(counts))")
        }
    }

    func testNonLoopingFromMiddleEndsAfterLastFrame() {
        let clock = PlaybackClock(fps: 10, frameCount: 10, startIndex: 7, loop: false)
        XCTAssertEqual(clock.frameIndex(atElapsed: 0), 7)
        XCTAssertEqual(clock.frameIndex(atElapsed: 0.1), 8)
        XCTAssertEqual(clock.frameIndex(atElapsed: 0.25), 9)
        XCTAssertEqual(clock.frameIndex(atElapsed: 0.3.nextDown), 9, "last frame gets its full duration")
        XCTAssertNil(clock.frameIndex(atElapsed: 0.3))
        XCTAssertNil(clock.frameIndex(atElapsed: 1e9))
        XCTAssertEqual(clock.stepCount, 3)
        XCTAssertEqual(clock.duration ?? -1, 0.3, accuracy: 1e-12)
    }

    func testLoopWrapsFromLastFrameToFrameZero() {
        let clock = PlaybackClock(fps: 12, frameCount: 5, startIndex: 3, loop: true)
        let indices = (0..<12).map { clock.index(ofStep: $0) }
        XCTAssertEqual(indices, [3, 4, 0, 1, 2, 3, 4, 0, 1, 2, 3, 4])
        XCTAssertNil(clock.stepCount)
        XCTAssertNil(clock.duration)
        // Far into a loop: still exact.
        let far = clock.step(atElapsed: 3600)
        XCTAssertEqual(far, 3600 * 12)
        XCTAssertEqual(clock.frameIndex(atElapsed: 3600), (3 + 3600 * 12) % 5)
    }

    func testEveryStartIndexLoopAndNoLoop() {
        for frameCount in 1...12 {
            for start in 0..<frameCount {
                for fps in [1.0, 12, 24, 60] {
                    let noLoop = PlaybackClock(fps: fps, frameCount: frameCount, startIndex: start, loop: false)
                    let looped = PlaybackClock(fps: fps, frameCount: frameCount, startIndex: start, loop: true)
                    for step in 0..<(frameCount * 3) {
                        let t = noLoop.presentationTime(ofStep: step) + 0.1 / fps
                        let expected = start + step < frameCount ? start + step : nil
                        XCTAssertEqual(noLoop.frameIndex(atElapsed: t), expected)
                        XCTAssertEqual(looped.frameIndex(atElapsed: t), (start + step) % frameCount)
                    }
                }
            }
        }
    }

    func testClampingAndDegenerateInputs() {
        XCTAssertEqual(PlaybackClock(fps: 0, frameCount: 3, startIndex: 0, loop: false).fps, 1)
        XCTAssertEqual(PlaybackClock(fps: 240, frameCount: 3, startIndex: 0, loop: false).fps, 60)
        XCTAssertEqual(PlaybackClock(fps: .nan, frameCount: 3, startIndex: 0, loop: false).fps, 12)
        XCTAssertEqual(PlaybackClock(fps: 12, frameCount: 3, startIndex: 9, loop: false).startIndex, 2)
        XCTAssertEqual(PlaybackClock(fps: 12, frameCount: 3, startIndex: -4, loop: false).startIndex, 0)
        let empty = PlaybackClock(fps: 12, frameCount: 0, startIndex: 0, loop: true)
        XCTAssertNil(empty.frameIndex(atElapsed: 0))
        let clock = PlaybackClock(fps: 12, frameCount: 3, startIndex: 0, loop: false)
        XCTAssertEqual(clock.frameIndex(atElapsed: -1), 0, "before start: first frame")
        XCTAssertEqual(clock.frameIndex(atElapsed: .nan), 0)
        XCTAssertNil(clock.frameIndex(atElapsed: .infinity))
    }

    func testOptionsDefaultsCodableAndLiveStart() throws {
        let defaults = PlaybackOptions()
        XCTAssertEqual(defaults.fps, 12)
        XCTAssertFalse(defaults.loop)
        XCTAssertEqual(defaults.stopBehavior, .returnToStart)
        XCTAssertEqual(defaults.liveStart, .lastFrames)
        XCTAssertEqual(defaults.liveStartFrameCount, 24)
        XCTAssertEqual(PlaybackOptions(fps: 100).fps, 60)

        let custom = PlaybackOptions(fps: 24, loop: true, stopBehavior: .stayOnCurrent, liveStart: .fromFirstFrame, liveStartFrameCount: 8)
        let decoded = try JSONDecoder().decode(PlaybackOptions.self, from: JSONEncoder().encode(custom))
        XCTAssertEqual(decoded, custom)
        let partial = try JSONDecoder().decode(PlaybackOptions.self, from: Data(#"{"fps": 8, "stopBehavior": "bogus"}"#.utf8))
        XCTAssertEqual(partial, PlaybackOptions(fps: 8))

        XCTAssertEqual(PlaybackOptions().liveStartIndex(frameCount: 100), 76)
        XCTAssertEqual(PlaybackOptions().liveStartIndex(frameCount: 10), 0)
        XCTAssertEqual(PlaybackOptions(liveStart: .fromFirstFrame).liveStartIndex(frameCount: 100), 0)
        XCTAssertNil(PlaybackOptions().liveStartIndex(frameCount: 0))
    }
}
