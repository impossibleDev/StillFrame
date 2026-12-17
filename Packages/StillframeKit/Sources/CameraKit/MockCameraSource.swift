import CoreGraphics
import CoreText
import Foundation
import ImageIO
import Observation
import QuartzCore
import UniformTypeIdentifiers

/// A camera that needs no hardware. With a folder it shows the images in it in name order and
/// each capture returns the current image then moves to the next (as if the animator moved the
/// puppet). With no folder it synthesises a moving test pattern at 4032×3024.
///
/// Fault injection: `simulatedCaptureDelay`, `failNextCapture`, `simulateDisconnect()`.
@MainActor
@Observable
public final class MockCameraSource: CameraSource {
    public nonisolated static let patternSize = PixelSize(width: 4032, height: 3024)
    /// Preview resolution; captures are always full resolution.
    nonisolated static let previewSize = PixelSize(width: 1008, height: 756)
    nonisolated static let previewInterval: Duration = .milliseconds(66) // ~15 fps

    public let id: String
    public let displayName: String
    public let kind: CameraSourceKind = .mock
    public let folder: URL?

    public private(set) var connectionState: CameraConnectionState = .disconnected
    public private(set) var capabilities: CameraCapabilities
    public private(set) var settings: CameraSettings
    public private(set) var capabilityReport: CapabilityReport?
    public let previewLayer: CALayer

    // MARK: Fault injection

    /// Seconds each capture waits before producing its image. A disconnect during the wait
    /// fails the capture with `.notConnected`.
    public var simulatedCaptureDelay: TimeInterval = 0
    /// The next capture throws `CameraError.captureFailed`, then the flag clears itself.
    public var failNextCapture = false

    /// Number of successful captures since init.
    public private(set) var captureCount = 0
    /// Frames drawn in the preview so far (the test pattern's frame counter).
    public private(set) var previewFrameNumber = 0

    @ObservationIgnored private var imageURLs: [URL] = []
    @ObservationIgnored private var currentIndex = 0
    @ObservationIgnored private var previewTask: Task<Void, Never>?
    @ObservationIgnored private var reconnectTask: Task<Void, Never>?
    /// Bumped on every disconnect so in-flight captures notice.
    @ObservationIgnored private var generation = 0

    public init(folder: URL? = nil) {
        self.folder = folder
        if let folder {
            id = "mock:" + folder.standardizedFileURL.path
            displayName = "Mock (\(folder.lastPathComponent))"
        } else {
            id = "mock:pattern"
            displayName = "Mock Camera"
        }
        capabilities = Self.makeCapabilities(max: Self.patternSize)
        settings = CameraSettings(iso: 100, shutterSeconds: 1.0 / 50, lensPosition: 0.5,
                                  whiteBalanceTemperature: 5600, whiteBalanceTint: 0, exposureBias: 0)
        let layer = CALayer()
        layer.contentsGravity = .resizeAspect
        layer.backgroundColor = CGColor(gray: 0, alpha: 1)
        layer.name = "MockCameraSource.preview"
        previewLayer = layer
    }

    // MARK: CameraSource

    public func start() async throws {
        if connectionState.isConnected { return }
        reconnectTask?.cancel()
        connectionState = .connecting
        if let folder {
            let urls = Self.imageURLs(in: folder)
            guard !urls.isEmpty else {
                connectionState = .failed("No images in \(folder.lastPathComponent)")
                throw CameraError.unsupported("The folder \(folder.lastPathComponent) contains no images")
            }
            imageURLs = urls
            currentIndex = min(currentIndex, urls.count - 1)
            let largest = await Task.detached { Self.largestSize(of: urls) }.value
            capabilities = Self.makeCapabilities(max: largest ?? Self.patternSize)
        }
        connectionState = .connected(detail: "Mock")
        capabilityReport = makeReport()
        startPreview()
    }

    public func stop() async {
        reconnectTask?.cancel()
        reconnectTask = nil
        generation += 1
        stopPreview()
        connectionState = .disconnected
    }

