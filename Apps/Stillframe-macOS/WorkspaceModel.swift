import AppKit
import CameraKit
import FrameCache
import Observation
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

/// The project workspace: camera sources, the open project's take, selection and undoable
/// frame operations. M2 uses one fixed take; M4 adds the scene/take explorer.
@MainActor
@Observable
final class WorkspaceModel {
    enum CanvasMode: Equatable {
        case live
        /// A selected frame, by index.
        case frame(Int)
        /// M3: playback. Not produced yet; the canvas treats it like `.frame`.
        case playback(Int)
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

    let registry = CameraSourceRegistry()
    let cache = FrameImageCache()
    /// Canvas-ready (screen colour-matched) display images, on top of `cache`.
    let canvasImages: CanvasImageProvider
    var selectedSourceID: String?

    private(set) var projectRoot: URL?
    private(set) var store: TakeStore?
    /// Mirror of `store.frames` with cache keys, rebuilt after every change.
    private(set) var items: [FrameItem] = []
    private(set) var selection: FrameSelection = .live
    private(set) var isCapturing = false
    /// Thumbnail height in the strip, in points.
    private(set) var stripThumbnailHeight: Double
    /// Still format for captures. HEIC by default; other formats become a setting later.
    var preferredFormat: StillFormat = .heic
    var message: StatusMessage?
    /// Shown once after opening a take whose folder disagreed with its metadata.
    var reconciliationNotice: ReconciliationReport?

    /// The window's undo manager, set by the window when it appears.
    @ObservationIgnored weak var undoManager: UndoManager?
    @ObservationIgnored private var identities: [URL: FrameIdentity] = [:]

    private struct FrameIdentity: Equatable {
        let id: UUID
        let version: Int
    }

    init() {
        canvasImages = CanvasImageProvider(cache: cache)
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
        if let focus = selection.focus, focus < items.count { return .frame(focus) }
        return .live
    }

    var canCapture: Bool {
        guard let source = selectedSource else { return false }
        return source.connectionState.isConnected && store != nil && !isCapturing
    }

    var canRetake: Bool { canCapture && selection.singleFrame != nil }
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
        do {
            let store = try TakeStore(directory: directory)
            undoManager?.removeAllActions(withTarget: self)
            cache.removeAll()
            canvasImages.removeAll()
            projectRoot = root
            self.store = store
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
        do {
            try store.reload()
            undoManager?.removeAllActions(withTarget: self)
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
            identities = [:]
            return
        }
        var newItems: [FrameItem] = []
        var newIdentities: [URL: FrameIdentity] = [:]
        newItems.reserveCapacity(store.frames.count)
        for frame in store.frames {
            let url = store.url(of: frame)
            newItems.append(FrameItem(id: frame.id, key: FrameImageKey(url: url, version: frame.contentVersion)))
            newIdentities[url] = FrameIdentity(id: frame.id, version: frame.contentVersion)
        }
        // Renumbering moves a different frame onto a URL without changing its contentVersion,
        // so the cache would serve the old pixels for that key. Drop every URL whose frame changed.
        for (url, identity) in identities where newIdentities[url] != identity {
            cache.invalidate(url: url)
            canvasImages.invalidate(url: url)
        }
        identities = newIdentities
        if items != newItems { items = newItems }
    }

    // MARK: Capture

    func capture() { startCapture(retaking: nil) }

    func retake() {
        guard canRetake, let index = selection.singleFrame, let record = record(at: index) else { return }
        startCapture(retaking: record.id)
    }

    private func startCapture(retaking frameID: UUID?) {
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
        guard canDuplicate, let index = selection.singleFrame else { return }
        run(.duplicate(at: index))
    }

    func deleteSelected() {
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
        selection = .single(index)
    }

    func showLive() { selection = .live }

    func stepBackward() {
        if let focus = selection.focus {
            selectFrame(max(focus - 1, 0))
        } else if !items.isEmpty {
            selectFrame(items.count - 1)
        }
    }

    func stepForward() {
        guard let focus = selection.focus else { return }
        if focus + 1 < items.count { selectFrame(focus + 1) } else { showLive() }
    }

    func goToFirst() {
        if !items.isEmpty { selectFrame(0) }
    }

    /// Decodes the neighbours of the shown frame ahead of time, so stepping stays instant.
    func prefetchAround(_ index: Int) {
        let keys = [index + 1, index - 1, index + 2].compactMap { key(at: $0) }
        canvasImages.prefetch(keys)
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

    // MARK: Messages

    func show(_ text: String, error: Bool) {
        message = StatusMessage(text: text, isError: error)
    }
}

extension ClosedRange where Bound == Double {
    func clamp(_ value: Double) -> Double { Swift.min(Swift.max(value, lowerBound), upperBound) }
}
