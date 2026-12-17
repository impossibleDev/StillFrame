import AppKit
import CameraKit
import FrameCache
import ProjectStore
import SwiftUI

struct WorkspaceWindow: View {
    @Environment(WorkspaceModel.self) private var model
    @Environment(\.undoManager) private var undoManager

    var body: some View {
        VStack(spacing: 0) {
            CameraCanvas()
            Divider().overlay(Theme.hairline)
            TransportBar()
            Divider().overlay(Theme.hairline)
            if model.hasProject {
                FrameStrip()
            } else {
                NoProjectStrip()
            }
        }
        .background(Theme.chrome)
        .toolbar {
            ToolbarItem(placement: .navigation) { SourcePicker() }
            ToolbarItem(placement: .primaryAction) {
                if let source = model.selectedSource { ConnectionChip(state: source.connectionState) }
            }
        }
        .onAppear {
            model.undoManager = undoManager
            model.startSelected()
        }
        .onChange(of: undoManager) { _, newValue in model.undoManager = newValue }
    }
}

enum Theme {
    static let chrome = Color(nsColor: NSColor(calibratedWhite: 0.11, alpha: 1))
    static let strip = Color(nsColor: NSColor(calibratedWhite: 0.085, alpha: 1))
    static let canvas = Color(nsColor: NSColor(calibratedWhite: 0.06, alpha: 1))
    static let hairline = Color.white.opacity(0.08)
    static let live = Color(nsColor: nsLive)
    static let reference = Color(nsColor: nsReference)
    static let secondaryText = Color.white.opacity(0.55)

    static let nsLive = NSColor(srgbRed: 0.94, green: 0.27, blue: 0.27, alpha: 1)
    static let nsReference = NSColor(srgbRed: 0.35, green: 0.62, blue: 1.0, alpha: 1)
}

func frameNumberString(_ index: Int) -> String { String(format: "%04d", index + 1) }

// MARK: - Canvas

private struct CameraCanvas: View {
    @Environment(WorkspaceModel.self) private var model

    var body: some View {
        ZStack {
            Theme.canvas
            if let source = model.selectedSource {
                // Kept hosted while a frame is shown so returning to live is instant.
                PreviewLayerView(layer: source.previewLayer)
                    .opacity(model.canvasMode == .live ? 1 : 0)
                    .id(source.id)
            }
            switch model.canvasMode {
            case .live:
                if model.selectedSource?.connectionState.isConnected != true { DisconnectedPlaceholder() }
            case .frame(let index), .playback(let index):
                if let key = model.key(at: index) { FrameImageView(index: index, key: key) }
            }
        }
        .overlay(alignment: .topLeading) { ModeBadge().padding(14) }
        .overlay(alignment: .top) { ReconciliationBanner().padding(.top, 14) }
        .overlay(alignment: .bottom) { StatusToast().padding(.bottom, 16) }
        .clipped()
    }
}

/// The selected frame at display size; shows the thumbnail (or the previous frame) while the
/// full image decodes, so stepping never flashes black.
private struct FrameImageView: View {
    @Environment(WorkspaceModel.self) private var model
    let index: Int
    let key: FrameImageKey
    @State private var image: CGImage?

    var body: some View {
        ImageLayerView(image: image)
            .task(id: key) {
                let images = model.canvasImages
                if let ready = images.cachedImage(key) {
                    image = ready
                } else {
                    if let thumbnail = model.cache.cachedThumbnail(key) { image = thumbnail }
                    let full = await images.image(key)
                    guard !Task.isCancelled else { return }
                    image = full ?? model.cache.cachedThumbnail(key)
                }
                model.prefetchAround(index)
            }
    }
}

/// Shows a CGImage aspect-fit in a layer (no SwiftUI image diffing on every step).
private struct ImageLayerView: NSViewRepresentable {
    let image: CGImage?

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        view.wantsLayer = true
        view.layer?.contentsGravity = .resizeAspect
        view.layerContentsRedrawPolicy = .never
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        view.layer?.contents = image
        CATransaction.commit()
    }
}

private struct ModeBadge: View {
    @Environment(WorkspaceModel.self) private var model

    var body: some View {
        HStack(spacing: 8) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(label).font(.system(size: 11, weight: .semibold).monospacedDigit()).tracking(1.2)
            if model.selection.frames.count > 1 {
                Text("\(model.selection.frames.count) selected")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Theme.secondaryText)
            }
            if model.canvasMode != .live {
                Button("Back to Live") { model.showLive() }
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Theme.secondaryText)
                    .help("Return to the live preview (L)")
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(.black.opacity(0.55), in: Capsule())
        .overlay(Capsule().strokeBorder(color.opacity(0.35), lineWidth: 1))
        .foregroundStyle(.white)
    }

    private var label: String {
        switch model.canvasMode {
        case .live: "LIVE"
        case .frame(let index): "FRAME \(frameNumberString(index))"
        case .playback(let index): "PLAY \(frameNumberString(index))"
        }
    }

    private var color: Color { model.canvasMode == .live ? Theme.live : Theme.reference }
}

