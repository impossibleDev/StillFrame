import Foundation

public enum PlaybackStopBehavior: String, Codable, Sendable, CaseIterable {
    /// Stopping (or reaching the end) selects the frame playback started from.
    case returnToStart
    /// Stopping (or reaching the end) selects the frame on screen.
    case stayOnCurrent
}

/// What Space does when the live slot is selected.
public enum PlaybackLiveStart: String, Codable, Sendable, CaseIterable {
    /// Play the whole take from frame 0.
    case fromFirstFrame
    /// Play the last `liveStartFrameCount` frames (a quick check of the latest captures).
    case lastFrames
}

public struct PlaybackOptions: Codable, Sendable, Hashable {
    public static let fpsRange: ClosedRange<Double> = 1...60

    /// Frames per second, 1...60 (clamped where used). Default 12.
    public var fps: Double
    public var loop: Bool
    public var stopBehavior: PlaybackStopBehavior
    public var liveStart: PlaybackLiveStart
    /// Frames played when `liveStart == .lastFrames`. Default 24.
    public var liveStartFrameCount: Int

    public init(
        fps: Double = 12,
        loop: Bool = false,
        stopBehavior: PlaybackStopBehavior = .returnToStart,
        liveStart: PlaybackLiveStart = .lastFrames,
        liveStartFrameCount: Int = 24
    ) {
        self.fps = Self.clampedFPS(fps)
        self.loop = loop
        self.stopBehavior = stopBehavior
        self.liveStart = liveStart
        self.liveStartFrameCount = max(1, liveStartFrameCount)
    }

    /// `fps` limited to `fpsRange` (non-finite values become the default, 12).
    public var clampedFPS: Double { Self.clampedFPS(fps) }

    public static func clampedFPS(_ fps: Double) -> Double {
        guard fps.isFinite else { return 12 }
        return min(max(fps, fpsRange.lowerBound), fpsRange.upperBound)
    }

    /// Index Space plays from when the live slot is selected, for a take of `frameCount` frames
    /// (nil if the take is empty).
    public func liveStartIndex(frameCount: Int) -> Int? {
        guard frameCount > 0 else { return nil }
        switch liveStart {
        case .fromFirstFrame: return 0
        case .lastFrames: return max(0, frameCount - max(1, liveStartFrameCount))
        }
    }

    private enum CodingKeys: String, CodingKey {
        case fps, loop, stopBehavior, liveStart, liveStartFrameCount
    }

    /// Missing keys and unknown enum values fall back to the defaults.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = PlaybackOptions()
        func value<T: Decodable>(_ type: T.Type, _ key: CodingKeys) -> T? {
            (try? container.decodeIfPresent(type, forKey: key)) ?? nil
        }
        self.init(
            fps: value(Double.self, .fps) ?? defaults.fps,
            loop: value(Bool.self, .loop) ?? defaults.loop,
            stopBehavior: value(PlaybackStopBehavior.self, .stopBehavior) ?? defaults.stopBehavior,
            liveStart: value(PlaybackLiveStart.self, .liveStart) ?? defaults.liveStart,
            liveStartFrameCount: value(Int.self, .liveStartFrameCount) ?? defaults.liveStartFrameCount
        )
    }
}

public struct PlaybackStats: Sendable, Equatable {
    /// Frames whose image was handed to `onFrame` (on time or late).
    public var framesShown: Int
    /// Frames whose image was not decoded at their due time (the previous image was held).
    public var framesLate: Int
    /// Largest delay of a late frame: from its due time until its image arrived or the next frame
    /// replaced it, in milliseconds.
    public var maxLatenessMs: Double
    /// Frames never due on any display refresh (the main thread stalled past a whole frame, or fps
    /// is above the display rate). Not counted as late.
    public var framesSkipped: Int

    public init(framesShown: Int = 0, framesLate: Int = 0, maxLatenessMs: Double = 0, framesSkipped: Int = 0) {
        self.framesShown = framesShown
        self.framesLate = framesLate
        self.maxLatenessMs = maxLatenessMs
        self.framesSkipped = framesSkipped
    }
}
