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

/// An entry in the Scene Explorer: a scene row or one of its take rows.
enum ExplorerItem: Hashable, Sendable {
    case scene(UUID)
    case take(TakeLocation)

    var sceneID: UUID {
        switch self {
        case .scene(let id): id
        case .take(let location): location.sceneID
        }
    }
}

/// An inline rename in progress in the Scene Explorer.
struct RenameState: Equatable {
    let item: ExplorerItem
    var draft: String
}

/// The project workspace: camera sources, the open project (scenes and takes), the current take,
/// selection, and undoable frame and project operations.
///
/// Undo: frame and project operations share the window's UndoManager. Every registration
/// captures the take's `TakeLocation` (ids), never a `TakeStore`, so it survives take switches and
/// scene renames (which move folders). Undoing a frame operation of another take switches to that
/// take first, visibly, then applies it.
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

    /// Where the take ends up after a project operation (first valid candidate wins).
    enum ProjectSelectionPolicy {
        /// The take the operation suggests (new / duplicated scene or take), else the current one.
        case applied
        /// Stay on the current take if it still exists (rename, move, deleting another item).
        case keepCurrent
    }

    nonisolated static let projectDefaultsKey = "projectFolder"
    nonisolated static let stripHeightDefaultsKey = "timelineThumbnailHeight"
    nonisolated static let stripHeightRange: ClosedRange<Double> = 48...160
    nonisolated static let snapshotTimerInterval: Duration = .seconds(60)

    let registry: CameraSourceRegistry
    let cache = FrameImageCache()
    let playback: PlaybackController
    var selectedSourceID: String?

    /// The open project. Its scenes and takes are the Scene Explorer.
    private(set) var document: ProjectDocument?
    /// The take shown in the workspace (`store`), mirrored to `document.current`.
    private(set) var currentTake: TakeLocation?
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
    /// Shown once per take after opening it, if its folder disagreed with its metadata.
    var reconciliationNotice: ReconciliationReport?
    /// Shown after opening a project whose folders disagreed with project.json / scene.json, or
    /// whose previous session did not end normally.
    var projectNotice: ProjectReconciliationReport?
    /// The open take's playback and onion-skin settings (saved to take.json shortly after a change).
    private(set) var settings = TakeSettings()
    /// Bumped when display images must be requested again (new size or colour space).
    private(set) var displayGeneration = 0

    // Scene Explorer state.
    /// The highlighted row. Selecting a take row switches to that take.
    private(set) var explorerSelection: ExplorerItem?
    /// Scenes whose takes are hidden (new scenes start expanded).
    var collapsedScenes: Set<UUID> = []
    var rename: RenameState?
    /// Bumped whenever frame counts of takes other than the current one may have changed.
    private(set) var explorerRevision = 0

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
    @ObservationIgnored private var snapshotTask: Task<Void, Never>?
    @ObservationIgnored private var terminateObserver: NSObjectProtocol?
    /// Takes whose reconciliation report was already shown this session.
    @ObservationIgnored private var reportedTakes: Set<UUID> = []
    @ObservationIgnored private var documentIsClosed = false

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
            MainActor.assumeIsolated { self?.closeProject() }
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
    /// A take is open (frame commands, capture and playback need one).
    var hasProject: Bool { store != nil }
    var hasDocument: Bool { document != nil }
    var projectRoot: URL? { document?.root }
    var projectName: String? { document?.name }

    var currentScene: SceneRecord? { currentTake.flatMap { document?.scene($0.sceneID) } }
    var currentTakeRecord: TakeRecord? {
        guard let currentTake, let scene = currentScene else { return nil }
        return scene.takes.first { $0.id == currentTake.takeID }
    }
    /// "Scene 1 — Take 2" (window subtitle, sidebar header).
    var currentTitle: String {
        guard let scene = currentScene, let take = currentTakeRecord else { return "" }
        return "\(scene.name) — \(take.name)"
    }

    func title(of location: TakeLocation) -> String {
        guard let scene = document?.scene(location.sceneID),
              let take = scene.takes.first(where: { $0.id == location.takeID }) else { return "another take" }
        return "\(scene.name) — \(take.name)"
    }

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
        panel.message = "Choose a project folder. Its scenes and takes are kept in the Scenes folder inside it."
        if let projectRoot { panel.directoryURL = projectRoot.deletingLastPathComponent() }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        openProject(at: url)
    }

    /// Opens (or creates) the project at `root` and reopens its last take. M2/M3 projects (a bare
    /// `Scenes/Scene 1/takes/take_01`) open through the document's adoption.
    func openProject(at root: URL) {
        interruptPlayback()
        saveSettingsNow()
        let previousRoot = document?.root
        // Release the previous project (final snapshot, session lock) before taking the new one's.
        closeDocument()
        do {
            let document = try ProjectDocument(root: root)
            installDocument(document)
            UserDefaults.standard.set(root.path, forKey: Self.projectDefaultsKey)
        } catch {
            show("Could not open \(root.lastPathComponent): \(error.localizedDescription)", error: true)
            if let previousRoot, previousRoot.standardizedFileURL != root.standardizedFileURL,
               let document = try? ProjectDocument(root: previousRoot) {
                installDocument(document)
            } else {
                clearDocument()
            }
        }
    }

    private func installDocument(_ document: ProjectDocument) {
        undoManager?.removeAllActions(withTarget: self)
        cache.removeAll()
        self.document = document
        documentIsClosed = false
        store = nil
        currentTake = nil
        keysByID = [:]
        items = []
        selection = .live
        rename = nil
        reportedTakes = []
        reconciliationNotice = nil
        projectNotice = Self.noticeWorthy(document.reconciliation)
        explorerRevision += 1
        if let location = firstValid([document.current]) {
            activateReporting(location)
        }
        startSnapshotTimer()
    }

    /// The report, if it is worth a banner. A project index built for the first time (a new
    /// project, or an M2/M3 project opening through adoption) adopts every folder; that alone is
    /// expected and not shown.
    private static func noticeWorthy(_ report: ProjectReconciliationReport) -> ProjectReconciliationReport? {
        guard !report.isClean else { return nil }
        if report.builtNewIndex {
            var rest = report
            rest.adoptedScenes = []
            rest.adoptedTakes = []
            if rest.isClean { return nil }
        }
        return report
    }

    private func clearDocument() {
        document = nil
        store = nil
        currentTake = nil
        keysByID = [:]
        items = []
        selection = .live
        explorerSelection = nil
        rename = nil
        projectNotice = nil
        reconciliationNotice = nil
        undoManager?.removeAllActions(withTarget: self)
    }

    /// Quit / window close: pending settings, a final snapshot, and the session lock released.
    func closeProject() {
        interruptPlayback()
        saveSettingsNow()
        closeDocument()
    }

    private func closeDocument() {
        snapshotTask?.cancel()
        snapshotTask = nil
        guard let document, !documentIsClosed else { return }
        documentIsClosed = true
        document.close()
    }

    private func startSnapshotTimer() {
        snapshotTask?.cancel()
        snapshotTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.snapshotTimerInterval)
                guard !Task.isCancelled, let self, !self.documentIsClosed else { return }
                self.document?.snapshotIfNeeded()
            }
        }
    }

    /// Re-reads the project and the open take from disk (disk wins). Undo history is cleared: it
    /// may no longer apply.
    func reloadFromDisk() {
        guard let document else { return }
        interruptPlayback()
        saveSettingsNow()
        do {
            try document.reload()
            undoManager?.removeAllActions(withTarget: self)
            explorerRevision += 1
            projectNotice = Self.noticeWorthy(document.reconciliation)
            guard let location = firstValid([currentTake]) else {
                store = nil
                currentTake = nil
                items = []
                selection = .live
                return
            }
            try activate(location)
            if let store {
                try store.reload()
                settings = store.settings
                rebuildItems()
                selection = clamped(selection)
                reconciliationNotice = store.reconciliation.isClean ? nil : store.reconciliation
            }
        } catch {
            show(error.localizedDescription, error: true)
        }
    }

    // MARK: Takes

    /// True if the location names a scene and take of the open project.
    func isValid(_ location: TakeLocation) -> Bool {
        document?.scene(location.sceneID)?.takes.contains { $0.id == location.takeID } ?? false
    }

    /// The first candidate that exists, else the project's first take.
    private func firstValid(_ candidates: [TakeLocation?]) -> TakeLocation? {
        if let match = candidates.lazy.compactMap({ $0 }).first(where: isValid) { return match }
        guard let scene = document?.scenes.first(where: { !$0.takes.isEmpty }), let take = scene.takes.first else {
            return nil
        }
        return TakeLocation(sceneID: scene.id, takeID: take.id)
    }

    /// A click (or arrow key) in the Scene Explorer.
    func selectInExplorer(_ item: ExplorerItem?) {
        guard item != explorerSelection else { return }
        if rename != nil, rename?.item != item { rename = nil }
        explorerSelection = item
        if case .take(let location) = item, location != currentTake {
            switchTake(to: location)
        }
    }

    /// Re-applies the explorer selection once the list is on screen. A selection that SwiftUI hands
    /// to the sidebar's outline view before its disclosure groups are laid out is never cleared
    /// again (it stays drawn as a second, grey selection), so the list starts with none and gets it
    /// on the next turn.
    func reapplyExplorerSelection() async {
        let item = explorerSelection
        explorerSelection = nil
        await Task.yield()
        try? await Task.sleep(for: .milliseconds(50))
        if explorerSelection == nil { explorerSelection = item }
    }

    func switchTake(to location: TakeLocation) {
        guard location != currentTake else { return }
        activateReporting(location)
    }

    private func activateReporting(_ location: TakeLocation) {
        do { try activate(location) } catch {
            show("Couldn’t open \(title(of: location)): \(error.localizedDescription)", error: true)
        }
    }

    /// Makes `location` the open take: stops playback, saves the old take's settings, swaps the
    /// store and resets the selection to live. Calling it for the open take picks up a fresh store
    /// when its folder moved (scene rename, undo), keeping the selection and the cached images.
    ///
    /// The image cache is left alone: keys are (url, contentVersion), so another take's images can
    /// never be confused with this one's, and they age out of the LRU (switching back is instant).
    private func activate(_ location: TakeLocation) throws {
        guard let document else { return }
        let newStore = try document.takeStore(for: location)
        let sameTake = location == currentTake
        if sameTake, newStore === store { return }
        interruptPlayback()
        saveSettingsNow()
        if !sameTake {
            // Other frame ids: nothing to move or invalidate (see rebuildItems).
            keysByID = [:]
        }
        store = newStore
        currentTake = location
        settings = newStore.settings
        if !sameTake {
            selection = .live
            explorerSelection = .take(location)
            collapsedScenes.remove(location.sceneID)
        }
        rebuildItems()
        if sameTake { selection = clamped(selection) }
        if !reportedTakes.contains(location.takeID) {
            reportedTakes.insert(location.takeID)
            reconciliationNotice = newStore.reconciliation.isClean ? nil : newStore.reconciliation
        } else if !sameTake {
            reconciliationNotice = nil
        }
        if document.current != location { document.current = location }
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
        //   new key, so an insert or delete decodes nothing again; the same happens when the take's
        //   folder moves (scene rename);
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

    // MARK: Project operations (Scene Explorer)

    func newScene() {
        runProject(.createScene(name: nil), selecting: .applied)
    }

    /// A new, empty take in `sceneID` (default: the current scene), which becomes the open take.
    func newTake(in sceneID: UUID? = nil) {
        guard let sceneID = sceneID ?? currentTake?.sceneID ?? document?.scenes.first?.id else { return }
        runProject(.createTake(in: sceneID), selecting: .applied)
    }

    func duplicate(_ item: ExplorerItem) {
        switch item {
        case .scene(let id): runProject(.duplicateScene(id), selecting: .applied)
        case .take(let location): runProject(.duplicateTake(location.takeID, in: location.sceneID), selecting: .applied)
        }
    }

    /// Moves a scene or take to the Trash (undoable). A project keeps at least one scene, and a
    /// scene at least one take.
    func moveToTrash(_ item: ExplorerItem) {
        guard canMoveToTrash(item) else { return }
        switch item {
        case .scene(let id): runProject(.deleteScene(id), selecting: .keepCurrent)
        case .take(let location): runProject(.deleteTake(location.takeID, in: location.sceneID), selecting: .keepCurrent)
        }
    }

    func canMoveToTrash(_ item: ExplorerItem) -> Bool {
        guard let document else { return false }
        switch item {
        case .scene: return document.scenes.count > 1
        case .take(let location): return (document.scene(location.sceneID)?.takes.count ?? 0) > 1
        }
    }

    /// ⌫ while the Scene Explorer has keyboard focus.
    func moveExplorerSelectionToTrash() -> Bool {
        guard rename == nil, let item = explorerSelection else { return false }
        if canMoveToTrash(item) {
            moveToTrash(item)
        } else {
            NSSound.beep()
        }
        return true
    }

    /// List reordering (`onMove` offsets: `destination` counts positions before the move).
    func moveScenes(from source: IndexSet, to destination: Int) {
        guard let document, source.count == 1, let from = source.first, document.scenes.indices.contains(from) else { return }
        let target = destination > from ? destination - 1 : destination
        guard target != from else { return }
        runProject(.moveScene(document.scenes[from].id, to: target), selecting: .keepCurrent)
    }

    func name(of item: ExplorerItem) -> String? {
        switch item {
        case .scene(let id): document?.scene(id)?.name
        case .take(let location): document?.scene(location.sceneID)?.takes.first { $0.id == location.takeID }?.name
        }
    }

    func beginRename(_ item: ExplorerItem) {
        guard let name = name(of: item) else { return }
        rename = RenameState(item: item, draft: name)
    }

    func cancelRename() -> Bool {
        guard rename != nil else { return false }
        rename = nil
        return true
    }

    /// Return or loss of focus in the rename field. Empty or unchanged names change nothing.
    func commitRename() {
        guard let rename else { return }
        self.rename = nil
        let newName = rename.draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !newName.isEmpty, newName != name(of: rename.item) else { return }
        switch rename.item {
        case .scene(let id): runProject(.renameScene(id, to: newName), selecting: .keepCurrent)
        case .take(let location):
            runProject(.renameTake(location.takeID, in: location.sceneID, to: newName), selecting: .keepCurrent)
        }
    }

    private func runProject(_ operation: ProjectOperation, selecting policy: ProjectSelectionPolicy) {
        do { try performProject(operation, selecting: policy) } catch {
            show(error.localizedDescription, error: true)
        }
    }

    /// Applies a project operation and registers its inverse (by ids, like frame operations).
    /// Afterwards the open take follows `policy`; undo and redo go to the take the operation
    /// suggests, else back to the take that was open before.
    private func performProject(_ operation: ProjectOperation, selecting policy: ProjectSelectionPolicy,
                                actionName: String? = nil, fallback: TakeLocation? = nil) throws {
        guard let document else { return }
        interruptPlayback()
        saveSettingsNow()
        let name = actionName ?? operation.actionName
        let before = currentTake
        let applied = try document.apply(operation)
        explorerRevision += 1
        let candidates: [TakeLocation?] = switch policy {
        case .applied: [applied.selection, fallback, currentTake]
        case .keepCurrent: [currentTake, fallback, applied.selection]
        }
        if let target = firstValid(candidates) {
            activateReporting(target)
        } else {
            store = nil
            currentTake = nil
            rebuildItems()
            selection = .live
        }
        if let item = explorerSelection, !exists(item) { explorerSelection = currentTake.map(ExplorerItem.take) }
        guard let undoManager else { return }
        let inverse = applied.inverse
        undoManager.registerUndo(withTarget: self) { model in
            MainActor.assumeIsolated {
                model.performProjectFromUndoManager(inverse, actionName: name, returningTo: before)
            }
        }
        undoManager.setActionName(name)
    }

    private func performProjectFromUndoManager(_ operation: ProjectOperation, actionName: String,
                                               returningTo location: TakeLocation?) {
        guard document != nil else { return }
        do {
            try performProject(operation, selecting: .applied, actionName: actionName, fallback: location)
        } catch {
            // e.g. the Trash was emptied: the scene or take can't come back. Say so, then resync.
            show("Couldn’t \(undoVerb) \(actionName): \(error.localizedDescription)", error: true)
            reloadAfterFailedUndo()
        }
    }

    private func exists(_ item: ExplorerItem) -> Bool {
        switch item {
        case .scene(let id): document?.scene(id) != nil
        case .take(let location): isValid(location)
        }
    }

    private var undoVerb: String { undoManager?.isRedoing == true ? "redo" : "undo" }

    /// After a failed undo/redo the project or take may be partly changed: disk wins.
    private func reloadAfterFailedUndo() {
        guard let document else { return }
        try? document.reload()
        explorerRevision += 1
        if let location = firstValid([currentTake]) {
            activateReporting(location)
            try? store?.reload()
        } else {
            store = nil
            currentTake = nil
        }
        rebuildItems()
        selection = clamped(selection)
    }

    // MARK: Backup

    var mirrorFolder: String? { document?.backup.mirrorFolder }

    func chooseMirrorFolder() {
        guard let document else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Use as Mirror"
        panel.message = "New and retaken frames are also copied to this folder, under the same paths as in the project."
        if let current = document.backup.mirrorFolder { panel.directoryURL = URL(fileURLWithPath: current) }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let rootPath = document.root.standardizedFileURL.path
        let path = url.standardizedFileURL.path
        guard path != rootPath, !path.hasPrefix(rootPath + "/"), !rootPath.hasPrefix(path + "/") else {
            show("The mirror folder must be outside the project folder", error: true)
            return
        }
        var backup = document.backup
        backup.mirrorFolder = path
        do {
            try document.updateBackup(backup)
            show("Backup mirror: \(url.lastPathComponent)", error: false)
        } catch {
            show("Couldn’t set the backup mirror: \(error.localizedDescription)", error: true)
        }
    }

    func clearMirrorFolder() {
        guard let document, document.backup.mirrorFolder != nil else { return }
        var backup = document.backup
        backup.mirrorFolder = nil
        do {
            try document.updateBackup(backup)
            show("Backup mirror cleared", error: false)
        } catch {
            show(error.localizedDescription, error: true)
        }
    }

    // MARK: Capture

    func capture() { startCapture(retaking: nil) }

    func retake() {
        guard canRetake, let index = selection.singleFrame, let record = record(at: index) else { return }
        startCapture(retaking: record.id)
    }

    /// The frame is saved into the take that was open when the shutter fired, even if the user
    /// switched takes meanwhile (the store is looked up again by id, in case its folder moved).
    private func startCapture(retaking frameID: UUID?) {
        interruptPlayback()
        guard canCapture, let source = selectedSource, let document, let location = currentTake else { return }
        let format = captureFormat(for: source)
        isCapturing = true
        Task {
            defer { isCapturing = false }
            do {
                let photo = try await source.capturePhoto(format: format)
                guard self.document === document, !documentIsClosed, isValid(location) else {
                    throw CameraError.captureFailed("The project or take changed while capturing; the frame was not saved")
                }
                let store = try document.takeStore(for: location)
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
                try perform(operation, in: location)
                if let report = source.capabilityReport { try? CapabilityReportWriter.write(report, toProject: document.root) }
                let saved = try document.takeStore(for: location)
                let record = frameID.flatMap { id in saved.frames.first { $0.id == id } } ?? saved.frames.last
                var text = "Saved \(record?.fileName ?? "frame") — \(photo.dimensions) "
                    + "(\(String(format: "%.1f", photo.dimensions.megapixels)) MP)"
                if location != currentTake { text += " to \(title(of: location))" }
                if let record, let mirrorError = document.mirror(frameURL: saved.url(of: record)) {
                    show(text + " · backup mirror copy failed: \(mirrorError.localizedDescription)", error: true)
                } else {
                    show(text, error: false)
                }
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
        guard let currentTake else { return }
        do { try perform(operation, in: currentTake) } catch {
            show(error.localizedDescription, error: true)
        }
    }

    /// Applies an operation to a take and registers its inverse, by take id. Undoing restores the
    /// selection from before the operation; redoing (the inverse's inverse, registered while
    /// undoing) restores the one after. A take other than the open one (a capture that finished
    /// after a switch) is changed without touching the workspace.
    private func perform(_ operation: FrameOperation, in location: TakeLocation, actionName: String? = nil,
                         selectionAfter: FrameSelection? = nil) throws {
        guard let document else { return }
        interruptPlayback()
        let name = actionName ?? operation.actionName
        let isOpenTake = location == currentTake
        let target: TakeStore
        if isOpenTake, let store {
            target = store
        } else {
            target = try document.takeStore(for: location)
        }
        let before = isOpenTake ? selection : .live
        let applied = try target.apply(operation)
        if isOpenTake {
            rebuildItems()
            selection = clamped(selectionAfter ?? Self.selection(suggested: applied.selection))
        } else {
            explorerRevision += 1
        }
        guard let undoManager else { return }
        let inverse = applied.inverse
        undoManager.registerUndo(withTarget: self) { model in
            MainActor.assumeIsolated {
                model.performFromUndoManager(inverse, actionName: name, selectionAfter: before, location: location)
            }
        }
        undoManager.setActionName(name)
    }

    /// Switches to the operation's take first (so the change is visible), then applies it.
    private func performFromUndoManager(_ operation: FrameOperation, actionName: String,
                                        selectionAfter: FrameSelection, location: TakeLocation) {
        guard document != nil else { return }
        let verb = undoVerb
        do {
            if location != currentTake {
                try activate(location)
                show("\(verb == "redo" ? "Redo" : "Undo") \(actionName) in \(title(of: location))", error: false)
            }
            try perform(operation, in: location, actionName: actionName, selectionAfter: selectionAfter)
        } catch {
            // e.g. the Trash was emptied: the frame can't come back. Say so; don't fail silently.
            show("Couldn’t \(verb) \(actionName): \(error.localizedDescription)", error: true)
            // The take may be partly changed; resync from disk.
            try? store?.reload()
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
