import AppKit
import CameraKit
import FrameCache
import SwiftUI

/// Strip geometry shared by the SwiftUI wrapper (height) and the AppKit layout (item size).
enum StripMetrics {
    static let labelHeight: CGFloat = 14
    static let labelGap: CGFloat = 5
    static let verticalInset: CGFloat = 10
    static let horizontalInset: CGFloat = 14
    static let spacing: CGFloat = 8

    static func stripHeight(thumbnailHeight: Double) -> CGFloat {
        CGFloat(thumbnailHeight) + labelGap + labelHeight + verticalInset * 2 + 1 // +1: flow layout wants the item strictly shorter
    }

    static func itemSize(thumbnailHeight: Double, aspect: Double) -> NSSize {
        NSSize(width: (thumbnailHeight * aspect).rounded(), height: CGFloat(thumbnailHeight) + labelGap + labelHeight)
    }
}

/// What the live slot at the end of the strip shows. The camera's preview layer can only live in
/// one layer tree (the canvas), so the slot is a status tile rather than a second live picture.
struct LiveTileState: Equatable {
    var isConnected: Bool
    var detail: String
    var isCapturing: Bool
    var nextFrameNumber: Int
}

/// The frame strip: SwiftUI wrapper reading the model, sized to the zoom level.
struct FrameStrip: View {
    @Environment(WorkspaceModel.self) private var model

    var body: some View {
        FrameStripView(
            items: model.items,
            selection: model.selection,
            thumbnailHeight: model.stripThumbnailHeight,
            aspect: model.frameAspect,
            live: liveState,
            cache: model.cache,
            onClick: { [model] index, modifiers in model.click(stripIndex: index, modifiers: modifiers) },
            onMagnify: { [model] magnification in model.magnifyTimeline(by: magnification) },
            registerPlayhead: { [model] follower in model.stripPlayhead = follower }
        )
        .frame(height: StripMetrics.stripHeight(thumbnailHeight: model.stripThumbnailHeight))
        .background(Theme.strip)
        #if DEBUG || STRIP_BENCHMARK
        .onAppear { StripBenchmark.model = model }
        #endif
    }

    private var liveState: LiveTileState {
        let state = model.selectedSource?.connectionState ?? .disconnected
        let detail: String = switch state {
        case .connected(let detail): detail
        case .connecting: "Connecting"
        case .reconnecting: "Reconnecting"
        case .disconnected: "No camera"
        case .failed: "Failed"
        }
        return LiveTileState(isConnected: state.isConnected, detail: detail,
                             isCapturing: model.isCapturing, nextFrameNumber: model.frameCount + 1)
    }
}

// MARK: - AppKit strip

