import Foundation
import Observation

/// A project folder: `project.json`, `Scenes/<scene>/scene.json`, `Scenes/<scene>/takes/take_NN/`
/// (each a TakeStore) and `.stillframe/` (journal, session lock, backups). Files on disk are the
/// truth; the JSON files are rebuildable indexes. Every operation is on disk before `scenes` changes.
@MainActor @Observable
public final class ProjectDocument {
    public let root: URL
    public private(set) var id = UUID()
    /// project.json `name`, else the root folder name.
    public private(set) var name: String
    /// In display order; never empty, and every scene has at least one take.
    public private(set) var scenes: [SceneRecord] = []
    /// What the last open / reload found and fixed.
    public private(set) var reconciliation = ProjectReconciliationReport()
    public private(set) var backup = BackupSettings()
    /// Persisted to project.json (debounced ~0.5 s, and on close). Set by the app when the user
    /// switches take. Validated on open (falls back to the first scene's first take).
    public var current: TakeLocation? {
        didSet {
            if current != oldValue && !suppressCurrentSave { scheduleCurrentSave() }
        }
    }

    // MARK: Internal state

    /// Open TakeStores by take id. Replaced when the take's folder moves.
    @ObservationIgnored var takeStores: [UUID: TakeStore] = [:]
    /// Unknown keys of project.json.
    @ObservationIgnored var projectExtras = JSONExtras()
    /// Unknown keys of each scene.json, by scene id.
    @ObservationIgnored var sceneExtras: [UUID: JSONExtras] = [:]
    /// project.json `name` as stored (nil = follow the folder name).
    @ObservationIgnored var storedName: String?
    /// Bytes of the project.json last written or read, to skip identical rewrites.
    @ObservationIgnored var lastProjectData: Data?
    @ObservationIgnored var suppressCurrentSave = false
    @ObservationIgnored var currentSaveTask: Task<Void, Never>?
    @ObservationIgnored let sessionID = UUID()
    @ObservationIgnored var isClosed = false
    @ObservationIgnored var lastSnapshotHash: Data?
    @ObservationIgnored var lastSnapshotCheck = Date()
    /// Session flags found on open; kept by reloads.
    @ObservationIgnored var sessionCrashed = false
    @ObservationIgnored var sessionOpenElsewhere = false

    /// Fault injection for tests: throw `InjectedCrash` right after step N (0-based) of the next
    /// `apply` (or `restoreMetadata`), leaving disk in whatever state a crash at that point would.
    @ObservationIgnored var crashAfterStep: Int?
    @ObservationIgnored var stepCounter = 0
    /// Set once the current operation has changed something on disk.
    @ObservationIgnored var mutationStarted = false
    /// Every URL this document put in the Trash (tests use it to clean up).
    @ObservationIgnored var trashLog: [URL] = []
    /// Trash URLs of TakeStores that were dropped from the cache.
    @ObservationIgnored var retiredTrashLog: [URL] = []

    /// Documents open in this process, by root path (weak), to tell a stale lock of our own pid
    /// from a document that is still open.
    static var openDocuments: [String: WeakDocument] = [:]

    final class WeakDocument {
        weak var document: ProjectDocument?
        init(_ document: ProjectDocument) { self.document = document }
    }

    /// Creates or opens the project: recovers an interrupted operation, reconciles with disk,
    /// takes the session lock and takes a metadata snapshot (if metadata changed since the last).
    public init(root: URL) throws {
        self.root = root.standardizedFileURL
        name = self.root.lastPathComponent
        try wrapIO {
            try FileManager.default.createDirectory(at: scenesURL, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: metaURL, withIntermediateDirectories: true)
        }
        let lockState = inspectSessionLock()
        sessionCrashed = lockState.crashed
        sessionOpenElsewhere = lockState.openElsewhere
        try wrapIO { try loadFromDisk() }
        writeSessionLock()
        Self.openDocuments[lockKey] = WeakDocument(self)
        snapshotOnOpen()
    }

