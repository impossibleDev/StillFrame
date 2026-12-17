import Foundation
import LinkProtocol

/// Reversible operation. `TakeStore.apply` returns its exact inverse for UndoManager; applying the
/// inverse returns the original operation again (redo), carrying whatever it needs (trashed URLs,
/// history file names, frame ids) so that frame ids stay stable.
public struct FrameOperation: Sendable {
    enum Kind: Sendable {
        case capture(IncomingFrame, at: Int?)
        case duplicate(at: Int)
        case delete(IndexSet)
        case retake(at: Int, IncomingFrame)
        /// Inverse of capture / duplicate / restore: move these frames to the Trash.
        case removeFrames(ids: [UUID])
        /// Inverse of delete / remove: put trashed files back at their original positions.
        case restoreFromTrash([TrashedFrame])
        /// Inverse of retake (and of itself): current file -> `.history/`, `historyPath` -> back in place.
        case swapWithHistory(id: UUID, historyPath: String, previous: FrameRecord)
    }

    let kind: Kind
    /// "Capture", "Duplicate Frame", "Delete Frame", "Delete 3 Frames", "Retake Frame".
    /// Inverses keep the name of the user action, so menus read "Undo Capture" / "Redo Capture".
    public let actionName: String

    init(_ kind: Kind, actionName: String) {
        self.kind = kind
        self.actionName = actionName
    }

    /// nil = append. A non-nil index inserts before the frame currently at `index` (0...count).
    public static func capture(_ frame: IncomingFrame, at index: Int? = nil) -> FrameOperation {
        FrameOperation(.capture(frame, at: index), actionName: "Capture")
    }

    /// Independent copy (APFS clone) inserted at index + 1.
    public static func duplicate(at index: Int) -> FrameOperation {
        FrameOperation(.duplicate(at: index), actionName: "Duplicate Frame")
    }

    /// Moves the files to the macOS Trash; the inverse restores them from there.
    public static func delete(at indices: IndexSet) -> FrameOperation {
        FrameOperation(.delete(indices), actionName: indices.count == 1 ? "Delete Frame" : "Delete \(indices.count) Frames")
    }

    /// Replaces the frame's file; the old file goes to `.history/`. The id is kept.
    public static func retake(at index: Int, with frame: IncomingFrame) -> FrameOperation {
        FrameOperation(.retake(at: index, frame), actionName: "Retake Frame")
    }
}

/// Everything needed to put a trashed frame back exactly where it was.
struct TrashedFrame: Sendable {
    /// The record as it was before deletion (fileName = old name).
    var record: FrameRecord
    /// Original position (0-based) in the take.
    var index: Int
    /// `FileManager.trashItem`'s resultingItemURL; nil if the system did not report it.
    var trashedURL: URL?
}

public struct AppliedOperation: Sendable {
    /// Register this with the UndoManager.
    public var inverse: FrameOperation
    /// Suggested selected index afterwards (nil = live slot).
    public var selection: Int?

    public init(inverse: FrameOperation, selection: Int?) {
        self.inverse = inverse
        self.selection = selection
    }
}
