import AppKit
import CameraKit
import FrameCache
import Observation
import Playback
import ProjectStore

/// What the strip has selected. `focus` is the frame the canvas shows; `nil` is the live slot
/// (index `frames.count` in the strip). Invariant: `focus == nil` ⇔ `frames.isEmpty`, otherwise
/// `focus ∈ frames`.
struct FrameSelection: Equatable, Sendable {
    var frames: IndexSet = []
    var focus: Int?
    /// Where a ⇧-click range starts.
    var anchor: Int?

    static let live = FrameSelection()
    static func single(_ index: Int) -> FrameSelection {
        FrameSelection(frames: [index], focus: index, anchor: index)
    }

    var isLive: Bool { focus == nil }
    /// The selected frame when exactly one is selected.
    var singleFrame: Int? { frames.count == 1 ? focus : nil }
}

/// One frame as the strip and canvas see it.
struct FrameItem: Equatable, Sendable {
    let id: UUID
    let key: FrameImageKey
}

/// An onion-skin layer: a neighbouring frame and its opacity.
struct OnionFrame: Equatable, Sendable {
    let key: FrameImageKey
    let opacity: Float
}

/// Receives the playing frame without going through SwiftUI (once per displayed frame).
@MainActor
protocol PlayheadFollowing: AnyObject {
    func setPlayhead(_ index: Int?)
}

/// The project workspace: camera sources, the open project's take, selection and undoable
/// frame operations. M2 uses one fixed take; M4 adds the scene/take explorer.
@MainActor
@Observable
final class WorkspaceModel {
    enum CanvasMode: Equatable {
        case live
        /// A selected frame, by index.
        case frame(Int)
        /// Playback is running; the frame shown is `playback.currentIndex`.
        case playback
    }

    struct StatusMessage: Identifiable {
        let id = UUID()
        let text: String
        let isError: Bool
    }

    nonisolated static let takeRelativePath = "Scenes/Scene 1/takes/take_01"
    nonisolated static let projectDefaultsKey = "projectFolder"
    nonisolated static let stripHeightDefaultsKey = "timelineThumbnailHeight"
    nonisolated static let stripHeightRange: ClosedRange<Double> = 48...160

    let registry: CameraSourceRegistry
    let cache = FrameImageCache()
    let playback: PlaybackController
    var selectedSourceID: String?

    private(set) var projectRoot: URL?
    private(set) var store: TakeStore?
    /// Mirror of `store.frames` with cache keys, rebuilt after every change.
    private(set) var items: [FrameItem] = []
    private(set) var selection: FrameSelection = .live {
        didSet {
            // Decode the neighbours of the shown frame ahead of time, so stepping stays instant.
            if let focus = selection.focus, focus != oldValue.focus { prefetchAround(focus) }
        }
    }
    private(set) var isCapturing = false
    /// Thumbnail height in the strip, in points.
    private(set) var stripThumbnailHeight: Double
    /// Still format for captures. HEIC by default; other formats become a setting later.
    var preferredFormat: StillFormat = .heic
    var message: StatusMessage?
    /// Shown once after opening a take whose folder disagreed with its metadata.
    var reconciliationNotice: ReconciliationReport?
    /// The open take's playback and onion-skin settings (saved to take.json shortly after a change).
    private(set) var settings = TakeSettings()
    /// Bumped when display images must be requested again (new size or colour space).
    private(set) var displayGeneration = 0

