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
/// - Display images are fully decoded into a 32-bit BGRA bitmap (in `targetColorSpace` when set)
///   before they are cached, so drawing them on the main thread never triggers a decode or a
///   colour conversion.
/// - Keys are exact: `(url, version)` names one set of pixels (versions are never reused within a
///   take), so any key may be cached and keys nobody asks for any more age out through the LRU.
///   `invalidate(url:)` drops every key for a URL; a decode in flight at that moment never inserts
///   its result (guarded by a per-URL generation counter).
@MainActor @Observable
public final class FrameImageCache {
    public let thumbnailMaxPixel: Int
    public let memoryLimitBytes: Int

    /// Longest side of display images. Changing it drops all display images (and detaches display
    /// decodes in flight). The app sets it from the canvas backing size, capped at 2560.
    @ObservationIgnored public var displayMaxPixel: Int {
        didSet {
            displayMaxPixel = max(1, displayMaxPixel)
            guard displayMaxPixel != oldValue else { return }
            resetDisplayImages()
        }
    }

    /// Colour space display images and thumbnails are rendered into (normally the screen's), so Core
    /// Animation does no colour matching on the main thread. nil = keep each file's own colour space.
    /// Changing it clears both caches (and detaches decodes in flight).
    @ObservationIgnored public var targetColorSpace: CGColorSpace? {
        didSet {
            guard !Self.sameColorSpace(oldValue, targetColorSpace) else { return }
            resetDisplayImages()
            resetThumbnails()
        }
    }

    // MARK: State (not observed: views ask for images explicitly)

    private enum Kind: Hashable { case thumbnail, display }

    private struct LoadKey: Hashable {
        var kind: Kind
        var key: FrameImageKey
    }

    /// What a load's result must still match to be cached: the URL's invalidation count and the
    /// cache-wide epoch of its kind (bumped when its rendering parameters change or on removeAll).
    private struct Generation: Equatable {
        var url: UInt64
        var epoch: UInt64
    }

    @MainActor private final class Load {
        let id: UInt64
        let loadKey: LoadKey
        let generation: Generation
        var priority: DecodePriority
        var inner: Task<DecodeOutcome, Never>?
        var task: Task<CGImage?, Never>?
        var demand = 0
        var prefetchHeld = false
        var finished = false

        init(id: UInt64, loadKey: LoadKey, generation: Generation, priority: DecodePriority) {
            self.id = id
            self.loadKey = loadKey
            self.generation = generation
            self.priority = priority
        }
    }

    @ObservationIgnored private let thumbnails: LRUCache<FrameImageKey, CGImage>
    @ObservationIgnored private let displayImages: LRUCache<FrameImageKey, CGImage>
    @ObservationIgnored private var inflight: [LoadKey: Load] = [:]
    @ObservationIgnored private var prefetching: [FrameImageKey: Load] = [:]
    /// Versions present in either cache, per URL (kept exact on insert, eviction and removal).
    @ObservationIgnored private var cachedVersions: [URL: Set<Int>] = [:]
    /// Bumped by `invalidate(url:)`; loads started before must not insert their result.
    @ObservationIgnored private var urlGenerations: [URL: UInt64] = [:]
    @ObservationIgnored private var thumbnailEpoch: UInt64 = 0
    @ObservationIgnored private var displayEpoch: UInt64 = 0
    @ObservationIgnored private var nextLoadID: UInt64 = 0
    @ObservationIgnored private var memoryPressureMonitor: MemoryPressureMonitor?
    @ObservationIgnored private let gate: DecodeGate

