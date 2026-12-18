import CoreGraphics
import FrameCache
import Foundation
import Observation
#if os(macOS)
import AppKit
#endif

/// One display refresh: `timestamp` is the refresh in progress, `targetTimestamp` the one the frame
/// prepared now will be shown at (CADisplayLink's values, CACurrentMediaTime seconds).
struct PlaybackTick: Sendable, Equatable {
    var timestamp: Double
    var targetTimestamp: Double
}

/// Source of display refreshes. The app uses the view's display link; tests drive ticks by hand.
@MainActor protocol PlaybackTickDriver: AnyObject {
    func start(_ handler: @escaping @MainActor (PlaybackTick) -> Void)
    func stop()
}

/// Plays a take's display images on the display link, frame-accurately.
///
/// Timing is derived from the display link's `targetTimestamp`: frame n of a run is due at
/// `anchor + n / fps`, so 24 fps on a 120 Hz display holds every frame for exactly 5 refreshes and on
/// 60 Hz alternates 3/2, with no drift over any length. A frame whose image is not decoded when due is
/// reported with a nil image (keep showing the previous one), counted in `stats.framesLate`, and the
/// clock keeps running: playback never stalls. All decoding happens off the main thread through
/// `FrameImageCache`; a look-ahead window (~1.5 s, at least 8 frames) slides with the playhead.
@MainActor @Observable
public final class PlaybackController {
    public private(set) var isPlaying = false
    /// The frame on screen (nil when not playing).
    public private(set) var currentIndex: Int?
    /// The frame playback started from (nil when not playing).
    public private(set) var startIndex: Int?
    public private(set) var stats = PlaybackStats()
    /// The options in effect (set by `play` and `update(options:)`).
    public private(set) var options = PlaybackOptions()

    /// Called on the main actor whenever the displayed frame changes; the image is nil only if it is
    /// still decoding (keep the previous image up). When a late image arrives while its frame is still
    /// current, it is called again for the same index with the image.
    @ObservationIgnored public var onFrame: ((_ index: Int, _ image: CGImage?) -> Void)?
    /// Called once when non-looping playback reaches the end; argument = index to select per stopBehavior.
    @ObservationIgnored public var onFinish: ((_ selectIndex: Int) -> Void)?

    // MARK: State

    private struct LateFrame {
        var step: Int
        var index: Int
        var dueTime: Double
    }

    @ObservationIgnored private let cache: FrameImageCache
    @ObservationIgnored private let prebufferTimeout: Double
    @ObservationIgnored private var keys: [FrameImageKey] = []
    @ObservationIgnored private var clock = PlaybackClock(fps: 12, frameCount: 0, startIndex: 0, loop: false)
    /// Display time of step 0 of `clock` (set by the first tick, moved when fps/loop change).
    @ObservationIgnored private var anchorTime: Double?
    @ObservationIgnored private var currentStep: Int?
    @ObservationIgnored private var lateFrame: LateFrame?
    @ObservationIgnored private var lateRequest: Task<Void, Never>?
    @ObservationIgnored private var prebufferTask: Task<Void, Never>?
    @ObservationIgnored private var prebufferWait: PrebufferWait?
    @ObservationIgnored private var driver: PlaybackTickDriver?
    /// Bumped on every play/stop so callbacks of an earlier run are ignored.
    @ObservationIgnored private var session: UInt64 = 0
    @ObservationIgnored private(set) var isRunning = false

    public convenience init(cache: FrameImageCache) {
        self.init(cache: cache, prebufferTimeout: 0.3)
    }

    /// `prebufferTimeout`: longest wait for the first frames before the clock starts.
    init(cache: FrameImageCache, prebufferTimeout: Double) {
        self.cache = cache
        self.prebufferTimeout = max(0, prebufferTimeout)
    }

    // MARK: Public API

    #if os(macOS)
    /// Pre-buffers the first frames (≤ 0.3 s wait), then runs on the view's display link
    /// (NSView.displayLink(target:selector:), macOS 14). Keeps a look-ahead window of decoded frames
    /// (~1.5 s worth) via FrameImageCache.prefetchDisplayImages; never decodes on the main thread.
    /// The view must be in a window on screen for its display link to fire. Calling `play` while
    /// playing restarts (no onFinish for the run it replaces). Empty `keys`: does nothing.
    public func play(keys: [FrameImageKey], from index: Int, options: PlaybackOptions, displayLinkView: NSView) {
        play(keys: keys, from: index, options: options, driver: DisplayLinkTickDriver(view: displayLinkView))
    }
    #endif

