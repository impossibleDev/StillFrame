import Foundation

// On-disk formats of the project level: project.json, scene.json, .stillframe/journal.json and
// .stillframe/session.lock. Decoding is lenient (a bad optional field falls back to its default);
// a file without a readable `id` counts as broken and is moved aside and rebuilt.

/// Decodes to nil instead of failing, for arrays whose bad elements should be skipped.
struct Lossy<T: Decodable>: Decodable {
    var value: T?

    init(from decoder: any Decoder) throws {
        value = try? T(from: decoder)
    }
}

/// project.json
struct ProjectFile: Codable, Equatable {
    static let currentSchemaVersion = 1

    var schemaVersion = ProjectFile.currentSchemaVersion
    var id: UUID
    var name: String?
    var sceneOrder: [UUID]
    var current: TakeLocation?
    var backup: BackupSettings?
    /// Addition: last known folder of every scene (uuidString -> folder name), so a scene whose
    /// folder disappears can be reported by path. A hint only; scene.json ids are authoritative.
    var sceneFolders: [String: String]?

    init(id: UUID, name: String?, sceneOrder: [UUID], current: TakeLocation?, backup: BackupSettings?,
         sceneFolders: [String: String]?) {
        self.id = id
        self.name = name
        self.sceneOrder = sceneOrder
        self.current = current
        self.backup = backup
        self.sceneFolders = sceneFolders
    }

    enum CodingKeys: String, CodingKey, CaseIterable {
        case schemaVersion, id, name, sceneOrder, current, backup, sceneFolders
    }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = c.lenient(Int.self, .schemaVersion) ?? Self.currentSchemaVersion
        id = try c.decode(UUID.self, forKey: .id)
        name = c.lenient(String.self, .name)
        sceneOrder = (c.lenient([Lossy<UUID>].self, .sceneOrder) ?? []).compactMap(\.value)
        current = c.lenient(TakeLocation.self, .current)
        backup = c.lenient(BackupSettings.self, .backup)
        sceneFolders = c.lenient([String: String].self, .sceneFolders)
    }

    func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(schemaVersion, forKey: .schemaVersion)
        try c.encode(id, forKey: .id)
        try c.encodeIfPresent(name, forKey: .name)
        try c.encode(sceneOrder, forKey: .sceneOrder)
        try c.encodeIfPresent(current, forKey: .current)
        try c.encodeIfPresent(backup, forKey: .backup)
        try c.encodeIfPresent(sceneFolders, forKey: .sceneFolders)
    }

    static let schema = JSONExtras.Schema(
        known: Set(CodingKeys.allCases.map(\.rawValue)),
        nestedKnown: ["backup": BackupSettings.knownKeys, "current": ["sceneID", "takeID"]])
}

/// scene.json
struct SceneFile: Codable, Equatable {
    static let currentSchemaVersion = 1

    struct Take: Codable, Equatable {
        var id: UUID
        var folder: String
        var name: String?

        enum CodingKeys: String, CodingKey, CaseIterable { case id, folder, name }

        init(id: UUID, folder: String, name: String?) {
            self.id = id
            self.folder = folder
            self.name = name
        }

        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decode(UUID.self, forKey: .id)
            folder = try c.decode(String.self, forKey: .folder)
            name = c.lenient(String.self, .name)
        }
    }

    var schemaVersion = SceneFile.currentSchemaVersion
    var id: UUID
    var name: String?
    var takes: [Take]

    init(id: UUID, name: String?, takes: [Take]) {
        self.id = id
        self.name = name
        self.takes = takes
    }

    init(record: SceneRecord) {
        self.init(id: record.id, name: record.name,
                  takes: record.takes.map { Take(id: $0.id, folder: $0.folderName, name: $0.name) })
    }

    enum CodingKeys: String, CodingKey, CaseIterable { case schemaVersion, id, name, takes }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = c.lenient(Int.self, .schemaVersion) ?? Self.currentSchemaVersion
        id = try c.decode(UUID.self, forKey: .id)
        name = c.lenient(String.self, .name)
        takes = (c.lenient([Lossy<Take>].self, .takes) ?? []).compactMap(\.value)
    }

    static let schema = JSONExtras.Schema(
        known: Set(CodingKeys.allCases.map(\.rawValue)),
        arrayKey: "takes", entryKnown: Set(Take.CodingKeys.allCases.map(\.rawValue)))
}