    public func capturePhoto(format: StillFormat) async throws -> CapturedPhoto {
        guard connectionState.isConnected else { throw CameraError.notConnected }
        guard capabilities.supportedStillFormats.contains(format) else {
            throw CameraError.unsupported("\(format.rawValue) stills")
        }
        if failNextCapture {
            failNextCapture = false
            throw CameraError.captureFailed("Simulated failure (failNextCapture)")
        }
        let startGeneration = generation
        if simulatedCaptureDelay > 0 {
            try await Task.sleep(for: .seconds(simulatedCaptureDelay))
        }
        guard connectionState.isConnected, generation == startGeneration else {
            throw CameraError.notConnected
        }

        let capturedAt = Date()
        let settingsAtCapture = settings
        let job: CaptureJob
        if imageURLs.isEmpty {
            job = .pattern(frame: previewFrameNumber, date: capturedAt)
        } else {
            job = .file(imageURLs[currentIndex])
            currentIndex = (currentIndex + 1) % imageURLs.count
        }
        let (data, size) = try await Task.detached(priority: .userInitiated) {
            try Self.render(job, format: format)
        }.value
        guard generation == startGeneration else { throw CameraError.notConnected }
        captureCount += 1
        if !imageURLs.isEmpty { refreshFolderPreview() }
        return CapturedPhoto(id: UUID(), format: format, data: data, dimensions: size,
                             capturedAt: capturedAt, settings: settingsAtCapture)
    }

    @discardableResult
    public func apply(_ request: CameraControlRequest) async throws -> [String: String] {
        guard connectionState.isConnected else { throw CameraError.notConnected }
        var rejected: [String: String] = [:]
        var s = settings
        func set(_ value: Double?, _ range: ControlRange?, _ name: String, _ property: CameraProperty,
                 _ keyPath: WritableKeyPath<CameraSettings, Double?>) {
            guard let value else { return }
            guard let range else { rejected[name] = "Not supported"; return }
            guard value >= range.min, value <= range.max else {
                rejected[name] = "Out of range \(range.min)…\(range.max)"
                return
            }
            s[keyPath: keyPath] = value
            s.locked.insert(property)
        }
        let c = capabilities
        set(request.iso, c.isoRange, "iso", .iso, \.iso)
        set(request.shutterSeconds, c.shutterRange, "shutterSeconds", .shutter, \.shutterSeconds)
        set(request.lensPosition, c.lensPositionRange, "lensPosition", .focus, \.lensPosition)
        set(request.whiteBalanceTemperature, c.whiteBalanceTemperatureRange,
            "whiteBalanceTemperature", .whiteBalance, \.whiteBalanceTemperature)
        if let tint = request.whiteBalanceTint {
            if (-150...150).contains(tint) { s.whiteBalanceTint = tint; s.locked.insert(.whiteBalance) }
            else { rejected["whiteBalanceTint"] = "Out of range -150…150" }
        }
        set(request.exposureBias, c.exposureBiasRange, "exposureBias", .exposure, \.exposureBias)
        s.locked.formUnion(request.lock)
        s.locked.subtract(request.unlock)
        settings = s
        return rejected
    }

    // MARK: Fault injection

