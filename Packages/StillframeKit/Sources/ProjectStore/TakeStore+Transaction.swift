import Foundation
import LinkProtocol

/// One frame in the desired order after an operation.
struct PlanEntry {
    enum Source {
        /// Already in the take under `record.fileName`.
        case inPlace
        /// A unique hidden temp file in the take folder (written or cloned for this operation).
        case staged(String)
        /// Elsewhere: an absolute path (Trash) or a take-relative path (`.history/…`).
        case external(String)
    }

    var record: FrameRecord
    var fingerprint: FileFingerprint?
    var source: Source
}

extension TakeStore {
    static let journalName = ".stillframe-journal.json"
    static let indexName = "take.json"

    var journalURL: URL { directory.appendingPathComponent(Self.journalName, isDirectory: false) }
    var indexURL: URL { directory.appendingPathComponent(Self.indexName, isDirectory: false) }

    // MARK: - Commit (journaled two-phase rename)

    /// Makes the take folder match `order` (positions -> canonical names), trashing `trash` and moving
    /// `history` files, then saves take.json and updates `frames`. Only files whose name changes are
    /// touched, so an operation renumbers just the affected tail.
    ///
    /// Steps (each followed by a fault-injection checkpoint):
    /// journal(planned) → trash each → each source → temp → journal(staged) → each temp → final
    /// → take.json → remove journal. Without phase-1 work the staged journal write is skipped.
    ///
    /// - Returns: trashed URLs keyed by the trashed file's old name.
    @discardableResult
    func commit(_ order: [PlanEntry], trash: [String] = [], history: [(from: String, to: String)] = [],
                actionName: String, indexDirty: Bool = true) throws -> [String: URL] {
        let journalID = UUID()
        let tag = String(journalID.uuidString.prefix(8))
        var tempCounter = 0
        func makeTemp(_ ext: String) -> String {
            tempCounter += 1
            return ".sf-tmp-\(tag)-\(tempCounter)" + (ext.isEmpty ? "" : ".\(ext)")
        }

        var moves: [Journal.Move] = []
        for name in trash {
            moves.append(Journal.Move(kind: .trash, from: name, temp: name, to: nil))
        }
        for move in history {
            moves.append(Journal.Move(kind: .rename, from: move.from, temp: makeTemp(FrameNaming.ext(of: move.from)), to: move.to))
        }

        var newFrames: [FrameRecord] = []
        newFrames.reserveCapacity(order.count)
        var newPrints: [UUID: FileFingerprint] = [:]
        newPrints.reserveCapacity(order.count)
        var stored: [String: StoredFrame] = [:]
        stored.reserveCapacity(order.count)

        for (position, entry) in order.enumerated() {
            let sourcePath: String
            switch entry.source {
            case .inPlace: sourcePath = entry.record.fileName
            case let .staged(path), let .external(path): sourcePath = path
            }
            let ext = FrameNaming.ext(of: sourcePath)
            let target = FrameNaming.canonicalName(position: position + 1, ext: ext)
            switch entry.source {
            case .inPlace:
                if sourcePath != target {
                    moves.append(Journal.Move(kind: .rename, from: sourcePath, temp: makeTemp(ext), to: target))
                }
            case let .staged(path):
                moves.append(Journal.Move(kind: .rename, from: path, temp: path, to: target))
            case let .external(path):
                moves.append(Journal.Move(kind: .rename, from: path, temp: makeTemp(ext), to: target))
            }
            var record = entry.record
            record.fileName = target
            newFrames.append(record)
            if let fingerprint = entry.fingerprint { newPrints[record.id] = fingerprint }
            stored[target] = StoredFrame(record: record, fingerprint: entry.fingerprint)
        }

        let target = TakeIndex(nextContentVersion: nextContentVersion, frames: stored, settings: settings)
        var trashed: [String: URL] = [:]

        guard !moves.isEmpty else {
            if indexDirty {
                mutationStarted = true
                try saveIndex(target)
                try checkpoint()
            }
            install(frames: newFrames, fingerprints: newPrints)
            return trashed
        }

        var journal = Journal(id: journalID, actionName: actionName, createdAt: Date(), phase: .planned,
                              moves: moves, target: target)
        mutationStarted = true
        try writeJournal(journal)
        try checkpoint()

        // Phase 1: trash, then move every renamed source to its unique temp name.
        for move in moves where move.kind == .trash {
            if let url = try trashFile(resolve(move.from)) { trashed[move.from] = url }
            try checkpoint()
        }
        for move in moves where move.kind == .rename && move.from != move.temp {
            try FS.renameExclusive(resolve(move.from), resolve(move.temp))
            try checkpoint()
        }
        if journal.hasPhase1 {
            journal.phase = .staged
            try writeJournal(journal)
            try checkpoint()
        }

        // Phase 2: temp names -> final names (all targets are free now).
        for move in moves where move.kind == .rename {
            guard let to = move.to else { continue }
            try FS.renameExclusive(resolve(move.temp), resolve(to))
            try checkpoint()
        }

        try saveIndex(target)
        try checkpoint()
        try FS.unlinkIfPresent(journalURL)
        install(frames: newFrames, fingerprints: newPrints)
        return trashed
    }

    func trashFile(_ url: URL) throws -> URL? {
        var resulting: NSURL?
        do {
            try FileManager.default.trashItem(at: url, resultingItemURL: &resulting)
        } catch {
            throw ProjectStoreError.trashUnavailable(error.localizedDescription)
        }
        let result = resulting as URL?
        if let result { trashLog.append(result) }
        return result
    }

