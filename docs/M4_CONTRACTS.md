# M4 contracts (project, scenes, takes, autosave, recovery, backup)

Match these public APIs exactly (additions are fine). Builds on docs/M2_CONTRACTS.md and docs/M3_CONTRACTS.md. Respect the constraints in docs/ROADMAP.md (stable ids; a future `sequences` key in project.json; unknown keys must survive).

## On disk

```
MyFilm/
  project.json                  { schemaVersion, id, name, sceneOrder: [sceneID], current: {sceneID, takeID}, backup: {...}, <unknown keys kept> }
  Scenes/
    <Scene Name>/               folder name = sanitised scene name (unique, case-insensitive; "/" and ":" replaced; leading "." stripped)
      scene.json                { schemaVersion, id, name, takes: [{ id, folder: "take_02", name: "Take 2" }], <unknown keys kept> }
      takes/
        take_01/ take.json frame_0001.heic …   (TakeStore, unchanged)
        take_02/
  .stillframe/
    journal.json                pending project-level operation (crash recovery)
    session.lock                { pid, openedAt }: present while open; a stale lock on open = previous session crashed
    backups/<ISO8601 basic>/    rolling metadata snapshots (project.json, every scene.json and take.json, same relative paths)
    camera-capabilities.json
```

- Take folders are always `take_NN` (2+ digits, next unused number) and are **never renamed**. A take's display name lives in scene.json.
- Renaming a scene renames its folder (journaled).
- **Disk wins:**
  - A scene folder with no scene.json, or a take folder not listed in it, is adopted: new id, name taken from the folder.
  - An entry whose folder is gone is dropped and reported.
  - A broken JSON file is moved aside as `*.corrupt-<date>` and rebuilt.
- **Existing M2/M3 projects** (`Scenes/Scene 1/takes/take_01`, no project.json or scene.json) open through adoption, with no migration step.
- A brand-new project gets `Scene 1 / Take 1`.

## ProjectStore module additions

```swift
public struct SceneRecord: Codable, Sendable, Hashable, Identifiable {
    public let id: UUID
    public var name: String
    public var folderName: String
    public var takes: [TakeRecord]
}
public struct TakeRecord: Codable, Sendable, Hashable, Identifiable {
    public let id: UUID
    public var name: String            // "Take 2", editable
    public var folderName: String      // "take_02", fixed
}
public struct TakeLocation: Codable, Sendable, Hashable { public var sceneID: UUID; public var takeID: UUID }

public struct BackupSettings: Codable, Sendable, Hashable {
    public var snapshotsToKeep: Int         // default 20
    public var snapshotInterval: TimeInterval   // default 300 s; a snapshot is taken on open, and then only if metadata changed
    public var mirrorFolder: String?        // optional second location (absolute path); new/retaken frame files are copied there under the same relative path
}

public struct ProjectReconciliationReport: Sendable, Equatable {
    public var adoptedScenes: [String]; public var adoptedTakes: [String]   // folder paths relative to the project root
    public var missingScenes: [String]; public var missingTakes: [String]
    public var corruptFilesRebuilt: [String]
    public var recoveredJournal: Bool
    public var previousSessionCrashed: Bool
    public var isClean: Bool { get }
}

/// Reversible project-level operation; `apply` returns its exact inverse (as with FrameOperation).
public struct ProjectOperation: Sendable {
    public var actionName: String { get }   // "New Scene", "Rename Scene", "Duplicate Take", "Move Scene to Trash", …
    public static func createScene(name: String?, at index: Int? = nil) -> ProjectOperation    // nil name = "Scene N"; creates "Take 1"
    public static func renameScene(_ id: UUID, to name: String) -> ProjectOperation
    public static func duplicateScene(_ id: UUID) -> ProjectOperation      // independent copy of every take (APFS clone), new ids, "<name> copy"
    public static func deleteScene(_ id: UUID) -> ProjectOperation         // whole folder to the macOS Trash
    public static func moveScene(_ id: UUID, to index: Int) -> ProjectOperation
    public static func createTake(in sceneID: UUID, name: String? = nil) -> ProjectOperation   // empty take, next take_NN; existing takes untouched
    public static func duplicateTake(_ id: UUID, in sceneID: UUID) -> ProjectOperation
    public static func renameTake(_ id: UUID, in sceneID: UUID, to name: String) -> ProjectOperation
    public static func deleteTake(_ id: UUID, in sceneID: UUID) -> ProjectOperation  // folder to the Trash; a scene's last take cannot be deleted (throws)
}
public struct AppliedProjectOperation: Sendable {
    public var inverse: ProjectOperation
    public var selection: TakeLocation?      // suggested current take afterwards
}

@MainActor @Observable
public final class ProjectDocument {
    public init(root: URL) throws            // creates or opens, recovers journal, reconciles, takes the session lock, snapshots
    public let root: URL
    public private(set) var id: UUID
    public private(set) var name: String     // defaults to the root folder name
    public private(set) var scenes: [SceneRecord]
    public private(set) var reconciliation: ProjectReconciliationReport
    public private(set) var backup: BackupSettings
    public var current: TakeLocation?        // persisted (debounced); set by the app when the user switches take

    public func scene(_ id: UUID) -> SceneRecord?
    public func directory(of location: TakeLocation) -> URL?
    /// Cached per take id. Returns a fresh store if the folder moved (scene rename / undo).
    public func takeStore(for location: TakeLocation) throws -> TakeStore
    @discardableResult public func apply(_ op: ProjectOperation) throws -> AppliedProjectOperation
    public func reload() throws
    public func updateBackup(_ settings: BackupSettings) throws
    public func snapshotIfNeeded()           // the app calls this on a timer and on quit
    /// Copies a frame file to the mirror folder if one is set; failures are reported, never thrown into the capture path.
    public func mirror(frameURL: URL) -> Error?
    public func close()                      // final snapshot, releases the session lock
}
```

## App

- **Window: NavigationSplitView.**
  - Sidebar is the Scene Explorer. Detail is the existing workspace (canvas, transport, strip).
  - Leave room for the M5 inspector (`.inspector`) and the future Scene/Sequence switcher in the toolbar.
- **Explorer:**
  - Scenes, each with its takes nested underneath, and the current take highlighted.
  - The current scene and take are shown prominently: a sidebar header, plus the window subtitle "Scene 1 — Take 2".
  - New Scene (+ button, ⇧⌘N), New Take (⌥⌘N), Duplicate, Rename (double-click or context menu, inline text field), Move to Trash (context menu), drag to reorder scenes.
  - Clicking a take switches to it: stop playback, open its TakeStore, restore its selection to live.
- **Return stays Capture,** unless a text field (the rename field) has focus. That guard already exists in KeyRouting.
- **Undo/redo for every frame and project operation** goes on one window UndoManager.
  - Frame-operation undo closures capture the **take id, not the TakeStore instance**.
  - When undone, they switch to that take first, then apply. Project operations work the same way.
- **On launch:** reopen the last project and take.
- **Reports:** if `previousSessionCrashed` or the report isn't clean, show the existing reconciliation banner with the project-level details too.
- **Backup:** snapshot timer (`snapshotIfNeeded`) and `close()` on quit. Call `mirror(frameURL:)` after each capture or retake, and surface mirror errors as a non-blocking message. Settings UI waits for M5; for now, File ▸ "Set Backup Mirror Folder…" and "Clear Backup Mirror".