    /// The window's undo manager, set by the window when it appears.
    @ObservationIgnored weak var undoManager: UndoManager?
    /// The canvas (display-link view for playback, target for playback frames).
    @ObservationIgnored weak var canvasView: CanvasView?
    /// The strip, which highlights and follows the playing frame.
    @ObservationIgnored weak var stripPlayhead: (any PlayheadFollowing)?
    /// Cache key of every frame by id, to find frames that were removed or got new content.
    @ObservationIgnored private var keysByID: [UUID: FrameImageKey] = [:]
    /// Selection when playback started (restored by `.returnToStart`).
    @ObservationIgnored private var playbackOrigin: FrameSelection?
    /// Display size / colour space that arrived during playback (applying it clears decoded images).
    @ObservationIgnored private var pendingDisplayTarget: (maxPixel: Int, colorSpace: CGColorSpace?)?
    @ObservationIgnored private var settingsSaveTask: Task<Void, Never>?
    @ObservationIgnored private var terminateObserver: NSObjectProtocol?

    init() {
        #if DEBUG
        // Development: `-MockCameraFolder <path>` makes the mock camera show that folder's images.
        let mockFolder = UserDefaults.standard.string(forKey: "MockCameraFolder").map { URL(fileURLWithPath: $0) }
        registry = CameraSourceRegistry(mockFolder: mockFolder)
        if mockFolder != nil { selectedSourceID = registry.mock.id }
        #else
        registry = CameraSourceRegistry()
        #endif
        playback = PlaybackController(cache: cache)
        let savedHeight = UserDefaults.standard.double(forKey: Self.stripHeightDefaultsKey)
        stripThumbnailHeight = savedHeight > 0 ? Self.stripHeightRange.clamp(savedHeight) : 72
        if let path = UserDefaults.standard.string(forKey: Self.projectDefaultsKey) {
            let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true)
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue {
                openProject(at: url)
            }
        }
        registry.start()
        playback.onFrame = { [weak self] index, image in self?.playbackShowed(index, image: image) }
        playback.onFinish = { [weak self] index in self?.endPlayback(selecting: index) }
        terminateObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.saveSettingsNow() }
        }
    }

    // MARK: Derived state

    var sources: [any CameraSource] { registry.sources }

    var selectedSource: (any CameraSource)? {
        sources.first { $0.id == selectedSourceID } ?? sources.first
    }

    var frameCount: Int { items.count }
    /// Strip index of the live slot.
    var liveIndex: Int { items.count }

    var canvasMode: CanvasMode {
        if playback.isPlaying { return .playback }
        if let focus = selection.focus, focus < items.count { return .frame(focus) }
        return .live
    }

    var canCapture: Bool {
        guard let source = selectedSource else { return false }
        return source.connectionState.isConnected && store != nil && !isCapturing
    }

    var canRetake: Bool { canCapture && selection.singleFrame != nil }
    var canPlay: Bool { !items.isEmpty }
    var isPlaying: Bool { playback.isPlaying }
    var canDuplicate: Bool { store != nil && selection.singleFrame != nil }
    var canDelete: Bool { store != nil && !selection.frames.isEmpty }
    var hasProject: Bool { store != nil }

    /// Width / height of the take's frames, for strip tiles. 4:3 until a frame says otherwise.
    var frameAspect: Double {
        guard let size = store?.frames.first?.dimensions, size.width > 0, size.height > 0 else { return 4.0 / 3.0 }
        return Double(size.width) / Double(size.height)
    }

    func record(at index: Int) -> FrameRecord? {
        guard let store, store.frames.indices.contains(index) else { return nil }
        return store.frames[index]
    }

    func key(at index: Int) -> FrameImageKey? {
        items.indices.contains(index) ? items[index].key : nil
    }

    var deleteTitle: String {
        let n = selection.frames.count
        return n > 1 ? "Move \(n) Frames to Trash" : "Move Frame to Trash"
    }

    // MARK: Sources

    func select(_ source: any CameraSource) {
        let previous = selectedSource
        selectedSourceID = source.id
        Task {
            if let previous, previous.id != source.id { await previous.stop() }
            await start(source)
        }
    }

    func startSelected() {
        guard let source = selectedSource else { return }
        Task { await start(source) }
    }

    private func start(_ source: any CameraSource) async {
        do { try await source.start() } catch {
            show(error.localizedDescription, error: true)
        }
    }

    /// HEIC unless the source can't, then the first format it supports.
    private func captureFormat(for source: any CameraSource) -> StillFormat {
        let supported = source.capabilities.supportedStillFormats
        if supported.isEmpty || supported.contains(preferredFormat) { return preferredFormat }
        return supported.first ?? preferredFormat
    }

    // MARK: Project

    func chooseProject() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Open Project"
        panel.message = "Choose a project folder. Frames are saved in \(Self.takeRelativePath)."
        if let projectRoot { panel.directoryURL = projectRoot.deletingLastPathComponent() }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        openProject(at: url)
    }

    func openProject(at root: URL) {
        let directory = root.appendingPathComponent(Self.takeRelativePath, isDirectory: true)
        interruptPlayback()
        saveSettingsNow()
        do {
            let store = try TakeStore(directory: directory)
            undoManager?.removeAllActions(withTarget: self)
            cache.removeAll()
            projectRoot = root
            self.store = store
            settings = store.settings
            selection = .live
            rebuildItems()
            reconciliationNotice = store.reconciliation.isClean ? nil : store.reconciliation
            UserDefaults.standard.set(root.path, forKey: Self.projectDefaultsKey)
        } catch {
            show("Could not open \(root.lastPathComponent): \(error.localizedDescription)", error: true)
        }
    }

    /// Re-reads the take from disk (disk wins). Undo history is cleared: it may no longer apply.
    func reloadTake() {
        guard let store else { return }
        interruptPlayback()
        saveSettingsNow()
        do {
            try store.reload()
            undoManager?.removeAllActions(withTarget: self)
            settings = store.settings
            rebuildItems()
            selection = clamped(selection)
            reconciliationNotice = store.reconciliation.isClean ? nil : store.reconciliation
        } catch {
            show(error.localizedDescription, error: true)
        }
    }

    private func rebuildItems() {
        guard let store else {
            items = []
            keysByID = [:]
            return
        }
        var newItems: [FrameItem] = []
        var newKeys: [UUID: FrameImageKey] = [:]
        newItems.reserveCapacity(store.frames.count)
        newKeys.reserveCapacity(store.frames.count)
        for frame in store.frames {
            let key = FrameImageKey(url: store.url(of: frame), version: frame.contentVersion)
            newItems.append(FrameItem(id: frame.id, key: key))
            newKeys[frame.id] = key
        }
        // Keys are exact ((url, contentVersion) never names two images), so nothing cached is ever
        // wrong and no blanket invalidation is needed:
        // - renumbered frames (same content, new file name) have their images re-filed under the
        //   new key, so an insert or delete decodes nothing again;
        // - frames that were removed or got new content are dropped early, to free memory, but only
        //   when no current frame uses that file name (invalidate(url:) drops every key of a URL);
        //   otherwise their stale keys just age out of the LRU.
        var moves: [FrameImageMove] = []
        for (id, newKey) in newKeys {
            if let oldKey = keysByID[id], oldKey.version == newKey.version, oldKey.url != newKey.url {
                moves.append(FrameImageMove(from: oldKey, to: newKey.url))
            }
        }
        cache.applyMoves(moves)
        let liveURLs = Set(newItems.map(\.key.url))
        for (id, oldKey) in keysByID where newKeys[id]?.version != oldKey.version && !liveURLs.contains(oldKey.url) {
            cache.invalidate(url: oldKey.url)
        }
        keysByID = newKeys
        if items != newItems { items = newItems }
    }

    // MARK: Capture

    func capture() { startCapture(retaking: nil) }

    func retake() {
        guard canRetake, let index = selection.singleFrame, let record = record(at: index) else { return }
        startCapture(retaking: record.id)
    }

    private func startCapture(retaking frameID: UUID?) {
        interruptPlayback()
        guard canCapture, let source = selectedSource, let store, let root = projectRoot else { return }
        let format = captureFormat(for: source)
        isCapturing = true
        Task {
            defer { isCapturing = false }
            do {
                let photo = try await source.capturePhoto(format: format)
                guard self.store === store else {
                    throw CameraError.captureFailed("The project changed while capturing; the frame was not saved")
                }
                let incoming = IncomingFrame(data: photo.data, format: photo.format, dimensions: photo.dimensions,
                                             capturedAt: photo.capturedAt, settings: photo.settings)
                let operation: FrameOperation
                if let frameID {
                    // The frame may have moved (undo, delete) while the shutter was out: find it again.
                    guard let index = store.frames.firstIndex(where: { $0.id == frameID }) else {
                        throw CameraError.captureFailed("The frame being retaken no longer exists")
                    }
                    operation = .retake(at: index, with: incoming)
                } else {
                    operation = .capture(incoming)
                }
                try perform(operation)
                if let report = source.capabilityReport { try? CapabilityReportWriter.write(report, toProject: root) }
                let name = frameID.flatMap { id in store.frames.first { $0.id == id } }?.fileName
                    ?? store.frames.last?.fileName ?? "frame"
                show("Saved \(name) — \(photo.dimensions) (\(String(format: "%.1f", photo.dimensions.megapixels)) MP)", error: false)
            } catch {
                show(error.localizedDescription, error: true)
            }
        }
    }

    func writeCapabilityReport() {
        guard let report = selectedSource?.capabilityReport, let projectRoot else { return }
        do {
            try CapabilityReportWriter.write(report, toProject: projectRoot)
            show("Wrote .stillframe/camera-capabilities.json", error: false)
        } catch {
            show(error.localizedDescription, error: true)
        }
    }

    // MARK: Frame operations

    func duplicateSelected() {
        interruptPlayback()
        guard canDuplicate, let index = selection.singleFrame else { return }
        run(.duplicate(at: index))
    }

    func deleteSelected() {
        interruptPlayback()
        guard canDelete else { return }
        run(.delete(at: selection.frames))
    }

    private func run(_ operation: FrameOperation) {
        do { try perform(operation) } catch {
            show(error.localizedDescription, error: true)
        }
    }

    /// Applies an operation and registers its inverse. Undoing restores the selection from before
    /// the operation; redoing (the inverse's inverse, registered while undoing) restores the one after.
    private func perform(_ operation: FrameOperation, actionName: String? = nil,
                         selectionAfter: FrameSelection? = nil) throws {
        guard let store else { return }
        interruptPlayback()
        let name = actionName ?? operation.actionName
        let before = selection
        let applied = try store.apply(operation)
        rebuildItems()
        selection = clamped(selectionAfter ?? Self.selection(suggested: applied.selection))
        guard let undoManager else { return }
        let inverse = applied.inverse
        undoManager.registerUndo(withTarget: self) { model in
            MainActor.assumeIsolated {
                model.performFromUndoManager(inverse, actionName: name, selectionAfter: before, store: store)
            }
        }
        undoManager.setActionName(name)
    }

    private func performFromUndoManager(_ operation: FrameOperation, actionName: String,
                                        selectionAfter: FrameSelection, store: TakeStore) {
        guard self.store === store else { return }
        do {
            try perform(operation, actionName: actionName, selectionAfter: selectionAfter)
        } catch {
            // e.g. the Trash was emptied: the frame can't come back. Say so; don't fail silently.
            show("Couldn’t \(actionName): \(error.localizedDescription)", error: true)
            // The take may be partly changed; resync from disk.
            try? store.reload()
            rebuildItems()
            selection = clamped(selection)
        }
    }

    private static func selection(suggested index: Int?) -> FrameSelection {
        index.map(FrameSelection.single) ?? .live
    }

    private func clamped(_ selection: FrameSelection) -> FrameSelection {
        let count = items.count
        var result = selection
        result.frames = IndexSet(selection.frames.filter { $0 < count })
        if let focus = result.focus, !result.frames.contains(focus) {
            result.focus = result.frames.last
        }
        if result.focus == nil, let focus = selection.focus, count > 0, result.frames.isEmpty {
            // The focused frame went away (e.g. deleted from disk): stay near where it was.
            result = .single(min(focus, count - 1))
        }
        if let anchor = result.anchor, anchor >= count { result.anchor = result.focus }
        if result.frames.isEmpty { result = .live }
        return result
    }

    // MARK: Selection & navigation

    /// A click in the strip. ⌘ toggles a frame, ⇧ extends from the anchor; the live slot is
    /// always selected on its own.
    func click(stripIndex index: Int, modifiers: NSEvent.ModifierFlags) {
        guard index >= 0 else { return }
        interruptPlayback()
        if index >= items.count {
            selection = .live
            return
        }
        if modifiers.contains(.command) {
            var next = selection
            if next.frames.contains(index) {
                next.frames.remove(index)
                if next.focus == index { next.focus = next.frames.integerLessThan(index) ?? next.frames.first }
            } else {
                next.frames.insert(index)
                next.focus = index
            }
            next.anchor = index
            selection = next.frames.isEmpty ? .live : next
        } else if modifiers.contains(.shift), let anchor = selection.anchor ?? selection.focus {
            let range = min(anchor, index)...max(anchor, index)
            selection = FrameSelection(frames: IndexSet(integersIn: range), focus: index, anchor: anchor)
        } else {
            selection = .single(index)
        }
    }

    func selectFrame(_ index: Int) {
        guard items.indices.contains(index) else { return }
        interruptPlayback()
        selection = .single(index)
    }

    func showLive() {
        interruptPlayback()
        selection = .live
    }

    func stepBackward() {
        interruptPlayback(selectingCurrentFrame: true)
        if let focus = selection.focus {
            selectFrame(max(focus - 1, 0))
        } else if !items.isEmpty {
            selectFrame(items.count - 1)
        }
    }

    func stepForward() {
        interruptPlayback(selectingCurrentFrame: true)
        guard let focus = selection.focus else { return }
        if focus + 1 < items.count { selectFrame(focus + 1) } else { showLive() }
    }

    func goToFirst() {
        if !items.isEmpty { selectFrame(0) }
    }

    /// Decodes the neighbours of the shown frame ahead of time (called when the focus moves).
    func prefetchAround(_ index: Int) {
        // Playback keeps its own look-ahead; a prefetch here would cancel it.
        guard !playback.isPlaying else { return }
        let keys = [index + 1, index - 1, index + 2].compactMap { key(at: $0) }
        cache.prefetchDisplayImages(keys)
    }

    // MARK: Timeline zoom

    func zoomTimelineIn() { setStripThumbnailHeight(stripThumbnailHeight * 1.25) }
    func zoomTimelineOut() { setStripThumbnailHeight(stripThumbnailHeight / 1.25) }
    var canZoomTimelineIn: Bool { stripThumbnailHeight < Self.stripHeightRange.upperBound }
    var canZoomTimelineOut: Bool { stripThumbnailHeight > Self.stripHeightRange.lowerBound }

    /// Pinch: `magnification` is the event's incremental magnification.
    func magnifyTimeline(by magnification: Double) {
        setStripThumbnailHeight(stripThumbnailHeight * (1 + magnification))
    }

    private func setStripThumbnailHeight(_ height: Double) {
        let clampedHeight = Self.stripHeightRange.clamp(height.rounded())
        guard clampedHeight != stripThumbnailHeight else { return }
        stripThumbnailHeight = clampedHeight
        UserDefaults.standard.set(clampedHeight, forKey: Self.stripHeightDefaultsKey)
    }

    // MARK: Playback

    /// Space: plays from the selection, or pauses (stops and selects per the stop behaviour).
    func togglePlayback() {
        if playback.isPlaying { stopPlayback() } else { startPlayback() }
    }

    /// Plays from the selected frame; with live selected, per `liveStart`.
    func startPlayback(from index: Int? = nil, options: PlaybackOptions? = nil) {
        guard !playback.isPlaying, !items.isEmpty, let view = canvasView, view.window != nil else { return }
        let count = items.count
        let start: Int
        if let index {
            start = min(max(index, 0), count - 1)
        } else if let focus = selection.focus {
            start = min(focus, count - 1)
        } else {
            switch settings.playback.liveStart {
            case .fromFirstFrame: start = 0
            case .lastFrames: start = max(0, count - settings.playback.liveStartFrameCount)
            }
        }
        playbackOrigin = selection
        playback.play(keys: items.map(\.key), from: start, options: options ?? playbackOptions, displayLinkView: view)
    }

    /// Space while playing, Esc, the pause button: stops and selects per the stop behaviour.
    func stopPlayback() {
        guard playback.isPlaying else { return }
        endPlayback(selecting: playback.stop())
    }

    /// Selection changes, captures and operations stop playback first. The selection goes back to
    /// what it was when playback started (what the menus refer to), or to the frame on screen.
    private func interruptPlayback(selectingCurrentFrame: Bool = false) {
        guard playback.isPlaying else { return }
        let current = playback.currentIndex
        playback.stop()
        finishPlayback()
        if selectingCurrentFrame, let current, items.indices.contains(current) {
            selection = .single(current)
        }
    }

    /// Natural end (non-looping), or a stop: `index` is what the controller suggests per stopBehavior.
    private func endPlayback(selecting index: Int?) {
        let origin = finishPlayback()
        switch settings.playback.stopBehavior {
        case .returnToStart:
            if let origin { selection = clamped(origin) }
        case .stayOnCurrent:
            if let index, items.indices.contains(index) { selection = .single(index) }
        }
    }

    /// Restores the canvas and strip, applies deferred display changes, logs the run.
    @discardableResult
    private func finishPlayback() -> FrameSelection? {
        let origin = playbackOrigin
        playbackOrigin = nil
        stripPlayhead?.setPlayhead(nil)
        let stats = playback.stats
        Self.log("playback: \(stats.framesShown) frames shown, \(stats.framesLate) late, max lateness "
                 + String(format: "%.1f", stats.maxLatenessMs) + " ms")
        if let pending = pendingDisplayTarget {
            pendingDisplayTarget = nil
            updateDisplayTarget(maxPixel: pending.maxPixel, colorSpace: pending.colorSpace)
        }
        return origin
    }

    /// Once per displayed frame, straight to the canvas layer and the strip (no SwiftUI).
    private func playbackShowed(_ index: Int, image: CGImage?) {
        guard playback.isPlaying else { return }
        canvasView?.showPlaybackFrame(image, key: key(at: index))
        stripPlayhead?.setPlayhead(index)
    }

    var playbackOptions: PlaybackOptions {
        let stored = settings.playback
        var options = PlaybackOptions()
        options.fps = stored.fps
        options.loop = stored.loop
        options.stopBehavior = PlaybackStopBehavior(rawValue: stored.stopBehavior.rawValue) ?? .returnToStart
        options.liveStart = PlaybackLiveStart(rawValue: stored.liveStart.rawValue) ?? .lastFrames
        options.liveStartFrameCount = stored.liveStartFrameCount
        return options
    }

    /// Maps Playback's options back onto the stored settings (fields are identical).
    static func playbackSettings(_ options: PlaybackOptions) -> PlaybackSettings {
        PlaybackSettings(
            fps: options.fps, loop: options.loop,
            stopBehavior: PlaybackSettings.StopBehavior(rawValue: options.stopBehavior.rawValue) ?? .returnToStart,
            liveStart: PlaybackSettings.LiveStart(rawValue: options.liveStart.rawValue) ?? .lastFrames,
            liveStartFrameCount: options.liveStartFrameCount)
    }

    // MARK: Onion skin

    func toggleOnionSkin() {
        updateSettings { $0.onionSkin.enabled.toggle() }
    }

    /// Layers to draw over the canvas, farthest first (so nearer frames end up on top). Live mode:
    /// the last `framesBefore` frames. Selected frame: `framesBefore` before and `framesAfter` after.
    /// None during playback.
    var onionFrames: [OnionFrame] {
        let onion = settings.onionSkin
        guard onion.enabled, !items.isEmpty else { return [] }
        var entries: [(index: Int, distance: Int)] = []
        switch canvasMode {
        case .playback:
            return []
        case .live:
            for k in stride(from: 1, through: onion.framesBefore, by: 1) where items.count - k >= 0 {
                entries.append((items.count - k, k))
            }
        case .frame(let focus):
            for k in stride(from: 1, through: onion.framesBefore, by: 1) where focus - k >= 0 {
                entries.append((focus - k, k))
            }
            for k in stride(from: 1, through: onion.framesAfter, by: 1) where focus + k < items.count {
                entries.append((focus + k, k))
            }
        }
        return entries
            .sorted { $0.distance != $1.distance ? $0.distance > $1.distance : $0.index < $1.index }
            .compactMap { entry in
                let opacity = Float(onion.opacity(atDistance: entry.distance))
                guard opacity > 0.001 else { return nil }
                return OnionFrame(key: items[entry.index].key, opacity: opacity)
            }
    }

    // MARK: Settings

    /// Changes the take's settings now and saves them to take.json shortly after (rapid changes,
    /// such as dragging a slider, are coalesced into one write). Not undoable.
    func updateSettings(_ change: (inout TakeSettings) -> Void) {
        var next = settings
        change(&next)
        next.clamp()
        guard next != settings else { return }
        let playbackChanged = next.playback != settings.playback
        settings = next
        if playbackChanged, playback.isPlaying { playback.update(options: playbackOptions) }
        guard store != nil else { return }
        settingsSaveTask?.cancel()
        settingsSaveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            self?.saveSettingsNow()
        }
    }

    /// Writes pending settings to the open take (before switching takes, and on quit).
    func saveSettingsNow() {
        settingsSaveTask?.cancel()
        settingsSaveTask = nil
        guard let store, store.settings != settings else { return }
        do {
            try store.updateSettings(settings)
        } catch {
            show("Couldn’t save the take’s settings: \(error.localizedDescription)", error: true)
        }
    }

    // MARK: Display target

    /// The canvas's needs: display images no larger than `maxPixel` on their long side, rendered in
    /// the screen's colour space (so Core Animation draws them without converting on the main
    /// thread). Applying a change drops decoded display images, so it waits while playing.
    func updateDisplayTarget(maxPixel: Int, colorSpace: CGColorSpace?) {
        if playback.isPlaying {
            pendingDisplayTarget = (maxPixel, colorSpace)
            return
        }
        var changed = false
        if let colorSpace, cache.targetColorSpace.map({ $0 != colorSpace }) ?? true {
            cache.targetColorSpace = colorSpace
            changed = true
        }
        if maxPixel != cache.displayMaxPixel {
            cache.displayMaxPixel = maxPixel
            changed = true
        }
        if changed {
            let spaceName = colorSpace.map { ($0.name as String?) ?? String(describing: $0) } ?? "file colour spaces"
            Self.log("display target: \(maxPixel) px, \(spaceName)")
            displayGeneration += 1
        }
    }

    nonisolated static func log(_ text: String) {
        FileHandle.standardError.write(Data(("[Stillframe] " + text + "\n").utf8))
    }

    // MARK: Messages

    func show(_ text: String, error: Bool) {
        message = StatusMessage(text: text, isError: error)
    }
}

extension ClosedRange where Bound == Double {
    func clamp(_ value: Double) -> Double { Swift.min(Swift.max(value, lowerBound), upperBound) }
}
