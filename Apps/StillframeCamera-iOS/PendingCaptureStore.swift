import Foundation
import CryptoKit
import LinkProtocol

/// A full-resolution still produced by the camera, still in memory.
struct CapturedStill: Sendable {
    var id: UUID
    var format: StillFormat
    var data: Data
    var dimensions: PixelSize
    var capturedAt: Date
    var settings: CameraSettings
}

/// A capture written to disk and waiting for the Mac's `PhotoAck`.
struct PendingCapture: Sendable, Hashable {
    var header: PhotoHeader
    var fileURL: URL
    var id: UUID { header.id }
}

/// Holds every capture until the Mac acknowledges it (plan §4, capture transaction).
///
/// Layout: `Application Support/pending/<id>.<ext>` (the photo) plus `<id>.json` (its `PhotoHeader`).
/// The photo is written first, the header second, both atomically; a capture exists only once
/// its header exists, so a crash mid-write leaves an orphan that `load()` deletes.
/// Thread-safe; file I/O happens on the caller's thread (call `save` off the main actor).
final class PendingCaptureStore: @unchecked Sendable {
    let directory: URL
    private let lock = NSLock()
    private var items: [UUID: PendingCapture] = [:]

    init(fileManager: FileManager = .default) {
        // Application Support, not Caches: iOS may purge Caches while the app is not running,
        // and a pending photo must survive until the Mac acknowledges it.
        let support = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        directory = support.appendingPathComponent("pending", isDirectory: true)
        try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        load()
    }

    var count: Int { lock.withLock { items.count } }

    /// Oldest first.
    func all() -> [PendingCapture] {
        lock.withLock { items.values.sorted { $0.header.capturedAt < $1.header.capturedAt } }
    }

    func get(_ id: UUID) -> PendingCapture? { lock.withLock { items[id] } }

    func contains(_ id: UUID) -> Bool { lock.withLock { items[id] != nil } }

    /// Hashes and writes the photo, then its header. Returns the pending capture to transfer.
    func save(_ still: CapturedStill) throws -> PendingCapture {
        let digest = SHA256.hash(data: still.data)
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        let header = PhotoHeader(
            id: still.id, format: still.format, byteCount: still.data.count, sha256: hex,
            dimensions: still.dimensions, capturedAt: still.capturedAt, settings: still.settings
        )
        let fileURL = photoURL(id: still.id, format: still.format)
        try still.data.write(to: fileURL, options: [.atomic])
        let json = try JSONEncoder().encode(header)
        try json.write(to: headerURL(id: still.id), options: [.atomic])
        let pending = PendingCapture(header: header, fileURL: fileURL)
        lock.withLock { items[still.id] = pending }
        return pending
    }

    /// Called after an accepted `PhotoAck`.
    func remove(_ id: UUID) {
        let removed = lock.withLock { items.removeValue(forKey: id) }
        let fm = FileManager.default
        if let removed { try? fm.removeItem(at: removed.fileURL) }
        try? fm.removeItem(at: headerURL(id: id))
    }

    // MARK: - Private

    private func photoURL(id: UUID, format: StillFormat) -> URL {
        directory.appendingPathComponent("\(id.uuidString).\(format.fileExtension)")
    }

    private func headerURL(id: UUID) -> URL {
        directory.appendingPathComponent("\(id.uuidString).json")
    }

    /// Rebuilds the index from disk and removes anything incomplete.
    private func load() {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: directory.path) else { return }
        var found: [UUID: PendingCapture] = [:]
        var referenced = Set<String>()
        let decoder = JSONDecoder()
        for name in names where name.hasSuffix(".json") {
            let url = directory.appendingPathComponent(name)
            guard let data = try? Data(contentsOf: url),
                  let header = try? decoder.decode(PhotoHeader.self, from: data) else {
                try? fm.removeItem(at: url)
                continue
            }
            let fileURL = photoURL(id: header.id, format: header.format)
            let size = (try? fm.attributesOfItem(atPath: fileURL.path)[.size] as? Int) ?? nil
            guard size == header.byteCount else {
                try? fm.removeItem(at: url)
                continue
            }
            found[header.id] = PendingCapture(header: header, fileURL: fileURL)
            referenced.insert(name)
            referenced.insert(fileURL.lastPathComponent)
        }
        // Orphans: photos without a header, temp files from interrupted atomic writes.
        for name in names where !referenced.contains(name) {
            try? fm.removeItem(at: directory.appendingPathComponent(name))
        }
        lock.withLock { items = found }
    }
}
