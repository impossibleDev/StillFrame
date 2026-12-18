import CryptoKit
import Foundation

extension ProjectDocument {
    // MARK: - Session lock

    /// Reads the lock left by an earlier session (before ours is written).
    func inspectSessionLock() -> (crashed: Bool, openElsewhere: Bool) {
        guard FS.exists(lockURL) else { return (false, false) }
        guard let data = try? Data(contentsOf: lockURL),
              let lock = try? ProjectCoding.decoder().decode(SessionLock.self, from: data) else {
            return (true, false)   // unreadable: a session ended without cleaning up
        }
        if lock.pid == getpid() {
            // Our pid: either another document of this process still has the project open, or the
            // lock is stale (a document dropped without close(), or a pid reused after a crash).
            if let other = Self.openDocuments[lockKey]?.document, !other.isClosed { return (false, true) }
            return (true, false)
        }
        guard lock.pid > 0 else { return (true, false) }
        if kill(lock.pid, 0) == 0 { return (false, true) }
        return errno == ESRCH ? (true, false) : (false, true)   // EPERM: alive, owned by someone else
    }

    func writeSessionLock() {
        let lock = SessionLock(pid: getpid(), openedAt: Date(), sessionID: sessionID)
        if let data = try? ProjectCoding.encoder().encode(lock) {
            try? FS.writeAtomically(data, to: lockURL)
        }
    }

    /// Removes the lock if it is ours (another session may have taken it over meanwhile).
    func removeSessionLock() {
        guard let data = try? Data(contentsOf: lockURL),
              let lock = try? ProjectCoding.decoder().decode(SessionLock.self, from: data),
              lock.sessionID == sessionID else { return }
        try? FS.unlinkIfPresent(lockURL)
    }

    // MARK: - Snapshots

    /// Snapshot folders, newest first.
    public func listSnapshots() -> [URL] {
        FS.subfolders(of: backupsURL)
            .sorted { Self.snapshotOrder($0) > Self.snapshotOrder($1) }
            .map { backupsURL.appendingPathComponent($0, isDirectory: true) }
    }

    /// Takes a snapshot if the interval has elapsed since the last one (or since open) and any
    /// metadata file changed since the last snapshot. The app calls this on a timer and on quit.
    public func snapshotIfNeeded() {
        guard Date().timeIntervalSince(lastSnapshotCheck) >= backup.snapshotInterval else { return }
        takeSnapshotIfChanged()
    }

    /// Restores project.json, scene.json and take.json files from a snapshot (image files are never
    /// touched), journaled, then reloads; reconciliation still applies (files on disk win). Scene
    /// files are matched to today's folders by scene id. The current metadata is snapshotted first,
    /// so a restore can itself be undone by restoring that snapshot. Not on the undo stack.
    public func restoreMetadata(from snapshot: URL) throws {
        let folder = snapshot.standardizedFileURL
        guard folder.deletingLastPathComponent().resolvingSymlinksInPath().path == backupsURL.resolvingSymlinksInPath().path,
              FS.isDirectory(folder) else {
            throw ProjectError.invalidSnapshot("“\(snapshot.lastPathComponent)” is not one of this project’s snapshots.")
        }
        let files = Self.readSnapshot(folder)
        guard !files.isEmpty else { throw ProjectError.invalidSnapshot("“\(folder.lastPathComponent)” has no metadata files.") }

        flushCurrent()
        takeSnapshotIfChanged()

        // Snapshot scene folder -> today's folder (by scene id, else by name).
        var folderMap: [String: String] = [:]
        for file in files {
            let parts = file.path.split(separator: "/").map(String.init)
            guard parts.count == 3, parts[0] == ProjectNaming.scenesFolder, parts[2] == ProjectNaming.sceneFile else { continue }
            if let decoded = try? ProjectCoding.decoder().decode(SceneFile.self, from: file.data), let scene = scene(decoded.id) {
                folderMap[parts[1]] = scene.folderName
            } else if FS.isDirectory(sceneURL(parts[1])) {
                folderMap[parts[1]] = parts[1]
            }
        }

        var plan = ProjectPlan(actionName: "Restore Backup")
        for file in files {
            let parts = file.path.split(separator: "/").map(String.init)
            if parts == [ProjectNaming.projectFile] {
                plan.write(file.data, to: ProjectNaming.projectFile)
            } else if parts.count == 3, parts[0] == ProjectNaming.scenesFolder, parts[2] == ProjectNaming.sceneFile,
                      let target = folderMap[parts[1]] {
                plan.write(file.data, to: "\(relativeScenePath(target))/\(ProjectNaming.sceneFile)")
            } else if parts.count == 5, parts[0] == ProjectNaming.scenesFolder, parts[2] == ProjectNaming.takesFolder,
                      parts[4] == ProjectNaming.takeFile, ProjectNaming.isPlainName(parts[3]),
                      let target = folderMap[parts[1]], FS.isDirectory(takeURL(target, parts[3])) {
                plan.write(file.data, to: "\(relativeTakePath(target, parts[3]))/\(ProjectNaming.takeFile)")
            }
        }

        stepCounter = 0
        mutationStarted = false
        do {
            try commit(plan)
            try loadFromDisk()
        } catch let crash as InjectedCrash {
            throw crash
        } catch {
            if mutationStarted {
                _ = try? recoverJournalIfNeeded()
                try? loadFromDisk()
            }
            throw Self.projectError(error)
        }
        for store in takeStores.values { try? store.reload() }
    }