/// Keys of a project.json / scene.json this version does not understand (a future `sequences`
/// list, keys added by hand…), kept so that rewriting the file never drops them. Known keys win.
///
/// Covered: unknown top-level keys, unknown keys inside known object values (`backup`, `current`),
/// and unknown keys of array entries (scene.json `takes`, matched by `id`).
struct JSONExtras {
    struct Schema: Sendable {
        var known: Set<String>
        var nestedKnown: [String: Set<String>] = [:]
        var arrayKey: String?
        var entryKnown: Set<String> = []
    }

    var top: [String: Any] = [:]
    var nested: [String: [String: Any]] = [:]
    var entries: [String: [String: Any]] = [:]

    var isEmpty: Bool { top.isEmpty && nested.isEmpty && entries.isEmpty }

    init() {}

    init(data: Data, schema: Schema) {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        for (key, value) in root where !schema.known.contains(key) {
            top[key] = value
        }
        for (key, known) in schema.nestedKnown {
            guard let object = root[key] as? [String: Any] else { continue }
            let unknown = object.filter { !known.contains($0.key) }
            if !unknown.isEmpty { nested[key] = unknown }
        }
        if let arrayKey = schema.arrayKey, let array = root[arrayKey] as? [Any] {
            for case let entry as [String: Any] in array {
                guard let id = entry["id"] as? String else { continue }
                let unknown = entry.filter { !schema.entryKnown.contains($0.key) }
                if !unknown.isEmpty { entries[id.uppercased()] = unknown }
            }
        }
    }

    /// `encoded` (the known part, as JSON) with the extras merged back in.
    func merged(into encoded: Data, schema: Schema) throws -> Data {
        guard !isEmpty, var root = try JSONSerialization.jsonObject(with: encoded) as? [String: Any] else { return encoded }
        for (key, value) in top where root[key] == nil {
            root[key] = value
        }
        for (key, extra) in nested {
            guard var object = root[key] as? [String: Any] else { continue }
            for (subkey, value) in extra where object[subkey] == nil { object[subkey] = value }
            root[key] = object
        }
        if let arrayKey = schema.arrayKey, !entries.isEmpty, let array = root[arrayKey] as? [Any] {
            root[arrayKey] = array.map { element -> Any in
                guard var entry = element as? [String: Any], let id = entry["id"] as? String,
                      let extra = entries[id.uppercased()] else { return element }
                for (key, value) in extra where entry[key] == nil { entry[key] = value }
                return entry
            }
        }
        return try JSONSerialization.data(withJSONObject: root, options: ProjectCoding.serializationOptions)
    }
}

/// `.stillframe/journal.json`: the plan of a project-level operation, written before touching files.
///
/// Phases (as in the take journal): `planned` with staging work = roll back (remove the staged
/// temp folders); otherwise roll forward (moves, staged folders into place, metadata writes).
struct ProjectJournal: Codable, Sendable {
    enum Phase: String, Codable, Sendable {
        case planned
        /// Every staged temp folder is complete.
        case staged
    }

    struct Move: Codable, Sendable, Equatable {
        enum Kind: String, Codable, Sendable { case rename, trash }
        var kind: Kind
        /// Relative to the project root, or absolute (an item in the Trash).
        var from: String
        /// Relative destination; nil for trash.
        var to: String?
    }

    /// A temp folder prepared in phase 1 (new or copied scene/take), renamed into place in phase 2.
    struct Staging: Codable, Sendable, Equatable {
        var temp: String
        var to: String
    }

    /// A metadata file to write once the folders are in place (complete contents, UTF-8 JSON).
    struct Write: Codable, Sendable, Equatable {
        var path: String
        var contents: String
    }

    var schemaVersion = 1
    var id: UUID
    var actionName: String
    var createdAt: Date
    var phase: Phase
    var moves: [Move]
    var staging: [Staging]
    var writes: [Write]
}

/// `.stillframe/session.lock`
struct SessionLock: Codable, Sendable {
    var pid: Int32
    var openedAt: Date
    /// Addition: identifies the ProjectDocument that wrote the lock, so close() only removes its own.
    var sessionID: UUID?
}

enum ProjectCoding {
    static let serializationOptions: JSONSerialization.WritingOptions = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]

    static func encoder() -> JSONEncoder {
        let encoder = StoreCoding.encoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return encoder
    }

    static func decoder() -> JSONDecoder { StoreCoding.decoder() }
}

