import Foundation

// Project-level model: scenes and takes (M4). See docs/M4_CONTRACTS.md.

public struct SceneRecord: Codable, Sendable, Hashable, Identifiable {
    /// Stable across renames, moves, Trash + restore. Never reused.
    public let id: UUID
    public var name: String
    /// Folder under `Scenes/` (the sanitised, unique form of `name`).
    public var folderName: String
    /// In display order; never empty.
    public var takes: [TakeRecord]

    public init(id: UUID = UUID(), name: String, folderName: String, takes: [TakeRecord]) {
        self.id = id
        self.name = name
        self.folderName = folderName
        self.takes = takes
    }

    /// Addition: the take with this id.
    public func take(_ id: UUID) -> TakeRecord? {
        takes.first { $0.id == id }
    }
}

public struct TakeRecord: Codable, Sendable, Hashable, Identifiable {
    /// Stable across renames, Trash + restore. Unique in the project.
    public let id: UUID
    /// "Take 2", editable.
    public var name: String
    /// "take_02", fixed (never renamed).
    public var folderName: String

    public init(id: UUID = UUID(), name: String, folderName: String) {
        self.id = id
        self.name = name
        self.folderName = folderName
    }
}

public struct TakeLocation: Codable, Sendable, Hashable {
    public var sceneID: UUID
    public var takeID: UUID

    public init(sceneID: UUID, takeID: UUID) {
        self.sceneID = sceneID
        self.takeID = takeID
    }
}

public struct BackupSettings: Codable, Sendable, Hashable {
    public static let snapshotsToKeepRange: ClosedRange<Int> = 1...1000

    /// Default 20. Clamped to 1...1000.
    public var snapshotsToKeep: Int
    /// Default 300 s. A snapshot is taken on open, and then only if metadata changed. Clamped to >= 0.
    public var snapshotInterval: TimeInterval
    /// Optional second location (absolute path). New/retaken frame files are copied there under
    /// the same relative path. The folder itself must exist when a frame is mirrored.
    public var mirrorFolder: String?

    public init(snapshotsToKeep: Int = 20, snapshotInterval: TimeInterval = 300, mirrorFolder: String? = nil) {
        self.snapshotsToKeep = snapshotsToKeep
        self.snapshotInterval = snapshotInterval
        self.mirrorFolder = mirrorFolder
        clamp()
    }

    public mutating func clamp() {
        snapshotsToKeep = min(max(snapshotsToKeep, Self.snapshotsToKeepRange.lowerBound), Self.snapshotsToKeepRange.upperBound)
        snapshotInterval = snapshotInterval.isFinite ? max(snapshotInterval, 0) : 300
        if let folder = mirrorFolder?.trimmingCharacters(in: .whitespacesAndNewlines) {
            mirrorFolder = folder.isEmpty ? nil : folder
        }
    }

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case snapshotsToKeep, snapshotInterval, mirrorFolder
    }

    public init(from decoder: any Decoder) throws {
        let defaults = BackupSettings()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        snapshotsToKeep = c.lenient(Int.self, .snapshotsToKeep) ?? defaults.snapshotsToKeep
        snapshotInterval = c.lenient(Double.self, .snapshotInterval) ?? defaults.snapshotInterval
        mirrorFolder = c.lenient(String.self, .mirrorFolder)
        clamp()
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(snapshotsToKeep, forKey: .snapshotsToKeep)
        try c.encode(snapshotInterval, forKey: .snapshotInterval)
        try c.encodeIfPresent(mirrorFolder, forKey: .mirrorFolder)
    }

    static var knownKeys: Set<String> { Set(CodingKeys.allCases.map(\.rawValue)) }
}