    /// Stops; returns the index to select per stopBehavior (nil if nothing was playing).
    @discardableResult public func stop() -> Int? {
        guard isPlaying else { return nil }
        let select = selectIndex()
        tearDown()
        return select
    }

    /// fps/loop changes apply live: the frame on screen keeps its onset and later frames follow the
    /// new rate; turning loop off mid-wrap ends at the last frame. stopBehavior applies to the next stop.
    public func update(options newOptions: PlaybackOptions) {
        var newOptions = newOptions
        newOptions.fps = newOptions.clampedFPS
        let old = options
        options = newOptions
        guard isPlaying, newOptions.fps != old.fps || newOptions.loop != old.loop else { return }
        if let anchorTime, let step = currentStep, let index = currentIndex {
            // Re-anchor on the frame on screen.
            let onset = anchorTime + clock.presentationTime(ofStep: step)
            clock = PlaybackClock(fps: newOptions.fps, frameCount: keys.count, startIndex: index, loop: newOptions.loop)
            self.anchorTime = onset
            currentStep = 0
            if var late = lateFrame, late.step == step {
                late.step = 0
                lateFrame = late
            } else {
                lateFrame = nil
            }
        } else {
            clock = PlaybackClock(fps: newOptions.fps, frameCount: keys.count, startIndex: clock.startIndex, loop: newOptions.loop)
        }
        prefetchWindow(fromStep: currentStep ?? 0)
    }

    // MARK: Internal (tests drive this with a manual tick driver)

    /// Look-ahead window length in frames: ~1.5 s, at least 8 (never more than the take).
    static func windowLength(fps: Double, frameCount: Int) -> Int {
        min(frameCount, max(8, Int((1.5 * PlaybackOptions.clampedFPS(fps)).rounded(.up))))
    }

