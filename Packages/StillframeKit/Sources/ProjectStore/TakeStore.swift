import Foundation
import Observation
import LinkProtocol

/// One take folder: `frame_NNNN.<ext>` files (the truth), `take.json` (rebuildable index),
/// `.history/` (old versions kept by retakes) and, during multi-file changes,
/// `.stillframe-journal.json`. Every mutation is on disk before `frames` changes.
@MainActor @Observable
public final class TakeStore {
    public let directory: URL
    /// In order; `frames[i].fileName` is `frame_<i+1>.<ext>`.
    public private(set) var frames: [FrameRecord] = []
    /// What the last open / reload found and fixed.
    public private(set) var reconciliation = ReconciliationReport()
    /// Playback and onion-skin settings, stored in take.json. Not undoable.
    public private(set) var settings = TakeSettings()

    @ObservationIgnored var fingerprints: [UUID: FileFingerprint] = [:]
    @ObservationIgnored var nextContentVersion = 1
    /// Fault injection for tests: throw `InjectedCrash` right after step N (0-based) of the next
    /// `apply`, leaving disk in whatever state a crash at that point would.
    @ObservationIgnored var crashAfterStep: Int?
    @ObservationIgnored var stepCounter = 0
    /// Every URL this store put in the Trash (tests use it to clean up).
    @ObservationIgnored var trashLog: [URL] = []
    /// Set once the current `apply` has changed something on disk.
    @ObservationIgnored var mutationStarted = false
    /// Parts of take.json this version does not understand, written back on every save.
    @ObservationIgnored var indexExtras = IndexExtras()

    /// Creates the folder if needed, recovers an interrupted operation, reconciles with disk.
    public init(directory: URL) throws {
        self.directory = directory.standardizedFileURL
        do {
            try FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true)
        } catch {
            throw ProjectStoreError.io(error.localizedDescription)
        }
        try wrapIO { try loadFromDisk() }
    }

    public func url(of frame: FrameRecord) -> URL {
        directory.appendingPathComponent(frame.fileName, isDirectory: false)
    }

    /// Addition: position of a frame by id.
    public func index(of id: UUID) -> Int? {
        frames.firstIndex { $0.id == id }
    }

    /// Addition: where retakes keep previous versions.
    public var historyDirectory: URL {
        directory.appendingPathComponent(".history", isDirectory: true)
    }

    /// Stores new settings in take.json (values are clamped to their ranges). Frames are untouched.
    /// Not undoable. Each call rewrites take.json, so callers should coalesce rapid changes.
    public func updateSettings(_ newSettings: TakeSettings) throws {
        var value = newSettings
        value.clamp()
        guard value != settings else { return }
        var stored: [String: StoredFrame] = [:]
        stored.reserveCapacity(frames.count)
        for frame in frames {
            stored[frame.fileName] = StoredFrame(record: frame, fingerprint: fingerprints[frame.id])
        }
        try wrapIO {
            try saveIndex(TakeIndex(nextContentVersion: nextContentVersion, frames: stored, settings: value))
        }
        settings = value
    }

    /// Re-reconciles from disk (disk wins). Also completes an interrupted operation.
    public func reload() throws {
        try wrapIO { try loadFromDisk() }
    }

    @discardableResult
    public func apply(_ op: FrameOperation) throws -> AppliedOperation {
        stepCounter = 0
        mutationStarted = false
        do {
            switch op.kind {
            case let .capture(frame, at):
                return try performCapture(frame, at: at)
            case let .duplicate(index):
                return try performDuplicate(at: index)
            case let .delete(indices):
                return try performRemove(indices: indices, actionName: op.actionName)
            case let .retake(index, frame):
                return try performRetake(at: index, with: frame)
            case let .removeFrames(ids):
                var indices = IndexSet()
                for id in ids {
                    guard let index = index(of: id) else { throw ProjectStoreError.frameNotFound(id) }
                    indices.insert(index)
                }
                return try performRemove(indices: indices, actionName: op.actionName)
            case let .restoreFromTrash(items):
                return try performRestore(items, actionName: op.actionName)
            case let .swapWithHistory(id, historyPath, previous):
                return try performSwap(id: id, historyPath: historyPath, previous: previous, actionName: op.actionName)
            }
        } catch let crash as InjectedCrash {
            throw crash
        } catch {
            // A real failure part-way: finish or roll back the journal and resync with disk.
            if mutationStarted { try? loadFromDisk() }
            throw Self.storeError(error)
        }
    }

    // MARK: - State (setters live in this file because of `private(set)`)

    func install(frames newFrames: [FrameRecord], fingerprints newPrints: [UUID: FileFingerprint]) {
        frames = newFrames
        fingerprints = newPrints
    }

    func install(report: ReconciliationReport) {
        reconciliation = report
    }

    func install(settings newSettings: TakeSettings) {
        if settings != newSettings { settings = newSettings }
    }

    // MARK: - Helpers

    func checkpoint() throws {
        let step = stepCounter
        stepCounter += 1
        if let crashAfterStep, step == crashAfterStep { throw InjectedCrash(step: step) }
    }

    func takeVersion() -> Int {
        defer { nextContentVersion += 1 }
        return nextContentVersion
    }

    func resolve(_ path: String) -> URL {
        path.hasPrefix("/") ? URL(fileURLWithPath: path) : directory.appendingPathComponent(path, isDirectory: false)
    }

    func currentEntries() -> [PlanEntry] {
        frames.map { PlanEntry(record: $0, fingerprint: fingerprints[$0.id], source: .inPlace) }
    }

    func checkIndex(_ index: Int, allowEnd: Bool = false) throws {
        let upper = allowEnd ? frames.count : frames.count - 1
        guard index >= 0, index <= upper else { throw ProjectStoreError.indexOutOfRange(index, count: frames.count) }
    }

    static func storeError(_ error: Error) -> Error {
        switch error {
        case is ProjectStoreError, is InjectedCrash: error
        case FSError.destinationExists: ProjectStoreError.io("A file with the target name already exists.")
        case let FSError.posix(message): ProjectStoreError.io(message)
        default: ProjectStoreError.io(error.localizedDescription)
        }
    }

    func wrapIO<T>(_ body: () throws -> T) throws -> T {
        do { return try body() } catch { throw Self.storeError(error) }
    }
}