struct FrameStripView: NSViewRepresentable {
    let items: [FrameItem]
    let selection: FrameSelection
    let thumbnailHeight: Double
    let aspect: Double
    let live: LiveTileState
    let cache: FrameImageCache
    let onClick: (Int, NSEvent.ModifierFlags) -> Void
    let onMagnify: (Double) -> Void
    /// Hands the coordinator to the model, which drives the playhead during playback.
    let registerPlayhead: (any PlayheadFollowing) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(cache: cache) }

    func makeNSView(context: Context) -> StripScrollView {
        let layout = NSCollectionViewFlowLayout()
        layout.scrollDirection = .horizontal
        layout.minimumLineSpacing = StripMetrics.spacing
        layout.minimumInteritemSpacing = 10_000 // one row
        // Real item size and insets are applied once the strip has its height (see applyItemSizeIfPossible).
        layout.sectionInset = NSEdgeInsetsZero
        layout.itemSize = NSSize(width: 1, height: 1)

        // Start at the strip's height so the flow layout never sees an item taller than the view.
        let collectionView = StripCollectionView(frame: NSRect(
            x: 0, y: 0, width: 400, height: StripMetrics.stripHeight(thumbnailHeight: thumbnailHeight)))
        collectionView.collectionViewLayout = layout
        collectionView.isSelectable = false // selection is the model's; clicks are handled in mouseDown
        collectionView.backgroundColors = [.clear]
        collectionView.register(FrameTileItem.self, forItemWithIdentifier: FrameTileItem.identifier)
        collectionView.register(LiveTileItem.self, forItemWithIdentifier: LiveTileItem.identifier)
        collectionView.dataSource = context.coordinator

        let scrollView = StripScrollView()
        scrollView.documentView = collectionView
        scrollView.hasHorizontalScroller = true
        scrollView.hasVerticalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.drawsBackground = false
        scrollView.verticalScrollElasticity = .none
        scrollView.horizontalScrollElasticity = .allowed

        context.coordinator.attach(collectionView)
        scrollView.onLayout = { [weak coordinator = context.coordinator] in coordinator?.scrollViewDidLayout() }
        context.coordinator.update(from: self)
        registerPlayhead(context.coordinator)
        return scrollView
    }

    func updateNSView(_ scrollView: StripScrollView, context: Context) {
        context.coordinator.update(from: self)
    }

    @MainActor
    final class Coordinator: NSObject, NSCollectionViewDataSource, PlayheadFollowing {
        let cache: FrameImageCache
        private weak var collectionView: StripCollectionView?
        private var items: [FrameItem] = []
        private var selection: FrameSelection = .live
        private var live = LiveTileState(isConnected: false, detail: "", isCapturing: false, nextFrameNumber: 1)
        private var onClick: ((Int, NSEvent.ModifierFlags) -> Void)?
        private var onMagnify: ((Double) -> Void)?
        /// A centring scroll waiting for the strip to have a real width (first layout, zoom).
        private var pendingCenter = true
        /// The playing frame, highlighted apart from the selection (nil when not playing).
        private var playhead: Int?

        init(cache: FrameImageCache) { self.cache = cache }

        func attach(_ collectionView: StripCollectionView) {
            self.collectionView = collectionView
            collectionView.onClick = { [weak self] index, modifiers in self?.onClick?(index, modifiers) }
            collectionView.onMagnify = { [weak self] magnification in self?.onMagnify?(magnification) }
            #if DEBUG || STRIP_BENCHMARK
            StripBenchmark.startIfRequested(collectionView: collectionView)
            #endif
        }

        func update(from view: FrameStripView) {
            onClick = view.onClick
            onMagnify = view.onMagnify
            guard let collectionView else { return }

            targetItemSize = StripMetrics.itemSize(thumbnailHeight: view.thumbnailHeight, aspect: view.aspect)
            let sizeChanged = applyItemSizeIfPossible()
            let itemsChanged = items != view.items
            let liveChanged = live != view.live
            let focusChanged = selection.focus != view.selection.focus
            let selectionChanged = selection != view.selection
            items = view.items
            live = view.live
            selection = view.selection

            if itemsChanged {
                collectionView.reloadData()
            } else {
                if selectionChanged { refreshVisibleItems() }
                if liveChanged, let item = collectionView.item(at: IndexPath(item: items.count, section: 0)) as? LiveTileItem {
                    item.configure(live, isSelected: selection.isLive)
                }
            }

            if sizeChanged { pendingCenter = true }
            if pendingCenter {
                if scrollToFocus(centered: true) { pendingCenter = false }
            } else if itemsChanged || focusChanged {
                scrollToFocus(centered: false)
            }
        }

        private var targetItemSize = NSSize(width: 1, height: 1)

        /// The flow layout complains (and misbehaves) if an item is taller than the view, which
        /// happens for a moment while SwiftUI grows the strip to a new height, or when the system
        /// switches to always-visible scrollers. Until the target size fits, use the largest that does;
        /// tiling calls back here whenever the height changes.
        @discardableResult
        private func applyItemSizeIfPossible() -> Bool {
            guard let collectionView, let layout = collectionView.collectionViewLayout as? NSCollectionViewFlowLayout,
                  let clipView = collectionView.enclosingScrollView?.contentView else { return false }
            let available = clipView.bounds.height - StripMetrics.verticalInset * 2 - 1
            guard available > 8 else { return false }
            var size = targetItemSize
            if size.height > available {
                size = NSSize(width: (size.width * available / size.height).rounded(), height: available.rounded(.down))
            }
            guard layout.itemSize != size else { return false }
            layout.sectionInset = NSEdgeInsets(top: StripMetrics.verticalInset, left: StripMetrics.horizontalInset,
                                               bottom: StripMetrics.verticalInset, right: StripMetrics.horizontalInset)
            layout.itemSize = size
            // Called from inside the scroll view's tiling pass, where the size change's own
            // invalidation is lost: without this, an empty take's lone live tile (nothing else
            // reloads the strip) stays at the 1×1 placeholder size.
            Task { @MainActor [weak collectionView] in
                collectionView?.collectionViewLayout?.invalidateLayout()
            }
            pendingCenter = true
            return true
        }

        func scrollViewDidLayout() {
            applyItemSizeIfPossible()
            if pendingCenter, scrollToFocus(centered: true) { pendingCenter = false }
        }

        private var focusIndex: Int { selection.focus ?? items.count }

        // MARK: Playhead

        /// Called once per displayed playback frame: restyles at most two visible tiles and scrolls
        /// only when the playing frame leaves the visible part of the strip (a page at a time).
        func setPlayhead(_ index: Int?) {
            guard index != playhead else { return }
            let previous = playhead
            playhead = index
            guard let collectionView else { return }
            for changed in [previous, index].compactMap({ $0 }) {
                if let item = collectionView.item(at: IndexPath(item: changed, section: 0)) {
                    configure(item, at: changed)
                }
            }
            if let index {
                follow(index)
            } else {
                scrollToFocus(centered: false)
            }
        }

        private func follow(_ index: Int) {
            guard let collectionView, let layout = collectionView.collectionViewLayout,
                  let clipView = collectionView.enclosingScrollView?.contentView, clipView.bounds.width > 1,
                  let frame = layout.layoutAttributesForItem(at: IndexPath(item: index, section: 0))?.frame
            else { return }
            let visible = clipView.documentVisibleRect
            guard frame.minX < visible.minX || frame.maxX > visible.maxX else { return }
            // The playing frame goes near the left edge, one frame before it still visible.
            var originX = frame.minX - (frame.width + StripMetrics.spacing) - StripMetrics.horizontalInset
            let contentWidth = max(collectionView.frame.width, layout.collectionViewContentSize.width)
            originX = min(max(0, originX), max(0, contentWidth - visible.width))
            clipView.scroll(to: NSPoint(x: originX, y: visible.minY))
            collectionView.enclosingScrollView?.reflectScrolledClipView(clipView)
        }

        private func refreshVisibleItems() {
            guard let collectionView else { return }
            for indexPath in collectionView.indexPathsForVisibleItems() {
                guard let item = collectionView.item(at: indexPath) else { continue }
                configure(item, at: indexPath.item)
            }
        }

        /// Returns false when the strip has no width yet, so the caller can retry after layout.
        @discardableResult
        private func scrollToFocus(centered: Bool) -> Bool {
            guard let collectionView, let layout = collectionView.collectionViewLayout,
                  let clipView = collectionView.enclosingScrollView?.contentView,
                  clipView.bounds.width > 1 else { return false }
            collectionView.layoutSubtreeIfNeeded()
            guard let frame = layout.layoutAttributesForItem(at: IndexPath(item: focusIndex, section: 0))?.frame else { return false }
            let visible = clipView.documentVisibleRect
            var originX = visible.minX
            if centered {
                originX = frame.midX - visible.width / 2
            } else {
                // Keep one neighbour visible on each side when stepping.
                let margin = min(frame.width + StripMetrics.spacing, visible.width / 3)
                if frame.minX - margin < visible.minX { originX = frame.minX - margin }
                else if frame.maxX + margin > visible.maxX { originX = frame.maxX + margin - visible.width }
            }
            let contentWidth = max(collectionView.frame.width, layout.collectionViewContentSize.width)
            let maxX = max(0, contentWidth - visible.width)
            originX = min(max(0, originX), maxX)
            guard abs(originX - visible.minX) > 0.5 else { return true }
            clipView.scroll(to: NSPoint(x: originX, y: visible.minY))
            collectionView.enclosingScrollView?.reflectScrolledClipView(clipView)
            return true
        }

        private func configure(_ item: NSCollectionViewItem, at index: Int) {
            if let item = item as? FrameTileItem, items.indices.contains(index) {
                let state: TileSelectionState = playhead == index ? .playing
                    : selection.focus == index ? .focused
                    : selection.frames.contains(index) ? .selected : .none
                item.configure(items[index], number: index + 1, state: state, cache: cache)
            } else if let item = item as? LiveTileItem {
                item.configure(live, isSelected: selection.isLive)
            }
        }

        // MARK: Data source

        func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int {
            items.count + 1
        }

        func collectionView(_ collectionView: NSCollectionView,
                            itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem {
            let identifier = indexPath.item < items.count ? FrameTileItem.identifier : LiveTileItem.identifier
            let item = collectionView.makeItem(withIdentifier: identifier, for: indexPath)
            configure(item, at: indexPath.item)
            return item
        }
    }
}

