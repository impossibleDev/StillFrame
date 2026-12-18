import CoreGraphics
import Foundation
import ImageIO
import QuartzCore
import UniformTypeIdentifiers
import XCTest
@testable import FrameCache
@testable import Playback

/// A simulated display: refreshes on a fixed real-time grid (`origin + k / hz`), delivered from a
/// main-actor task. A refresh the main actor misses is skipped, as a real display link would.
@MainActor final class RealTimeTickDriver: PlaybackTickDriver {
    let hz: Double
    private var task: Task<Void, Never>?
    private(set) var ticks = 0
    private(set) var missedRefreshes = 0
    private(set) var maxHandlerMs = 0.0
    private(set) var totalHandlerMs = 0.0

    init(hz: Double) { self.hz = hz }

    func start(_ handler: @escaping @MainActor (PlaybackTick) -> Void) {
        let interval = 1 / hz
        task = Task { @MainActor [weak self] in
            let origin = CACurrentMediaTime()
            var k = 0
            while !Task.isCancelled {
                k += 1
                let wait = origin + Double(k) * interval - CACurrentMediaTime()
                if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
                guard !Task.isCancelled, let self else { break }
                let behind = Int((CACurrentMediaTime() - (origin + Double(k) * interval)) / interval)
                if behind > 0 {
                    missedRefreshes += behind
                    k += behind
                }
                let start = CACurrentMediaTime()
                handler(PlaybackTick(timestamp: origin + Double(k) * interval, targetTimestamp: origin + Double(k + 1) * interval))
                let ms = (CACurrentMediaTime() - start) * 1000
                ticks += 1
                totalHandlerMs += ms
                maxHandlerMs = max(maxHandlerMs, ms)
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
    }
}

/// Playback benchmark: 600 full-resolution (4032x3024) HEIC frames at 24 fps, display images at
/// 1600 px, on a simulated 120 Hz display in real time for ~5 s (STILLFRAME_PLAYBACK_BENCH_SECONDS).
/// Set STILLFRAME_SKIP_LONG_TESTS=1 to skip. STILLFRAME_PLAYBACK_BENCH_DIR plays an existing take
/// folder (frame_*.heic) instead of the generated one.
@MainActor
final class PlaybackBenchmarkTests: XCTestCase {
    private static let frameCount = 600
    private static let width = 4032
    private static let height = 3024
    private static let masters = 8

    private var environment: [String: String] { ProcessInfo.processInfo.environment }

    private func benchmarkFrames() throws -> [URL] {
        let fm = FileManager.default
        if let custom = environment["STILLFRAME_PLAYBACK_BENCH_DIR"] {
            let folder = URL(fileURLWithPath: custom, isDirectory: true)
            let urls = try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
                .filter { $0.lastPathComponent.hasPrefix("frame_") && $0.pathExtension.lowercased() == "heic" }
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
            guard !urls.isEmpty else { throw XCTSkip("no frame_*.heic in \(custom)") }
            return urls
        }
        let types = CGImageDestinationCopyTypeIdentifiers() as? [String] ?? []
        guard types.contains(UTType.heic.identifier) else { throw XCTSkip("HEIC encoding unavailable") }
        let folder = fm.temporaryDirectory.appendingPathComponent("StillframePlaybackBenchmark-v1", isDirectory: true)
        let urls = (1...Self.frameCount).map { folder.appendingPathComponent(String(format: "frame_%04d.heic", $0)) }
        if urls.allSatisfy({ fm.fileExists(atPath: $0.path) }) { return urls }

        try? fm.removeItem(at: folder)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let start = Date()
        // A few distinct photo-like masters, cloned (APFS copy-on-write) to 600 files.
        let masterURLs = try (0..<Self.masters).map { seed -> URL in
            let url = folder.appendingPathComponent("master\(seed).heic.tmp")
            try Self.writeHEIC(Self.busyImage(width: Self.width, height: Self.height, seed: UInt64(seed + 1)), to: url)
            return url
        }
        for (offset, url) in urls.enumerated() { try fm.copyItem(at: masterURLs[offset % Self.masters], to: url) }
        for url in masterURLs { try fm.removeItem(at: url) }
        let size = (try? fm.attributesOfItem(atPath: urls[0].path)[.size] as? Int) ?? 0
        print("[PlaybackBenchmark] generated \(Self.frameCount) HEIC \(Self.width)x\(Self.height) (\(size / 1024) KB each) "
              + "in \(String(format: "%.1f", Date().timeIntervalSince(start))) s")
        return urls
    }

    func testBenchmarkPlayback600HEICAt24FPSOn120Hz() async throws {
        if environment["STILLFRAME_SKIP_LONG_TESTS"] != nil { throw XCTSkip("STILLFRAME_SKIP_LONG_TESTS set") }
        let seconds = Double(environment["STILLFRAME_PLAYBACK_BENCH_SECONDS"] ?? "") ?? 5
        let urls = try benchmarkFrames()
        let keys = urls.map { FrameImageKey(url: $0, version: 1) }
        let cache = FrameImageCache(displayMaxPixel: 1600)
        cache.targetColorSpace = CGColorSpace(name: CGColorSpace.displayP3)
        let controller = PlaybackController(cache: cache)
        var lateIndices: [Int] = []
        controller.onFrame = { index, image in if image == nil { lateIndices.append(index) } }
        let driver = RealTimeTickDriver(hz: 120)

        let playStart = CACurrentMediaTime()
        controller.play(keys: keys, from: 0, options: PlaybackOptions(fps: 24, loop: true), driver: driver)
        await controller.waitForPrebuffer()
        let prebufferMs = (CACurrentMediaTime() - playStart) * 1000
        let window = PlaybackController.windowLength(fps: 24, frameCount: keys.count)
        let prebuffered = keys.prefix(window).filter { cache.cachedDisplayImage($0) != nil }.count

        try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        let stats = controller.stats
        let lastIndex = controller.currentIndex ?? -1
        controller.stop()
        let sample = cache.cachedDisplayImage(keys[0])

        print("[PlaybackBenchmark] \(keys.count) frames \(urls.count == Self.frameCount ? "\(Self.width)x\(Self.height) " : "")HEIC, "
              + "24 fps, display \(sample.map { "\($0.width)x\($0.height)" } ?? "?") P3, 120 Hz simulated, \(seconds) s")
        print("[PlaybackBenchmark] pre-buffer: \(String(format: "%.0f", prebufferMs)) ms, \(prebuffered)/\(window) window frames ready")
        print("[PlaybackBenchmark] framesShown \(stats.framesShown), framesLate \(stats.framesLate) \(lateIndices.prefix(20)), "
              + "maxLateness \(String(format: "%.1f", stats.maxLatenessMs)) ms, framesSkipped \(stats.framesSkipped), "
              + "reached index \(lastIndex)")
        print("[PlaybackBenchmark] refreshes \(driver.ticks), missed \(driver.missedRefreshes), main-actor tick cost "
              + "avg \(String(format: "%.3f", driver.totalHandlerMs / Double(max(1, driver.ticks)))) ms, "
              + "max \(String(format: "%.3f", driver.maxHandlerMs)) ms; display decodes \(cache.displayDecodeCount), "
              + "\(cache.displayImageBytes / 1_048_576) MB cached")

        XCTAssertGreaterThan(stats.framesShown, Int(seconds * 24 * 0.9))
        XCTAssertEqual(stats.framesLate, 0, "late frames after pre-buffer")
    }

    // MARK: Image generation

    private static func writeHEIC(_ image: CGImage, to url: URL) throws {
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.heic.identifier as CFString, 1, nil) else {
            throw XCTSkip("No HEIC encoder")
        }
        CGImageDestinationAddImage(destination, image, [
            kCGImageDestinationLossyCompressionQuality: 0.8,
            kCGImageDestinationEmbedThumbnail: true,
        ] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw XCTSkip("HEIC encode failed") }
    }

    /// Photo-like content (gradient + many translucent shapes) so HEIC encode/decode cost is realistic.
    private static func busyImage(width: Int, height: Int, seed: UInt64) -> CGImage {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        var state = seed &* 0x9E3779B97F4A7C15
        func next() -> CGFloat {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return CGFloat(state >> 40) / CGFloat(1 << 24)
        }
        let gradient = CGGradient(colorsSpace: space, colors: [
            CGColor(red: next(), green: next(), blue: next(), alpha: 1),
            CGColor(red: next(), green: next(), blue: next(), alpha: 1),
            CGColor(red: next(), green: next(), blue: next(), alpha: 1),
        ] as CFArray, locations: [0, 0.5, 1])!
        context.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: width, y: height), options: [])
        for _ in 0..<800 {
            context.setFillColor(CGColor(red: next(), green: next(), blue: next(), alpha: 0.6))
            let size = 10 + next() * CGFloat(width) / 10
            context.fillEllipse(in: CGRect(x: next() * CGFloat(width), y: next() * CGFloat(height), width: size, height: size))
        }
        return context.makeImage()!
    }
}
