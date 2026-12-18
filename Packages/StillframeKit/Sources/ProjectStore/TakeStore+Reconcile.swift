import Foundation
import LinkProtocol

extension TakeStore {
    struct DiskFile {
        var name: String
        var fingerprint: FileFingerprint
    }

    /// Recover journal → adopt orphans → read take.json → list files → rebuild records → rename to
    /// contiguous canonical names (journaled) → save take.json if anything changed.
    func loadFromDisk() throws {
        var report = ReconciliationReport()
        preloadIndexExtras()
        report.recoveredJournal = try recoverJournalIfNeeded()
        report.recoveredFiles = try adoptOrphans()

        let loaded = loadIndex()
        report.indexWasUnreadable = loaded.unreadable
        let index = loaded.index
        if loaded.unreadable {
            indexExtras = IndexExtras()
            install(settings: TakeSettings())
        } else if loaded.existed {
            indexExtras = loaded.extras
            install(settings: index.settings ?? TakeSettings())
        }
        let maxStored = index.frames.values.map(\.contentVersion).max() ?? 0
        nextContentVersion = max(index.nextContentVersion, maxStored + 1, 1)

        let files = try listFrameFiles()
        let fileNames = Set(files.map(\.name))
        var dirty = !loaded.existed || loaded.unreadable
        var usedIDs = Set<UUID>()
        var entries: [PlanEntry] = []
        entries.reserveCapacity(files.count)

        for file in files {
            if let stored = index.frames[file.name], !usedIDs.contains(stored.id) {
                var record = stored.record(fileName: file.name)
                if let old = stored.fingerprint {
                    if !old.matches(file.fingerprint) {
                        // Edited outside the app: new content version so caches refresh.
                        record.contentVersion = takeVersion()
                        record.dimensions = FS.readDimensions(resolve(file.name)) ?? record.dimensions
                        dirty = true
                    }
                } else {
                    dirty = true
                }
                usedIDs.insert(record.id)
                entries.append(PlanEntry(record: record, fingerprint: file.fingerprint, source: .inPlace))
            } else {
                let ext = FrameNaming.ext(of: file.name)
                let record = FrameRecord(fileName: file.name, format: FrameNaming.format(forExtension: ext),
                                         capturedAt: nil, dimensions: FS.readDimensions(resolve(file.name)),
                                         settings: nil, contentVersion: takeVersion())
                usedIDs.insert(record.id)
                report.addedFromDisk.append(file.name)
                entries.append(PlanEntry(record: record, fingerprint: file.fingerprint, source: .inPlace))
                dirty = true
            }
        }

        report.missingOnDisk = index.frames.keys.filter { !fileNames.contains($0) }.sorted()
        if !report.missingOnDisk.isEmpty { dirty = true }
        if index.nextContentVersion != nextContentVersion { dirty = true }

        for (position, entry) in entries.enumerated() {
            let target = FrameNaming.canonicalName(position: position + 1, ext: FrameNaming.ext(of: entry.record.fileName))
            if target != entry.record.fileName { report.renamed[entry.record.fileName] = target }
        }

        try commit(entries, actionName: "Reconcile", indexDirty: dirty)
        install(report: report)
    }

    func loadIndex() -> (index: TakeIndex, existed: Bool, unreadable: Bool, extras: IndexExtras) {
        guard FS.exists(indexURL) else { return (.empty, false, false, IndexExtras()) }
        do {
            let data = try Data(contentsOf: indexURL)
            let index = try StoreCoding.decoder().decode(TakeIndex.self, from: data)
            return (index, true, false, IndexExtras(data: data))
        } catch {
            // Keep the unreadable file for inspection (hidden, ignored) and rebuild from disk.
            let aside = directory.appendingPathComponent(".take.unreadable-\(Date().formatted(StoreCoding.isoBasic)).json")
            try? FS.renameReplacing(indexURL, aside)
            return (.empty, true, true, IndexExtras())
        }
    }

    /// Recognized, visible, regular image files: `frame_<n>` names by number first, then the rest
    /// in Finder order. Hidden files, `.history/`, folders and unknown files are ignored.
    func listFrameFiles() throws -> [DiskFile] {
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        } catch {
            throw ProjectStoreError.io(error.localizedDescription)
        }
        var numbered: [(number: Int, file: DiskFile)] = []
        var others: [DiskFile] = []
        for name in names where !name.hasPrefix(".") && FrameNaming.isRecognizedImage(name) {
            guard let fingerprint = FS.fingerprint(resolve(name)) else { continue }
            let file = DiskFile(name: name, fingerprint: fingerprint)
            if let number = FrameNaming.frameNumber(of: name) {
                numbered.append((number, file))
            } else {
                others.append(file)
            }
        }
        numbered.sort { $0.number != $1.number ? $0.number < $1.number : $0.file.name < $1.file.name }
        others.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        return numbered.map(\.file) + others
    }
}