    // MARK: - Queries

    public func scene(_ id: UUID) -> SceneRecord? {
        scenes.first { $0.id == id }
    }

    /// Addition: the take at a location, if both still exist.
    public func take(at location: TakeLocation) -> TakeRecord? {
        scene(location.sceneID)?.take(location.takeID)
    }

    /// Addition: where a scene's folder is.
    public func directory(ofScene id: UUID) -> URL? {
        scene(id).map { sceneURL($0.folderName) }
    }

    public func directory(of location: TakeLocation) -> URL? {
        guard let scene = scene(location.sceneID), let take = scene.take(location.takeID) else { return nil }
        return takeURL(scene.folderName, take.folderName)
    }

    /// Cached per take id. Returns a fresh store if the folder moved (scene rename / undo). Opening
    /// a take runs TakeStore's own recovery and reconciliation.
    public func takeStore(for location: TakeLocation) throws -> TakeStore {
        guard let scene = scene(location.sceneID) else { throw ProjectError.sceneNotFound(location.sceneID) }
        guard let take = scene.take(location.takeID) else { throw ProjectError.takeNotFound(location.takeID) }
        let directory = takeURL(scene.folderName, take.folderName).standardizedFileURL
        if let cached = takeStores[take.id], cached.directory == directory { return cached }
        retireStore(take.id)
        guard FS.isDirectory(directory) else {
            throw ProjectError.folderMissing(relativeTakePath(scene.folderName, take.folderName))
        }
        let store = try TakeStore(directory: directory)
        takeStores[take.id] = store
        return store
    }

    // MARK: - Reload / settings

    /// Re-reconciles from disk (disk wins). Also completes an interrupted operation. Cached
    /// TakeStores whose take is gone or whose folder moved are dropped.
    public func reload() throws {
        try wrapIO { try loadFromDisk() }
    }

    /// Stores new backup settings in project.json (clamped). Not undoable.
    /// Throws if the mirror folder is not an absolute path, or is inside the project.
    public func updateBackup(_ settings: BackupSettings) throws {
        var value = settings
        value.clamp()
        if let mirror = value.mirrorFolder {
            guard mirror.hasPrefix("/") else { throw ProjectError.mirrorUnavailable("“\(mirror)” is not an absolute path.") }
            let mirrorPath = URL(fileURLWithPath: mirror).standardizedFileURL.resolvingSymlinksInPath().path
            let rootPath = root.resolvingSymlinksInPath().path
            if mirrorPath == rootPath || mirrorPath.hasPrefix(rootPath + "/") || rootPath.hasPrefix(mirrorPath + "/") {
                throw ProjectError.mirrorUnavailable("The mirror folder can’t contain, or be inside, the project folder.")
            }
        }
        guard value != backup else { return }
        try wrapIO { try writeProjectFile(scenes: scenes, current: current, backup: value) }
        backup = value
    }

    /// Releases the session lock after flushing `current` and taking a final snapshot (if metadata
    /// changed). The document stays usable for reading; call it once, when the window closes or
    /// the app quits.
    public func close() {
        guard !isClosed else { return }
        currentSaveTask?.cancel()
        currentSaveTask = nil
        flushCurrent()
        takeSnapshotIfChanged()
        removeSessionLock()
        if Self.openDocuments[lockKey]?.document === self { Self.openDocuments[lockKey] = nil }
        isClosed = true
    }

    // MARK: - State setters (here because of `private(set)`)

    func install(id newID: UUID, storedName newName: String?) {
        if id != newID { id = newID }
        storedName = newName
        let display = newName ?? root.lastPathComponent
        if name != display { name = display }
    }

    func install(scenes newScenes: [SceneRecord]) {
        if scenes != newScenes { scenes = newScenes }
    }

    func install(report: ProjectReconciliationReport) {
        if reconciliation != report { reconciliation = report }
    }

    func install(backup newBackup: BackupSettings) {
        if backup != newBackup { backup = newBackup }
    }

