import CoreGraphics
import Foundation
import Observation

/// Main-actor cache of decoded frame images.
///
/// - Thumbnails (strip cells) and display images (canvas / playback) live in separate LRU caches.
///   Display images are byte-limited (`bytesPerRow * height`); thumbnails are count- and byte-limited.
/// - All decoding happens off the main actor through ImageIO, at most `maxConcurrentDecodes` at a time.
///   Waiting work is ordered: on-demand display images, then on-demand thumbnails, then prefetches.
/// - Concurrent requests for the same key share one decode. If every requester of a not-yet-started
///   load is cancelled (and no prefetch holds it), the load is cancelled too.
/// - Display images are fully decoded into a 32-bit BGRA bitmap before they are cached, so drawing them
///   on the main thread never triggers a decode.
/// - A key with a newer `version` for the same URL evicts older versions; `invalidate(url:)` drops all.
@MainActor @Observable
public final class FrameImageCache {
    public let thumbnailMaxPixel: Int
    public let displayMaxPixel: Int
    public let memoryLimitBytes: Int

    // MARK: State (not observed: views ask for images explicitly)

    private enum Kind: Hashable { case thumbnail, display }

    private struct LoadKey: Hashable {
        var kind: Kind
        var key: FrameImageKey
    }

    @MainActor private final class Load {
        let id: UInt64
        let loadKey: LoadKey
        var priority: DecodePriority
        var inner: Task<DecodeOutcome, Never>?
        var task: Task<CGImage?, Never>?
        var demand = 0
        var prefetchHeld = false
        var finished = false

        init(id: UInt64, loadKey: LoadKey, priority: DecodePriority) {
            self.id = id
            self.loadKey = loadKey
            self.priority = priority
        }
    }

    @ObservationIgnored private let thumbnails: LRUCache<FrameImageKey, CGImage>
    @ObservationIgnored private let displayImages: LRUCache<FrameImageKey, CGImage>
    @ObservationIgnored private var inflight: [LoadKey: Load] = [:]
    @ObservationIgnored private var prefetching: [FrameImageKey: Load] = [:]
    /// Highest version seen per URL; requests for older versions are served but never cached.
    @ObservationIgnored private var latestVersion: [URL: Int] = [:]
    /// Versions that may be present in either cache, per URL (superset; used to purge by URL).
    @ObservationIgnored private var cachedVersions: [URL: Set<Int>] = [:]
    @ObservationIgnored private var nextLoadID: UInt64 = 0
    @ObservationIgnored private var memoryPressureMonitor: MemoryPressureMonitor?
    @ObservationIgnored private let gate: DecodeGate

    // Counters for diagnostics and tests.
    @ObservationIgnored private(set) var loadsStarted = 0
    @ObservationIgnored private(set) var decodesPerformed = 0
    /// Thumbnail decodes that ran (diagnostics).
    @ObservationIgnored public private(set) var thumbnailDecodeCount = 0
    /// Display-image decodes that ran (diagnostics).
    @ObservationIgnored public private(set) var displayDecodeCount = 0

    public convenience init(thumbnailMaxPixel: Int = 320, displayMaxPixel: Int = 2560, memoryLimitBytes: Int = 1_500_000_000) {
        self.init(
            thumbnailMaxPixel: thumbnailMaxPixel, displayMaxPixel: displayMaxPixel, memoryLimitBytes: memoryLimitBytes,
            thumbnailCountLimit: 4000, thumbnailMemoryLimitBytes: 400_000_000, maxConcurrentDecodes: 4
        )
    }

    /// Full initializer. `thumbnailCountLimit` / `thumbnailMemoryLimitBytes` bound the thumbnail LRU
    /// (a 320 px 4:3 thumbnail is ~300 KB). `maxConcurrentDecodes` bounds ImageIO work in flight (required
    /// here so `FrameImageCache()` resolves unambiguously to the short initializer).
    public init(
        thumbnailMaxPixel: Int = 320,
        displayMaxPixel: Int = 2560,
        memoryLimitBytes: Int = 1_500_000_000,
        thumbnailCountLimit: Int = 4000,
        thumbnailMemoryLimitBytes: Int = 400_000_000,
        maxConcurrentDecodes: Int,
        respondsToMemoryPressure: Bool = true
    ) {
        self.thumbnailMaxPixel = max(1, thumbnailMaxPixel)
        self.displayMaxPixel = max(1, displayMaxPixel)
        self.memoryLimitBytes = max(0, memoryLimitBytes)
        self.thumbnails = LRUCache(countLimit: thumbnailCountLimit, costLimit: thumbnailMemoryLimitBytes)
        self.displayImages = LRUCache(costLimit: self.memoryLimitBytes)
        self.gate = DecodeGate(limit: maxConcurrentDecodes)
        if respondsToMemoryPressure { startMonitoringMemoryPressure() }
    }