// MARK: - Scroll and collection views

final class StripScrollView: NSScrollView {
    var onLayout: (() -> Void)?

    /// Always overlay scrollers: a legacy scroller would take height from the strip (and appear
    /// and disappear with content width), changing the space thumbnails have.
    override var scrollerStyle: NSScroller.Style {
        get { .overlay }
        set { super.scrollerStyle = .overlay }
    }

    /// Called whenever the scroll view is resized and re-tiles its clip view.
    override func tile() {
        super.tile()
        onLayout?()
    }

    /// The strip only scrolls sideways: a mostly-vertical scroll (mouse wheel, or a vertical
    /// trackpad swipe) is turned into horizontal scrolling. Horizontal swipes pass through.
    override func scrollWheel(with event: NSEvent) {
        guard abs(event.scrollingDeltaY) > abs(event.scrollingDeltaX),
              let cgEvent = event.cgEvent?.copy() else {
            super.scrollWheel(with: event)
            return
        }
        cgEvent.setDoubleValueField(.scrollWheelEventDeltaAxis2, value: cgEvent.getDoubleValueField(.scrollWheelEventDeltaAxis1))
        cgEvent.setDoubleValueField(.scrollWheelEventDeltaAxis1, value: 0)
        cgEvent.setDoubleValueField(.scrollWheelEventPointDeltaAxis2, value: cgEvent.getDoubleValueField(.scrollWheelEventPointDeltaAxis1))
        cgEvent.setDoubleValueField(.scrollWheelEventPointDeltaAxis1, value: 0)
        cgEvent.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: cgEvent.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1))
        cgEvent.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: 0)
        super.scrollWheel(with: NSEvent(cgEvent: cgEvent) ?? event)
    }
}