private struct DisconnectedPlaceholder: View {
    @Environment(WorkspaceModel.self) private var model

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "camera.metering.unknown")
                .font(.system(size: 34, weight: .light))
            Text(title).font(.system(size: 15, weight: .medium))
            Text("Open Stillframe Camera on your iPhone and connect it by USB, or choose another source in the toolbar.")
                .font(.system(size: 12))
                .foregroundStyle(Theme.secondaryText)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 340)
        }
        .foregroundStyle(.white.opacity(0.85))
    }

    private var title: String {
        switch model.selectedSource?.connectionState {
        case .connecting?: "Connecting…"
        case .reconnecting(let n)?: "Reconnecting (attempt \(n))…"
        case .failed(let reason)?: reason
        default: "No camera connected"
        }
    }
}

private struct StatusToast: View {
    @Environment(WorkspaceModel.self) private var model

    var body: some View {
        if let message = model.message {
            Label(message.text, systemImage: message.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .font(.system(size: 12, weight: .medium))
                .padding(.horizontal, 12).padding(.vertical, 7)
                .background(.black.opacity(0.7), in: Capsule())
                .foregroundStyle(message.isError ? Color.orange : .white)
                .id(message.id)
                .transition(.opacity)
                .task(id: message.id) {
                    try? await Task.sleep(for: .seconds(message.isError ? 6 : 3))
                    if model.message?.id == message.id { model.message = nil }
                }
        }
    }
}

/// Non-blocking notice, shown once after opening a take whose folder and metadata disagreed.
private struct ReconciliationBanner: View {
    @Environment(WorkspaceModel.self) private var model
    @State private var expanded = false

    var body: some View {
        if let report = model.reconciliationNotice {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: "wrench.and.screwdriver")
                        .foregroundStyle(.yellow)
                    Text("The take folder was repaired when it was opened")
                        .font(.system(size: 12, weight: .semibold))
                    Spacer(minLength: 12)
                    Button(expanded ? "Hide Details" : "Details") { expanded.toggle() }
                        .buttonStyle(.plain)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Theme.secondaryText)
                    Button { model.reconciliationNotice = nil } label: { Image(systemName: "xmark") }
                        .buttonStyle(.plain)
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(Theme.secondaryText)
                        .help("Dismiss")
                }
                Text(Self.summary(report))
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.secondaryText)
                if expanded {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(Self.lines(report), id: \.self) { line in
                                Text(line).font(.system(size: 11).monospacedDigit())
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 160)
                }
            }
            .padding(12)
            .frame(width: 460)
            .background(.black.opacity(0.78), in: RoundedRectangle(cornerRadius: 9))
            .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Theme.hairline))
            .foregroundStyle(.white)
            .transition(.opacity)
        }
    }

    static func summary(_ report: ReconciliationReport) -> String {
        var parts: [String] = []
        func count(_ n: Int, _ one: String, _ many: String) -> String { n == 1 ? "1 \(one)" : "\(n) \(many)" }
        if !report.addedFromDisk.isEmpty {
            parts.append(count(report.addedFromDisk.count, "file found with no entry", "files found with no entry") + " (added)")
        }
        if !report.missingOnDisk.isEmpty {
            parts.append(count(report.missingOnDisk.count, "entry whose file is gone", "entries whose files are gone") + " (dropped)")
        }
        if !report.renamed.isEmpty {
            parts.append(count(report.renamed.count, "file renamed", "files renamed") + " to close numbering gaps")
        }
        if report.recoveredJournal { parts.append("an interrupted operation was completed or rolled back") }
        if !report.recoveredFiles.isEmpty {
            parts.append(count(report.recoveredFiles.count, "interrupted capture recovered", "interrupted captures recovered"))
        }
        if report.indexWasUnreadable { parts.append("take.json was unreadable and was rebuilt from the files") }
        return parts.joined(separator: " · ")
    }

    static func lines(_ report: ReconciliationReport) -> [String] {
        report.addedFromDisk.sorted().map { "+ \($0)  added from disk" }
            + report.missingOnDisk.sorted().map { "− \($0)  missing, dropped" }
            + report.renamed.sorted { $0.key < $1.key }.map { "\($0.key) → \($0.value)" }
            + report.recoveredFiles.sorted().map { "+ \($0)  recovered from an interrupted capture" }
            + (report.recoveredJournal ? ["Recovered an interrupted operation from the journal"] : [])
    }
}

// MARK: - Transport / info bar

private struct TransportBar: View {
    @Environment(WorkspaceModel.self) private var model

