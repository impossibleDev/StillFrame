import Foundation
import ImageIO
import LinkProtocol

/// Frame file naming rules: `frame_NNNN.<ext>`, at least 4 digits, contiguous from 0001.
enum FrameNaming {
    static let recognizedExtensions: Set<String> = ["heic", "jpg", "jpeg", "dng", "png", "tif", "tiff"]

    /// Lowercased path extension of a name or path.
    static func ext(of name: String) -> String {
        (name as NSString).pathExtension.lowercased()
    }

    static func isRecognizedImage(_ name: String) -> Bool {
        recognizedExtensions.contains(ext(of: name))
    }

    static func canonicalName(position: Int, ext: String) -> String {
        let digits = String(position)
        let padded = digits.count >= 4 ? digits : String(repeating: "0", count: 4 - digits.count) + digits
        return ext.isEmpty ? "frame_\(padded)" : "frame_\(padded).\(ext)"
    }

    /// The number in `frame_<digits>.<ext>` (case-insensitive prefix, any digit count), else nil.
    static func frameNumber(of name: String) -> Int? {
        let stem = (name as NSString).deletingPathExtension
        guard stem.count > 6, stem.lowercased().hasPrefix("frame_") else { return nil }
        let digits = stem.dropFirst(6)
        guard digits.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return Int(digits)
    }

    static func format(forExtension ext: String) -> StillFormat {
        switch ext.lowercased() {
        case "heic", "heif": .heic
        case "dng": .proRAW
        default: .jpeg
        }
    }
}

/// Size + modification time, used to notice files that were edited outside the app.
struct FileFingerprint: Codable, Sendable, Hashable {
    var size: Int64
    var modificationTime: Double

    func matches(_ other: FileFingerprint) -> Bool {
        size == other.size && abs(modificationTime - other.modificationTime) < 0.001
    }
}

enum FSError: Error {
    case destinationExists
    case posix(String)
}

/// Thin POSIX helpers. Everything here is synchronous and cheap; no Foundation coordination.
enum FS {
    static func exists(_ url: URL) -> Bool {
        var st = stat()
        return url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return false }
            return lstat(path, &st) == 0
        }
    }

    /// Fingerprint of a regular file, nil if it is missing or not a regular file.
    static func fingerprint(_ url: URL) -> FileFingerprint? {
        var st = stat()
        let ok = url.withUnsafeFileSystemRepresentation { path -> Bool in
            guard let path else { return false }
            return lstat(path, &st) == 0
        }
        guard ok, (st.st_mode & S_IFMT) == S_IFREG else { return nil }
        let mtime = Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1_000_000_000
        return FileFingerprint(size: Int64(st.st_size), modificationTime: mtime)
    }

    private static func errnoMessage(_ what: String) -> String {
        "\(what): \(String(cString: strerror(errno)))"
    }

    /// rename(2) that refuses to overwrite (RENAME_EXCL).
    static func renameExclusive(_ from: URL, _ to: URL) throws {
        let result = from.withUnsafeFileSystemRepresentation { src in
            to.withUnsafeFileSystemRepresentation { dst in
                renamex_np(src!, dst!, UInt32(RENAME_EXCL))
            }
        }
        if result != 0 {
            if errno == EEXIST { throw FSError.destinationExists }
            throw FSError.posix(errnoMessage("rename \(from.lastPathComponent) → \(to.lastPathComponent)"))
        }
    }

    /// rename(2) that atomically replaces the destination.
    static func renameReplacing(_ from: URL, _ to: URL) throws {
        let result = from.withUnsafeFileSystemRepresentation { src in
            to.withUnsafeFileSystemRepresentation { dst in
                rename(src!, dst!)
            }
        }
        if result != 0 {
            throw FSError.posix(errnoMessage("rename \(from.lastPathComponent) → \(to.lastPathComponent)"))
        }
    }

    static func unlinkIfPresent(_ url: URL) throws {
        let result = url.withUnsafeFileSystemRepresentation { unlink($0!) }
        if result != 0 && errno != ENOENT {
            throw FSError.posix(errnoMessage("unlink \(url.lastPathComponent)"))
        }
    }

    /// Creates a new file (fails if it exists), writes all bytes and fsyncs before closing.
    static func writeSynced(_ data: Data, to url: URL) throws {
        let fd = url.withUnsafeFileSystemRepresentation { open($0!, O_WRONLY | O_CREAT | O_EXCL, 0o644) }
        guard fd >= 0 else { throw FSError.posix(errnoMessage("create \(url.lastPathComponent)")) }
        var failure: String?
        data.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
            guard var base = buffer.baseAddress else { return }
            var remaining = buffer.count
            while remaining > 0 {
                let written = write(fd, base, remaining)
                if written < 0 {
                    if errno == EINTR { continue }
                    failure = errnoMessage("write \(url.lastPathComponent)")
                    return
                }
                remaining -= written
                base = base.advanced(by: written)
            }
        }
        if failure == nil && fsync(fd) != 0 { failure = errnoMessage("fsync \(url.lastPathComponent)") }
        close(fd)
        if let failure {
            try? unlinkIfPresent(url)
            throw FSError.posix(failure)
        }
    }

    /// Temp file in the same folder + fsync + rename over the destination.
    static func writeAtomically(_ data: Data, to url: URL) throws {
        let temp = url.deletingLastPathComponent().appendingPathComponent(".sf-meta-\(UUID().uuidString).tmp")
        try writeSynced(data, to: temp)
        do {
            try renameReplacing(temp, url)
        } catch {
            try? unlinkIfPresent(temp)
            throw error
        }
    }

    /// Pixel size from the image header (no full decode). EXIF orientations 5–8 swap width/height,
    /// so the result is the size as displayed.
    static func readDimensions(_ url: URL) -> PixelSize? {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, options),
              CGImageSourceGetCount(source) > 0,
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any],
              let width = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue
        else { return nil }
        let orientation = (props[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        return (5...8).contains(orientation) ? PixelSize(width: height, height: width) : PixelSize(width: width, height: height)
    }
}

