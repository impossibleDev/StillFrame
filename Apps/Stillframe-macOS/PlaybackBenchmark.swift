#if DEBUG
import AppKit
import Playback
import ProjectStore
import QuartzCore

/// Instruments-free playback check, debug builds only. Launch with `-PlaybackBenchmark YES`:
/// after the window settles it plays the whole take from frame 1 at 24 fps twice (cold, then
/// with the display images the first run left in the cache) and logs PlaybackStats plus the
/// display-refresh intervals seen meanwhile (hitches = intervals over 1.5× the refresh period).
/// It also logs the canvas geometry (live picture rect, onion layer frames). Changes nothing on
/// disk and leaves the app running.
@MainActor
final class PlaybackBenchmark: NSObject {
    private static var running: PlaybackBenchmark?

    private weak var model: WorkspaceModel?
    private var link: CADisplayLink?
    private var last: CFTimeInterval = 0
    private var intervals: [Double] = []
    private var expected = 1.0 / 60

    static func startIfRequested(model: WorkspaceModel) {
        PlaybackVerification.startIfRequested(model: model)
        guard UserDefaults.standard.bool(forKey: "PlaybackBenchmark"), running == nil else { return }
        let benchmark = PlaybackBenchmark(model: model)
        running = benchmark
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(3))
            await benchmark.run()
            running = nil
        }
    }

    private init(model: WorkspaceModel) {
        self.model = model
    }

    private func log(_ text: String) { WorkspaceModel.log("[PlaybackBenchmark] " + text) }

    private func run() async {
        guard let model, let view = model.canvasView else { return log("no canvas") }
        log("start: \(model.frameCount) frames, display images ≤ \(model.cache.displayMaxPixel) px")
        log("geometry (\(model.canvasMode)): " + view.debugGeometry())
        var options = model.playbackOptions
        options.fps = 24
        options.loop = false
        for run in 1...2 {
            model.selectFrame(0)
            try? await Task.sleep(for: .milliseconds(800))
            if run == 1 { log("geometry (frame 1): " + view.debugGeometry()) }
            startLink(on: view)
            let started = CACurrentMediaTime()
            model.startPlayback(from: 0, options: options)
            var firstFrameAt: CFTimeInterval?
            while model.isPlaying {
                if firstFrameAt == nil, model.playback.currentIndex != nil { firstFrameAt = CACurrentMediaTime() }
                try? await Task.sleep(for: .milliseconds(5))
            }
            let elapsed = CACurrentMediaTime() - started
            stopLink()
            let stats = model.playback.stats
            let startup = firstFrameAt.map { String(format: "%.0f", ($0 - started) * 1000) } ?? "?"
            log("run \(run) (\(run == 1 ? "cold" : "warm")): \(stats.framesShown) shown, \(stats.framesLate) late, "
                + "\(stats.framesSkipped) skipped, max lateness \(String(format: "%.1f", stats.maxLatenessMs)) ms, "
                + "first frame after ~\(startup) ms, total \(String(format: "%.2f", elapsed)) s "
                + "(ideal \(String(format: "%.2f", Double(model.frameCount) / 24)) s)")
            report()
            try? await Task.sleep(for: .seconds(1))
        }
        log("done")
    }

    private func startLink(on view: NSView) {
        intervals.removeAll()
        last = 0
        link = view.displayLink(target: self, selector: #selector(tick(_:)))
        link?.add(to: .main, forMode: .common)
    }

    private func stopLink() {
        link?.invalidate()
        link = nil
    }

    @objc private func tick(_ link: CADisplayLink) {
        expected = link.targetTimestamp - link.timestamp
        if last > 0 {
            let interval = link.timestamp - last
            intervals.append(interval)
            if interval > expected * 1.5 {
                log(String(format: "  hitch %.1f ms at refresh %d, playing frame %d", interval * 1000, intervals.count,
                           (model?.playback.currentIndex ?? -1) + 1))
            }
        }
        last = link.timestamp
    }

    private func report() {
        guard !intervals.isEmpty else { return }
        let sorted = intervals.sorted()
        let ms = { (v: Double) in String(format: "%.1f", v * 1000) }
        let p = { (q: Double) in sorted[min(sorted.count - 1, Int(Double(sorted.count) * q))] }
        let hitches = intervals.filter { $0 > expected * 1.5 }.count
        log("  display refreshes: \(intervals.count), period \(ms(expected)) ms, median \(ms(p(0.5))) ms, "
            + "p99 \(ms(p(0.99))) ms, max \(ms(sorted.last!)) ms, hitches(>1.5x) \(hitches)")
    }
}

