import Foundation
import LinkProtocol

extension TakeStore {
    // MARK: Capture

    func performCapture(_ frame: IncomingFrame, at: Int?) throws -> AppliedOperation {
        let index = at ?? frames.count
        try checkIndex(index, allowEnd: true)
        let staged = try stageIncoming(frame)
        let record = FrameRecord(fileName: staged.name, format: frame.format, capturedAt: frame.capturedAt,
                                 dimensions: frame.dimensions ?? FS.readDimensions(resolve(staged.name)),
                                 settings: frame.settings, contentVersion: takeVersion())
        var order = currentEntries()
        order.insert(PlanEntry(record: record, fingerprint: staged.fingerprint, source: .staged(staged.name)), at: index)
        try commit(order, actionName: "Capture")
        return AppliedOperation(inverse: FrameOperation(.removeFrames(ids: [record.id]), actionName: "Capture"),
                                selection: at == nil ? nil : index)
    }

    // MARK: Duplicate

    func performDuplicate(at index: Int) throws -> AppliedOperation {
        try checkIndex(index)
        let source = frames[index]
        let sourceURL = url(of: source)
        guard FS.exists(sourceURL) else { throw ProjectStoreError.fileMissing(source.fileName) }
        let stagedName = ".sf-incoming-\(UUID().uuidString).\(source.fileExtension)"
        let stagedURL = resolve(stagedName)
        mutationStarted = true
        try FileManager.default.copyItem(at: sourceURL, to: stagedURL)   // APFS clone: independent file
        try checkpoint()
        let record = FrameRecord(fileName: stagedName, format: source.format, capturedAt: source.capturedAt,
                                 dimensions: source.dimensions, settings: source.settings, contentVersion: takeVersion())
        var order = currentEntries()
        order.insert(PlanEntry(record: record, fingerprint: FS.fingerprint(stagedURL), source: .staged(stagedName)),
                     at: index + 1)
        try commit(order, actionName: "Duplicate Frame")
        return AppliedOperation(inverse: FrameOperation(.removeFrames(ids: [record.id]), actionName: "Duplicate Frame"),
                                selection: index + 1)
    }

    // MARK: Delete / remove (to Trash)

    func performRemove(indices: IndexSet, actionName: String) throws -> AppliedOperation {
        guard let first = indices.first else { throw ProjectStoreError.emptySelection }
        for index in indices { try checkIndex(index) }
        let removed = indices.map { (index: $0, record: frames[$0]) }
        for item in removed where !FS.exists(url(of: item.record)) {
            throw ProjectStoreError.fileMissing(item.record.fileName)
        }
        let order = currentEntries().enumerated().filter { !indices.contains($0.offset) }.map(\.element)
        let trashed = try commit(order, trash: removed.map(\.record.fileName), actionName: actionName)
        let items = removed.map {
            TrashedFrame(record: $0.record, index: $0.index, trashedURL: trashed[$0.record.fileName])
        }
        return AppliedOperation(inverse: FrameOperation(.restoreFromTrash(items), actionName: actionName),
                                selection: first < frames.count ? first : nil)
    }

    // MARK: Restore from Trash

    func performRestore(_ items: [TrashedFrame], actionName: String) throws -> AppliedOperation {
        let sorted = items.sorted { $0.index < $1.index }
        guard let first = sorted.first else { throw ProjectStoreError.emptySelection }
        var order = currentEntries()
        var ids: [UUID] = []
        for item in sorted {
            guard let trashedURL = item.trashedURL, FS.exists(trashedURL) else {
                throw ProjectStoreError.trashItemMissing(item.record.fileName)
            }
            guard item.index >= 0, item.index <= order.count else {
                throw ProjectStoreError.indexOutOfRange(item.index, count: order.count)
            }
            guard index(of: item.record.id) == nil else { throw ProjectStoreError.io("The frame is already in the take.") }
            order.insert(PlanEntry(record: item.record, fingerprint: FS.fingerprint(trashedURL),
                                   source: .external(trashedURL.path)), at: item.index)
            ids.append(item.record.id)
        }
        try commit(order, actionName: actionName)
        return AppliedOperation(inverse: FrameOperation(.removeFrames(ids: ids), actionName: actionName),
                                selection: first.index)
    }