final class StripCollectionView: NSCollectionView {
    var onClick: ((Int, NSEvent.ModifierFlags) -> Void)?
    var onMagnify: ((Double) -> Void)?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let point = convert(event.locationInWindow, from: nil)
        guard let index = itemIndex(at: point) else { return }
        onClick?(index, event.modifierFlags.intersection([.command, .shift]))
    }

    /// From the layout, not `indexPathForItem(at:)`: that hit-tests item views, and tiles
    /// deliberately don't take hits (so clicks always arrive here).
    private func itemIndex(at point: NSPoint) -> Int? {
        let probe = NSRect(x: point.x - 0.5, y: point.y - 0.5, width: 1, height: 1)
        return collectionViewLayout?.layoutAttributesForElements(in: probe)
            .first { $0.representedElementCategory == .item && $0.frame.contains(point) }?
            .indexPath?.item
    }

    /// Navigation keys are menu commands; keep NSCollectionView's own keyboard selection out of it.
    override func keyDown(with event: NSEvent) {
        nextResponder?.keyDown(with: event)
    }

    override func magnify(with event: NSEvent) {
        onMagnify?(Double(event.magnification))
    }
}

// MARK: - Tiles

enum TileSelectionState { case none, selected, focused, playing }

@MainActor
private enum TileStyle {
    static let cornerRadius: CGFloat = 3
    static let ringInset: CGFloat = -3
    static let ringWidth: CGFloat = 2
    static let placeholder = NSColor(calibratedWhite: 1, alpha: 0.06).cgColor
    static let numberFont = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .medium)
    static let focusedNumberFont = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .semibold)

    static func disableActions(_ body: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        body()
        CATransaction.commit()
    }
}