/// What opening (or reloading) the project found and fixed. Paths are relative to the project root.
public struct ProjectReconciliationReport: Sendable, Equatable {
    /// Scene folders with no (readable) scene.json, adopted with a new id ("Scenes/Opening").
    public var adoptedScenes: [String]
    /// Take folders not listed in their scene.json, adopted with a new id ("Scenes/Opening/takes/take_03").
    public var adoptedTakes: [String]
    /// Scenes listed in project.json whose folder is gone (dropped).
    public var missingScenes: [String]
    /// Takes listed in a scene.json whose folder is gone (dropped).
    public var missingTakes: [String]
    /// Unreadable JSON files that were moved aside (`<name>.corrupt-<date>`) and rebuilt.
    public var corruptFilesRebuilt: [String]
    /// An interrupted project-level operation was completed or rolled back.
    public var recoveredJournal: Bool
    /// A session lock was left behind by a session that is no longer running.
    public var previousSessionCrashed: Bool
    /// Addition: the session lock belongs to a session that is still running (another process,
    /// or another open ProjectDocument in this process). The project was opened anyway.
    public var openElsewhere: Bool
    /// Addition: there was no project.json, so the project index was built from the folders
    /// (an M2/M3 project opening for the first time, or a brand-new project). Adoption entries
    /// are expected in that case; the app may choose not to show them.
    public var builtNewIndex: Bool

    public init(adoptedScenes: [String] = [], adoptedTakes: [String] = [], missingScenes: [String] = [],
                missingTakes: [String] = [], corruptFilesRebuilt: [String] = [], recoveredJournal: Bool = false,
                previousSessionCrashed: Bool = false, openElsewhere: Bool = false, builtNewIndex: Bool = false) {
        self.adoptedScenes = adoptedScenes
        self.adoptedTakes = adoptedTakes
        self.missingScenes = missingScenes
        self.missingTakes = missingTakes
        self.corruptFilesRebuilt = corruptFilesRebuilt
        self.recoveredJournal = recoveredJournal
        self.previousSessionCrashed = previousSessionCrashed
        self.openElsewhere = openElsewhere
        self.builtNewIndex = builtNewIndex
    }

    /// `builtNewIndex` alone does not make a report unclean.
    public var isClean: Bool {
        adoptedScenes.isEmpty && adoptedTakes.isEmpty && missingScenes.isEmpty && missingTakes.isEmpty
            && corruptFilesRebuilt.isEmpty && !recoveredJournal && !previousSessionCrashed && !openElsewhere
    }
}

/// Errors of project-level operations (scene/take folders, backup, snapshots).
public enum ProjectError: Error, LocalizedError, Equatable {
    case sceneNotFound(UUID)
    case takeNotFound(UUID)
    /// A scene's last take cannot be deleted.
    case lastTake
    /// A project's last scene cannot be deleted.
    case lastScene
    /// A scene or take name that is empty after trimming whitespace.
    case invalidName
    case indexOutOfRange(Int, count: Int)
    /// The scene or take is already in the project (e.g. a restore applied twice).
    case alreadyInProject(String)
    /// A scene or take folder that should exist is gone (reload to resync).
    case folderMissing(String)
    case trashUnavailable(String)
    /// Undo of a delete: the folder is no longer in the Trash (emptied or moved by the user).
    case trashItemMissing(String)
    /// The mirror folder is not set to an absolute path outside the project, or is not reachable.
    case mirrorUnavailable(String)
    /// A file that is not inside the project folder.
    case notInProject(String)
    /// A snapshot folder that is not one of this project's snapshots, or is unreadable.
    case invalidSnapshot(String)
    case io(String)

    public var errorDescription: String? {
        switch self {
        case .sceneNotFound:
            "The scene is no longer part of this project."
        case .takeNotFound:
            "The take is no longer part of this project."
        case .lastTake:
            "A scene needs at least one take, so its last take can’t be moved to the Trash."
        case .lastScene:
            "A project needs at least one scene, so its last scene can’t be moved to the Trash."
        case .invalidName:
            "The name can’t be empty."
        case let .indexOutOfRange(index, count):
            "Position \(index + 1) does not exist (there are \(count) items)."
        case let .alreadyInProject(name):
            "“\(name)” is already part of the project."
        case let .folderMissing(path):
            "The folder “\(path)” is missing from the project."
        case let .trashUnavailable(reason):
            "The folder could not be moved to the Trash: \(reason)"
        case let .trashItemMissing(name):
            "“\(name)” can’t be restored because it is no longer in the Trash."
        case let .mirrorUnavailable(reason):
            "The backup mirror folder is not available: \(reason)"
        case let .notInProject(path):
            "“\(path)” is not inside the project folder."
        case let .invalidSnapshot(reason):
            "The backup snapshot can’t be used: \(reason)"
        case let .io(reason):
            "A file operation failed: \(reason)"
        }
    }
}