    /// Runs on the decode thread right before each decode (tests use it to hold a decode in flight).
    @ObservationIgnored var decodeHookForTesting: (@Sendable (URL) -> Void)?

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
        self.targetColorSpace = nil
        self.thumbnails = LRUCache(countLimit: thumbnailCountLimit, costLimit: thumbnailMemoryLimitBytes)
        self.displayImages = LRUCache(costLimit: self.memoryLimitBytes)
        self.gate = DecodeGate(limit: maxConcurrentDecodes)
        if respondsToMemoryPressure { startMonitoringMemoryPressure() }
    }

    // MARK: Public API

    public func cachedThumbnail(_ key: FrameImageKey) -> CGImage? {
        thumbnails.value(for: key)
    }

    public func thumbnail(_ key: FrameImageKey) async -> CGImage? {
        if let image = thumbnails.value(for: key) { return image }
        let load = existingOrNewLoad(LoadKey(kind: .thumbnail, key: key), priority: .thumbnail)
        return await awaitDemand(load)
    }

    public func cachedDisplayImage(_ key: FrameImageKey) -> CGImage? {
        displayImages.value(for: key)
    }

    public func displayImage(_ key: FrameImageKey) async -> CGImage? {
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
            if displayImages.value(for: key) != nil { continue }
            if prefetching[key] != nil { continue }
            let load = existingOrNewLoad(LoadKey(kind: .display, key: key), priority: .prefetch)
            load.prefetchHeld = true
            prefetching[key] = load
        }
    }

    /// Re-files cached images of renamed-but-unchanged frames (renumbering after an insert or delete)
    /// under their new URLs, so they need no decode. Optional: without it the new keys simply decode
    /// once and the old keys age out. Do not `invalidate` the destination URLs afterwards.
    public func applyMoves(_ moves: [FrameImageMove]) {
        guard !moves.isEmpty else { return }
        let pairs = moves.map { (from: $0.from, to: $0.destination) }
        let movedThumbnails = Set(thumbnails.rekey(pairs))
        let movedDisplay = Set(displayImages.rekey(pairs))
        for move in moves {
            let source = move.from
            if var versions = cachedVersions[source.url] {
                versions.remove(source.version)
                cachedVersions[source.url] = versions.isEmpty ? nil : versions
            }
        }
        for key in movedThumbnails.union(movedDisplay) {
            cachedVersions[key.url, default: []].insert(key.version)
        }
        // A source key that is also a destination (chains) was re-added above; drop keys now absent.
        for move in moves { forgetIfAbsent(move.from) }
    }

    /// Drops every cached key of `url` and detaches in-flight loads for it: their results are returned
    /// to whoever awaits them but are never cached.
    public func invalidate(url: URL) {
        urlGenerations[url, default: 0] &+= 1
        if let versions = cachedVersions.removeValue(forKey: url) {
            for version in versions {
                let key = FrameImageKey(url: url, version: version)
                thumbnails.remove(key)
                displayImages.remove(key)
            }
        }
        for (loadKey, load) in inflight where loadKey.key.url == url {
            detach(load)
        }
    }

    public func removeAll() {
        thumbnailEpoch &+= 1
        displayEpoch &+= 1
        thumbnails.removeAll()
        displayImages.removeAll()
        cachedVersions.removeAll()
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
            forgetIfAbsent(displayImages.trim(toCost: displayImages.totalCost / 2))
        case .critical:
            let dropped = displayImages.keysByRecency
            displayImages.removeAll()
            forgetIfAbsent(dropped)
            for load in prefetching.values where load.demand == 0 { cancel(load) }
            prefetching.removeAll()
            forgetIfAbsent(thumbnails.trim(toCost: thumbnails.totalCost / 2))
        }
    }

    // MARK: Diagnostics

    public var thumbnailCount: Int { thumbnails.count }
    public var displayImageCount: Int { displayImages.count }
    public var displayImageBytes: Int { displayImages.totalCost }
    public var thumbnailBytes: Int { thumbnails.totalCost }

    var pendingPrefetchCount: Int { prefetching.values.filter { !$0.finished }.count }
    var inflightCount: Int { inflight.count }
    /// URLs with an index entry (tests: the index must not outgrow the caches).
    var indexedURLCount: Int { cachedVersions.count }

    /// Waits until every load currently in flight has finished (tests).
    func waitForPendingLoads() async {
        while let task = inflight.values.first(where: { !$0.finished })?.task {
            _ = await task.value
        }
    }

    // MARK: Loads

    private func currentGeneration(_ loadKey: LoadKey) -> Generation {
        Generation(
            url: urlGenerations[loadKey.key.url] ?? 0,
            epoch: loadKey.kind == .display ? displayEpoch : thumbnailEpoch
        )
    }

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
        let load = Load(id: nextLoadID, loadKey: loadKey, generation: currentGeneration(loadKey), priority: priority)
        inflight[loadKey] = load

        let url = loadKey.key.url
        let colorSpace = targetColorSpace
        let hook = decodeHookForTesting
        let work: @Sendable () -> CGImage?
        switch loadKey.kind {
        case .thumbnail:
            let maxPixel = thumbnailMaxPixel
            work = {
                hook?(url)
                return FrameDecoder.thumbnail(at: url, maxPixel: maxPixel, colorSpace: colorSpace)
            }
        case .display:
            let maxPixel = displayMaxPixel
            work = {
                hook?(url)
                return FrameDecoder.displayImage(at: url, maxPixel: maxPixel, colorSpace: colorSpace)
            }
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
        guard isTracked, load.generation == currentGeneration(load.loadKey), let image = outcome.image else { return }
        let cost = FrameDecoder.byteCost(of: image)
        let evicted: [FrameImageKey]
        switch load.loadKey.kind {
        case .thumbnail: evicted = thumbnails.insert(image, for: key, cost: cost)
        case .display: evicted = displayImages.insert(image, for: key, cost: cost)
        }
        cachedVersions[key.url, default: []].insert(key.version)
        forgetIfAbsent(evicted)
    }

    // MARK: Parameter changes

    private func resetDisplayImages() {
        displayEpoch &+= 1
        let dropped = displayImages.keysByRecency
        displayImages.removeAll()
        forgetIfAbsent(dropped)
        for (loadKey, load) in inflight where loadKey.kind == .display { detach(load) }
        prefetching.removeAll()
    }

    private func resetThumbnails() {
        thumbnailEpoch &+= 1
        let dropped = thumbnails.keysByRecency
        thumbnails.removeAll()
        forgetIfAbsent(dropped)
        for (loadKey, load) in inflight where loadKey.kind == .thumbnail { detach(load) }
    }

    // MARK: Index

    private func forgetIfAbsent(_ keys: [FrameImageKey]) {
        for key in keys { forgetIfAbsent(key) }
    }

    private func forgetIfAbsent(_ key: FrameImageKey) {
        guard !thumbnails.contains(key), !displayImages.contains(key),
              var versions = cachedVersions[key.url] else { return }
        versions.remove(key.version)
        cachedVersions[key.url] = versions.isEmpty ? nil : versions
    }

    private static func sameColorSpace(_ a: CGColorSpace?, _ b: CGColorSpace?) -> Bool {
        switch (a, b) {
        case (nil, nil): return true
        case let (a?, b?): return a === b || CFEqual(a, b)
        default: return false
        }
    }

    // MARK: Memory pressure

    private func startMonitoringMemoryPressure() {
        memoryPressureMonitor = MemoryPressureMonitor { [weak self] level in
            self?.handleMemoryPressure(level)
        }
    }
}