/// Folder naming rules of the project level.
enum ProjectNaming {
    static let scenesFolder = "Scenes"
    static let takesFolder = "takes"
    static let metaFolder = ".stillframe"
    static let projectFile = "project.json"
    static let sceneFile = "scene.json"
    static let takeFile = "take.json"
    static let tempPrefix = ".sf-tmp-"
    static let metaTempPrefix = ".sf-meta-"
    /// APFS allows 255 UTF-8 bytes per name; leave room for " 999" and `.corrupt-…` suffixes.
    static let maxFolderBytes = 200

    /// "/" and ":" replaced by "-", control characters by spaces, whitespace trimmed, leading "."
    /// stripped, length capped. Never empty ("Scene").
    static func sanitize(_ name: String) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in name.precomposedStringWithCanonicalMapping.unicodeScalars {
            if scalar == "/" || scalar == ":" {
                scalars.append("-")
            } else if CharacterSet.controlCharacters.contains(scalar) || CharacterSet.newlines.contains(scalar) {
                scalars.append(" ")
            } else {
                scalars.append(scalar)
            }
        }
        var result = String(scalars).trimmingCharacters(in: .whitespaces)
        while result.hasPrefix(".") {
            result.removeFirst()
            result = result.trimmingCharacters(in: .whitespaces)
        }
        if result.utf8.count > maxFolderBytes {
            var capped = ""
            for character in result {
                if capped.utf8.count + String(character).utf8.count > maxFolderBytes { break }
                capped.append(character)
            }
            result = capped.trimmingCharacters(in: .whitespaces)
        }
        return result.isEmpty ? "Scene" : result
    }

    /// Case- and normalization-insensitive key, as APFS compares names.
    static func key(_ name: String) -> String {
        name.precomposedStringWithCanonicalMapping.lowercased()
    }

    /// `base`, else "base 2", "base 3"… — the first not in `taken` (keys from `key(_:)`).
    static func unique(_ base: String, taken: Set<String>) -> String {
        if !taken.contains(key(base)) { return base }
        var counter = 2
        while taken.contains(key("\(base) \(counter)")) { counter += 1 }
        return "\(base) \(counter)"
    }

    /// True if `folder` is what `name` would get as a folder: its sanitised form, possibly with a
    /// " N" uniqueness suffix (case-insensitive).
    static func folder(_ folder: String, fits name: String) -> Bool {
        let base = key(sanitize(name))
        let folderKey = key(folder)
        if folderKey == base { return true }
        guard let space = folderKey.lastIndex(of: " ") else { return false }
        let suffix = folderKey[folderKey.index(after: space)...]
        guard !suffix.isEmpty, suffix.allSatisfy({ $0.isASCII && $0.isNumber }), let n = Int(suffix), n >= 2 else { return false }
        return String(folderKey[..<space]) == base
    }

    /// "take_NN" (2+ digits).
    static func takeFolder(_ number: Int) -> String {
        number < 10 ? "take_0\(number)" : "take_\(number)"
    }

    /// N of "take_N" (case-insensitive, any digit count), else nil.
    static func takeNumber(_ folder: String) -> Int? {
        let lower = folder.lowercased()
        guard lower.hasPrefix("take_"), lower.count > 5 else { return nil }
        let digits = lower.dropFirst(5)
        guard digits.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return Int(digits)
    }

    /// Display name of an adopted take folder: "take_03" -> "Take 3", anything else as is.
    static func takeName(forFolder folder: String) -> String {
        if let number = takeNumber(folder) { return "Take \(number)" }
        return folder
    }

    /// A plain, visible folder name (not a path, not hidden).
    static func isPlainName(_ name: String) -> Bool {
        !name.isEmpty && !name.hasPrefix(".") && !name.contains("/") && name != ".."
    }

    static func trimmed(_ name: String?) -> String? {
        guard let value = name?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return value
    }
}

extension FS {
    static func isDirectory(_ url: URL) -> Bool {
        var st = stat()
        let ok = url.withUnsafeFileSystemRepresentation { path -> Bool in
            guard let path else { return false }
            return lstat(path, &st) == 0
        }
        return ok && (st.st_mode & S_IFMT) == S_IFDIR
    }

    /// Names in a folder (empty if it is missing or unreadable).
    static func names(in url: URL) -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []
    }

    /// Visible sub-folders (no hidden names, no files, no symlinks).
    static func subfolders(of url: URL) -> [String] {
        names(in: url).filter { !$0.hasPrefix(".") && isDirectory(url.appendingPathComponent($0, isDirectory: true)) }
    }
}