    // MARK: Retake / revert

    func performRetake(at index: Int, with frame: IncomingFrame) throws -> AppliedOperation {
        try checkIndex(index)
        let current = frames[index]
        guard FS.exists(url(of: current)) else { throw ProjectStoreError.fileMissing(current.fileName) }
        let historyPath = try makeHistoryPath(for: current.fileName)
        let staged = try stageIncoming(frame)
        let record = FrameRecord(id: current.id, fileName: staged.name, format: frame.format, capturedAt: frame.capturedAt,
                                 dimensions: frame.dimensions ?? FS.readDimensions(resolve(staged.name)),
                                 settings: frame.settings, contentVersion: takeVersion())
        var order = currentEntries()
        order[index] = PlanEntry(record: record, fingerprint: staged.fingerprint, source: .staged(staged.name))
        try commit(order, history: [(from: current.fileName, to: historyPath)], actionName: "Retake Frame")
        return AppliedOperation(
            inverse: FrameOperation(.swapWithHistory(id: current.id, historyPath: historyPath, previous: current),
                                    actionName: "Retake Frame"),
            selection: index)
    }

    /// Current file -> `.history/`, the file at `historyPath` -> back in place (with `previous`'s metadata
    /// but a new contentVersion). Its inverse is the same swap the other way round.
    func performSwap(id: UUID, historyPath: String, previous: FrameRecord, actionName: String) throws -> AppliedOperation {
        guard let index = index(of: id) else { throw ProjectStoreError.frameNotFound(id) }
        let historyURL = resolve(historyPath)
        guard FS.exists(historyURL) else { throw ProjectStoreError.historyFileMissing(historyPath) }
        let current = frames[index]
        guard FS.exists(url(of: current)) else { throw ProjectStoreError.fileMissing(current.fileName) }
        let newHistoryPath = try makeHistoryPath(for: current.fileName)
        let record = FrameRecord(id: current.id, fileName: historyPath, format: previous.format,
                                 capturedAt: previous.capturedAt, dimensions: previous.dimensions,
                                 settings: previous.settings, contentVersion: takeVersion())
        var order = currentEntries()
        order[index] = PlanEntry(record: record, fingerprint: FS.fingerprint(historyURL), source: .external(historyPath))
        try commit(order, history: [(from: current.fileName, to: newHistoryPath)], actionName: actionName)
        return AppliedOperation(
            inverse: FrameOperation(.swapWithHistory(id: id, historyPath: newHistoryPath, previous: current),
                                    actionName: actionName),
            selection: index)
    }

    // MARK: Staging

    /// Writes the bytes to a unique hidden temp file in the take folder and fsyncs it.
    func stageIncoming(_ frame: IncomingFrame) throws -> (name: String, fingerprint: FileFingerprint?) {
        let name = ".sf-incoming-\(UUID().uuidString).\(frame.format.fileExtension)"
        let url = resolve(name)
        mutationStarted = true
        try FS.writeSynced(frame.data, to: url)
        let fingerprint = FS.fingerprint(url)
        try checkpoint()
        return (name, fingerprint)
    }

    /// `.history/frame_NNNN__<ISO8601 basic>.<ext>`, unique within `.history/`.
    func makeHistoryPath(for fileName: String) throws -> String {
        try FileManager.default.createDirectory(at: historyDirectory, withIntermediateDirectories: true)
        let stem = (fileName as NSString).deletingPathExtension
        let ext = FrameNaming.ext(of: fileName)
        let stamp = Date().formatted(StoreCoding.isoBasic)
        var name = "\(stem)__\(stamp).\(ext)"
        var counter = 2
        while FS.exists(historyDirectory.appendingPathComponent(name)) {
            name = "\(stem)__\(stamp)-\(counter).\(ext)"
            counter += 1
        }
        return ".history/" + name
    }
}
