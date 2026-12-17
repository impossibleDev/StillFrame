@preconcurrency import AVFoundation
import SwiftUI
import UIKit
import LinkTransport

struct RootView: View {
    @Bindable var model: AppModel

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            switch model.permission {
            case .denied:
                PermissionDeniedView(openSettings: model.openSettings)
            case .unknown:
                ProgressView().tint(.white)
            case .authorized:
                CameraPreview(session: model.camera.session, camera: model.camera, isHidden: model.isDimmed)
                    .ignoresSafeArea()
                StatusOverlay(model: model)
            }
            if model.isDimmed {
                DimOverlay { model.isDimmed = false }
            }
        }
        .animation(.easeInOut(duration: 0.2), value: model.isDimmed)
    }
}

// MARK: - Status overlay

private struct StatusOverlay: View {
    @Bindable var model: AppModel

    var body: some View {
        VStack {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 6) {
                    Label(linkText, systemImage: linkIcon)
                        .font(.headline)
                    if let summary = model.cameraSummary {
                        Text(summary).font(.caption).foregroundStyle(.secondary)
                    }
                    if let camera = cameraText {
                        Label(camera, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption).foregroundStyle(.yellow)
                    }
                    if model.link.pendingCount > 0 {
                        Label("\(model.link.pendingCount) photo\(model.link.pendingCount == 1 ? "" : "s") waiting to upload",
                              systemImage: "arrow.up.circle")
                            .font(.caption)
                    }
                    if let event = model.link.lastEvent {
                        Text(event).font(.caption2).foregroundStyle(.secondary)
                    }
                }
                .padding(12)
                .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 12))
                Spacer()
            }
            Spacer()
            HStack {
                Spacer()
                Button {
                    model.isDimmed = true
                } label: {
                    Label("Dim screen", systemImage: "moon.fill")
                        .font(.title3.weight(.semibold))
                        .padding(.horizontal, 22)
                        .padding(.vertical, 14)
                }
                .buttonStyle(.borderedProminent)
                .tint(.white.opacity(0.18))
                .accessibilityHint("Turns the screen black while the camera keeps running. Tap anywhere to wake.")
            }
        }
        .padding(20)
        .foregroundStyle(.white)
    }

    private var linkText: String {
        switch model.link.status {
        case .stopped: "Paused"
        case .waiting: "Waiting for Mac…"
        case .connected(let name, let transport): "Connected to \(name) via \(transport == .usb ? "USB" : "Wi-Fi")"
        case .failed(let reason): reason
        }
    }

    private var linkIcon: String {
        switch model.link.status {
        case .stopped: "pause.circle"
        case .waiting: "antenna.radiowaves.left.and.right"
        case .connected(_, let transport): transport == .usb ? "cable.connector" : "wifi"
        case .failed: "xmark.octagon"
        }
    }

    private var cameraText: String? {
        switch model.cameraState {
        case .idle, .running: nil
        case .interrupted(let reason): reason
        case .failed(let reason): reason
        }
    }
}

// MARK: - Dim overlay

private struct DimOverlay: View {
    let wake: () -> Void

    var body: some View {
        Color.black
            .ignoresSafeArea()
            .overlay(alignment: .bottom) {
                Text("Camera running · tap to wake")
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.12))
                    .padding(.bottom, 12)
            }
            .contentShape(Rectangle())
            .onTapGesture(perform: wake)
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel("Screen dimmed. Tap to wake.")
    }
}

// MARK: - Permission

private struct PermissionDeniedView: View {
    let openSettings: () -> Void

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "camera.fill").font(.system(size: 44))
            Text("Camera access is off").font(.title2.weight(.semibold))
            Text("Stillframe Camera needs the camera to send the live preview and full-resolution frames to Stillframe on your Mac. Turn on Camera for Stillframe Camera in Settings.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 460)
            Button("Open Settings", action: openSettings)
                .buttonStyle(.borderedProminent)
        }
        .padding(32)
        .foregroundStyle(.white)
    }
}

// MARK: - Preview

/// On-phone preview. Rotated to stay level with the horizon as the phone turns; this affects
/// only what the phone shows, never the stream or the photos.
struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession
    let camera: CameraController
    let isHidden: Bool

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.previewLayer.session = session
        view.previewLayer.videoGravity = .resizeAspect
        view.camera = camera
        return view
    }

    func updateUIView(_ view: PreviewView, context: Context) {
        // Hidden while dimmed, to save power; the session keeps running.
        view.previewLayer.isHidden = isHidden
        view.attachRotationCoordinatorIfNeeded()
    }
}

final class PreviewView: UIView {
    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }

    var camera: CameraController?
    private var coordinator: AVCaptureDevice.RotationCoordinator?
    private var observation: NSKeyValueObservation?
    private var retryTimer: Timer?

    override func didMoveToWindow() {
        super.didMoveToWindow()
        attachRotationCoordinatorIfNeeded()
    }

    /// The device exists only once the camera has configured; retry briefly until then.
    func attachRotationCoordinatorIfNeeded() {
        guard coordinator == nil, window != nil else { return }
        guard let device = camera?.videoDevice else {
            guard retryTimer == nil else { return }
            retryTimer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.attachRotationCoordinatorIfNeeded() }
            }
            return
        }
        retryTimer?.invalidate()
        retryTimer = nil
        let coordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: previewLayer)
        self.coordinator = coordinator
        apply(coordinator.videoRotationAngleForHorizonLevelPreview)
        observation = coordinator.observe(\.videoRotationAngleForHorizonLevelPreview, options: [.new]) { [weak self] coordinator, _ in
            let angle = coordinator.videoRotationAngleForHorizonLevelPreview
            Task { @MainActor in self?.apply(angle) }
        }
    }

    private func apply(_ angle: CGFloat) {
        guard let connection = previewLayer.connection, connection.isVideoRotationAngleSupported(angle) else { return }
        connection.videoRotationAngle = angle
    }
}