    /// Sets `current` without scheduling a save (the caller has written project.json).
    func install(current newCurrent: TakeLocation?) {
        suppressCurrentSave = true
        current = newCurrent
        suppressCurrentSave = false
    }

    // MARK: - Current (debounced persistence)

    func scheduleCurrentSave() {
        guard !isClosed else { return }
        currentSaveTask?.cancel()
        currentSaveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            self?.flushCurrent()
        }
    }

    /// Writes project.json if `current` (or anything else) differs from what is on disk.
    func flushCurrent() {
        currentSaveTask?.cancel()
        currentSaveTask = nil
        try? writeProjectFile(scenes: scenes, current: current, backup: backup)
    }

    // MARK: - Cache

    func retireStore(_ takeID: UUID) {
        if let store = takeStores.removeValue(forKey: takeID) {
            retiredTrashLog += store.trashLog
        }
    }

    /// Drops cached stores whose take is gone or whose folder moved.
    func pruneStores() {
        for (takeID, store) in takeStores {
            let location = scenes.first { $0.take(takeID) != nil }
            guard let scene = location, let take = scene.take(takeID),
                  takeURL(scene.folderName, take.folderName).standardizedFileURL == store.directory else {
                retireStore(takeID)
                continue
            }
        }
    }

    /// Every Trash item this document and its take stores created (tests).
    var allTrashed: [URL] {
        trashLog + retiredTrashLog + takeStores.values.flatMap(\.trashLog)
    }

    // MARK: - Paths

    var scenesURL: URL { root.appendingPathComponent(ProjectNaming.scenesFolder, isDirectory: true) }
    var metaURL: URL { root.appendingPathComponent(ProjectNaming.metaFolder, isDirectory: true) }
    var projectFileURL: URL { root.appendingPathComponent(ProjectNaming.projectFile, isDirectory: false) }
    var journalURL: URL { metaURL.appendingPathComponent("journal.json", isDirectory: false) }
    var lockURL: URL { metaURL.appendingPathComponent("session.lock", isDirectory: false) }
    var backupsURL: URL { metaURL.appendingPathComponent("backups", isDirectory: true) }
    var lockKey: String { root.resolvingSymlinksInPath().path }

    func sceneURL(_ folder: String) -> URL {
        scenesURL.appendingPathComponent(folder, isDirectory: true)
    }

    func takesURL(_ sceneFolder: String) -> URL {
        sceneURL(sceneFolder).appendingPathComponent(ProjectNaming.takesFolder, isDirectory: true)
    }

    func takeURL(_ sceneFolder: String, _ takeFolder: String) -> URL {
        takesURL(sceneFolder).appendingPathComponent(takeFolder, isDirectory: true)
    }

    func relativeScenePath(_ folder: String) -> String { "\(ProjectNaming.scenesFolder)/\(folder)" }

    func relativeTakePath(_ sceneFolder: String, _ takeFolder: String) -> String {
        "\(ProjectNaming.scenesFolder)/\(sceneFolder)/\(ProjectNaming.takesFolder)/\(takeFolder)"
    }

    /// Absolute paths stay as they are; others are relative to the root.
    func resolve(_ path: String) -> URL {
        path.hasPrefix("/") ? URL(fileURLWithPath: path) : root.appendingPathComponent(path)
    }

    // MARK: - Errors

    func checkpoint() throws {
        let step = stepCounter
        stepCounter += 1
        if let crashAfterStep, step == crashAfterStep { throw InjectedCrash(step: step) }
    }

    static func projectError(_ error: Error) -> Error {
        switch error {
        case is ProjectError, is InjectedCrash, is ProjectStoreError: error
        case FSError.destinationExists: ProjectError.io("A folder with the target name already exists.")
        case let FSError.posix(message): ProjectError.io(message)
        default: ProjectError.io(error.localizedDescription)
        }
    }

    func wrapIO<T>(_ body: () throws -> T) throws -> T {
        do { return try body() } catch { throw Self.projectError(error) }
    }
}