    func writeJournal(_ journal: Journal) throws {
        try FS.writeAtomically(StoreCoding.encoder().encode(journal), to: journalURL)
    }

    func saveIndex(_ index: TakeIndex) throws {
        var index = index
        if index.settings == nil { index.settings = settings }
        var data = try StoreCoding.encoder().encode(index)
        if !indexExtras.isEmpty { data = try indexExtras.merged(into: data) }
        try FS.writeAtomically(data, to: indexURL)
    }

    /// Settings and unknown keys of the take.json on disk, read before recovery rewrites it
    /// (a journal written by an older version carries no settings).
    func preloadIndexExtras() {
        guard let data = try? Data(contentsOf: indexURL) else {
            indexExtras = IndexExtras()
            return
        }
        indexExtras = IndexExtras(data: data)
        if let stored = (try? StoreCoding.decoder().decode(SettingsOnly.self, from: data))?.settings {
            install(settings: stored)
        }
    }

    private struct SettingsOnly: Decodable {
        var settings: TakeSettings?

        private enum CodingKeys: String, CodingKey { case settings }

        init(from decoder: any Decoder) throws {
            settings = try decoder.container(keyedBy: CodingKeys.self).lenient(TakeSettings.self, .settings)
        }
    }

    // MARK: - Recovery

    /// Completes (or, where forward is impossible, rolls back) an interrupted operation.
    /// - Returns: true if a journal was found.
    func recoverJournalIfNeeded() throws -> Bool {
        guard FS.exists(journalURL) else { return false }
        guard let data = try? Data(contentsOf: journalURL),
              var journal = try? StoreCoding.decoder().decode(Journal.self, from: data) else {
            // Unreadable plan: keep it for inspection; temp files are adopted as orphans afterwards.
            let aside = directory.appendingPathComponent(".stillframe-journal.unreadable-\(Date().formatted(StoreCoding.isoBasic)).json")
            try FS.renameReplacing(journalURL, aside)
            return true
        }

        if journal.phase == .planned && journal.hasPhase1 {
            // Phase 2 has not started, so every rename source is at `from` or at `temp`.
            var feasible = journal.moves.allSatisfy { move in
                move.kind == .trash || move.from == move.temp || FS.exists(resolve(move.temp)) || FS.exists(resolve(move.from))
            }
            if feasible {
                for move in journal.moves where move.kind == .trash && FS.exists(resolve(move.from)) {
                    do { _ = try trashFile(resolve(move.from)) } catch { feasible = false; break }
                }
            }
            if feasible {
                for move in journal.moves where move.kind == .rename && move.from != move.temp {
                    if FS.exists(resolve(move.temp)) { continue }
                    do { try FS.renameExclusive(resolve(move.from), resolve(move.temp)) } catch { feasible = false; break }
                }
            }
            if !feasible {
                // Roll back: sources back to their original names; take.json was never rewritten.
                for move in journal.moves where move.kind == .rename && move.from != move.temp {
                    let temp = resolve(move.temp)
                    if FS.exists(temp) && !FS.exists(resolve(move.from)) {
                        try? FS.renameExclusive(temp, resolve(move.from))
                    }
                }
                try FS.unlinkIfPresent(journalURL)
                return true
            }
            journal.phase = .staged
            try writeJournal(journal)
        }

        // Roll forward phase 2. Missing files are skipped; reconciliation closes any gaps.
        for move in journal.moves where move.kind == .rename {
            guard let to = move.to else { continue }
            let temp = resolve(move.temp)
            guard FS.exists(temp) else { continue }
            try place(temp, at: resolve(to))
        }
        try saveIndex(journal.target)
        try FS.unlinkIfPresent(journalURL)
        return true
    }

    /// Moves into place; if something unexpected occupies the name, uses a visible conflict name
    /// so the file is still picked up by reconciliation (nothing is overwritten).
    func place(_ temp: URL, at destination: URL) throws {
        do {
            try FS.renameExclusive(temp, destination)
        } catch FSError.destinationExists {
            let folder = destination.deletingLastPathComponent()
            let stem = destination.deletingPathExtension().lastPathComponent
            let ext = destination.pathExtension
            var counter = 1
            while true {
                let candidate = folder.appendingPathComponent("\(stem)_conflict-\(counter)" + (ext.isEmpty ? "" : ".\(ext)"))
                do {
                    try FS.renameExclusive(temp, candidate)
                    return
                } catch FSError.destinationExists {
                    counter += 1
                }
            }
        }
    }

    /// Hidden temp files left by a crash with no journal referencing them: metadata temps are
    /// removed, image temps (e.g. a capture that never got journaled) are put back into the take.
    func adoptOrphans() throws -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        var adopted: [String] = []
        for name in names.sorted() where name.hasPrefix(".sf-") {
            let url = resolve(name)
            if name.hasPrefix(".sf-meta-") {
                try FS.unlinkIfPresent(url)
            } else if FrameNaming.isRecognizedImage(name), FS.fingerprint(url) != nil {
                let newName = "recovered-\(UUID().uuidString.prefix(8).lowercased()).\(FrameNaming.ext(of: name))"
                try FS.renameExclusive(url, resolve(newName))
                adopted.append(newName)
            }
        }
        return adopted
    }
}