    func snapshotOnOpen() {
        removeTempLeftovers(in: backupsURL)
        lastSnapshotHash = listSnapshots().first.map { Self.storedDigest(of: $0) ?? Self.hash(Self.readSnapshot($0)) }
        takeSnapshotIfChanged()
        lastSnapshotCheck = Date()
    }

    /// Writes a snapshot unless the metadata is identical to the newest one.
    func takeSnapshotIfChanged() {
        let files = metadataFiles()
        let digest = Self.hash(files)
        guard digest != lastSnapshotHash, !files.isEmpty else { return }
        do {
            try writeSnapshot(files, digest: digest)
            lastSnapshotHash = digest
            lastSnapshotCheck = Date()
        } catch {
            // Backups are best effort; the next check tries again.
        }
    }

    /// project.json, every scene.json and every take.json, by path relative to the root.
    func metadataFiles() -> [(path: String, data: Data)] {
        var files: [(path: String, data: Data)] = []
        if let data = try? Data(contentsOf: projectFileURL) { files.append((ProjectNaming.projectFile, data)) }
        for scene in scenes {
            if let data = try? Data(contentsOf: sceneFileURL(scene.folderName)) {
                files.append(("\(relativeScenePath(scene.folderName))/\(ProjectNaming.sceneFile)", data))
            }
            for take in scene.takes {
                let url = takeURL(scene.folderName, take.folderName).appendingPathComponent(ProjectNaming.takeFile)
                if let data = try? Data(contentsOf: url) {
                    files.append(("\(relativeTakePath(scene.folderName, take.folderName))/\(ProjectNaming.takeFile)", data))
                }
            }
        }
        return files.sorted { $0.path < $1.path }
    }

    static let digestName = ".digest"

    /// The digest written with a snapshot (hex SHA-256 of its files), if present and well-formed.
    static func storedDigest(of snapshot: URL) -> Data? {
        guard let text = try? String(contentsOf: snapshot.appendingPathComponent(digestName), encoding: .utf8) else { return nil }
        let hex = Array(text.trimmingCharacters(in: .whitespacesAndNewlines).utf8)
        guard hex.count == 64 else { return nil }
        var bytes: [UInt8] = []
        for i in stride(from: 0, to: 64, by: 2) {
            guard let byte = UInt8(String(decoding: hex[i..<i + 2], as: UTF8.self), radix: 16) else { return nil }
            bytes.append(byte)
        }
        return Data(bytes)
    }

