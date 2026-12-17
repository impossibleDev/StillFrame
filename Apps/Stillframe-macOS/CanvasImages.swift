import AppKit
import FrameCache

/// Display images for the canvas, colour-matched to the screen off the main thread.
///
/// Why: a CGImage whose colour space differs from the screen's is converted by Core Animation on
/// the main thread when it is committed to a layer: about 10 ms for a 2560 px frame, which made
/// every step of the selection drop a display refresh. Matching it in the background first keeps
/// the commit a plain copy (measured: 0 dropped refreshes stepping 600 frames at 24 fps, versus
/// one per step without).
///
/// This belongs in FrameCache (decode display images straight into a target colour space); until
/// it does, a small LRU of matched images lives here, on top of FrameImageCache.
@MainActor
final class CanvasImageProvider {
    private let cache: FrameImageCache
    private let capacity: Int
    private var entries: [FrameImageKey: CGImage] = [:]
    private var recency: [FrameImageKey] = []
    private var inFlight: [FrameImageKey: Task<CGImage?, Never>] = [:]
    /// In-flight loads nobody is waiting for yet; a newer prefetch may cancel them.
    private var prefetchOnly: Set<FrameImageKey> = []
    private var matchedSpace: CGColorSpace?

    init(cache: FrameImageCache, capacity: Int = 6) {
        self.cache = cache
        self.capacity = capacity
    }

    /// The colour space the canvas is shown in: the main screen's, sRGB if unknown.
    private var targetSpace: CGColorSpace {
        NSScreen.main?.colorSpace?.cgColorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
    }

    private func dropEntriesIfScreenChanged() {
        let space = targetSpace
        if let matchedSpace, matchedSpace == space { return }
        matchedSpace = space
        entries.removeAll()
        recency.removeAll()
    }

    func cachedImage(_ key: FrameImageKey) -> CGImage? {
        dropEntriesIfScreenChanged()
        guard let image = entries[key] else { return nil }
        touch(key)
        return image
    }

    func image(_ key: FrameImageKey) async -> CGImage? {
        if let image = cachedImage(key) { return image }
        prefetchOnly.remove(key)
        return await load(key).value
    }

    /// Loads and matches these keys ahead of time; cancels earlier prefetches that are not listed.
    func prefetch(_ keys: [FrameImageKey]) {
        dropEntriesIfScreenChanged()
        let wanted = Set(keys)
        for key in prefetchOnly where !wanted.contains(key) {
            inFlight[key]?.cancel()
            inFlight[key] = nil
            prefetchOnly.remove(key)
        }
        for key in keys where entries[key] == nil && inFlight[key] == nil {
            prefetchOnly.insert(key)
            _ = load(key)
        }
    }

    func invalidate(url: URL) {
        for key in entries.keys where key.url == url { entries[key] = nil }
        recency.removeAll { $0.url == url }
        for (key, task) in inFlight where key.url == url {
            task.cancel()
            inFlight[key] = nil
            prefetchOnly.remove(key)
        }
    }

    func removeAll() {
        entries.removeAll()
        recency.removeAll()
        inFlight.values.forEach { $0.cancel() }
        inFlight.removeAll()
        prefetchOnly.removeAll()
    }

    private func load(_ key: FrameImageKey) -> Task<CGImage?, Never> {
        if let task = inFlight[key] { return task }
        let space = targetSpace
        let cache = cache
        let task = Task { [weak self] () -> CGImage? in
            guard let decoded = await cache.displayImage(key), !Task.isCancelled else { return nil }
            let matched = await Task.detached(priority: .userInitiated) {
                Self.match(decoded, to: space)
            }.value
            guard let self, !Task.isCancelled else { return matched }
            self.inFlight[key] = nil
            self.prefetchOnly.remove(key)
            if self.matchedSpace == space { self.store(matched, for: key) }
            return matched
        }
        inFlight[key] = task
        return task
    }

    private func store(_ image: CGImage, for key: FrameImageKey) {
        entries[key] = image
        touch(key)
        while recency.count > capacity {
            entries[recency.removeFirst()] = nil
        }
    }

    private func touch(_ key: FrameImageKey) {
        recency.removeAll { $0 == key }
        recency.append(key)
    }

    /// Redraws into an opaque 32-bit BGRA bitmap in `space` (the layout Core Animation uses as is).
    nonisolated static func match(_ image: CGImage, to space: CGColorSpace) -> CGImage {
        if image.colorSpace == space, image.bitsPerComponent == 8,
           image.bitmapInfo.contains(.byteOrder32Little), image.alphaInfo == .noneSkipFirst {
            return image
        }
        let bitmapInfo = CGImageByteOrderInfo.order32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue
        guard let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: space, bitmapInfo: bitmapInfo) else { return image }
        context.interpolationQuality = .none
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return context.makeImage() ?? image
    }
}
