import Foundation

/// The disk work of one project-level operation.
struct ProjectPlan {
    struct StagedFolder {
        var entry: ProjectJournal.Staging
        /// Builds the temp folder (at the URL passed in); calls `checkpoint()` after each step.
        var prepare: (URL) throws -> Void
    }

    var actionName: String
    var moves: [ProjectJournal.Move] = []
    var staging: [StagedFolder] = []
    var writes: [ProjectJournal.Write] = []

    mutating func write(_ data: Data, to path: String) {
        writes.append(ProjectJournal.Write(path: path, contents: String(decoding: data, as: UTF8.self)))
    }
}

extension ProjectDocument {
    // MARK: - Commit

    /// Runs a plan with crash safety. Steps (each followed by a fault-injection checkpoint):
    /// journal(planned) → prepare each staged temp folder (own checkpoints) → journal(staged)
    /// → each move (trash / rename) → each staged folder into place → each metadata write
    /// → remove journal. Without staging work the staged journal write is skipped.
    ///
    /// - Returns: Trash URLs keyed by the trashed item's relative path.
    @discardableResult
    func commit(_ plan: ProjectPlan) throws -> [String: URL] {
        var journal = ProjectJournal(id: UUID(), actionName: plan.actionName, createdAt: Date(), phase: .planned,
                                     moves: plan.moves, staging: plan.staging.map(\.entry), writes: plan.writes)
        mutationStarted = true
        try writeJournal(journal)
        try checkpoint()

        // Phase 1: build new / copied folders under hidden temp names.
        for item in plan.staging {
            try item.prepare(resolve(item.entry.temp))
        }
        if !plan.staging.isEmpty {
            journal.phase = .staged
            try writeJournal(journal)
            try checkpoint()
        }

        // Phase 2: from here on, recovery rolls forward.
        var trashed: [String: URL] = [:]
        for move in plan.moves {
            switch move.kind {
            case .trash:
                if let url = try trashItem(resolve(move.from)) { trashed[move.from] = url }
            case .rename:
                guard let to = move.to else { continue }
                try FS.renameExclusive(resolve(move.from), resolve(to))
            }
            try checkpoint()
        }
        for item in plan.staging {
            try FS.renameExclusive(resolve(item.entry.temp), resolve(item.entry.to))
            try checkpoint()
        }
        for write in plan.writes {
            let data = Data(write.contents.utf8)
            try FS.writeAtomically(data, to: resolve(write.path))
            if write.path == ProjectNaming.projectFile { lastProjectData = data }
            try checkpoint()
        }
        try FS.unlinkIfPresent(journalURL)
        return trashed
    }

    func writeJournal(_ journal: ProjectJournal) throws {
        try FS.writeAtomically(ProjectCoding.encoder().encode(journal), to: journalURL)
    }

    func trashItem(_ url: URL) throws -> URL? {
        var resulting: NSURL?
        do {
            try FileManager.default.trashItem(at: url, resultingItemURL: &resulting)
        } catch {
            throw ProjectError.trashUnavailable(error.localizedDescription)
        }
        let result = resulting as URL?
        if let result { trashLog.append(result) }
        return result
    }

    // MARK: - Recovery

    /// Completes (or, for unfinished staging, rolls back) an interrupted operation.
    ///
    /// If any move cannot be completed (its source and destination are both missing, or both
    /// present), the metadata writes are skipped and reconciliation rebuilds from disk instead.
    /// - Returns: true if a journal was found.
    func recoverJournalIfNeeded() throws -> Bool {
        guard FS.exists(journalURL) else { return false }
        guard let data = try? Data(contentsOf: journalURL),
              let journal = try? ProjectCoding.decoder().decode(ProjectJournal.self, from: data) else {
            // Unreadable plan: keep it for inspection; temp folders are removed as leftovers.
            moveAside(journalURL)
            return true
        }
        let fm = FileManager.default

        if journal.phase == .planned && !journal.staging.isEmpty {
            // Roll back: the staged folders may be incomplete; nothing else was touched yet.
            for item in journal.staging where FS.exists(resolve(item.temp)) {
                try? fm.removeItem(at: resolve(item.temp))
            }
            try FS.unlinkIfPresent(journalURL)
            return true
        }

        var failed = false
        for move in journal.moves {
            let source = resolve(move.from)
            switch move.kind {
            case .trash:
                if FS.exists(source) {
                    do { _ = try trashItem(source) } catch { failed = true }
                }
            case .rename:
                guard let to = move.to else { continue }
                let destination = resolve(to)
                if FS.exists(destination) {
                    if FS.exists(source) { failed = true }   // something else took the name
                } else if FS.exists(source) {
                    do { try FS.renameExclusive(source, destination) } catch { failed = true }
                } else {
                    failed = true   // e.g. the Trash item vanished
                }
            }
        }
        for item in journal.staging {
            let temp = resolve(item.temp)
            let destination = resolve(item.to)
            if FS.exists(destination) {
                if FS.exists(temp) {
                    failed = true
                    try? fm.removeItem(at: temp)
                }
            } else if FS.exists(temp) {
                do { try FS.renameExclusive(temp, destination) } catch {
                    failed = true
                    try? fm.removeItem(at: temp)
                }
            } else {
                failed = true
            }
        }
        if !failed {
            for write in journal.writes {
                let url = resolve(write.path)
                guard FS.isDirectory(url.deletingLastPathComponent()) else { continue }
                try? FS.writeAtomically(Data(write.contents.utf8), to: url)
            }
        }
        try FS.unlinkIfPresent(journalURL)
        return true
    }
}
