import Foundation

/// Pure, testable timing: frame i is shown at t = i / fps after start (never by counting ticks).
///
/// A *step* counts frames from the start of playback: step 0 shows `startIndex`, step n is due at
/// `presentationTime(ofStep: n) = n / fps`. Looping wraps from the last frame to frame 0 of the
/// range (the whole take); without looping, playback ends once the last frame has had its full
/// duration.
public struct PlaybackClock: Sendable, Equatable {
    public let fps: Double
    public let frameCount: Int
    public let startIndex: Int
    public let loop: Bool

    /// `fps` is clamped to 1...60, `startIndex` to the frames.
    public init(fps: Double, frameCount: Int, startIndex: Int, loop: Bool) {
        self.fps = PlaybackOptions.clampedFPS(fps)
        self.frameCount = max(0, frameCount)
        self.startIndex = min(max(0, startIndex), max(0, frameCount - 1))
        self.loop = loop
    }

    /// nil = playback finished (non-looping, past the last frame) or there are no frames.
    public func frameIndex(atElapsed seconds: Double) -> Int? {
        index(ofStep: step(atElapsed: seconds))
    }

    public func presentationTime(ofStep step: Int) -> Double {
        Double(step) / fps
    }

    /// The step due at `seconds` after start: the largest n with `presentationTime(ofStep: n) <= seconds`
    /// (exact at frame boundaries, whatever the floating-point rounding of `seconds * fps`).
    public func step(atElapsed seconds: Double) -> Int {
        guard seconds > 0 else { return 0 }   // also NaN
        let scaled = min(seconds * fps, 1e15)    // also +infinity
        var step = Int(scaled.rounded(.down))
        if presentationTime(ofStep: step + 1) <= seconds {
            step += 1
        } else if step > 0, presentationTime(ofStep: step) > seconds {
            step -= 1
        }
        return step
    }

    /// The frame shown at `step`, nil when non-looping playback is past the end.
    public func index(ofStep step: Int) -> Int? {
        guard frameCount > 0, step >= 0 else { return nil }
        let raw = startIndex + step
        if loop { return raw % frameCount }
        return raw < frameCount ? raw : nil
    }

    /// Steps until non-looping playback ends (nil when looping).
    public var stepCount: Int? {
        loop ? nil : frameCount - startIndex
    }

    /// Seconds from start until non-looping playback ends (nil when looping).
    public var duration: Double? {
        stepCount.map { presentationTime(ofStep: $0) }
    }
}