    func play(keys: [FrameImageKey], from index: Int, options newOptions: PlaybackOptions, driver newDriver: PlaybackTickDriver) {
        if isPlaying { tearDown() }
        guard !keys.isEmpty else { return }
        var newOptions = newOptions
        newOptions.fps = newOptions.clampedFPS
        session &+= 1
        let session = session
        self.keys = keys
        options = newOptions
        clock = PlaybackClock(fps: newOptions.fps, frameCount: keys.count, startIndex: index, loop: newOptions.loop)
        anchorTime = nil
        currentStep = nil
        lateFrame = nil
        stats = PlaybackStats()
        startIndex = clock.startIndex
        currentIndex = clock.startIndex
        isPlaying = true
        driver = newDriver

        prefetchWindow(fromStep: 0)
        let first = windowKeys(fromStep: 0)
        if first.allSatisfy({ cache.cachedDisplayImage($0) != nil }) {
            startClock(session: session)
            return
        }
        // Wait (bounded) for the first window: on-demand requests outrank the strip's thumbnails.
        let wait = PrebufferWait(count: first.count)
        let cache = cache
        wait.tasks = first.map { key in
            Task { @MainActor in
                _ = await cache.displayImage(key)
                wait.loadFinished()
            }
        }
        let timeout = prebufferTimeout
        wait.tasks.append(Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            wait.fire()
        })
        prebufferWait = wait
        prebufferTask = Task { [weak self] in
            await wait.wait()
            self?.startClock(session: session)
        }
    }

    /// Waits until pre-buffering is over (tests).
    func waitForPrebuffer() async {
        await prebufferTask?.value
    }

    // MARK: Running

    private func startClock(session: UInt64) {
        guard session == self.session, isPlaying, let driver else { return }
        prebufferTask = nil
        prebufferWait = nil
        isRunning = true
        driver.start { [weak self] tick in
            self?.handle(tick, session: session)
        }
    }

    private func handle(_ tick: PlaybackTick, session: UInt64) {
        guard session == self.session, isPlaying else { return }
        let target = tick.targetTimestamp
        let anchor: Double
        if let anchorTime {
            anchor = anchorTime
        } else {
            anchor = target
            anchorTime = target
        }
        // A frame due within a quarter refresh of this vsync is shown on it: absorbs timestamp jitter
        // so cadences stay exact (24 fps @ 120 Hz = 5,5,5…; @ 60 Hz = 3,2,3,2…).
        let refresh = min(max(target - tick.timestamp, 0), 1.0 / 24)
        let step = max(currentStep ?? 0, clock.step(atElapsed: target - anchor + refresh / 4))

        guard let index = clock.index(ofStep: step) else {
            finish()
            return
        }
        if step != currentStep {
            if let previous = currentStep, step > previous + 1 { stats.framesSkipped += step - previous - 1 }
            if let late = lateFrame {
                // Superseded before its image arrived.
                noteLateness(late, at: target)
            }
            lateFrame = nil
            lateRequest?.cancel()
            lateRequest = nil
            currentStep = step
            currentIndex = index
            let dueTime = anchor + clock.presentationTime(ofStep: step)
            let key = keys[index]
            if let image = cache.cachedDisplayImage(key) {
                stats.framesShown += 1
                onFrame?(index, image)
            } else {
                stats.framesLate += 1
                lateFrame = LateFrame(step: step, index: index, dueTime: dueTime)
                let cache = cache
                lateRequest = Task { _ = await cache.displayImage(key) }   // on-demand priority
                onFrame?(index, nil)
            }
            prefetchWindow(fromStep: step)
        } else if let late = lateFrame, let image = cache.cachedDisplayImage(keys[late.index]) {
            noteLateness(late, at: target)
            lateFrame = nil
            lateRequest = nil
            stats.framesShown += 1
            onFrame?(late.index, image)
        }
    }

    private func noteLateness(_ late: LateFrame, at time: Double) {
        stats.maxLatenessMs = max(stats.maxLatenessMs, (time - late.dueTime) * 1000)
    }

    private func finish() {
        let select = selectIndex()
        tearDown()
        if let select { onFinish?(select) }
    }

    private func selectIndex() -> Int? {
        switch options.stopBehavior {
        case .returnToStart: return startIndex
        case .stayOnCurrent: return currentIndex ?? startIndex
        }
    }

    private func tearDown() {
        session &+= 1
        driver?.stop()
        driver = nil
        prebufferWait?.fire()
        prebufferWait = nil
        prebufferTask?.cancel()
        prebufferTask = nil
        lateRequest?.cancel()
        lateRequest = nil
        lateFrame = nil
        isRunning = false
        isPlaying = false
        currentIndex = nil
        startIndex = nil
        currentStep = nil
        anchorTime = nil
        keys = []
        cache.prefetchDisplayImages([])
    }

    // MARK: Look-ahead

    private func windowKeys(fromStep step: Int) -> [FrameImageKey] {
        let length = Self.windowLength(fps: clock.fps, frameCount: keys.count)
        var result: [FrameImageKey] = []
        result.reserveCapacity(length)
        for offset in 0..<length {
            guard let index = clock.index(ofStep: step + offset) else { break }
            result.append(keys[index])
        }
        return result
    }

    private func prefetchWindow(fromStep step: Int) {
        cache.prefetchDisplayImages(windowKeys(fromStep: step))
    }
}

/// Resumes its waiter once: when every pre-buffer load has finished, on timeout, or on stop.
@MainActor private final class PrebufferWait {
    private var continuation: CheckedContinuation<Void, Never>?
    private var remaining: Int
    private var fired = false
    var tasks: [Task<Void, Never>] = []

    init(count: Int) {
        remaining = count
    }

    func wait() async {
        guard !fired else { return }
        await withCheckedContinuation { continuation = $0 }
    }

    func loadFinished() {
        remaining -= 1
        if remaining <= 0 { fire() }
    }

    func fire() {
        guard !fired else { return }
        fired = true
        for task in tasks { task.cancel() }   // drops on-demand interest; the look-ahead keeps the loads
        tasks = []
        continuation?.resume()
        continuation = nil
    }
}

#if os(macOS)
/// Ticks from `NSView.displayLink(target:selector:)` (macOS 14), on the main run loop in common modes
/// (keeps running during window resizes and menu tracking).
@MainActor final class DisplayLinkTickDriver: NSObject, PlaybackTickDriver {
    private weak var view: NSView?
    private var link: CADisplayLink?
    private var handler: (@MainActor (PlaybackTick) -> Void)?

    init(view: NSView) {
        self.view = view
    }

    func start(_ handler: @escaping @MainActor (PlaybackTick) -> Void) {
        stop()
        guard let view else { return }
        self.handler = handler
        let link = view.displayLink(target: self, selector: #selector(tick(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    func stop() {
        link?.invalidate()   // releases the link's strong reference to self
        link = nil
        handler = nil
    }

    @objc private func tick(_ link: CADisplayLink) {
        handler?(PlaybackTick(timestamp: link.timestamp, targetTimestamp: link.targetTimestamp))
    }
}
#endif
