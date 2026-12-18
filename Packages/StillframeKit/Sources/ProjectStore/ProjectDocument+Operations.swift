import Foundation

extension ProjectDocument {
    /// Applies a project operation (journaled, on disk before `scenes` changes) and returns its
    /// exact inverse. If `current` would point at something that no longer exists, it is moved to
    /// the suggested selection.
    @discardableResult
    public func apply(_ op: ProjectOperation) throws -> AppliedProjectOperation {
        stepCounter = 0
        mutationStarted = false
        do {
            switch op.kind {
            case let .createScene(name, at):
                return try performCreateScene(name: name, at: at, actionName: op.actionName)
            case let .renameScene(id, name):
                return try performRenameScene(id, to: name, actionName: op.actionName)
            case let .duplicateScene(id):
                return try performDuplicateScene(id, actionName: op.actionName)
            case let .trashScene(id):
                return try performTrashScene(id, actionName: op.actionName)
            case let .restoreScene(item):
                return try performRestoreScene(item, actionName: op.actionName)
            case let .moveScene(id, index):
                return try performMoveScene(id, to: index, actionName: op.actionName)
            case let .createTake(sceneID, name):
                return try performCreateTake(in: sceneID, name: name, actionName: op.actionName)
            case let .duplicateTake(id, sceneID):
                return try performDuplicateTake(id, in: sceneID, actionName: op.actionName)
            case let .renameTake(id, sceneID, name):
                return try performRenameTake(id, in: sceneID, to: name, actionName: op.actionName)
            case let .trashTake(id, sceneID):
                return try performTrashTake(id, in: sceneID, actionName: op.actionName)
            case let .restoreTake(item):
                return try performRestoreTake(item, actionName: op.actionName)
            }
        } catch let crash as InjectedCrash {
            throw crash
        } catch {
            // A real failure part-way: finish or roll back the journal and resync with disk.
            if mutationStarted {
                _ = try? recoverJournalIfNeeded()
                try? loadFromDisk()
            }
            throw Self.projectError(error)
        }
    }

    // MARK: - Lookup

    func sceneIndex(_ id: UUID) throws -> Int {
        guard let index = scenes.firstIndex(where: { $0.id == id }) else { throw ProjectError.sceneNotFound(id) }
        return index
    }

    func takeIndex(_ id: UUID, in scene: SceneRecord) throws -> Int {
        guard let index = scene.takes.firstIndex(where: { $0.id == id }) else { throw ProjectError.takeNotFound(id) }
        return index
    }

    func requireFolder(_ url: URL, _ relative: String) throws {
        guard FS.isDirectory(url) else { throw ProjectError.folderMissing(relative) }
    }

    func tempName() -> String {
        ProjectNaming.tempPrefix + UUID().uuidString.prefix(8).lowercased()
    }

    /// `current` after the change: kept if still valid, else the suggestion, else the first take.
    func nextCurrent(_ newScenes: [SceneRecord], suggestion: TakeLocation?) -> TakeLocation? {
        if Self.isValid(current, in: newScenes) { return current }
        if Self.isValid(suggestion, in: newScenes) { return suggestion }
        return Self.firstTake(of: newScenes.first)
    }

    /// Adds the project.json write if its bytes change.
    func addProjectWrite(_ plan: inout ProjectPlan, scenes newScenes: [SceneRecord], current newCurrent: TakeLocation?) throws {
        let data = try projectFileData(scenes: newScenes, current: newCurrent, backup: backup)
        if data != lastProjectData || !FS.exists(projectFileURL) {
            plan.write(data, to: ProjectNaming.projectFile)
        }
    }

    /// Commits, then installs the new scenes and current take.
    @discardableResult
    func finish(_ plan: ProjectPlan, scenes newScenes: [SceneRecord], current newCurrent: TakeLocation?) throws -> [String: URL] {
        let trashed = try commit(plan)
        install(scenes: newScenes)
        install(current: newCurrent)
        pruneStores()
        return trashed
    }

    /// Completes a pending TakeStore journal of a take before its folder is copied.
    func settleTake(_ scene: SceneRecord, _ take: TakeRecord) throws {
        let journal = takeURL(scene.folderName, take.folderName).appendingPathComponent(TakeStore.journalName)
        guard FS.exists(journal) else { return }
        if let store = takeStores[take.id] {
            try store.reload()
        } else {
            _ = try takeStore(for: TakeLocation(sceneID: scene.id, takeID: take.id))
        }
    }