    /// Drops the "connection". In-flight captures fail with `.notConnected`. With
    /// `reconnectAfter`, the source shows `.reconnecting` and comes back by itself.
    public func simulateDisconnect(reconnectAfter delay: TimeInterval? = nil) {
        generation += 1
        stopPreview()
        reconnectTask?.cancel()
        guard let delay else {
            connectionState = .disconnected
            return
        }
        connectionState = .reconnecting(attempt: 1)
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, !Task.isCancelled else { return }
            self.reconnectTask = nil
            try? await self.start()
        }
    }

    // MARK: Preview

    private func startPreview() {
        previewTask?.cancel()
        if !imageURLs.isEmpty {
            refreshFolderPreview()
            return
        }
        previewTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let frame = self.previewFrameNumber + 1
                let date = Date()
                let image = await Task.detached(priority: .userInitiated) {
                    Self.testPattern(size: Self.previewSize, frame: frame, date: date).map(SendableImage.init)
                }.value
                guard !Task.isCancelled else { return }
                self.previewFrameNumber = frame
                self.show(image?.cgImage)
                try? await Task.sleep(for: Self.previewInterval)
            }
        }
    }

    private func refreshFolderPreview() {
        guard !imageURLs.isEmpty else { return }
        let url = imageURLs[currentIndex]
        let index = currentIndex
        previewTask?.cancel()
        previewTask = Task { [weak self] in
            let image = await Task.detached(priority: .userInitiated) {
                Self.loadImage(url, maxPixelSize: Self.previewSize.width * 2).map(SendableImage.init)
            }.value
            guard let self, !Task.isCancelled, self.currentIndex == index else { return }
            self.previewFrameNumber += 1
            self.show(image?.cgImage)
        }
    }

    private func stopPreview() {
        previewTask?.cancel()
        previewTask = nil
    }

    private func show(_ image: CGImage?) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        previewLayer.contents = image
        CATransaction.commit()
    }

    // MARK: Capabilities

    private static func makeCapabilities(max: PixelSize) -> CameraCapabilities {
        var sizes = [max]
        let half = PixelSize(width: max.width / 2, height: max.height / 2)
        if half.width > 0 { sizes.append(half) }
        return CameraCapabilities(
            maxPhotoDimensions: max,
            supportedPhotoDimensions: sizes,
            supportedStillFormats: [.heic, .jpeg],
            supportsProRAW: false,
            isoRange: ControlRange(min: 25, max: 3200),
            shutterRange: ControlRange(min: 1.0 / 8000, max: 1.0),
            lensPositionRange: ControlRange(min: 0, max: 1),
            whiteBalanceTemperatureRange: ControlRange(min: 2500, max: 10000),
            exposureBiasRange: ControlRange(min: -8, max: 8),
            lockableProperties: Set(CameraProperty.allCases))
    }

    private func makeReport() -> CapabilityReport {
        var probes: [String: String] = [
            "mock.mode": imageURLs.isEmpty ? "testPattern" : "folder",
            "mock.previewSize": Self.previewSize.description,
        ]
        if let folder {
            probes["mock.folder"] = folder.path
            probes["mock.imageCount"] = String(imageURLs.count)
        }
        return CapabilityReport(sourceKind: kind.rawValue, deviceName: displayName, deviceModel: "Mock",
                                osVersion: HostInfo.osVersion, capabilities: capabilities, probes: probes)
    }

    // MARK: Rendering (nonisolated, runs off the main actor)

    enum CaptureJob: Sendable {
        case pattern(frame: Int, date: Date)
        case file(URL)
    }

    nonisolated static func render(_ job: CaptureJob, format: StillFormat) throws -> (Data, PixelSize) {
        let image: CGImage?
        switch job {
        case let .pattern(frame, date): image = testPattern(size: patternSize, frame: frame, date: date)
        case let .file(url): image = loadImage(url, maxPixelSize: nil)
        }
        guard let image else { throw CameraError.captureFailed("Could not render the mock image") }
        let data = try StillEncoding.encode(image, as: format)
        return (data, PixelSize(width: image.width, height: image.height))
    }

    nonisolated static func imageURLs(in folder: URL) -> [URL] {
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles])) ?? []
        return urls
            .filter { UTType(filenameExtension: $0.pathExtension)?.conforms(to: .image) ?? false }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    nonisolated static func largestSize(of urls: [URL]) -> PixelSize? {
        urls.compactMap { url -> PixelSize? in
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
                  let w = p[kCGImagePropertyPixelWidth] as? Int,
                  let h = p[kCGImagePropertyPixelHeight] as? Int else { return nil }
            // Orientations 5–8 are rotated 90°.
            let o = p[kCGImagePropertyOrientation] as? Int ?? 1
            return o >= 5 ? PixelSize(width: h, height: w) : PixelSize(width: w, height: h)
        }.max { $0.width * $0.height < $1.width * $1.height }
    }

    /// Decodes an image with its EXIF orientation applied. `maxPixelSize` nil = full size.
    nonisolated static func loadImage(_ url: URL, maxPixelSize: Int?) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = p[kCGImagePropertyPixelWidth] as? Int,
              let h = p[kCGImagePropertyPixelHeight] as? Int else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize ?? max(w, h),
        ]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
    }

    /// Colour bars, a grid, moving shapes, a frame counter and a timestamp. Drawn in a
    /// 4032×3024 coordinate space and scaled to `size`, so preview and capture match.
    nonisolated static func testPattern(size: PixelSize, frame: Int, date: Date) -> CGImage? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: size.width, height: size.height, bitsPerComponent: 8,
                                  bytesPerRow: 0, space: space,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        let W = 4032.0, H = 3024.0
        ctx.scaleBy(x: CGFloat(size.width) / W, y: CGFloat(size.height) / H)

        // Background and colour bars (top half; CG origin is bottom-left).
        ctx.setFillColor(CGColor(srgbRed: 0.12, green: 0.12, blue: 0.14, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: W, height: H))
        let bars: [(Double, Double, Double)] = [
            (0.75, 0.75, 0.75), (0.75, 0.75, 0), (0, 0.75, 0.75), (0, 0.75, 0),
            (0.75, 0, 0.75), (0.75, 0, 0), (0, 0, 0.75),
        ]
        let barWidth = W / Double(bars.count)
        for (i, c) in bars.enumerated() {
            ctx.setFillColor(CGColor(srgbRed: c.0, green: c.1, blue: c.2, alpha: 1))
            ctx.fill(CGRect(x: Double(i) * barWidth, y: H * 0.62, width: barWidth + 1, height: H * 0.38))
        }

        // Grid.
        ctx.setStrokeColor(CGColor(gray: 1, alpha: 0.18))
        ctx.setLineWidth(4)
        for x in stride(from: 0.0, through: W, by: 252) {
            ctx.move(to: CGPoint(x: x, y: 0)); ctx.addLine(to: CGPoint(x: x, y: H * 0.62))
        }
        for y in stride(from: 0.0, through: H * 0.62, by: 252) {
            ctx.move(to: CGPoint(x: 0, y: y)); ctx.addLine(to: CGPoint(x: W, y: y))
        }
        ctx.strokePath()

        // Moving shapes.
        let t = Double(frame) * 0.08
        let cx = W / 2 + 1500 * cos(t), cy = H * 0.31 + 600 * sin(2 * t)
        ctx.setFillColor(CGColor(srgbRed: 1, green: 0.45, blue: 0.1, alpha: 1))
        ctx.fillEllipse(in: CGRect(x: cx - 220, y: cy - 220, width: 440, height: 440))
        ctx.saveGState()
        ctx.translateBy(x: W / 2 - 1500 * cos(t * 0.7), y: H * 0.31)
        ctx.rotate(by: t)
        ctx.setFillColor(CGColor(srgbRed: 0.2, green: 0.8, blue: 1, alpha: 0.9))
        ctx.fill(CGRect(x: -180, y: -180, width: 360, height: 360))
        ctx.restoreGState()

        // Crosshair at the centre, useful for checking framing.
        ctx.setStrokeColor(CGColor(gray: 1, alpha: 0.8))
        ctx.setLineWidth(6)
        ctx.move(to: CGPoint(x: W / 2 - 120, y: H / 2)); ctx.addLine(to: CGPoint(x: W / 2 + 120, y: H / 2))
        ctx.move(to: CGPoint(x: W / 2, y: H / 2 - 120)); ctx.addLine(to: CGPoint(x: W / 2, y: H / 2 + 120))
        ctx.strokePath()

        // Text: frame counter, timestamp, label.
        let stamp = date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true, timeZone: .current))
        drawText(String(format: "FRAME %06d", frame), in: ctx, at: CGPoint(x: 140, y: H * 0.62 + 120), size: 200)
        drawText(stamp, in: ctx, at: CGPoint(x: 140, y: 140), size: 130)
        drawText("STILLFRAME MOCK  \(Int(W))×\(Int(H))", in: ctx, at: CGPoint(x: 140, y: 330), size: 90)
        return ctx.makeImage()
    }

    private nonisolated static func drawText(_ text: String, in ctx: CGContext, at point: CGPoint, size: CGFloat) {
        let font = CTFontCreateWithName("Menlo-Bold" as CFString, size, nil)
        let attrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 1, alpha: 1),
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attrs))
        // Dark plate behind the text so it reads on any background.
        let bounds = CTLineGetImageBounds(line, ctx)
        ctx.setFillColor(CGColor(gray: 0, alpha: 0.6))
        ctx.fill(CGRect(x: point.x + bounds.minX - 30, y: point.y + bounds.minY - 30,
                        width: bounds.width + 60, height: bounds.height + 60))
        ctx.textPosition = point
        CTLineDraw(line, ctx)
    }
}