    // MARK: Public API

    public func cachedThumbnail(_ key: FrameImageKey) -> CGImage? {
        guard isCurrent(key) else { return nil }
        return thumbnails.value(for: key)
    }

    public func thumbnail(_ key: FrameImageKey) async -> CGImage? {
        noteVersion(key)
        if let image = thumbnails.value(for: key) { return image }
        let load = existingOrNewLoad(LoadKey(kind: .thumbnail, key: key), priority: .thumbnail)
        return await awaitDemand(load)
    }

    public func cachedDisplayImage(_ key: FrameImageKey) -> CGImage? {
        guard isCurrent(key) else { return nil }
        return displayImages.value(for: key)
    }

    public func displayImage(_ key: FrameImageKey) async -> CGImage? {
        noteVersion(key)
        if let image = displayImages.value(for: key) { return image }
        let load = existingOrNewLoad(LoadKey(kind: .display, key: key), priority: .display)
        return await awaitDemand(load)
    }

    /// Starts decoding display images for `keys` (in order, below on-demand requests). Prefetches from an
    /// earlier call whose keys are not in `keys` are cancelled unless an on-demand request also waits on them.
    /// Keys already cached are marked recently used so they survive eviction.
    public func prefetchDisplayImages(_ keys: [FrameImageKey]) {
        let wanted = Set(keys)
        for (key, load) in prefetching where !wanted.contains(key) {
            load.prefetchHeld = false
            if load.demand == 0 { cancel(load) }
        }
        prefetching = prefetching.filter { wanted.contains($0.key) && !$0.value.finished }

        var seen = Set<FrameImageKey>()
        for key in keys where seen.insert(key).inserted {
            noteVersion(key)
            guard isCurrent(key) else { continue }
            if displayImages.value(for: key) != nil { continue }
            if prefetching[key] != nil { continue }
            let load = existingOrNewLoad(LoadKey(kind: .display, key: key), priority: .prefetch)
            load.prefetchHeld = true
            prefetching[key] = load
        }
    }

    /// Drops every cached version of `url` and detaches in-flight loads for it (their results are not cached).
    public func invalidate(url: URL) {
        if let versions = cachedVersions.removeValue(forKey: url) {
            for version in versions {
                let key = FrameImageKey(url: url, version: version)
                thumbnails.remove(key)
                displayImages.remove(key)
            }
        }
        latestVersion.removeValue(forKey: url)
        for (loadKey, load) in inflight where loadKey.key.url == url {
            detach(load)
        }
    }

    public func removeAll() {
        thumbnails.removeAll()
        displayImages.removeAll()
        cachedVersions.removeAll()
        latestVersion.removeAll()
        for load in Array(inflight.values) { detach(load) }
        prefetching.removeAll()
    }

    /// Trims caches in response to memory pressure. Called automatically from a dispatch
    /// memory-pressure source; callable directly (e.g. when the window is hidden).
    /// Warning: halves display-image memory. Critical: drops all display images, cancels prefetches
    /// and halves thumbnail memory.
    public func handleMemoryPressure(_ level: MemoryPressureLevel) {
        switch level {
        case .warning:
            displayImages.trim(toCost: displayImages.totalCost / 2)
        case .critical:
            displayImages.removeAll()
            for load in prefetching.values where load.demand == 0 { cancel(load) }
            prefetching.removeAll()
            thumbnails.trim(toCost: thumbnails.totalCost / 2)
        }
    }

    // MARK: Diagnostics

    public var thumbnailCount: Int { thumbnails.count }
    public var displayImageCount: Int { displayImages.count }
    public var displayImageBytes: Int { displayImages.totalCost }
    public var thumbnailBytes: Int { thumbnails.totalCost }

    var pendingPrefetchCount: Int { prefetching.values.filter { !$0.finished }.count }
    var inflightCount: Int { inflight.count }

    /// Waits until every load currently in flight has finished (tests).
    func waitForPendingLoads() async {
        while let task = inflight.values.first(where: { !$0.finished })?.task {
            _ = await task.value
        }
    }

    // MARK: Loads