    /// Gives every frame of a copied take.json a fresh id (unknown keys are kept). An unreadable
    /// take.json is removed: the copy's TakeStore rebuilds it from the files, with new ids.
    static func refreshFrameIDs(inTake folder: URL) throws {
        let url = folder.appendingPathComponent(ProjectNaming.takeFile, isDirectory: false)
        guard FS.exists(url) else { return }
        guard let data = try? Data(contentsOf: url),
              var root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            try FS.unlinkIfPresent(url)
            return
        }
        if var frames = root["frames"] as? [String: Any] {
            for (name, value) in frames {
                guard var entry = value as? [String: Any] else { continue }
                entry["id"] = UUID().uuidString
                frames[name] = entry
            }
            root["frames"] = frames
        }
        let out = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys])
        try FS.writeAtomically(out, to: url)
    }

    func uniqueSceneName(_ base: String) -> String {
        ProjectNaming.unique(base, taken: Set(scenes.map { ProjectNaming.key($0.name) }))
    }

    // MARK: - Scenes

    func performCreateScene(name: String?, at: Int?, actionName: String) throws -> AppliedProjectOperation {
        let index = at ?? scenes.count
        guard index >= 0, index <= scenes.count else { throw ProjectError.indexOutOfRange(index, count: scenes.count) }
        let displayName: String
        if let name = ProjectNaming.trimmed(name) {
            displayName = name
        } else {
            var number = scenes.count + 1
            let names = Set(scenes.map { ProjectNaming.key($0.name) })
            while names.contains(ProjectNaming.key("Scene \(number)")) { number += 1 }
            displayName = "Scene \(number)"
        }
        let folder = ProjectNaming.unique(ProjectNaming.sanitize(displayName), taken: takenSceneFolders())
        let take = TakeRecord(name: "Take 1", folderName: ProjectNaming.takeFolder(1))
        let scene = SceneRecord(name: displayName, folderName: folder, takes: [take])
        var newScenes = scenes
        newScenes.insert(scene, at: index)
        let selection = TakeLocation(sceneID: scene.id, takeID: take.id)
        let newCurrent = nextCurrent(newScenes, suggestion: selection)
        sceneExtras[scene.id] = JSONExtras()
        let sceneData = try sceneFileData(scene)

        var plan = ProjectPlan(actionName: actionName)
        let temp = "\(ProjectNaming.scenesFolder)/\(tempName())"
        plan.staging.append(.init(entry: .init(temp: temp, to: relativeScenePath(folder))) { [unowned self] url in
            try FileManager.default.createDirectory(
                at: url.appendingPathComponent(ProjectNaming.takesFolder).appendingPathComponent(take.folderName),
                withIntermediateDirectories: true)
            try checkpoint()
            try FS.writeAtomically(sceneData, to: url.appendingPathComponent(ProjectNaming.sceneFile))
            try checkpoint()
        })
        try addProjectWrite(&plan, scenes: newScenes, current: newCurrent)
        try finish(plan, scenes: newScenes, current: newCurrent)
        return AppliedProjectOperation(inverse: ProjectOperation(.trashScene(scene.id), actionName: actionName),
                                       selection: selection)
    }

    func performRenameScene(_ id: UUID, to name: String, actionName: String) throws -> AppliedProjectOperation {
        guard let newName = ProjectNaming.trimmed(name) else { throw ProjectError.invalidName }
        let index = try sceneIndex(id)
        let old = scenes[index]
        let inverse = ProjectOperation(.renameScene(id, to: old.name), actionName: actionName)
        guard newName != old.name else { return AppliedProjectOperation(inverse: inverse, selection: current) }

        let target = ProjectNaming.unique(ProjectNaming.sanitize(newName), taken: takenSceneFolders(except: old.folderName))
        // A name that maps to the same folder (case-insensitively) only changes scene.json.
        let metadataOnly = ProjectNaming.key(target) == ProjectNaming.key(old.folderName)
        var scene = old
        scene.name = newName
        if !metadataOnly {
            try requireFolder(sceneURL(old.folderName), relativeScenePath(old.folderName))
            scene.folderName = target
        }
        var newScenes = scenes
        newScenes[index] = scene

        var plan = ProjectPlan(actionName: actionName)
        if !metadataOnly {
            plan.moves.append(.init(kind: .rename, from: relativeScenePath(old.folderName), to: relativeScenePath(target)))
        }
        plan.write(try sceneFileData(scene), to: "\(relativeScenePath(scene.folderName))/\(ProjectNaming.sceneFile)")
        try addProjectWrite(&plan, scenes: newScenes, current: current)
        try finish(plan, scenes: newScenes, current: current)
        return AppliedProjectOperation(inverse: inverse, selection: current)
    }

    func performDuplicateScene(_ id: UUID, actionName: String) throws -> AppliedProjectOperation {
        let index = try sceneIndex(id)
        let source = scenes[index]
        let sourceURL = sceneURL(source.folderName)
        try requireFolder(sourceURL, relativeScenePath(source.folderName))
        for take in source.takes { try settleTake(source, take) }

        let name = uniqueSceneName("\(source.name) copy")
        let folder = ProjectNaming.unique(ProjectNaming.sanitize(name), taken: takenSceneFolders())
        let takes = source.takes.map { TakeRecord(name: $0.name, folderName: $0.folderName) }
        let scene = SceneRecord(name: name, folderName: folder, takes: takes)
        var newScenes = scenes
        newScenes.insert(scene, at: index + 1)
        var copyExtras = sceneExtras[source.id] ?? JSONExtras()
        copyExtras.entries = [:]
        sceneExtras[scene.id] = copyExtras
        let sceneData = try sceneFileData(scene)
        let position = current.flatMap { location in
            location.sceneID == source.id ? source.takes.firstIndex { $0.id == location.takeID } : nil
        } ?? 0
        let selection = TakeLocation(sceneID: scene.id, takeID: takes[min(position, takes.count - 1)].id)
        let newCurrent = nextCurrent(newScenes, suggestion: selection)

        var plan = ProjectPlan(actionName: actionName)
        let temp = "\(ProjectNaming.scenesFolder)/\(tempName())"
        plan.staging.append(.init(entry: .init(temp: temp, to: relativeScenePath(folder))) { [unowned self] url in
            try FileManager.default.copyItem(at: sourceURL, to: url)   // APFS clone: independent files
            try checkpoint()
            for take in takes {
                let takeFolder = url.appendingPathComponent(ProjectNaming.takesFolder).appendingPathComponent(take.folderName)
                try Self.refreshFrameIDs(inTake: takeFolder)
                try checkpoint()
            }
            try FS.writeAtomically(sceneData, to: url.appendingPathComponent(ProjectNaming.sceneFile))
            try checkpoint()
        })
        try addProjectWrite(&plan, scenes: newScenes, current: newCurrent)
        try finish(plan, scenes: newScenes, current: newCurrent)
        return AppliedProjectOperation(inverse: ProjectOperation(.trashScene(scene.id), actionName: actionName),
                                       selection: selection)
    }

    func performTrashScene(_ id: UUID, actionName: String) throws -> AppliedProjectOperation {
        let index = try sceneIndex(id)
        guard scenes.count > 1 else { throw ProjectError.lastScene }
        let scene = scenes[index]
        let relative = relativeScenePath(scene.folderName)
        try requireFolder(sceneURL(scene.folderName), relative)
        var newScenes = scenes
        newScenes.remove(at: index)
        let suggestion = current?.sceneID == id ? Self.firstTake(of: newScenes[min(index, newScenes.count - 1)]) : current
        let newCurrent = nextCurrent(newScenes, suggestion: suggestion)

        var plan = ProjectPlan(actionName: actionName)
        plan.moves.append(.init(kind: .trash, from: relative, to: nil))
        try addProjectWrite(&plan, scenes: newScenes, current: newCurrent)
        let trashed = try finish(plan, scenes: newScenes, current: newCurrent)
        for take in scene.takes { retireStore(take.id) }
        let item = TrashedScene(record: scene, index: index, trashedURL: trashed[relative])
        return AppliedProjectOperation(inverse: ProjectOperation(.restoreScene(item), actionName: actionName),
                                       selection: newCurrent)
    }

    func performRestoreScene(_ item: TrashedScene, actionName: String) throws -> AppliedProjectOperation {
        guard scene(item.record.id) == nil else { throw ProjectError.alreadyInProject(item.record.name) }
        let takeIDs = Set(scenes.flatMap { $0.takes.map(\.id) })
        guard !item.record.takes.contains(where: { takeIDs.contains($0.id) }) else {
            throw ProjectError.alreadyInProject(item.record.name)
        }
        guard let trashedURL = item.trashedURL, FS.isDirectory(trashedURL) else {
            throw ProjectError.trashItemMissing(item.record.name)
        }
        var scene = item.record
        let taken = takenSceneFolders()
        if taken.contains(ProjectNaming.key(scene.folderName)) {
            scene.folderName = ProjectNaming.unique(ProjectNaming.sanitize(scene.name), taken: taken)
        }
        var newScenes = scenes
        newScenes.insert(scene, at: min(max(item.index, 0), newScenes.count))
        let selection = Self.firstTake(of: scene)
        let newCurrent = nextCurrent(newScenes, suggestion: selection)

        var plan = ProjectPlan(actionName: actionName)
        plan.moves.append(.init(kind: .rename, from: trashedURL.path, to: relativeScenePath(scene.folderName)))
        try addProjectWrite(&plan, scenes: newScenes, current: newCurrent)
        try finish(plan, scenes: newScenes, current: newCurrent)
        return AppliedProjectOperation(inverse: ProjectOperation(.trashScene(scene.id), actionName: actionName),
                                       selection: selection)
    }

    func performMoveScene(_ id: UUID, to index: Int, actionName: String) throws -> AppliedProjectOperation {
        let from = try sceneIndex(id)
        guard index >= 0, index < scenes.count else { throw ProjectError.indexOutOfRange(index, count: scenes.count) }
        let inverse = ProjectOperation(.moveScene(id, to: from), actionName: actionName)
        guard from != index else { return AppliedProjectOperation(inverse: inverse, selection: current) }
        var newScenes = scenes
        let scene = newScenes.remove(at: from)
        newScenes.insert(scene, at: index)
        var plan = ProjectPlan(actionName: actionName)
        try addProjectWrite(&plan, scenes: newScenes, current: current)
        try finish(plan, scenes: newScenes, current: current)
        return AppliedProjectOperation(inverse: inverse, selection: current)
    }

    // MARK: - Takes

    func performCreateTake(in sceneID: UUID, name: String?, actionName: String) throws -> AppliedProjectOperation {
        let index = try sceneIndex(sceneID)
        var scene = scenes[index]
        try requireFolder(sceneURL(scene.folderName), relativeScenePath(scene.folderName))
        let number = nextTakeNumber(sceneFolder: scene.folderName, records: scene.takes)
        let take = TakeRecord(name: ProjectNaming.trimmed(name) ?? "Take \(number)", folderName: ProjectNaming.takeFolder(number))
        scene.takes.append(take)
        var newScenes = scenes
        newScenes[index] = scene
        let selection = TakeLocation(sceneID: sceneID, takeID: take.id)

        var plan = ProjectPlan(actionName: actionName)
        let temp = "\(relativeScenePath(scene.folderName))/\(ProjectNaming.takesFolder)/\(tempName())"
        plan.staging.append(.init(entry: .init(temp: temp, to: relativeTakePath(scene.folderName, take.folderName))) { [unowned self] url in
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            try checkpoint()
        })
        plan.write(try sceneFileData(scene), to: "\(relativeScenePath(scene.folderName))/\(ProjectNaming.sceneFile)")
        try finish(plan, scenes: newScenes, current: current)
        return AppliedProjectOperation(inverse: ProjectOperation(.trashTake(take.id, sceneID: sceneID), actionName: actionName),
                                       selection: selection)
    }

    func performDuplicateTake(_ id: UUID, in sceneID: UUID, actionName: String) throws -> AppliedProjectOperation {
        let index = try sceneIndex(sceneID)
        var scene = scenes[index]
        let position = try takeIndex(id, in: scene)
        let source = scene.takes[position]
        let sourceURL = takeURL(scene.folderName, source.folderName)
        try requireFolder(sourceURL, relativeTakePath(scene.folderName, source.folderName))
        try settleTake(scene, source)
        let number = nextTakeNumber(sceneFolder: scene.folderName, records: scene.takes)
        let take = TakeRecord(name: "\(source.name) copy", folderName: ProjectNaming.takeFolder(number))
        scene.takes.insert(take, at: position + 1)
        var newScenes = scenes
        newScenes[index] = scene
        let selection = TakeLocation(sceneID: sceneID, takeID: take.id)

        var plan = ProjectPlan(actionName: actionName)
        let temp = "\(relativeScenePath(scene.folderName))/\(ProjectNaming.takesFolder)/\(tempName())"
        plan.staging.append(.init(entry: .init(temp: temp, to: relativeTakePath(scene.folderName, take.folderName))) { [unowned self] url in
            try FileManager.default.copyItem(at: sourceURL, to: url)   // APFS clone: independent files
            try checkpoint()
            try Self.refreshFrameIDs(inTake: url)
            try checkpoint()
        })
        plan.write(try sceneFileData(scene), to: "\(relativeScenePath(scene.folderName))/\(ProjectNaming.sceneFile)")
        try finish(plan, scenes: newScenes, current: current)
        return AppliedProjectOperation(inverse: ProjectOperation(.trashTake(take.id, sceneID: sceneID), actionName: actionName),
                                       selection: selection)
    }

    func performRenameTake(_ id: UUID, in sceneID: UUID, to name: String, actionName: String) throws -> AppliedProjectOperation {
        guard let newName = ProjectNaming.trimmed(name) else { throw ProjectError.invalidName }
        let index = try sceneIndex(sceneID)
        var scene = scenes[index]
        let position = try takeIndex(id, in: scene)
        let oldName = scene.takes[position].name
        let inverse = ProjectOperation(.renameTake(id, sceneID: sceneID, to: oldName), actionName: actionName)
        guard newName != oldName else { return AppliedProjectOperation(inverse: inverse, selection: current) }
        scene.takes[position].name = newName
        var newScenes = scenes
        newScenes[index] = scene
        var plan = ProjectPlan(actionName: actionName)
        plan.write(try sceneFileData(scene), to: "\(relativeScenePath(scene.folderName))/\(ProjectNaming.sceneFile)")
        try finish(plan, scenes: newScenes, current: current)
        return AppliedProjectOperation(inverse: inverse, selection: current)
    }

    func performTrashTake(_ id: UUID, in sceneID: UUID, actionName: String) throws -> AppliedProjectOperation {
        let index = try sceneIndex(sceneID)
        var scene = scenes[index]
        let position = try takeIndex(id, in: scene)
        guard scene.takes.count > 1 else { throw ProjectError.lastTake }
        let take = scene.takes[position]
        let relative = relativeTakePath(scene.folderName, take.folderName)
        try requireFolder(takeURL(scene.folderName, take.folderName), relative)
        scene.takes.remove(at: position)
        var newScenes = scenes
        newScenes[index] = scene
        let suggestion = current?.takeID == id
            ? TakeLocation(sceneID: sceneID, takeID: scene.takes[min(position, scene.takes.count - 1)].id)
            : current
        let newCurrent = nextCurrent(newScenes, suggestion: suggestion)

        var plan = ProjectPlan(actionName: actionName)
        plan.moves.append(.init(kind: .trash, from: relative, to: nil))
        plan.write(try sceneFileData(scene), to: "\(relativeScenePath(scene.folderName))/\(ProjectNaming.sceneFile)")
        try addProjectWrite(&plan, scenes: newScenes, current: newCurrent)
        let trashed = try finish(plan, scenes: newScenes, current: newCurrent)
        retireStore(id)
        let item = TrashedTake(sceneID: sceneID, record: take, index: position, trashedURL: trashed[relative])
        return AppliedProjectOperation(inverse: ProjectOperation(.restoreTake(item), actionName: actionName),
                                       selection: newCurrent)
    }

    func performRestoreTake(_ item: TrashedTake, actionName: String) throws -> AppliedProjectOperation {
        let index = try sceneIndex(item.sceneID)
        var scene = scenes[index]
        guard !scenes.contains(where: { $0.take(item.record.id) != nil }) else {
            throw ProjectError.alreadyInProject(item.record.name)
        }
        guard let trashedURL = item.trashedURL, FS.isDirectory(trashedURL) else {
            throw ProjectError.trashItemMissing(item.record.name)
        }
        try requireFolder(sceneURL(scene.folderName), relativeScenePath(scene.folderName))
        var take = item.record
        if !isTakeFolderFree(take.folderName, sceneFolder: scene.folderName) {
            take.folderName = ProjectNaming.takeFolder(nextTakeNumber(sceneFolder: scene.folderName, records: scene.takes))
        }
        scene.takes.insert(take, at: min(max(item.index, 0), scene.takes.count))
        var newScenes = scenes
        newScenes[index] = scene
        let selection = TakeLocation(sceneID: item.sceneID, takeID: take.id)

        var plan = ProjectPlan(actionName: actionName)
        try FileManager.default.createDirectory(at: takesURL(scene.folderName), withIntermediateDirectories: true)
        plan.moves.append(.init(kind: .rename, from: trashedURL.path, to: relativeTakePath(scene.folderName, take.folderName)))
        plan.write(try sceneFileData(scene), to: "\(relativeScenePath(scene.folderName))/\(ProjectNaming.sceneFile)")
        try finish(plan, scenes: newScenes, current: current)
        return AppliedProjectOperation(inverse: ProjectOperation(.trashTake(take.id, sceneID: item.sceneID), actionName: actionName),
                                       selection: selection)
    }
}
