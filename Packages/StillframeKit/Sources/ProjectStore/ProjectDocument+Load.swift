import Foundation

extension ProjectDocument {
    /// Recover journal → clean temp leftovers → read project.json → list scene folders and read each
    /// scene.json (adopting, dropping and rebuilding as needed) → order scenes → validate `current`
    /// → write the indexes that changed. TakeStores are not opened here (that happens lazily).
    func loadFromDisk() throws {
        var report = ProjectReconciliationReport()
        report.previousSessionCrashed = sessionCrashed
        report.openElsewhere = sessionOpenElsewhere
        let fm = FileManager.default
        try fm.createDirectory(at: scenesURL, withIntermediateDirectories: true)
        try fm.createDirectory(at: metaURL, withIntermediateDirectories: true)

        report.recoveredJournal = try recoverJournalIfNeeded()
        removeTempLeftovers(in: root)
        removeTempLeftovers(in: metaURL)
        removeTempLeftovers(in: scenesURL)

        // project.json
        let project = readProjectFile(&report)
        report.builtNewIndex = project.file == nil && !project.corrupt
        install(id: project.file?.id ?? UUID(),
                storedName: project.file == nil ? root.lastPathComponent : project.file?.name)
        projectExtras = project.extras
        install(backup: project.file?.backup ?? BackupSettings())

        // Scenes on disk.
        var usedSceneIDs = Set<UUID>()
        var usedTakeIDs = Set<UUID>()
        var extras: [UUID: JSONExtras] = [:]
        var found: [SceneRecord] = []
        let folders = FS.subfolders(of: scenesURL).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        for folder in folders {
            let loaded = try loadScene(folder, usedSceneIDs: &usedSceneIDs, usedTakeIDs: &usedTakeIDs, report: &report)
            extras[loaded.record.id] = loaded.extras
            found.append(loaded.record)
        }
        sceneExtras = extras

        // Order: project.json first, then folders it does not list (in Finder order).
        let byID = Dictionary(found.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var ordered: [SceneRecord] = []
        var seen = Set<UUID>()
        for id in project.file?.sceneOrder ?? [] where seen.insert(id).inserted {
            if let scene = byID[id] {
                ordered.append(scene)
            } else {
                let folder = project.file?.sceneFolders?[id.uuidString] ?? id.uuidString
                report.missingScenes.append(relativeScenePath(folder))
            }
        }
        for scene in found where !seen.contains(scene.id) {
            ordered.append(scene)
        }
        if ordered.isEmpty {
            let scene = try createDefaultScene()
            sceneExtras[scene.id] = JSONExtras()
            ordered.append(scene)
        }

        var location = project.file?.current
        if !Self.isValid(location, in: ordered) { location = Self.firstTake(of: ordered.first) }

        install(scenes: ordered)
        install(current: location)
        try writeProjectFile(scenes: ordered, current: location, backup: backup)
        pruneStores()
        install(report: report)
    }

    // MARK: - project.json

    func readProjectFile(_ report: inout ProjectReconciliationReport) -> (file: ProjectFile?, extras: JSONExtras, corrupt: Bool) {
        lastProjectData = nil
        guard FS.exists(projectFileURL) else { return (nil, JSONExtras(), false) }
        if let data = try? Data(contentsOf: projectFileURL),
           let file = try? ProjectCoding.decoder().decode(ProjectFile.self, from: data) {
            lastProjectData = data
            return (file, JSONExtras(data: data, schema: ProjectFile.schema), false)
        }
        moveAside(projectFileURL)
        report.corruptFilesRebuilt.append(ProjectNaming.projectFile)
        return (nil, JSONExtras(), true)
    }

    func projectFileData(scenes: [SceneRecord], current: TakeLocation?, backup: BackupSettings) throws -> Data {
        var folders: [String: String] = [:]
        for scene in scenes { folders[scene.id.uuidString] = scene.folderName }
        let file = ProjectFile(id: id, name: storedName, sceneOrder: scenes.map(\.id), current: current,
                               backup: backup, sceneFolders: folders)
        let data = try ProjectCoding.encoder().encode(file)
        return try projectExtras.merged(into: data, schema: ProjectFile.schema)
    }

    /// Writes project.json unless the same bytes are already on disk.
    func writeProjectFile(scenes: [SceneRecord], current: TakeLocation?, backup: BackupSettings) throws {
        let data = try projectFileData(scenes: scenes, current: current, backup: backup)
        if data == lastProjectData && FS.exists(projectFileURL) { return }
        try FS.writeAtomically(data, to: projectFileURL)
        lastProjectData = data
    }

    // MARK: - scene.json

    func sceneFileData(_ scene: SceneRecord, extras: JSONExtras? = nil) throws -> Data {
        let data = try ProjectCoding.encoder().encode(SceneFile(record: scene))
        return try (extras ?? sceneExtras[scene.id] ?? JSONExtras()).merged(into: data, schema: SceneFile.schema)
    }

    func sceneFileURL(_ folder: String) -> URL {
        sceneURL(folder).appendingPathComponent(ProjectNaming.sceneFile, isDirectory: false)
    }

    /// Reads (or adopts) one scene folder and reconciles its takes with the take folders on disk.
    func loadScene(_ folder: String, usedSceneIDs: inout Set<UUID>, usedTakeIDs: inout Set<UUID>,
                   report: inout ProjectReconciliationReport) throws -> (record: SceneRecord, extras: JSONExtras) {
        let url = sceneURL(folder)
        removeTempLeftovers(in: url)
        let fileURL = sceneFileURL(folder)
        var file: SceneFile?
        var extras = JSONExtras()
        var existing: Data?
        if FS.exists(fileURL) {
            if let data = try? Data(contentsOf: fileURL),
               let decoded = try? ProjectCoding.decoder().decode(SceneFile.self, from: data) {
                file = decoded
                extras = JSONExtras(data: data, schema: SceneFile.schema)
                existing = data
            } else {
                moveAside(fileURL)
                report.corruptFilesRebuilt.append("\(relativeScenePath(folder))/\(ProjectNaming.sceneFile)")
            }
        } else {
            report.adoptedScenes.append(relativeScenePath(folder))
        }

        var sceneID = file?.id ?? UUID()
        if usedSceneIDs.contains(sceneID) { sceneID = UUID() }   // e.g. a scene folder copied in Finder
        usedSceneIDs.insert(sceneID)
        var name = ProjectNaming.trimmed(file?.name) ?? folder
        // Renamed in Finder: the folder wins.
        if !ProjectNaming.folder(folder, fits: name) { name = folder }

        let takesDir = takesURL(folder)
        removeTempLeftovers(in: takesDir)
        let takeFolders = FS.subfolders(of: takesDir)
        let onDisk = Set(takeFolders)
        var used = Set<String>()
        var takes: [TakeRecord] = []
        for entry in file?.takes ?? [] {
            guard !used.contains(entry.folder) else { continue }   // listed twice
            guard ProjectNaming.isPlainName(entry.folder), onDisk.contains(entry.folder) else {
                report.missingTakes.append(relativeTakePath(folder, entry.folder))
                continue
            }
            var takeID = entry.id
            if usedTakeIDs.contains(takeID) { takeID = UUID() }
            usedTakeIDs.insert(takeID)
            used.insert(entry.folder)
            takes.append(TakeRecord(id: takeID, name: ProjectNaming.trimmed(entry.name) ?? ProjectNaming.takeName(forFolder: entry.folder),
                                    folderName: entry.folder))
        }
        for takeFolder in takeFolders.filter({ !used.contains($0) }).sorted(by: Self.takeFolderOrder) {
            let record = TakeRecord(name: ProjectNaming.takeName(forFolder: takeFolder), folderName: takeFolder)
            usedTakeIDs.insert(record.id)
            takes.append(record)
            report.adoptedTakes.append(relativeTakePath(folder, takeFolder))
        }
        if takes.isEmpty {
            // Every scene has a take: give an empty scene folder a new, empty one.
            let number = nextTakeNumber(sceneFolder: folder, records: [])
            let takeFolder = ProjectNaming.takeFolder(number)
            try FileManager.default.createDirectory(at: takeURL(folder, takeFolder), withIntermediateDirectories: true)
            let record = TakeRecord(name: "Take \(number)", folderName: takeFolder)
            usedTakeIDs.insert(record.id)
            takes.append(record)
        }

        let record = SceneRecord(id: sceneID, name: name, folderName: folder, takes: takes)
        let data = try sceneFileData(record, extras: extras)
        if data != existing { try FS.writeAtomically(data, to: fileURL) }
        return (record, extras)
    }

    /// "Scene 1" with an empty "Take 1", for a new project (or one whose scenes are all gone).
    func createDefaultScene() throws -> SceneRecord {
        let folder = ProjectNaming.unique(ProjectNaming.sanitize("Scene 1"), taken: takenSceneFolders())
        let take = TakeRecord(name: "Take 1", folderName: ProjectNaming.takeFolder(1))
        let scene = SceneRecord(name: "Scene 1", folderName: folder, takes: [take])
        try FileManager.default.createDirectory(at: takeURL(folder, take.folderName), withIntermediateDirectories: true)
        try FS.writeAtomically(sceneFileData(scene, extras: JSONExtras()), to: sceneFileURL(folder))
        return scene
    }

    // MARK: - Naming helpers

    /// Keys of every name in `Scenes/` (folders, files, hidden items), excluding `except`.
    func takenSceneFolders(except: String? = nil) -> Set<String> {
        var taken = Set(FS.names(in: scenesURL).map(ProjectNaming.key))
        for scene in scenes { taken.insert(ProjectNaming.key(scene.folderName)) }
        if let except {
            taken.remove(ProjectNaming.key(except))
        }
        return taken
    }

    /// One more than the highest `take_N` on disk or in `records`.
    func nextTakeNumber(sceneFolder: String, records: [TakeRecord]) -> Int {
        let names = FS.names(in: takesURL(sceneFolder)) + records.map(\.folderName)
        return (names.compactMap(ProjectNaming.takeNumber).max() ?? 0) + 1
    }

    func isTakeFolderFree(_ folder: String, sceneFolder: String) -> Bool {
        let key = ProjectNaming.key(folder)
        return !FS.names(in: takesURL(sceneFolder)).contains { ProjectNaming.key($0) == key }
    }

    static func takeFolderOrder(_ a: String, _ b: String) -> Bool {
        switch (ProjectNaming.takeNumber(a), ProjectNaming.takeNumber(b)) {
        case let (x?, y?) where x != y: x < y
        case (.some, nil): true
        case (nil, .some): false
        default: a.localizedStandardCompare(b) == .orderedAscending
        }
    }

    static func isValid(_ location: TakeLocation?, in scenes: [SceneRecord]) -> Bool {
        guard let location, let scene = scenes.first(where: { $0.id == location.sceneID }) else { return false }
        return scene.take(location.takeID) != nil
    }

    static func firstTake(of scene: SceneRecord?) -> TakeLocation? {
        guard let scene, let take = scene.takes.first else { return nil }
        return TakeLocation(sceneID: scene.id, takeID: take.id)
    }

    // MARK: - Leftovers

    /// Moves a broken file aside as `<name>.corrupt-<ISO8601 basic>` (unique).
    func moveAside(_ url: URL) {
        let stamp = Date().formatted(StoreCoding.isoBasic)
        let folder = url.deletingLastPathComponent()
        var candidate = folder.appendingPathComponent("\(url.lastPathComponent).corrupt-\(stamp)")
        var counter = 2
        while FS.exists(candidate) {
            candidate = folder.appendingPathComponent("\(url.lastPathComponent).corrupt-\(stamp)-\(counter)")
            counter += 1
        }
        try? FS.renameExclusive(url, candidate)
    }

    /// Hidden temp items of an interrupted operation with no journal referencing them: metadata
    /// temp files, and staged folders (new or copied scenes/takes, never the only copy of anything).
    func removeTempLeftovers(in folder: URL) {
        for name in FS.names(in: folder) {
            if name.hasPrefix(ProjectNaming.metaTempPrefix) || name.hasPrefix(ProjectNaming.tempPrefix) {
                try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
            }
        }
    }
}
