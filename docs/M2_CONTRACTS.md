# M2 contracts (frame storage, cache, strip)

Implementers must match these public APIs exactly (additions are fine). All main-actor types are `@MainActor`.

## ProjectStore module (`Packages/StillframeKit/Sources/ProjectStore`, depends on StillframeCore + LinkProtocol)

M2 works on one take folder. M4 adds Project/Scene/Take explorer types on top; design TakeStore so it is reusable per take.

```swift
/// A frame to be written. Built by the app from CameraKit.CapturedPhoto.
public struct IncomingFrame: Sendable {
    public var data: Data
    public var format: StillFormat          // from LinkProtocol
    public var dimensions: PixelSize?
    public var capturedAt: Date
    public var settings: CameraSettings?
    public init(data: Data, format: StillFormat, dimensions: PixelSize?, capturedAt: Date, settings: CameraSettings?)
}

public struct FrameRecord: Codable, Sendable, Hashable, Identifiable {
    public let id: UUID                     // stable across renumbering, retakes keep the id
    public var fileName: String             // "frame_0007.heic"; number == 1-based position
    public var format: StillFormat
    public var capturedAt: Date?
    public var dimensions: PixelSize?
    public var settings: CameraSettings?
    public var contentVersion: Int          // +1 on every retake / file replacement (cache key)
}

public struct ReconciliationReport: Sendable, Equatable {
    public var addedFromDisk: [String]      // image files with no metadata entry
    public var missingOnDisk: [String]      // metadata entries whose file is gone (dropped)
    public var renamed: [String: String]    // old -> new, to close numbering gaps / fix names
    public var recoveredJournal: Bool       // an interrupted operation was completed or rolled back
    public var isClean: Bool { get }
}

/// Reversible operation. `apply` returns its exact inverse for UndoManager.
public struct FrameOperation: Sendable {
    public var actionName: String { get }   // "Capture", "Duplicate Frame", "Delete 3 Frames", "Retake Frame"
    public static func capture(_ frame: IncomingFrame, at index: Int? = nil) -> FrameOperation  // nil = append
    public static func duplicate(at index: Int) -> FrameOperation      // independent copy inserted at index+1
    public static func delete(at indices: IndexSet) -> FrameOperation  // moves files to the macOS Trash
    public static func retake(at index: Int, with frame: IncomingFrame) -> FrameOperation  // old file -> .history/
    // internal cases for inverses (restore-from-trash, revert-retake, …) are implementation details
}

public struct AppliedOperation: Sendable {
    public var inverse: FrameOperation
    public var selection: Int?              // suggested selected index afterwards (nil = live slot)
}

@MainActor @Observable
public final class TakeStore {
    public init(directory: URL) throws       // creates the folder if needed, recovers journal, reconciles
    public let directory: URL
    public private(set) var frames: [FrameRecord]
    public private(set) var reconciliation: ReconciliationReport
    public func url(of frame: FrameRecord) -> URL
    @discardableResult public func apply(_ op: FrameOperation) throws -> AppliedOperation
    public func reload() throws              // re-reconcile from disk (disk wins)
}

public enum ProjectStoreError: Error, LocalizedError { /* indexOutOfRange, fileMissing, trashUnavailable(String), io(String), … */ }
```

On-disk rules (see docs/PHASE0_PLAN.md §6): files `frame_NNNN.<ext>`, 4 digits (5+ allowed past 9999), contiguous from 0001; `take.json` atomic; insert/delete renumber via journaled two-phase rename under `.stillframe-journal.json` in the take folder; retake keeps old file in `.history/frame_NNNN__<ISO8601 basic>.<ext>`; delete uses `FileManager.trashItem` and remembers the trashed URL so the inverse can restore it (if the Trash item is gone, the inverse throws a clear error); duplicate uses `FileManager.copyItem` (APFS clone).

## FrameCache module (`Packages/StillframeKit/Sources/FrameCache`, no dependencies)

```swift
public struct FrameImageKey: Hashable, Sendable {
    public var url: URL
    public var version: Int                 // FrameRecord.contentVersion
    public init(url: URL, version: Int)
}

@MainActor @Observable
public final class FrameImageCache {
    public init(thumbnailMaxPixel: Int = 320, displayMaxPixel: Int = 2560, memoryLimitBytes: Int = 1_500_000_000)
    public func cachedThumbnail(_ key: FrameImageKey) -> CGImage?          // synchronous, memory only
    public func thumbnail(_ key: FrameImageKey) async -> CGImage?          // decodes off-main via ImageIO thumbnailing
    public func cachedDisplayImage(_ key: FrameImageKey) -> CGImage?
    public func displayImage(_ key: FrameImageKey) async -> CGImage?        // downsampled to displayMaxPixel, fully decoded
    public func prefetchDisplayImages(_ keys: [FrameImageKey])             // cancels stale prefetches
    public func invalidate(url: URL)
    public func removeAll()
}
```

## App (Apps/Stillframe-macOS)

- The chosen folder is a project root; M2 uses the fixed take `Scenes/Scene 1/takes/take_01` (M4 adds the explorer).
- Frame strip: horizontal, scrollable, zoomable thumbnails with frame numbers; last slot is the live camera preview; clear selection highlight; multi-select with ⇧/⌘ click.
- Selection model: index into frames, or live (= frames.count). Live selected → canvas shows live preview; frame selected → canvas shows that frame (selected-frame mode), with a clear mode badge.
- Commands (menu + shortcuts, no overrides of standard macOS shortcuts): Capture ↩ (appends, selects live), Retake ⌥↩ (selected frame), Duplicate ⌘D, Delete ⌫ (to Trash), ←/→ step, Home/End first/live, L live, zoom strip ⌘+ / ⌘− (strip only, via menu "Zoom Timeline In/Out"). Undo/redo through the window UndoManager, action names from FrameOperation.
- Arrow keys / Space / Return must not fire while a text field has focus.
