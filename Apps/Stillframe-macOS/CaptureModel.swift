import AppKit
import CameraKit
import Observation
import UniformTypeIdentifiers

/// M1 capture model: one camera source, one capture folder, sequential full-resolution frames.
/// Replaced by ProjectStore-backed scenes/takes in M2/M4.
@MainActor
@Observable
final class CaptureModel {
    enum CanvasMode: Equatable { case live, reference }

    let registry = CameraSourceRegistry()
    var selectedSourceID: String?
    private(set) var folder: URL?
    private(set) var canvasMode: CanvasMode = .live
    private(set) var lastCapture: LastCapture?
    private(set) var isCapturing = false
    var message: StatusMessage?

    struct LastCapture {
        let url: URL
        let image: NSImage
        let dimensions: PixelSize
        let byteCount: Int
        let frameNumber: Int
    }

    struct StatusMessage: Identifiable {
        let id = UUID()
        let text: String
        let isError: Bool
    }

    init() {
        if let saved = UserDefaults.standard.url(forKey: "captureFolder"),
           FileManager.default.fileExists(atPath: saved.path) {
            folder = saved
        }
        registry.start()
    }

    var sources: [any CameraSource] { registry.sources }

    var selectedSource: (any CameraSource)? {
        sources.first { $0.id == selectedSourceID } ?? sources.first
    }

    var canCapture: Bool {
        guard let source = selectedSource else { return false }
        return source.connectionState.isConnected && folder != nil && !isCapturing
    }

    func select(_ source: any CameraSource) {
        let previous = selectedSource
        selectedSourceID = source.id
        Task {
            if let previous, previous.id != source.id { await previous.stop() }
            await start(source)
        }
    }

    func startSelected() {
        guard let source = selectedSource else { return }
        Task { await start(source) }
    }

    private func start(_ source: any CameraSource) async {
        do { try await source.start() } catch {
            show(error.localizedDescription, error: true)
        }
    }

    func showLive() { canvasMode = .live }

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Use Folder"
        panel.message = "Choose where captured frames are saved."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        folder = url
        UserDefaults.standard.set(url, forKey: "captureFolder")
    }

    func capture() {
        guard canCapture, let source = selectedSource, let folder else { return }
        isCapturing = true
        Task {
            defer { isCapturing = false }
            do {
                let photo = try await source.capturePhoto(format: .heic)
                let number = Self.nextFrameNumber(in: folder)
                let url = folder.appendingPathComponent(String(format: "frame_%04d.%@", number, photo.format.fileExtension))
                // Atomic write: the frame exists completely or not at all.
                try photo.data.write(to: url, options: [.atomic])
                guard let image = NSImage(contentsOf: url) else {
                    throw CameraError.captureFailed("Saved file could not be decoded")
                }
                lastCapture = LastCapture(url: url, image: image, dimensions: photo.dimensions,
                                          byteCount: photo.data.count, frameNumber: number)
                canvasMode = .reference
                // Keep the runtime capability report current alongside the frames.
                if let report = source.capabilityReport { try? CapabilityReportWriter.write(report, toProject: folder) }
                show("Saved \(url.lastPathComponent) — \(photo.dimensions) (\(String(format: "%.1f", photo.dimensions.megapixels)) MP)", error: false)
            } catch {
                show(error.localizedDescription, error: true)
            }
        }
    }

    func writeCapabilityReport() {
        guard let report = selectedSource?.capabilityReport, let folder else { return }
        do {
            try CapabilityReportWriter.write(report, toProject: folder)
            show("Wrote .stillframe/camera-capabilities.json", error: false)
        } catch {
            show(error.localizedDescription, error: true)
        }
    }

    private func show(_ text: String, error: Bool) {
        message = StatusMessage(text: text, isError: error)
    }

    static func nextFrameNumber(in folder: URL) -> Int {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        let numbers = names.compactMap { name -> Int? in
            guard name.hasPrefix("frame_") else { return nil }
            let digits = name.dropFirst(6).prefix { $0.isNumber }
            return Int(digits)
        }
        return (numbers.max() ?? 0) + 1
    }
}