/// Persisted per-frame metadata in take.json (keyed by file name).
struct StoredFrame: Codable, Sendable, Equatable {
    var id: UUID
    var format: StillFormat
    var capturedAt: Date?
    var dimensions: PixelSize?
    var settings: CameraSettings?
    var contentVersion: Int
    var fileSize: Int64?
    var modificationTime: Double?

    init(record: FrameRecord, fingerprint: FileFingerprint?) {
        id = record.id
        format = record.format
        capturedAt = record.capturedAt
        dimensions = record.dimensions
        settings = record.settings
        contentVersion = record.contentVersion
        fileSize = fingerprint?.size
        modificationTime = fingerprint?.modificationTime
    }

    var fingerprint: FileFingerprint? {
        guard let fileSize, let modificationTime else { return nil }
        return FileFingerprint(size: fileSize, modificationTime: modificationTime)
    }

    func record(fileName: String) -> FrameRecord {
        FrameRecord(id: id, fileName: fileName, format: format, capturedAt: capturedAt,
                    dimensions: dimensions, settings: settings, contentVersion: contentVersion)
    }
}

/// take.json: a rebuildable index. The files on disk are the source of truth.
///
/// Schema 1 throughout: `settings` was added as an optional key (absent = defaults), so older
/// readers ignore it and older files read fine.
struct TakeIndex: Codable, Sendable, Equatable {
    static let currentSchemaVersion = 1

    var schemaVersion: Int = TakeIndex.currentSchemaVersion
    /// Next value for FrameRecord.contentVersion (never reused within the take).
    var nextContentVersion: Int
    var frames: [String: StoredFrame]
    /// nil when the file has no (readable) settings; writers always fill it in.
    var settings: TakeSettings?

    init(schemaVersion: Int = TakeIndex.currentSchemaVersion, nextContentVersion: Int,
         frames: [String: StoredFrame], settings: TakeSettings? = nil) {
        self.schemaVersion = schemaVersion
        self.nextContentVersion = nextContentVersion
        self.frames = frames
        self.settings = settings
    }

    static let empty = TakeIndex(nextContentVersion: 1, frames: [:])

    enum CodingKeys: String, CodingKey, CaseIterable {
        case schemaVersion, nextContentVersion, frames, settings
    }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? Self.currentSchemaVersion
        nextContentVersion = try c.decode(Int.self, forKey: .nextContentVersion)
        frames = try c.decode([String: StoredFrame].self, forKey: .frames)
        // A malformed settings object must not make the frame index unreadable.
        settings = c.lenient(TakeSettings.self, .settings)
    }

    func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(schemaVersion, forKey: .schemaVersion)
        try c.encode(nextContentVersion, forKey: .nextContentVersion)
        try c.encode(frames, forKey: .frames)
        try c.encodeIfPresent(settings, forKey: .settings)
    }
}

/// The parts of a take.json this version does not understand (keys added by a newer app or by
/// hand), kept so that rewriting the index never drops them. Known keys always win on merge.
///
/// Covered: unknown top-level keys, unknown keys anywhere under `settings`, and unknown keys of a
/// frame entry (matched to the frame by `id`, so they follow it through renumbering). Frames that
/// are removed lose their extras.
struct IndexExtras {
    /// Unknown top-level keys and unknown parts of `settings`, as a JSON object tree.
    var tree: [String: Any] = [:]
    /// Unknown keys of frame entries, by frame id (uuidString).
    var frames: [String: [String: Any]] = [:]

    var isEmpty: Bool { tree.isEmpty && frames.isEmpty }