/// Base tile: picture area on top, number label below, selection ring around the picture.
class TileView: NSView {
    let pictureLayer = CALayer()
    let ringLayer = CALayer()
    let numberField = NSTextField(labelWithString: "")

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        pictureLayer.cornerRadius = TileStyle.cornerRadius
        pictureLayer.masksToBounds = true
        pictureLayer.backgroundColor = TileStyle.placeholder
        ringLayer.cornerRadius = TileStyle.cornerRadius - TileStyle.ringInset
        ringLayer.borderWidth = TileStyle.ringWidth
        ringLayer.borderColor = NSColor.clear.cgColor
        layer?.addSublayer(pictureLayer)
        layer?.addSublayer(ringLayer)
        numberField.alignment = .center
        numberField.font = TileStyle.numberFont
        numberField.lineBreakMode = .byClipping
        addSubview(numberField)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// Clicks go to the collection view, which maps them to items.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    var pictureRect: NSRect {
        let y = StripMetrics.labelHeight + StripMetrics.labelGap
        return NSRect(x: 0, y: y, width: bounds.width, height: max(0, bounds.height - y))
    }

    override func layout() {
        super.layout()
        TileStyle.disableActions {
            pictureLayer.frame = pictureRect
            ringLayer.frame = pictureRect.insetBy(dx: TileStyle.ringInset, dy: TileStyle.ringInset)
        }
        numberField.frame = NSRect(x: -4, y: 0, width: bounds.width + 8, height: StripMetrics.labelHeight)
    }

    func setRing(_ color: NSColor?) {
        TileStyle.disableActions { ringLayer.borderColor = (color ?? .clear).cgColor }
    }
}

final class FrameTileView: TileView {
    func setImage(_ image: CGImage?, fade: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(!fade)
        if fade {
            let transition = CATransition()
            transition.type = .fade
            transition.duration = 0.12
            pictureLayer.add(transition, forKey: "contents")
        }
        pictureLayer.contents = image
        CATransaction.commit()
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        pictureLayer.contentsGravity = .resizeAspectFill
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
}

final class FrameTileItem: NSCollectionViewItem {
    static let identifier = NSUserInterfaceItemIdentifier("FrameTile")
    private let tile = FrameTileView()
    private var shown: FrameItem?
    private var loadTask: Task<Void, Never>?

    override func loadView() { view = tile }

    func configure(_ frame: FrameItem, number: Int, state: TileSelectionState, cache: FrameImageCache) {
        tile.numberField.stringValue = String(format: "%04d", number)
        switch state {
        case .focused:
            tile.setRing(Theme.nsReference)
            tile.numberField.textColor = .white
            tile.numberField.font = TileStyle.focusedNumberFont
        case .playing:
            tile.setRing(Theme.nsPlaying)
            tile.numberField.textColor = Theme.nsPlaying
            tile.numberField.font = TileStyle.focusedNumberFont
        case .selected:
            tile.setRing(Theme.nsReference.withAlphaComponent(0.5))
            tile.numberField.textColor = NSColor(calibratedWhite: 1, alpha: 0.85)
            tile.numberField.font = TileStyle.numberFont
        case .none:
            tile.setRing(nil)
            tile.numberField.textColor = NSColor(calibratedWhite: 1, alpha: 0.42)
            tile.numberField.font = TileStyle.numberFont
        }

        // Same frame and same content: keep the picture (and any load in flight).
        guard frame != shown else { return }
        shown = frame
        loadTask?.cancel()
        loadTask = nil
        if let image = cache.cachedThumbnail(frame.key) {
            tile.setImage(image, fade: false)
            return
        }
        tile.setImage(nil, fade: false)
        loadTask = Task { [weak self] in
            let image = await cache.thumbnail(frame.key)
            guard let self, !Task.isCancelled, self.shown == frame else { return }
            self.tile.setImage(image, fade: true)
        }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        loadTask?.cancel()
        loadTask = nil
        shown = nil
        tile.setImage(nil, fade: false)
    }
}

final class LiveTileView: TileView {
    private let dotLayer = CALayer()
    private let titleField = NSTextField(labelWithString: "LIVE")
    private let detailField = NSTextField(labelWithString: "")