/// Scripted behaviour check, debug builds only. Launch with `-PlaybackVerify <output folder>`:
/// drives Space / Esc / O through the menu bar's key equivalents (and the text-field key routing),
/// the stop behaviours, loop and interruptions, logs what happened, and writes canvas snapshots
/// plus an onion-over-live difference measurement. Restores the take's settings at the end.
@MainActor
enum PlaybackVerification {
    private static var started = false

    static func startIfRequested(model: WorkspaceModel) {
        guard !started, let output = UserDefaults.standard.string(forKey: "PlaybackVerify") else { return }
        started = true
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(3))
            await run(model: model, output: URL(fileURLWithPath: output, isDirectory: true))
        }
    }

    private static func log(_ text: String) { WorkspaceModel.log("[Verify] " + text) }
    private static func pause(_ ms: Int) async { try? await Task.sleep(for: .milliseconds(ms)) }

    private static func describe(_ model: WorkspaceModel) -> String {
        let sel = model.selection.focus.map { "frame \($0 + 1)" } ?? "live"
        let play = model.isPlaying
            ? "playing \((model.playback.currentIndex ?? -1) + 1) from \((model.playback.startIndex ?? -1) + 1)"
            : "stopped"
        return "\(play), selection \(sel)"
    }

    /// A bare key as the keyboard would send it, offered to the app's routing then the menu bar.
    private static func press(_ characters: String, keyCode: UInt16, window: NSWindow?) -> String {
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                           timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: window?.windowNumber ?? 0, context: nil,
                                           characters: characters, charactersIgnoringModifiers: characters,
                                           isARepeat: false, keyCode: keyCode) else { return "no event" }
        let editing = (window?.firstResponder as? NSTextView)?.isEditable == true
        if KeyRouting.consume(event) { return editing ? "went to text field" : "key routing" }
        return NSApp.mainMenu?.performKeyEquivalent(with: event) == true ? "menu" : "not handled"
    }

    // Menu actions run on the next turn of the run loop: let them land before looking.
    private static func space(_ window: NSWindow?) async -> String { await settle(press(" ", keyCode: 49, window: window)) }
    private static func escape(_ window: NSWindow?) async -> String { await settle(press("\u{1b}", keyCode: 53, window: window)) }
    private static func oKey(_ window: NSWindow?) async -> String { await settle(press("o", keyCode: 31, window: window)) }
    private static func settle(_ result: String) async -> String {
        await pause(120)
        return result
    }

    private static func snapshot(_ view: NSView, to url: URL) -> NSBitmapImageRep? {
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
        return rep
    }

    /// Mean and max absolute RGB difference (0...255) inside `rect` (view points).
    private static func difference(_ a: NSBitmapImageRep, _ b: NSBitmapImageRep, in rect: CGRect, viewHeight: CGFloat,
                                   shiftPixels dx: Int = 0) -> (Double, Int) {
        let scale = CGFloat(a.pixelsWide) / max(1, a.size.width)
        let x0 = Int((rect.minX * scale).rounded(.up)) + 2, x1 = Int((rect.maxX * scale).rounded(.down)) - 2
        // Bitmap rows run top to bottom; the view's y runs bottom to top.
        let y0 = Int(((viewHeight - rect.maxY) * scale).rounded(.up)) + 2, y1 = Int(((viewHeight - rect.minY) * scale).rounded(.down)) - 2
        var total = 0.0, count = 0, maxDiff = 0
        for y in stride(from: max(0, y0), to: min(a.pixelsHigh, y1), by: 2) {
            for x in stride(from: max(0, x0), to: min(a.pixelsWide, x1), by: 2) {
                guard let ca = a.colorAt(x: x, y: y), let cb = b.colorAt(x: x + dx, y: y) else { continue }
                for (u, v) in [(ca.redComponent, cb.redComponent), (ca.greenComponent, cb.greenComponent), (ca.blueComponent, cb.blueComponent)] {
                    let d = Int((abs(u - v) * 255).rounded())
                    total += Double(d); count += 1; maxDiff = max(maxDiff, d)
                }
            }
        }
        return (count > 0 ? total / Double(count) : -1, maxDiff)
    }

    private static func run(model: WorkspaceModel, output: URL) async {
        try? FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        guard let canvas = model.canvasView, let window = canvas.window, model.frameCount > 30 else { return log("not ready") }
        let saved = model.settings
        let last = model.frameCount - 1
        log("start: \(model.frameCount) frames, source \(model.selectedSource?.displayName ?? "none"), \(describe(model))")

        // Onion over live: the mock camera shows a copy of the last frame, so onion frame 1 (the
        // last frame) must land exactly on the live picture.
        model.showLive()
        model.updateSettings { $0.onionSkin = OnionSkinSettings(enabled: false, framesBefore: 1, framesAfter: 0, opacity: 0.5, falloff: 0.5) }
        await pause(1500)
        let plain = snapshot(canvas, to: output.appendingPathComponent("live-no-onion.png"))
        log("O → \(await oKey(window)); onion enabled \(model.settings.onionSkin.enabled)")
        await pause(1500)
        let onion = snapshot(canvas, to: output.appendingPathComponent("live-onion-last-frame-50pct.png"))
        log("live geometry: " + canvas.debugGeometry())
        if let plain, let onion {
            let (mean, maxDiff) = difference(plain, onion, in: canvas.liveContentRect(), viewHeight: canvas.bounds.height)
            log(String(format: "onion(last frame, 50%%) over live(last frame): mean |Δ| %.2f, max |Δ| %d of 255", mean, maxDiff))
            let (shifted, shiftedMax) = difference(plain, plain, in: canvas.liveContentRect(), viewHeight: canvas.bounds.height, shiftPixels: 1)
            log(String(format: "  control: live vs itself shifted 1 px: mean |Δ| %.2f, max %d (a 1 px onion misregistration at 50%% would give about half)", shifted, shiftedMax))
        }
        model.updateSettings { $0.onionSkin.framesBefore = 3 }
        await pause(1200)
        _ = snapshot(canvas, to: output.appendingPathComponent("live-onion-3-before.png"))
        log("O → \(await oKey(window)); onion enabled \(model.settings.onionSkin.enabled), layers \(model.onionFrames.count)")
        log("O → \(await oKey(window)); onion enabled \(model.settings.onionSkin.enabled), layers \(model.onionFrames.count)")

        // Selected frame: 2 before, 2 after.
        model.updateSettings { $0.onionSkin = OnionSkinSettings(enabled: true, framesBefore: 2, framesAfter: 2, opacity: 0.35, falloff: 0.5) }
        model.selectFrame(299)
        await pause(1500)
        _ = snapshot(canvas, to: output.appendingPathComponent("frame-0300-onion-2-2.png"))
        log("frame geometry: " + canvas.debugGeometry())
        let opacities = model.onionFrames.map { String(format: "%.4f", $0.opacity) }.joined(separator: ", ")
        log("onion opacities (farthest first): \(opacities)")

        // Space from a selected frame, Space again (returnToStart).
        model.updateSettings { $0.playback = PlaybackSettings(fps: 24, loop: false, stopBehavior: .returnToStart) }
        model.selectFrame(99)
        await pause(300)
        log("Space → \(await space(window)); \(describe(model)); onion layers \(model.onionFrames.count)")
        await pause(700)
        log("  after 0.7 s: \(describe(model)); geometry: \(canvas.debugGeometry())")
        log("Space → \(await space(window)); \(describe(model)) (expect frame 100: return to start)")

        // Esc stops.
        log("Space → \(await space(window)); \(describe(model))")
        await pause(500)
        log("Esc → \(await escape(window)); \(describe(model)) (expect frame 100)")
        log("Esc while stopped → \(await escape(window)) (expect not handled: Esc keeps its usual meaning)")

        // Stay on current.
        model.updateSettings { $0.playback.stopBehavior = .stayOnCurrent }
        log("Space → \(await space(window)); \(describe(model))")
        await pause(1000)
        let shown = (model.playback.currentIndex ?? -1) + 1
        log("Space → \(await space(window)); \(describe(model)) (expect frame \(shown): stay on current)")

        // Live selected: lastFrames 24 and fromFirstFrame.
        model.showLive()
        log("live, Space → \(await space(window)); \(describe(model)) (expect from \(last + 1 - 23))")
        log("Esc → \(await escape(window)); \(describe(model))")
        model.updateSettings { $0.playback.stopBehavior = .returnToStart }
        model.showLive()
        log("live, Space → \(await space(window)); Esc → \(await escape(window)); \(describe(model)) (expect live: return to start)")
        model.updateSettings { $0.playback.liveStart = .fromFirstFrame }
        log("live (fromFirstFrame), Space → \(await space(window)); \(describe(model)) (expect from 1)")
        log("Esc → \(await escape(window)); \(describe(model))")
        model.updateSettings { $0.playback.liveStart = .lastFrames }

        // End of take without loop: stayOnCurrent ends on the last frame, returnToStart on the start.
        model.updateSettings { $0.playback.stopBehavior = .stayOnCurrent }
        model.selectFrame(last - 6)
        log("Space at frame \(last - 5) → \(await space(window))")
        await pause(800)
        log("  after 0.8 s: \(describe(model)) (expect stopped on frame \(last + 1))")
        model.updateSettings { $0.playback.stopBehavior = .returnToStart }
        model.selectFrame(last - 6)
        _ = await space(window)
        await pause(800)
        log("  returnToStart, after 0.8 s: \(describe(model)) (expect stopped on frame \(last - 5))")

        // Loop: wraps past the end and keeps playing.
        model.updateSettings { $0.playback.loop = true }
        model.selectFrame(last - 6)
        _ = await space(window)
        await pause(1000)
        log("loop, after 1.0 s from frame \(last - 5): \(describe(model)) (expect still playing, wrapped to ~frame 18)")
        model.updateSettings { $0.playback.fps = 6 }
        await pause(500)
        log("fps → 6 while playing: \(describe(model)), controller fps \(model.playback.options.fps)")
        log("Esc → \(await escape(window)); \(describe(model))")
        model.updateSettings { $0.playback.loop = false; $0.playback.fps = 24 }

        // Interruptions.
        model.selectFrame(199)
        _ = await space(window)
        await pause(500)
        let playing = (model.playback.currentIndex ?? -1) + 1
        model.stepForward()
        log("→ while playing frame \(playing): \(describe(model)) (expect stopped, frame \(playing + 1))")
        _ = await space(window)
        await pause(300)
        model.click(stripIndex: 9, modifiers: [])
        log("strip click while playing: \(describe(model)) (expect stopped, frame 10)")
        _ = await space(window)
        await pause(300)
        model.showLive()
        log("L while playing: \(describe(model)) (expect stopped, live)")

        // Space / O in a text field go to the field.
        if let field = findEditableField(in: window.contentView) {
            window.makeFirstResponder(field)
            await pause(100)
            log("fps field focused: Space → \(await space(window)), O → \(await oKey(window)); \(describe(model)); onion \(model.settings.onionSkin.enabled)")
            window.makeFirstResponder(nil)
        } else {
            log("fps field not found")
        }

        model.updateSettings { $0 = saved }
        model.saveSettingsNow()
        log("settings restored; done")
    }

    private static func findEditableField(in view: NSView?) -> NSTextField? {
        guard let view else { return nil }
        if let field = view as? NSTextField, field.isEditable { return field }
        for sub in view.subviews { if let found = findEditableField(in: sub) { return found } }
        return nil
    }
}
#endif