    static let knownFrameKeys: Set<String> = [
        "id", "format", "capturedAt", "dimensions", "settings", "contentVersion", "fileSize", "modificationTime",
    ]

    /// Every key of `settings` this version writes (all its fields are non-optional).
    nonisolated(unsafe) private static let knownSettingsTree: [String: Any] = {  // immutable after init
        guard let data = try? JSONEncoder().encode(TakeSettings()),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return object
    }()

    /// Reads the extras of a take.json; empty if it is unreadable.
    init(data: Data) {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        let known = Set(TakeIndex.CodingKeys.allCases.map(\.rawValue))
        for (key, value) in root where !known.contains(key) {
            tree[key] = value
        }
        if let settings = root["settings"] as? [String: Any] {
            let unknown = Self.unknownParts(of: settings, known: Self.knownSettingsTree)
            if !unknown.isEmpty { tree["settings"] = unknown }
        }
        if let entries = root["frames"] as? [String: Any] {
            for case let entry as [String: Any] in entries.values {
                guard let id = entry["id"] as? String else { continue }
                let unknown = entry.filter { !Self.knownFrameKeys.contains($0.key) }
                if !unknown.isEmpty { frames[id] = unknown }
            }
        }
    }

    init() {}

    /// Keys of `object` missing from `known`, recursing into objects present in both.
    private static func unknownParts(of object: [String: Any], known: [String: Any]) -> [String: Any] {
        var result: [String: Any] = [:]
        for (key, value) in object {
            guard let knownValue = known[key] else {
                result[key] = value
                continue
            }
            if let child = value as? [String: Any], let knownChild = knownValue as? [String: Any] {
                let unknown = unknownParts(of: child, known: knownChild)
                if !unknown.isEmpty { result[key] = unknown }
            }
        }
        return result
    }

    /// Adds `extra`'s keys to `object` where it has none; objects present in both are merged.
    private static func add(_ extra: [String: Any], to object: inout [String: Any]) {
        for (key, value) in extra {
            if var existing = object[key] as? [String: Any], let extraChild = value as? [String: Any] {
                add(extraChild, to: &existing)
                object[key] = existing
            } else if object[key] == nil {
                object[key] = value
            }
        }
    }

    /// `encoded` (a TakeIndex as JSON) with the extras merged back in.
    func merged(into encoded: Data) throws -> Data {
        guard !isEmpty, var root = try JSONSerialization.jsonObject(with: encoded) as? [String: Any] else { return encoded }
        Self.add(tree, to: &root)
        if !frames.isEmpty, var entries = root["frames"] as? [String: Any] {
            for (name, value) in entries {
                guard var entry = value as? [String: Any], let id = entry["id"] as? String,
                      let extra = frames[id] else { continue }
                Self.add(extra, to: &entry)
                entries[name] = entry
            }
            root["frames"] = entries
        }
        return try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys])
    }
}

/// `.stillframe-journal.json`: the plan of a multi-file change, written before touching files.
struct Journal: Codable, Sendable {
    enum Phase: String, Codable, Sendable {
        /// Plan recorded; phase 1 (sources -> unique temp names, trashing) may be partly done.
        case planned
        /// Phase 1 complete; phase 2 (temp names -> final names) may be partly done.
        case staged
    }

    struct Move: Codable, Sendable, Equatable {
        enum Kind: String, Codable, Sendable {
            case rename
            case trash
        }
        var kind: Kind
        /// Relative to the take folder, or absolute (e.g. an item in the Trash).
        var from: String
        /// Unique temp name in the take folder (== from when the source already is one).
        var temp: String
        /// Final relative path; nil for trash moves.
        var to: String?

        var needsPhase1: Bool { kind == .trash || from != temp }
    }

    var schemaVersion: Int = 1
    var id: UUID
    var actionName: String
    var createdAt: Date
    var phase: Phase
    var moves: [Move]
    /// The complete take.json to write once the moves are done.
    var target: TakeIndex

    var hasPhase1: Bool { moves.contains { $0.needsPhase1 } }
}

enum StoreCoding {
    static let isoFractional = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    static let isoPlain = Date.ISO8601FormatStyle()
    /// ISO 8601 basic (yyyyMMdd'T'HHmmss'Z'), used in `.history/` file names.
    static let isoBasic = Date.ISO8601FormatStyle(dateSeparator: .omitted, dateTimeSeparator: .standard,
                                                  timeSeparator: .omitted, timeZoneSeparator: .omitted)

    static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(date.formatted(StoreCoding.isoFractional))
        }
        return encoder
    }

    static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let string = try container.decode(String.self)
            if let date = try? Date(string, strategy: StoreCoding.isoFractional) { return date }
            if let date = try? Date(string, strategy: StoreCoding.isoPlain) { return date }
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Not an ISO 8601 date: \(string)")
        }
        return decoder
    }
}