    /// Files are cloned from the project where possible (APFS: unchanged blocks are shared between
    /// snapshots), else written from the bytes that were hashed.
    func writeSnapshot(_ files: [(path: String, data: Data)], digest: Data) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: backupsURL, withIntermediateDirectories: true)
        let temp = backupsURL.appendingPathComponent(ProjectNaming.tempPrefix + UUID().uuidString.prefix(8).lowercased(),
                                                     isDirectory: true)
        do {
            for file in files {
                let url = temp.appendingPathComponent(file.path, isDirectory: false)
                try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                let source = root.appendingPathComponent(file.path, isDirectory: false)
                // Same MainActor turn as the read, so the clone has the hashed bytes.
                if (try? fm.copyItem(at: source, to: url)) == nil {
                    try? fm.removeItem(at: url)
                    try file.data.write(to: url)
                }
            }
            try Data(digest.map { String(format: "%02x", $0) }.joined().utf8)
                .write(to: temp.appendingPathComponent(Self.digestName))
            // Same second as an existing snapshot: a higher counter, so it still sorts newest.
            let stamp = Date().formatted(StoreCoding.isoBasic)
            let sameSecond = FS.names(in: backupsURL).map(Self.snapshotOrder).filter { $0.stamp == stamp }
            var counter = (sameSecond.map(\.counter).max() ?? 0) + 1
            var name = counter == 1 ? stamp : "\(stamp)-\(counter)"
            counter += 1
            while true {
                do {
                    try FS.renameExclusive(temp, backupsURL.appendingPathComponent(name, isDirectory: true))
                    break
                } catch FSError.destinationExists {
                    name = "\(stamp)-\(counter)"
                    counter += 1
                }
            }
        } catch {
            try? fm.removeItem(at: temp)
            throw error
        }
        for old in listSnapshots().dropFirst(backup.snapshotsToKeep) {
            try? fm.removeItem(at: old)
        }
    }

    /// Every .json file in a snapshot folder, by relative path.
    static func readSnapshot(_ folder: URL) -> [(path: String, data: Data)] {
        guard let enumerator = FileManager.default.enumerator(atPath: folder.path) else { return [] }
        var files: [(path: String, data: Data)] = []
        while let path = enumerator.nextObject() as? String {
            guard path.hasSuffix(".json"), !path.split(separator: "/").contains(where: { $0.hasPrefix(".") }) else { continue }
            let url = folder.appendingPathComponent(path, isDirectory: false)
            guard FS.fingerprint(url) != nil, let data = try? Data(contentsOf: url) else { continue }
            files.append((path, data))
        }
        return files.sorted { $0.path < $1.path }
    }

    static func hash(_ files: [(path: String, data: Data)]) -> Data {
        var hasher = SHA256()
        for file in files {
            hasher.update(data: Data(file.path.utf8))
            hasher.update(data: Data([0]))
            withUnsafeBytes(of: UInt64(file.data.count).bigEndian) { hasher.update(bufferPointer: $0) }
            hasher.update(data: file.data)
        }
        return Data(hasher.finalize())
    }

    /// (stamp, counter) of "20261218T101010Z" / "20261218T101010Z-3", for sorting.
    static func snapshotOrder(_ name: String) -> SnapshotKey {
        let parts = name.split(separator: "-", maxSplits: 1)
        let counter = parts.count == 2 ? Int(parts[1]) ?? 0 : 1
        return SnapshotKey(stamp: String(parts.first ?? ""), counter: counter)
    }

    struct SnapshotKey: Comparable {
        var stamp: String
        var counter: Int
        static func < (a: SnapshotKey, b: SnapshotKey) -> Bool {
            a.stamp != b.stamp ? a.stamp < b.stamp : a.counter < b.counter
        }
    }

    // MARK: - Mirror

    /// Copies a frame file to the mirror folder, under the same path relative to the project
    /// root, replacing an older copy atomically. Returns nil on success or when no mirror is set.
    /// Failures are returned, never thrown into the capture path.
    public func mirror(frameURL: URL) -> Error? {
        guard let folder = backup.mirrorFolder else { return nil }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder, isDirectory: &isDirectory), isDirectory.boolValue else {
            return ProjectError.mirrorUnavailable("“\(folder)” can’t be found. Is the drive connected?")
        }
        let rootPath = root.resolvingSymlinksInPath().path
        let filePath = frameURL.standardizedFileURL.resolvingSymlinksInPath().path
        guard filePath.hasPrefix(rootPath + "/") else { return ProjectError.notInProject(frameURL.lastPathComponent) }
        let relative = String(filePath.dropFirst(rootPath.count + 1))
        let destination = URL(fileURLWithPath: folder, isDirectory: true).appendingPathComponent(relative, isDirectory: false)
        let parent = destination.deletingLastPathComponent()
        let ext = destination.pathExtension
        let temp = parent.appendingPathComponent(".sf-mirror-\(UUID().uuidString)" + (ext.isEmpty ? "" : ".\(ext)"))
        do {
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: frameURL, to: temp)
            try FS.renameReplacing(temp, destination)
            return nil
        } catch {
            try? FS.unlinkIfPresent(temp)
            return ProjectError.mirrorUnavailable(Self.projectError(error).localizedDescription)
        }
    }
}
