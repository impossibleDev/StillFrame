import AppKit
@preconcurrency import AVFoundation
import FrameCache
import SwiftUI

/// What the canvas shows, as SwiftUI sees it. Playback frames bypass this: the model hands them
/// to `CanvasView.showPlaybackFrame` directly, once per displayed frame.
struct CanvasContent: Equatable {
    enum Mode: Equatable {
        case live
        case frame(FrameImageKey)
        case playback
    }

    var mode: Mode
    /// Farthest first.
    var onion: [OnionFrame]
    /// Width / height of the take's frames (the live picture's shape when the preview can't tell).
    var frameAspect: Double
    var displayGeneration: Int
}

/// Hosts `CanvasView` in SwiftUI.
struct CanvasRepresentable: NSViewRepresentable {
    let model: WorkspaceModel
    let previewLayer: CALayer?
    let content: CanvasContent

    func makeNSView(context: Context) -> CanvasView {
        let view = CanvasView(cache: model.cache)
        view.onDisplayTarget = { [weak model] maxPixel, colorSpace in
            model?.updateDisplayTarget(maxPixel: maxPixel, colorSpace: colorSpace)
        }
        model.canvasView = view
        return view
    }

    func updateNSView(_ view: CanvasView, context: Context) {
        model.canvasView = view
        view.host(previewLayer)
        view.apply(content)
    }
}

/// The camera canvas: one layer tree with, bottom to top, the source's live preview, the selected
/// frame, the onion-skin layers and the playback layer.
///
/// Alignment: the preview layer, the frame layer and the playback layer all fill the view with
/// aspect-fit gravity. Onion layers use the same gravity in the same rect as the picture under
/// them: the view's bounds over a selected frame (identical to the frame layer, so frames of one
/// take line up pixel for pixel), and the rect the live picture occupies over the live preview
/// (from AVCaptureVideoPreviewLayer, or the shape of the preview's image, or the take's frame
/// shape for sources that can't tell).
final class CanvasView: NSView {
    /// (long-side pixels, colour space) the canvas wants display images in.
    var onDisplayTarget: ((Int, CGColorSpace?) -> Void)?

    private let cache: FrameImageCache
    private let previewHost = CALayer()
    private var hostedPreview: CALayer?
    private let frameLayer = CALayer()
    private let onionContainer = CALayer()
    private var onionSlots: [OnionSlot] = []
    private let playbackLayer = CALayer()

    private var content = CanvasContent(mode: .live, onion: [], frameAspect: 4.0 / 3.0, displayGeneration: 0)
    private var frameKey: FrameImageKey?
    private var frameTask: Task<Void, Never>?
    private var lastPlaybackKey: FrameImageKey?
    private var liveRectTimer: Timer?
    private var displayTargetTask: Task<Void, Never>?
    private var windowObservers: [NSObjectProtocol] = []
    private var lastDisplayTarget: (Int, CGColorSpace?)?

    private final class OnionSlot {
        let layer = CALayer()
        var key: FrameImageKey?
        var task: Task<Void, Never>?
    }

    static let maxDisplayPixel = 2560

