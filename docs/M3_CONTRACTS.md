# M3 contracts (playback, onion skin)

Match these public APIs exactly (additions fine). Builds on docs/M2_CONTRACTS.md.

## FrameCache changes (owned by the Playback agent)

- **Exact-key semantics.** `FrameRecord.contentVersion` is a take-wide counter that is never reused, so `(url, version)` uniquely identifies pixels. Remove the per-URL "older/newer version" ordering: any key may be cached, and stale keys age out through the LRU. `invalidate(url:)` drops every key for that URL. A decode in flight when `invalidate` runs must never insert its result.
- **Target colour space.** `public var targetColorSpace: CGColorSpace?`. When set, display images and thumbnails are rendered into it, so Core Animation does no colour conversion on the main thread. Changing it clears both caches.
- **Display size.** `public var displayMaxPixel: Int` becomes settable; changing it clears display images. The app sets it from the canvas backing size, capped at 2560.
- **Embedded thumbnails.** Strip thumbnails should use the file's embedded thumbnail when it is at least `thumbnailMaxPixel` (`kCGImageSourceCreateThumbnailFromImageIfAbsent` plus a size check), otherwise decode from the full image.

## Playback module (`Packages/StillframeKit/Sources/Playback`, depends on FrameCache)

```swift
public enum PlaybackStopBehavior: String, Codable, Sendable, CaseIterable { case returnToStart, stayOnCurrent }
public enum PlaybackLiveStart: String, Codable, Sendable, CaseIterable { case fromFirstFrame, lastFrames }   // what Space does when live is selected

public struct PlaybackOptions: Codable, Sendable, Hashable {
    public var fps: Double                    // 1...60, default 12
    public var loop: Bool                     // default false
    public var stopBehavior: PlaybackStopBehavior   // default .returnToStart
    public var liveStart: PlaybackLiveStart   // default .lastFrames
    public var liveStartFrameCount: Int       // default 24 (used with .lastFrames)
    public init(...)                          // all defaulted
}

/// Pure, testable timing: frame i is shown at t = i / fps after start (never by counting ticks).
public struct PlaybackClock: Sendable, Equatable {
    public init(fps: Double, frameCount: Int, startIndex: Int, loop: Bool)
    /// nil = playback finished (non-looping, past the last frame).
    public func frameIndex(atElapsed seconds: Double) -> Int?
    public func presentationTime(ofStep step: Int) -> Double
}

public struct PlaybackStats: Sendable, Equatable {
    public var framesShown: Int
    public var framesLate: Int                // image not decoded at its due time (previous image held)
    public var maxLatenessMs: Double
}

@MainActor @Observable
public final class PlaybackController {
    public init(cache: FrameImageCache)
    public private(set) var isPlaying: Bool
    public private(set) var currentIndex: Int?
    public private(set) var startIndex: Int?
    public private(set) var stats: PlaybackStats
    /// Called on the main actor whenever the displayed frame changes; the image is nil only if it is still decoding.
    public var onFrame: ((_ index: Int, _ image: CGImage?) -> Void)?
    /// Called once when non-looping playback reaches the end; argument = index to select per stopBehavior.
    public var onFinish: ((_ selectIndex: Int) -> Void)?
    /// Pre-buffers the first frames (≤ 0.3 s wait), then runs on the view's display link
    /// (NSView.displayLink(target:selector:), macOS 14). Keeps a look-ahead window of decoded frames
    /// (~1.5 s worth) via FrameImageCache.prefetchDisplayImages; never decodes on the main thread.
    public func play(keys: [FrameImageKey], from index: Int, options: PlaybackOptions, displayLinkView: NSView)
    /// Stops; returns the index to select per stopBehavior.
    @discardableResult public func stop() -> Int?
    public func update(options: PlaybackOptions)   // fps/loop changes apply live
}
```

## ProjectStore addition (owned by the App agent)

```swift
public struct OnionSkinSettings: Codable, Sendable, Hashable {
    public var enabled: Bool            // default true
    public var framesBefore: Int        // 0...10, default 2
    public var framesAfter: Int         // 0...10, default 0 (shown only in selected-frame mode)
    public var opacity: Double          // 0...1, opacity of the nearest frame, default 0.35
    public var falloff: Double          // 0...1, each further frame multiplied by (1 - falloff), default 0.5
}
public struct TakeSettings: Codable, Sendable, Hashable {
    public var playback: PlaybackSettings   // mirrors Playback.PlaybackOptions fields (ProjectStore must not depend on Playback)
    public var onionSkin: OnionSkinSettings
}
// TakeStore: public private(set) var settings: TakeSettings; public func updateSettings(_:) throws
// Persisted in take.json; unknown keys must survive a rewrite. Settings changes are not undoable.
```

## App behaviour

- **Canvas modes, each with its own badge:** LIVE (red), FRAME 0007 (blue), PLAYING 0007 / 0120 · 12 fps (green). Selecting or capturing anything stops playback.
- **Space** plays from the selected frame. When live is selected it follows `liveStart`. Space again pauses: it stops and selects per `stopBehavior`. **Esc** also stops.
- **Onion skin:** previous frames drawn over the live preview (live mode), and before/after frames around a selected frame. The layers are CALayers stacked over the canvas in the same aspect-fit rect, using FrameImageCache display images. Hidden during playback. **O** toggles it.
- **Transport bar:** play/pause button, fps field/stepper, loop toggle, onion toggle with opacity and frame-count controls (a small popover). The full properties panel comes in M5.
- **Measured:** 24 fps across 500+ frames with zero late frames once pre-buffered (PlaybackStats), on the 600-frame test project.