/// Reversible project-level operation; `ProjectDocument.apply` returns its exact inverse (as with
/// FrameOperation). Applying the inverse returns the original operation again (redo). Ids stay
/// stable through rename, move, Trash and restore.
public struct ProjectOperation: Sendable {
    enum Kind: Sendable {
        case createScene(name: String?, at: Int?)
        case renameScene(UUID, to: String)
        case duplicateScene(UUID)
        /// deleteScene, and the inverse of create / duplicate / restore.
        case trashScene(UUID)
        case restoreScene(TrashedScene)
        case moveScene(UUID, to: Int)
        case createTake(sceneID: UUID, name: String?)
        case duplicateTake(UUID, sceneID: UUID)
        case renameTake(UUID, sceneID: UUID, to: String)
        /// deleteTake, and the inverse of create / duplicate / restore.
        case trashTake(UUID, sceneID: UUID)
        case restoreTake(TrashedTake)
    }

    let kind: Kind
    /// Inverses keep the name of the user action ("Undo New Scene" / "Redo New Scene").
    public let actionName: String

    init(_ kind: Kind, actionName: String) {
        self.kind = kind
        self.actionName = actionName
    }

    /// nil name = "Scene N"; creates "Take 1". `index` is the position in the new order (nil = end).
    public static func createScene(name: String?, at index: Int? = nil) -> ProjectOperation {
        ProjectOperation(.createScene(name: name, at: index), actionName: "New Scene")
    }

    public static func renameScene(_ id: UUID, to name: String) -> ProjectOperation {
        ProjectOperation(.renameScene(id, to: name), actionName: "Rename Scene")
    }

    /// Independent copy of every take (APFS clone), new ids (scene, takes and frames), "<name> copy",
    /// inserted right after the original.
    public static func duplicateScene(_ id: UUID) -> ProjectOperation {
        ProjectOperation(.duplicateScene(id), actionName: "Duplicate Scene")
    }

    /// Whole folder to the macOS Trash. A project's last scene cannot be deleted (throws).
    public static func deleteScene(_ id: UUID) -> ProjectOperation {
        ProjectOperation(.trashScene(id), actionName: "Move Scene to Trash")
    }

    /// `index` is the scene's position in the new order (0..<count).
    public static func moveScene(_ id: UUID, to index: Int) -> ProjectOperation {
        ProjectOperation(.moveScene(id, to: index), actionName: "Move Scene")
    }

    /// Empty take in the next unused `take_NN` folder, appended; existing takes untouched.
    /// nil name = "Take N" (N = the folder number).
    public static func createTake(in sceneID: UUID, name: String? = nil) -> ProjectOperation {
        ProjectOperation(.createTake(sceneID: sceneID, name: name), actionName: "New Take")
    }

    /// Independent copy (APFS clone) with fresh frame ids, "<name> copy", inserted after the original.
    public static func duplicateTake(_ id: UUID, in sceneID: UUID) -> ProjectOperation {
        ProjectOperation(.duplicateTake(id, sceneID: sceneID), actionName: "Duplicate Take")
    }

    /// Display name only; the folder is never renamed.
    public static func renameTake(_ id: UUID, in sceneID: UUID, to name: String) -> ProjectOperation {
        ProjectOperation(.renameTake(id, sceneID: sceneID, to: name), actionName: "Rename Take")
    }

    /// Folder to the Trash; a scene's last take cannot be deleted (throws `ProjectError.lastTake`).
    public static func deleteTake(_ id: UUID, in sceneID: UUID) -> ProjectOperation {
        ProjectOperation(.trashTake(id, sceneID: sceneID), actionName: "Move Take to Trash")
    }
}

/// Everything needed to put a trashed scene folder back where it was.
struct TrashedScene: Sendable {
    var record: SceneRecord
    var index: Int
    var trashedURL: URL?
}

/// Everything needed to put a trashed take folder back where it was.
struct TrashedTake: Sendable {
    var sceneID: UUID
    var record: TakeRecord
    var index: Int
    var trashedURL: URL?
}

public struct AppliedProjectOperation: Sendable {
    /// Register this with the UndoManager.
    public var inverse: ProjectOperation
    /// Suggested current take afterwards. `ProjectDocument.current` is only changed by `apply`
    /// when it would otherwise point at a scene or take that no longer exists.
    public var selection: TakeLocation?

    public init(inverse: ProjectOperation, selection: TakeLocation?) {
        self.inverse = inverse
        self.selection = selection
    }
}