    override init(frame: NSRect) {
        super.init(frame: frame)
        pictureLayer.backgroundColor = NSColor(calibratedWhite: 0.04, alpha: 1).cgColor
        pictureLayer.borderWidth = 1
        pictureLayer.borderColor = NSColor(calibratedWhite: 1, alpha: 0.08).cgColor
        dotLayer.cornerRadius = 3.5
        layer?.addSublayer(dotLayer)
        titleField.font = .systemFont(ofSize: 10, weight: .bold)
        titleField.attributedStringValue = NSAttributedString(string: "LIVE", attributes: [
            .kern: 1.2, .font: NSFont.systemFont(ofSize: 10, weight: .bold), .foregroundColor: NSColor.white,
        ])
        detailField.font = .systemFont(ofSize: 9, weight: .medium)
        detailField.textColor = NSColor(calibratedWhite: 1, alpha: 0.5)
        detailField.alignment = .center
        detailField.lineBreakMode = .byTruncatingTail
        addSubview(titleField)
        addSubview(detailField)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func configure(_ state: LiveTileState, isSelected: Bool) {
        TileStyle.disableActions {
            dotLayer.backgroundColor = (state.isConnected ? Theme.nsLive : NSColor(calibratedWhite: 0.5, alpha: 1)).cgColor
            dotLayer.opacity = state.isCapturing ? 0.4 : 1
        }
        detailField.stringValue = state.isCapturing ? "Capturing…" : state.detail
        numberField.stringValue = String(format: "%04d", state.nextFrameNumber)
        numberField.textColor = isSelected ? Theme.nsLive : NSColor(calibratedWhite: 1, alpha: 0.3)
        numberField.font = isSelected ? TileStyle.focusedNumberFont : TileStyle.numberFont
        setRing(isSelected ? Theme.nsLive : nil)
        let compact = pictureRect.height < 60
        detailField.isHidden = compact
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let picture = pictureRect
        titleField.sizeToFit()
        let title = titleField.frame.size
        let groupWidth = 7 + 5 + title.width
        let compact = picture.height < 60
        let centerY = compact ? picture.midY : picture.midY + 6
        let originX = picture.midX - groupWidth / 2
        TileStyle.disableActions {
            dotLayer.frame = NSRect(x: originX, y: centerY - 3.5, width: 7, height: 7)
        }
        titleField.frame = NSRect(x: originX + 12, y: centerY - title.height / 2, width: title.width, height: title.height)
        detailField.frame = NSRect(x: picture.minX + 4, y: centerY - 22, width: picture.width - 8, height: 12)
    }
}

final class LiveTileItem: NSCollectionViewItem {
    static let identifier = NSUserInterfaceItemIdentifier("LiveTile")
    private let tile = LiveTileView()

    override func loadView() { view = tile }

    func configure(_ state: LiveTileState, isSelected: Bool) {
        tile.configure(state, isSelected: isSelected)
    }
}


#if DEBUG || STRIP_BENCHMARK
/// Instruments-free smoothness check, debug builds only. Launch with
/// `-StripBenchmark YES` (or `defaults write … StripBenchmark -bool YES`): after the window settles
/// it scrolls the strip end to end at a fixed speed, steps the selection through every frame at
/// 24 fps, then duplicates the middle frame (an insert) and counts the thumbnails decoded again.
/// Frame-interval statistics and decode counts go to stderr. It changes the open take (the insert)
/// and quits when done: run it on a scratch copy of a project.
@MainActor
final class StripBenchmark: NSObject {
    private static var running: StripBenchmark?
    /// The workspace the benchmark drives (set by the strip when it appears).
    static weak var model: WorkspaceModel?

    private weak var collectionView: NSCollectionView?
    private var link: CADisplayLink?
    private var phase = 0
    private var last: CFTimeInterval = 0
    private var intervals: [Double] = []
    private var expected: Double = 1.0 / 60
    private var stepIndex = 0
    private var nextStepTime: CFTimeInterval = 0
    private var started: CFTimeInterval = 0

