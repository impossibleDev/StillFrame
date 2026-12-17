import AppKit
import CameraKit
import SwiftUI

struct CaptureWindow: View {
    @Environment(CaptureModel.self) private var model

    var body: some View {
        VStack(spacing: 0) {
            CameraCanvas()
            Divider().overlay(Theme.hairline)
            CaptureBar()
        }
        .background(Theme.chrome)
        .toolbar {
            ToolbarItem(placement: .navigation) { SourcePicker() }
            ToolbarItem(placement: .primaryAction) {
                if let source = model.selectedSource { ConnectionChip(state: source.connectionState) }
            }
        }
        .onAppear { model.startSelected() }
    }
}

enum Theme {
    static let chrome = Color(nsColor: NSColor(calibratedWhite: 0.11, alpha: 1))
    static let canvas = Color(nsColor: NSColor(calibratedWhite: 0.06, alpha: 1))
    static let hairline = Color.white.opacity(0.08)
    static let live = Color(red: 0.94, green: 0.27, blue: 0.27)
    static let reference = Color(red: 0.35, green: 0.62, blue: 1.0)
    static let secondaryText = Color.white.opacity(0.55)
}

// MARK: - Canvas

private struct CameraCanvas: View {
    @Environment(CaptureModel.self) private var model

    var body: some View {
        ZStack {
            Theme.canvas
            if let source = model.selectedSource {
                PreviewLayerView(layer: source.previewLayer)
                    .opacity(model.canvasMode == .live ? 1 : 0)
                    .id(source.id)
            }
            if model.canvasMode == .reference, let capture = model.lastCapture {
                Image(nsImage: capture.image)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
            }
            if model.selectedSource?.connectionState.isConnected != true {
                DisconnectedPlaceholder()
            }
        }
        .overlay(alignment: .topLeading) { ModeBadge().padding(14) }
        .overlay(alignment: .bottom) { StatusToast().padding(.bottom, 16) }
        .clipped()
    }
}

private struct ModeBadge: View {
    @Environment(CaptureModel.self) private var model

    var body: some View {
        HStack(spacing: 8) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(label).font(.system(size: 11, weight: .semibold)).tracking(1.2)
            if model.canvasMode == .reference {
                Button("Back to Live") { model.showLive() }
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Theme.secondaryText)
                    .help("Return to live preview (L)")
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(.black.opacity(0.55), in: Capsule())
        .foregroundStyle(.white)
    }

    private var label: String {
        switch model.canvasMode {
        case .live: "LIVE"
        case .reference: "FRAME \(model.lastCapture.map { String(format: "%04d", $0.frameNumber) } ?? "")"
        }
    }

    private var color: Color { model.canvasMode == .live ? Theme.live : Theme.reference }
}

private struct DisconnectedPlaceholder: View {
    @Environment(CaptureModel.self) private var model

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
    @Environment(CaptureModel.self) private var model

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

// MARK: - Bottom bar

private struct CaptureBar: View {
    @Environment(CaptureModel.self) private var model

    var body: some View {
        HStack(spacing: 16) {
            Button { model.chooseFolder() } label: {
                Label(model.folder?.lastPathComponent ?? "Choose Capture Folder…", systemImage: "folder")
                    .lineLimit(1)
            }
            .buttonStyle(.borderless)
            .help(model.folder?.path ?? "Choose where frames are saved")

            if let capture = model.lastCapture {
                Text("\(capture.url.lastPathComponent) · \(capture.dimensions.description) · \(ByteCountFormatter.string(fromByteCount: Int64(capture.byteCount), countStyle: .file))")
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(Theme.secondaryText)
            }

            Spacer()

            Button { model.capture() } label: {
                HStack(spacing: 8) {
                    if model.isCapturing { ProgressView().controlSize(.small) }
                    else { Circle().fill(Theme.live).frame(width: 9, height: 9) }
                    Text("Capture").font(.system(size: 13, weight: .semibold))
                    Text("↩").font(.system(size: 11)).foregroundStyle(Theme.secondaryText)
                }
                .padding(.horizontal, 14).padding(.vertical, 6)
            }
            .buttonStyle(.bordered)
            .disabled(!model.canCapture)
        }
        .padding(.horizontal, 16)
        .frame(height: 48)
        .background(Theme.chrome)
    }
}

// MARK: - Toolbar

private struct SourcePicker: View {
    @Environment(CaptureModel.self) private var model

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
