import Foundation

// Per-take settings, stored under "settings" in take.json.
//
// Decoding is lenient on purpose: a missing, malformed or out-of-range field falls back to its
// default (or is clamped) instead of failing, so a bad setting never makes the frame index
// unreadable. Keys this version does not know are kept when take.json is rewritten
// (see `TakeIndex.Extras`).

/// Playback settings of a take. Mirrors `Playback.PlaybackOptions` field for field
/// (ProjectStore must not depend on Playback); the app maps between the two.
public struct PlaybackSettings: Codable, Sendable, Hashable {
    public enum StopBehavior: String, Codable, Sendable, CaseIterable {
        case returnToStart, stayOnCurrent
    }

    /// What Space does when the live slot is selected.
    public enum LiveStart: String, Codable, Sendable, CaseIterable {
        case fromFirstFrame, lastFrames
    }

    public static let fpsRange: ClosedRange<Double> = 1...60
    public static let liveStartFrameCountRange: ClosedRange<Int> = 1...10_000

    /// Frames per second, 1...60.
    public var fps: Double
    public var loop: Bool
    public var stopBehavior: StopBehavior
    public var liveStart: LiveStart
    /// Used with `.lastFrames`.
    public var liveStartFrameCount: Int

    public init(fps: Double = 12, loop: Bool = false, stopBehavior: StopBehavior = .returnToStart,
                liveStart: LiveStart = .lastFrames, liveStartFrameCount: Int = 24) {
        self.fps = fps
        self.loop = loop
        self.stopBehavior = stopBehavior
        self.liveStart = liveStart
        self.liveStartFrameCount = liveStartFrameCount
        clamp()
    }

    /// Brings every field into its valid range.
    public mutating func clamp() {
        fps = fps.isFinite ? min(max(fps, Self.fpsRange.lowerBound), Self.fpsRange.upperBound) : 12
        liveStartFrameCount = min(max(liveStartFrameCount, Self.liveStartFrameCountRange.lowerBound),
                                  Self.liveStartFrameCountRange.upperBound)
    }

    private enum CodingKeys: String, CodingKey {
        case fps, loop, stopBehavior, liveStart, liveStartFrameCount
    }

    public init(from decoder: any Decoder) throws {
        let defaults = PlaybackSettings()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        fps = c.lenient(Double.self, .fps) ?? defaults.fps
        loop = c.lenient(Bool.self, .loop) ?? defaults.loop
        stopBehavior = c.lenient(StopBehavior.self, .stopBehavior) ?? defaults.stopBehavior
        liveStart = c.lenient(LiveStart.self, .liveStart) ?? defaults.liveStart
        liveStartFrameCount = c.lenient(Int.self, .liveStartFrameCount) ?? defaults.liveStartFrameCount
        clamp()
    }
}

public struct OnionSkinSettings: Codable, Sendable, Hashable {
    public static let frameCountRange: ClosedRange<Int> = 0...10

    public var enabled: Bool
    /// 0...10.
    public var framesBefore: Int
    /// 0...10; shown only in selected-frame mode.
    public var framesAfter: Int
    /// 0...1, opacity of the nearest frame.
    public var opacity: Double
    /// 0...1; each further frame is multiplied by (1 − falloff).
    public var falloff: Double

    public init(enabled: Bool = true, framesBefore: Int = 2, framesAfter: Int = 0,
                opacity: Double = 0.35, falloff: Double = 0.5) {
        self.enabled = enabled
        self.framesBefore = framesBefore
        self.framesAfter = framesAfter
        self.opacity = opacity
        self.falloff = falloff
        clamp()
    }

    public mutating func clamp() {
        framesBefore = min(max(framesBefore, Self.frameCountRange.lowerBound), Self.frameCountRange.upperBound)
        framesAfter = min(max(framesAfter, Self.frameCountRange.lowerBound), Self.frameCountRange.upperBound)
        opacity = opacity.isFinite ? min(max(opacity, 0), 1) : 0.35
        falloff = falloff.isFinite ? min(max(falloff, 0), 1) : 0.5
    }

    /// Opacity of the k-th frame away from the shown one (k = 1 is the nearest).
    public func opacity(atDistance k: Int) -> Double {
        guard k >= 1 else { return 0 }
        return opacity * pow(1 - falloff, Double(k - 1))
    }

    private enum CodingKeys: String, CodingKey {
        case enabled, framesBefore, framesAfter, opacity, falloff
    }

    public init(from decoder: any Decoder) throws {
        let defaults = OnionSkinSettings()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = c.lenient(Bool.self, .enabled) ?? defaults.enabled
        framesBefore = c.lenient(Int.self, .framesBefore) ?? defaults.framesBefore
        framesAfter = c.lenient(Int.self, .framesAfter) ?? defaults.framesAfter
        opacity = c.lenient(Double.self, .opacity) ?? defaults.opacity
        falloff = c.lenient(Double.self, .falloff) ?? defaults.falloff
        clamp()
    }
}

/// Settings stored with a take. Changes are not undoable.
public struct TakeSettings: Codable, Sendable, Hashable {
    public var playback: PlaybackSettings
    public var onionSkin: OnionSkinSettings

    public init(playback: PlaybackSettings = PlaybackSettings(), onionSkin: OnionSkinSettings = OnionSkinSettings()) {
        self.playback = playback
        self.onionSkin = onionSkin
    }

    public mutating func clamp() {
        playback.clamp()
        onionSkin.clamp()
    }

    private enum CodingKeys: String, CodingKey {
        case playback, onionSkin
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        playback = c.lenient(PlaybackSettings.self, .playback) ?? PlaybackSettings()
        onionSkin = c.lenient(OnionSkinSettings.self, .onionSkin) ?? OnionSkinSettings()
    }
}

extension KeyedDecodingContainer {
    /// The value if present and decodable, else nil (never throws).
    func lenient<T: Decodable>(_ type: T.Type, _ key: Key) -> T? {
        (try? decodeIfPresent(type, forKey: key)) ?? nil
    }
}
