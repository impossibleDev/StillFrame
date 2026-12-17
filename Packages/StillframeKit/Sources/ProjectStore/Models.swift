import Foundation
import LinkProtocol

/// A frame to be written. Built by the app from CameraKit.CapturedPhoto.
public struct IncomingFrame: Sendable {
    public var data: Data
    public var format: StillFormat
    /// Pixel size if known; when nil it is read from the written file via ImageIO.
    public var dimensions: PixelSize?
    public var capturedAt: Date
    public var settings: CameraSettings?

    public init(data: Data, format: StillFormat, dimensions: PixelSize?, capturedAt: Date, settings: CameraSettings?) {
        self.data = data
        self.format = format
        self.dimensions = dimensions
        self.capturedAt = capturedAt
        self.settings = settings
    }
}

/// One frame of a take. Position in `TakeStore.frames` == number in `fileName` − 1.
public struct FrameRecord: Codable, Sendable, Hashable, Identifiable {
    /// Stable across renumbering, delete/restore and retakes.
    public let id: UUID
    /// "frame_0007.heic"; the number is the 1-based position.
    public var fileName: String
    /// Closest still format. The file extension is authoritative for the real container:
    /// imported PNG/TIFF files report `.jpeg` (i.e. "non-RAW raster").
    public var format: StillFormat
    public var capturedAt: Date?
    public var dimensions: PixelSize?
    public var settings: CameraSettings?
    /// Unique per file content within the take (take-wide monotonic counter). It is never reused,
    /// so `(url, contentVersion)` identifies the image bytes even after renumbering.
    public var contentVersion: Int

    public init(id: UUID = UUID(), fileName: String, format: StillFormat, capturedAt: Date? = nil,
                dimensions: PixelSize? = nil, settings: CameraSettings? = nil, contentVersion: Int = 1) {
        self.id = id
        self.fileName = fileName
        self.format = format
        self.capturedAt = capturedAt
        self.dimensions = dimensions
        self.settings = settings
        self.contentVersion = contentVersion
    }

    /// Lowercased file extension ("heic", "jpg", "dng", "png", "tif"…).
    public var fileExtension: String { FrameNaming.ext(of: fileName) }

    /// The number encoded in the file name (1-based), if it is a frame name.
    public var frameNumber: Int? { FrameNaming.frameNumber(of: fileName) }
}

/// What reconciliation found and fixed when the take was opened or reloaded.
public struct ReconciliationReport: Sendable, Equatable {
    /// Image files with no metadata entry (names as found on disk, before any rename).
    public var addedFromDisk: [String]
    /// Metadata entries whose file is gone (dropped from the index).
    public var missingOnDisk: [String]
    /// old -> new, to close numbering gaps / fix names.
    public var renamed: [String: String]
    /// An interrupted operation was completed or rolled back.
    public var recoveredJournal: Bool
    /// Addition: temp files of an interrupted write (e.g. a capture that crashed before it was
    /// journaled) that were put back into the take under these names, so no capture is lost.
    public var recoveredFiles: [String]
    /// Addition: take.json could not be decoded; it was moved aside and rebuilt from disk.
    public var indexWasUnreadable: Bool

    public init(addedFromDisk: [String] = [], missingOnDisk: [String] = [], renamed: [String: String] = [:],
                recoveredJournal: Bool = false, recoveredFiles: [String] = [], indexWasUnreadable: Bool = false) {
        self.addedFromDisk = addedFromDisk
        self.missingOnDisk = missingOnDisk
        self.renamed = renamed
        self.recoveredJournal = recoveredJournal
        self.recoveredFiles = recoveredFiles
        self.indexWasUnreadable = indexWasUnreadable
    }

    public var isClean: Bool {
        addedFromDisk.isEmpty && missingOnDisk.isEmpty && renamed.isEmpty && !recoveredJournal
            && recoveredFiles.isEmpty && !indexWasUnreadable
    }
}

public enum ProjectStoreError: Error, LocalizedError, Equatable {
    /// A frame index (or insert position) outside the take.
    case indexOutOfRange(Int, count: Int)
    /// An operation was given no frames (e.g. delete with an empty selection).
    case emptySelection
    /// A frame file that should exist is not on disk (reload to resync).
    case fileMissing(String)
    /// A frame id referenced by an undo/redo operation is no longer in the take.
    case frameNotFound(UUID)
    /// The file could not be moved to the Trash (e.g. volume without a Trash).
    case trashUnavailable(String)
    /// Undo of a delete: the file is no longer in the Trash (emptied or moved by the user).
    case trashItemMissing(String)
    /// Undo of a retake: the previous version is no longer in `.history/`.
    case historyFileMissing(String)
    /// Any other file-system failure.
    case io(String)

    public var errorDescription: String? {
        switch self {
        case let .indexOutOfRange(index, count):
            "Frame \(index + 1) does not exist (the take has \(count) frames)."
        case .emptySelection:
            "No frames are selected."
        case let .fileMissing(name):
            "The frame file “\(name)” is missing from the take folder."
        case .frameNotFound:
            "The frame is no longer part of this take."
        case let .trashUnavailable(reason):
            "The frame could not be moved to the Trash: \(reason)"
        case let .trashItemMissing(name):
            "“\(name)” can’t be restored because it is no longer in the Trash."
        case let .historyFileMissing(name):
            "The previous version “\(name)” is no longer in the take’s history folder."
        case let .io(reason):
            "A file operation failed: \(reason)"
        }
    }
}

/// Thrown by the internal fault-injection hook (`TakeStore.crashAfterStep`) to simulate a crash.
struct InjectedCrash: Error, Equatable {
    let step: Int
}