    private func existingOrNewLoad(_ loadKey: LoadKey, priority: DecodePriority) -> Load {
        if let load = inflight[loadKey] {
            if priority < load.priority {
                load.priority = priority
                let gate = gate, id = load.id
                Task { await gate.promote(id: id, to: priority) }
            }
            return load
        }
        nextLoadID += 1
        loadsStarted += 1
        let load = Load(id: nextLoadID, loadKey: loadKey, priority: priority)
        inflight[loadKey] = load

        let url = loadKey.key.url
        let work: @Sendable () -> CGImage?
        switch loadKey.kind {
        case .thumbnail:
            let maxPixel = thumbnailMaxPixel
            work = { FrameDecoder.thumbnail(at: url, maxPixel: maxPixel) }
        case .display:
            let maxPixel = displayMaxPixel
            work = { FrameDecoder.displayImage(at: url, maxPixel: maxPixel) }
        }
        let gate = gate, id = load.id
        let taskPriority: TaskPriority = priority == .prefetch ? .utility : .userInitiated
        // Started synchronously so decoding begins even while the main actor is busy.
        let inner = Task.detached(priority: taskPriority) {
            await DecodePipeline.run(gate: gate, id: id, priority: priority, work: work)
        }
        load.inner = inner
        load.task = Task { [weak self] in
            let outcome = await inner.value
            self?.complete(load, with: outcome)
            return outcome.image
        }
        return load
    }

    private func awaitDemand(_ load: Load) async -> CGImage? {
        guard let task = load.task else { return nil }
        load.demand += 1
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            Task { @MainActor [weak self] in self?.dropDemand(load) }
        }
    }

    private func dropDemand(_ load: Load) {
        load.demand -= 1
        if load.demand <= 0 && !load.prefetchHeld && !load.finished {
            cancel(load)
        }
    }

    /// Cancels a load that nobody needs any more. A decode already running finishes; its result is dropped.
    private func cancel(_ load: Load) {
        load.inner?.cancel()
        detach(load)
    }

    /// Stops tracking a load so new requests start fresh and its result is not cached.
    /// Loads nobody awaits are also cancelled.
    private func detach(_ load: Load) {
        if inflight[load.loadKey] === load { inflight.removeValue(forKey: load.loadKey) }
        if prefetching[load.loadKey.key] === load { prefetching.removeValue(forKey: load.loadKey.key) }
        load.prefetchHeld = false
        if load.demand <= 0 { load.inner?.cancel() }
    }

    private func complete(_ load: Load, with outcome: DecodeOutcome) {
        load.finished = true
        if outcome.didDecode {
            decodesPerformed += 1
            switch load.loadKey.kind {
            case .thumbnail: thumbnailDecodeCount += 1
            case .display: displayDecodeCount += 1
            }
        }
        let key = load.loadKey.key
        let isTracked = inflight[load.loadKey] === load
        if isTracked { inflight.removeValue(forKey: load.loadKey) }
        if prefetching[key] === load { prefetching.removeValue(forKey: key) }
        guard isTracked, let image = outcome.image, isCurrent(key) else { return }
        let cost = FrameDecoder.byteCost(of: image)
        switch load.loadKey.kind {
        case .thumbnail: thumbnails.insert(image, for: key, cost: cost)
        case .display: displayImages.insert(image, for: key, cost: cost)
        }
        cachedVersions[key.url, default: []].insert(key.version)
    }

    // MARK: Versions

    /// Records `key.version` for its URL; a newer version evicts all older cached versions of that URL.
    private func noteVersion(_ key: FrameImageKey) {
        if let latest = latestVersion[key.url], latest >= key.version { return }
        latestVersion[key.url] = key.version
        guard var versions = cachedVersions[key.url] else { return }
        for version in versions where version < key.version {
            let old = FrameImageKey(url: key.url, version: version)
            thumbnails.remove(old)
            displayImages.remove(old)
            versions.remove(version)
        }
        cachedVersions[key.url] = versions.isEmpty ? nil : versions
        for (loadKey, load) in inflight where loadKey.key.url == key.url && loadKey.key.version < key.version {
            if load.demand == 0 { cancel(load) }
        }
    }

    private func isCurrent(_ key: FrameImageKey) -> Bool {
        guard let latest = latestVersion[key.url] else { return true }
        return key.version >= latest
    }

    // MARK: Memory pressure

    private func startMonitoringMemoryPressure() {
        memoryPressureMonitor = MemoryPressureMonitor { [weak self] level in
            self?.handleMemoryPressure(level)
        }
    }
}