    var body: some View {
        HStack(spacing: 14) {
            Button { model.chooseProject() } label: {
                Label(model.projectRoot?.lastPathComponent ?? "Open Project…", systemImage: "folder")
                    .lineLimit(1)
            }
            .buttonStyle(.borderless)
            .help(model.projectRoot?.path ?? "Choose a project folder (⌘O)")

            if model.hasProject {
                Text("Scene 1 › take_01 · \(model.frameCount) \(model.frameCount == 1 ? "frame" : "frames")")
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(Theme.secondaryText)
                    .lineLimit(1)
                SelectionInfo()
            }

            Spacer(minLength: 8)

            HStack(spacing: 2) {
                Button { model.zoomTimelineOut() } label: { Image(systemName: "minus.magnifyingglass") }
                    .disabled(!model.canZoomTimelineOut)
                    .help("Zoom Timeline Out (⌘−)")
                Button { model.zoomTimelineIn() } label: { Image(systemName: "plus.magnifyingglass") }
                    .disabled(!model.canZoomTimelineIn)
                    .help("Zoom Timeline In (⌘+)")
            }
            .buttonStyle(.borderless)
            .foregroundStyle(Theme.secondaryText)
            .disabled(!model.hasProject)

            Button { model.capture() } label: {
                HStack(spacing: 8) {
                    if model.isCapturing { ProgressView().controlSize(.small) }
                    else { Circle().fill(Theme.live).frame(width: 9, height: 9) }
                    Text("Capture").font(.system(size: 13, weight: .semibold))
                    Text("↩").font(.system(size: 11)).foregroundStyle(Theme.secondaryText)
                }
                .padding(.horizontal, 12).padding(.vertical, 4)
            }
            .buttonStyle(.bordered)
            .disabled(!model.canCapture)
            .help(model.hasProject ? "Capture a frame (↩)" : "Open a project first")
        }
        .padding(.horizontal, 14)
        .frame(height: 40)
        .background(Theme.chrome)
    }
}

/// "frame_0007.heic · 4032×3024 · 3.1 MB" for the shown frame.
private struct SelectionInfo: View {
    @Environment(WorkspaceModel.self) private var model

    var body: some View {
        if case .frame(let index) = model.canvasMode, let record = model.record(at: index), let key = model.key(at: index) {
            Text(describe(record, url: key.url))
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(.white.opacity(0.8))
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }

    private func describe(_ record: FrameRecord, url: URL) -> String {
        var parts = [record.fileName]
        if let dimensions = record.dimensions { parts.append(dimensions.description) }
        if let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize {
            parts.append(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file))
        }
        return parts.joined(separator: " · ")
    }
}

private struct NoProjectStrip: View {
    @Environment(WorkspaceModel.self) private var model

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "film.stack").font(.system(size: 18, weight: .light))
            VStack(alignment: .leading, spacing: 2) {
                Text("No project open").font(.system(size: 12, weight: .semibold))
                Text("Choose a folder for this film. Frames are saved in \(WorkspaceModel.takeRelativePath).")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.secondaryText)
            }
            Button("Open Project…") { model.chooseProject() }
                .controlSize(.small)
        }
        .foregroundStyle(.white.opacity(0.85))
        .frame(maxWidth: .infinity)
        .frame(height: StripMetrics.stripHeight(thumbnailHeight: model.stripThumbnailHeight))
        .background(Theme.strip)
    }
}

// MARK: - Toolbar

private struct SourcePicker: View {
    @Environment(WorkspaceModel.self) private var model

    var body: some View {
        Menu {
            ForEach(model.sources, id: \.id) { source in
                Button { model.select(source) } label: {
                    Label(source.displayName, systemImage: icon(for: source.kind))
                }
            }
        } label: {
            Label(model.selectedSource?.displayName ?? "No Camera", systemImage: icon(for: model.selectedSource?.kind))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Camera source")
    }

    private func icon(for kind: CameraSourceKind?) -> String {
        switch kind {
        case .companion?: "iphone"
        case .continuity?: "iphone.and.arrow.forward"
        case .mock?: "photo.stack"
        case nil: "camera"
        }
    }
}

struct ConnectionChip: View {
    let state: CameraConnectionState

    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(text).font(.system(size: 11, weight: .medium))
        }
        .padding(.horizontal, 9).padding(.vertical, 4)
        .background(Color.white.opacity(0.06), in: Capsule())
        .help("Camera connection")
    }

    private var text: String {
        switch state {
        case .connected(let detail): "Connected · \(detail)"
        case .connecting: "Connecting…"
        case .reconnecting: "Reconnecting…"
        case .disconnected: "Disconnected"
        case .failed: "Connection failed"
        }
    }

    private var color: Color {
        switch state {
        case .connected: .green
        case .connecting, .reconnecting: .yellow
        case .disconnected: .gray
        case .failed: .red
        }
    }
}

// MARK: - Preview layer host

/// Hosts a camera source's preview layer, keeping it sized to the view.
struct PreviewLayerView: NSViewRepresentable {
    let layer: CALayer

    func makeNSView(context: Context) -> HostView {
        let view = HostView()
        view.host(layer)
        return view
    }

    func updateNSView(_ view: HostView, context: Context) { view.host(layer) }

    final class HostView: NSView {
        private var hosted: CALayer?

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            layer?.backgroundColor = .clear
        }

        required init?(coder: NSCoder) { fatalError() }

        func host(_ sublayer: CALayer) {
            guard hosted !== sublayer else { return }
            hosted?.removeFromSuperlayer()
            hosted = sublayer
            layer?.addSublayer(sublayer)
            needsLayout = true
        }

        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            hosted?.frame = bounds
            CATransaction.commit()
        }
    }
}