    init(cache: FrameImageCache) {
        self.cache = cache
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        layer?.backgroundColor = NSColor(calibratedWhite: 0.06, alpha: 1).cgColor
        for sublayer in [previewHost, frameLayer, onionContainer, playbackLayer] {
            Self.quiet(sublayer)
            layer?.addSublayer(sublayer)
        }
        frameLayer.contentsGravity = .resizeAspect
        playbackLayer.contentsGravity = .resizeAspect
        frameLayer.isHidden = true
        playbackLayer.isHidden = true
        onionContainer.isHidden = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// No implicit animations on any of the canvas's layers.
    private static func quiet(_ layer: CALayer) {
        let none = NSNull()
        layer.actions = ["contents": none, "opacity": none, "hidden": none, "bounds": none,
                         "position": none, "frame": none, "sublayers": none]
    }

    private func withoutAnimation(_ body: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        body()
        CATransaction.commit()
    }

    // MARK: Content

    func host(_ preview: CALayer?) {
        guard hostedPreview !== preview else { return }
        withoutAnimation {
            if hostedPreview?.superlayer === previewHost { hostedPreview?.removeFromSuperlayer() }
            hostedPreview = preview
            if let preview {
                previewHost.addSublayer(preview)
                preview.frame = previewHost.bounds
            }
        }
        layoutOnion()
    }

    func apply(_ new: CanvasContent) {
        let old = content
        content = new
        let reload = new.displayGeneration != old.displayGeneration
        withoutAnimation {
            switch new.mode {
            case .live:
                previewHost.isHidden = false
                frameLayer.isHidden = true
                hidePlaybackLayer()
                setFrame(nil, force: false)
            case .frame(let key):
                // Leaving playback on this frame: keep its picture up while the frame layer loads.
                if old.mode == .playback, lastPlaybackKey == key, let shown = playbackLayer.contents {
                    frameLayer.contents = shown
                    frameKey = nil
                }
                previewHost.isHidden = true
                frameLayer.isHidden = false
                hidePlaybackLayer()
                setFrame(key, force: reload)
            case .playback:
                // Until the first playback frame arrives, whatever was on screen stays.
                break
            }
            if new.mode != .playback {
                updateOnion(new.onion, reload: reload)
            }
            onionContainer.isHidden = new.mode == .playback || new.onion.isEmpty || !playbackLayer.isHidden
            layoutOnionLayers()
        }
        if new.frameAspect != old.frameAspect { scheduleDisplayTarget(after: .zero) }
        updateLiveRectTimer()
    }

    /// Playback: one call per displayed frame. A nil image (still decoding) keeps the previous one.
    func showPlaybackFrame(_ image: CGImage?, key: FrameImageKey?) {
        guard let image else { return }
        withoutAnimation {
            playbackLayer.contents = image
            if playbackLayer.isHidden {
                playbackLayer.isHidden = false
                previewHost.isHidden = true
                frameLayer.isHidden = true
                onionContainer.isHidden = true
            }
        }
        lastPlaybackKey = key
    }

    private func hidePlaybackLayer() {
        guard !playbackLayer.isHidden || playbackLayer.contents != nil else { return }
        playbackLayer.isHidden = true
        playbackLayer.contents = nil
    }

    private func setFrame(_ key: FrameImageKey?, force: Bool) {
        guard force || key != frameKey else { return }
        frameKey = key
        frameTask?.cancel()
        frameTask = nil
        guard let key else {
            frameLayer.contents = nil
            return
        }
        if let ready = cache.cachedDisplayImage(key) {
            frameLayer.contents = ready
            return
        }
        // The thumbnail (or the previous frame) stays up while the display image decodes.
        if let thumbnail = cache.cachedThumbnail(key) { frameLayer.contents = thumbnail }
        let cache = cache
        frameTask = Task { [weak self] in
            let image = await cache.displayImage(key)
            guard let self, !Task.isCancelled, self.frameKey == key else { return }
            guard let image = image ?? cache.cachedThumbnail(key) else { return }
            self.withoutAnimation { self.frameLayer.contents = image }
        }
    }

    // MARK: Onion skin

    private func updateOnion(_ frames: [OnionFrame], reload: Bool) {
        while onionSlots.count > frames.count {
            let slot = onionSlots.removeLast()
            slot.task?.cancel()
            slot.layer.removeFromSuperlayer()
        }
        while onionSlots.count < frames.count {
            let slot = OnionSlot()
            Self.quiet(slot.layer)
            slot.layer.contentsGravity = .resizeAspect
            onionContainer.addSublayer(slot.layer)
            onionSlots.append(slot)
        }
        for (slot, frame) in zip(onionSlots, frames) {
            slot.layer.opacity = frame.opacity
            load(frame.key, into: slot, force: reload)
        }
    }

    /// Display image when cached; otherwise the thumbnail first, then the display image.
    private func load(_ key: FrameImageKey, into slot: OnionSlot, force: Bool) {
        guard force || slot.key != key else { return }
        slot.key = key
        slot.task?.cancel()
        slot.task = nil
        if let ready = cache.cachedDisplayImage(key) {
            slot.layer.contents = ready
            return
        }
        let thumbnail = cache.cachedThumbnail(key)
        slot.layer.contents = thumbnail
        let cache = cache
        slot.task = Task { [weak self, weak slot] in
            if thumbnail == nil, let small = await cache.thumbnail(key) {
                guard let self, let slot, !Task.isCancelled, slot.key == key else { return }
                if slot.layer.contents == nil { self.withoutAnimation { slot.layer.contents = small } }
            }
            let image = await cache.displayImage(key)
            guard let self, let slot, !Task.isCancelled, slot.key == key, let image else { return }
            self.withoutAnimation { slot.layer.contents = image }
        }
    }

    /// Where the onion layers go: over a frame, exactly the frame layer's rect (the bounds, same
    /// gravity); over live, the rect of the live picture.
    var onionRect: CGRect {
        content.mode == .live ? liveContentRect() : bounds
    }

    /// The live picture's rect, in this view's coordinates.
    func liveContentRect() -> CGRect {
        if let video = hostedPreview as? AVCaptureVideoPreviewLayer {
            let rect = video.layerRectConverted(fromMetadataOutputRect: CGRect(x: 0, y: 0, width: 1, height: 1))
            if rect.width > 1, rect.height > 1, rect.minX.isFinite, rect.minY.isFinite {
                return previewHost.convert(rect, from: video)
            }
        }
        if let contents = hostedPreview?.contents, CFGetTypeID(contents as CFTypeRef) == CGImage.typeID {
            let image = contents as! CGImage // swiftlint:disable:this force_cast
            if image.width > 0, image.height > 0 {
                return Self.aspectFit(Double(image.width) / Double(image.height), in: bounds)
            }
        }
        return Self.aspectFit(content.frameAspect, in: bounds)
    }

    /// Centred aspect-fit, as Core Animation's `.resizeAspect` computes it.
    static func aspectFit(_ aspect: Double, in rect: CGRect) -> CGRect {
        guard aspect > 0, rect.width > 0, rect.height > 0 else { return rect }
        let width: CGFloat
        let height: CGFloat
        if rect.width / rect.height > aspect {
            height = rect.height
            width = rect.height * aspect
        } else {
            width = rect.width
            height = rect.width / aspect
        }
        return CGRect(x: rect.midX - width / 2, y: rect.midY - height / 2, width: width, height: height)
    }

    private func layoutOnion() {
        withoutAnimation { layoutOnionLayers() }
    }

    private func layoutOnionLayers() {
        onionContainer.frame = bounds
        let rect = onionRect
        for slot in onionSlots where slot.layer.frame != rect {
            slot.layer.frame = rect
        }
    }

    /// Live preview formats can change without notice (another camera, a new resolution);
    /// recheck the live rect twice a second while onion layers are over it.
    private func updateLiveRectTimer() {
        let needed = content.mode == .live && !content.onion.isEmpty && window != nil
        if needed, liveRectTimer == nil {
            liveRectTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.layoutOnion() }
            }
        } else if !needed {
            liveRectTimer?.invalidate()
            liveRectTimer = nil
        }
    }

    #if DEBUG
    /// Frames of the canvas layers, for alignment checks (debug builds).
    func debugGeometry() -> String {
        func r(_ rect: CGRect) -> String {
            String(format: "(%.2f, %.2f, %.2f×%.2f)", rect.minX, rect.minY, rect.width, rect.height)
        }
        var parts = ["bounds \(r(bounds))", "live rect \(r(liveContentRect()))"]
        if let preview = hostedPreview { parts.append("preview \(type(of: preview)) \(r(preview.frame))") }
        parts.append("frame layer \(r(frameLayer.frame))\(frameLayer.isHidden ? " hidden" : "")")
        for (i, slot) in onionSlots.enumerated() {
            parts.append("onion[\(i)] \(r(slot.layer.frame)) α\(String(format: "%.3f", slot.layer.opacity))"
                         + (slot.key.map { " \($0.url.lastPathComponent)" } ?? ""))
        }
        parts.append("onion \(onionContainer.isHidden ? "hidden" : "shown")")
        return parts.joined(separator: "; ")
    }
    #endif

    // MARK: Layout and display target

    override func layout() {
        super.layout()
        withoutAnimation {
            for sublayer in [previewHost, frameLayer, playbackLayer] { sublayer.frame = bounds }
            hostedPreview?.frame = previewHost.bounds
            layoutOnionLayers()
        }
        scheduleDisplayTarget(after: .milliseconds(300))
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        layer?.contentsScale = window?.backingScaleFactor ?? 2
        scheduleDisplayTarget(after: .zero)
    }

    // MARK: First responder

    /// The canvas takes keyboard focus when the window opens and when clicked, so the transport
    /// bar's frame-rate field never starts out focused (it would swallow Space, arrows and O).
    override var acceptsFirstResponder: Bool { true }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        super.mouseDown(with: event)
    }

    private func takeInitialFocus() {
        Task { [weak self] in
            for delay in [0, 100, 400] {
                try? await Task.sleep(for: .milliseconds(delay))
                guard let self, let window = self.window else { return }
                if window.firstResponder is NSTextView || window.firstResponder === window {
                    window.makeFirstResponder(self)
                }
            }
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { takeInitialFocus() }
        windowObservers.forEach(NotificationCenter.default.removeObserver)
        windowObservers = []
        if let window {
            for name in [NSWindow.didChangeScreenNotification, NSWindow.didChangeScreenProfileNotification,
                         NSWindow.didChangeBackingPropertiesNotification] {
                windowObservers.append(NotificationCenter.default.addObserver(
                    forName: name, object: window, queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated { self?.scheduleDisplayTarget(after: .zero) }
                })
            }
            scheduleDisplayTarget(after: .zero)
        }
        updateLiveRectTimer()
    }

    private func scheduleDisplayTarget(after delay: Duration) {
        displayTargetTask?.cancel()
        displayTargetTask = Task { [weak self] in
            if delay > .zero {
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled else { return }
            }
            self?.sendDisplayTarget()
        }
    }

    /// Long side of the frame's aspect-fit rect in backing pixels, rounded up to 128, capped at 2560.
    private func sendDisplayTarget() {
        guard let window, bounds.width > 16, bounds.height > 16 else { return }
        let fit = Self.aspectFit(content.frameAspect, in: bounds)
        let longSide = max(fit.width, fit.height) * window.backingScaleFactor
        let quantum = 128.0
        let maxPixel = min(Self.maxDisplayPixel, max(256, Int((longSide / quantum).rounded(.up) * quantum)))
        let colorSpace = (window.screen ?? NSScreen.main ?? NSScreen.screens.first)?.colorSpace?.cgColorSpace
        // Not on a screen yet (window still being placed): look again shortly.
        if window.screen == nil { scheduleDisplayTarget(after: .milliseconds(500)) }
        if let last = lastDisplayTarget, last.0 == maxPixel, last.1 == colorSpace { return }
        lastDisplayTarget = (maxPixel, colorSpace)
        onDisplayTarget?(maxPixel, colorSpace)
    }
}