    static func startIfRequested(collectionView: NSCollectionView) {
        guard UserDefaults.standard.bool(forKey: "StripBenchmark"), running == nil else { return }
        let benchmark = StripBenchmark(collectionView: collectionView)
        running = benchmark
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(3))
            benchmark.begin()
        }
    }

    private init(collectionView: NSCollectionView) {
        self.collectionView = collectionView
    }

    private var count: Int { Self.model?.frameCount ?? 0 }
    private func select(_ index: Int) { Self.model?.selectFrame(index) }

    private func log(_ text: String) { FileHandle.standardError.write(Data(("[StripBenchmark] " + text + "\n").utf8)) }

    private func begin() {
        guard let collectionView, let clip = collectionView.enclosingScrollView?.contentView else { return }
        clip.scroll(to: .zero)
        select(0)
        link = collectionView.displayLink(target: self, selector: #selector(tick(_:)))
        link?.add(to: .main, forMode: .common)
        log("start: \(count) frames, content width \(Int(collectionView.frame.width)) pt")
    }

    @objc private func tick(_ link: CADisplayLink) {
        let now = link.timestamp
        expected = link.targetTimestamp - link.timestamp
        if last > 0 { intervals.append(now - last) }
        last = now
        if started == 0 { started = now; nextStepTime = now }
        guard let collectionView, let clip = collectionView.enclosingScrollView?.contentView else { return finish() }
        switch phase {
        case 0: // scroll right at 3000 pt/s
            let x = clip.bounds.minX + 3000 * expected
            let maxX = collectionView.frame.width - clip.bounds.width
            clip.scroll(to: NSPoint(x: min(x, maxX), y: 0))
            collectionView.enclosingScrollView?.reflectScrolledClipView(clip)
            if x >= maxX { report("scroll →"); phase = 1; stepIndex = 0 }
        case 1: // step selection at 24 fps (each step scrolls the strip and decodes the canvas image)
            if now >= nextStepTime {
                nextStepTime = now + 1.0 / 24
                if stepIndex < count { select(stepIndex); stepIndex += 1 } else {
                    report("step 24 fps")
                    phase = 2
                    link.isPaused = true
                    Task { await self.insertTest() }
                }
            }
        default: break
        }
    }

    /// Caches every thumbnail, duplicates the middle frame, then asks for every thumbnail again:
    /// the decodes in between are the cost of the insert.
    private func insertTest() async {
        guard let model = Self.model else { return finish() }
        let cache = model.cache
        func allThumbnails() async {
            await withTaskGroup(of: Void.self) { group in
                for key in model.items.map(\.key) { group.addTask { _ = await cache.thumbnail(key) } }
            }
        }
        await allThumbnails()
        let middle = model.frameCount / 2
        model.selectFrame(middle)
        try? await Task.sleep(for: .seconds(1))
        let before = cache.thumbnailDecodeCount
        let start = CACurrentMediaTime()
        model.duplicateSelected()
        let elapsed = CACurrentMediaTime() - start
        try? await Task.sleep(for: .seconds(1))
        let visible = cache.thumbnailDecodeCount - before
        await allThumbnails()
        let total = cache.thumbnailDecodeCount - before
        log("insert at \(middle + 1) of \(model.frameCount - 1): duplicate took \(String(format: "%.1f", elapsed * 1000)) ms; "
            + "thumbnails decoded: \(visible) for the visible strip, \(total) to show every frame again")
        finish()
    }

    private func report(_ name: String) {
        defer { intervals.removeAll(); last = 0; started = 0 }
        guard !intervals.isEmpty else { return }
        let sorted = intervals.sorted()
        let ms = { (v: Double) in String(format: "%.1f", v * 1000) }
        let hitches = intervals.filter { $0 > expected * 1.5 }.count
        let p = { (q: Double) in sorted[min(sorted.count - 1, Int(Double(sorted.count) * q))] }
        log("\(name): \(intervals.count) frames, expected \(ms(expected)) ms, median \(ms(p(0.5))) ms, p99 \(ms(p(0.99))) ms, max \(ms(sorted.last!)) ms, hitches(>1.5x) \(hitches)")
    }

    private func finish() {
        link?.invalidate()
        link = nil
        log("done")
        StripBenchmark.running = nil
        NSApp.terminate(nil)
    }
}
#endif
