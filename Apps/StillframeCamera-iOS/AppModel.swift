@preconcurrency import AVFoundation
import Observation
import SwiftUI
import LinkProtocol

/// Wires camera, encoder, pending store and link together, and follows the app lifecycle:
/// everything runs while the app is active; on background the camera and listener stop cleanly
/// (pending captures stay on disk) and resume on return to the foreground.
@MainActor @Observable
final class AppModel {
    enum Permission: Equatable { case unknown, authorized, denied }

    private(set) var permission: Permission = .unknown
    private(set) var cameraState: CameraController.State = .idle
    private(set) var cameraSummary: String?
    var isDimmed = false

    @ObservationIgnored let identity: DeviceIdentity
    @ObservationIgnored let camera: CameraController
    @ObservationIgnored let encoder: PreviewEncoder
    @ObservationIgnored let store: PendingCaptureStore
    let link: LinkSession

    @ObservationIgnored private var isActive = false

    init() {
        let identity = DeviceIdentity.current()
        let camera = CameraController(identity: identity)
        let encoder = PreviewEncoder()
        let store = PendingCaptureStore()
        self.identity = identity
        self.camera = camera
        self.encoder = encoder
        self.store = store
        self.link = LinkSession(camera: camera, encoder: encoder, store: store, identity: identity)

        camera.onVideoSample = { [encoder] sample in encoder.encode(sample) }
        camera.onStateChange = { [weak self] state in
            Task { @MainActor in self?.cameraState = state }
        }
        camera.onConfigured = { [weak self] report in
            Task { @MainActor in
                guard let self else { return }
                self.cameraSummary = Self.summary(of: report.capabilities)
                self.link.cameraConfigured(report)
            }
        }
    }

    func scenePhaseChanged(_ phase: ScenePhase) {
        switch phase {
        case .active: becomeActive()
        case .background: enterBackground()
        case .inactive: break
        @unknown default: break
        }
    }

    private func becomeActive() {
        guard !isActive else { return }
        isActive = true
        UIApplication.shared.isIdleTimerDisabled = true
        link.start()
        Task { await startCameraIfPermitted() }
    }

    private func enterBackground() {
        guard isActive else { return }
        isActive = false
        UIApplication.shared.isIdleTimerDisabled = false
        camera.stop()
        link.stop()
    }

    private func startCameraIfPermitted() async {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            permission = .authorized
        case .notDetermined:
            let granted = await AVCaptureDevice.requestAccess(for: .video)
            permission = granted ? .authorized : .denied
        default:
            permission = .denied
        }
        if permission == .authorized && isActive {
            camera.start()
        }
    }

    func openSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) {
            UIApplication.shared.open(url)
        }
    }

    private static func summary(of caps: CameraCapabilities) -> String {
        var parts: [String] = []
        if let max = caps.maxPhotoDimensions {
            parts.append(String(format: "%.0f MP (%@)", max.megapixels, max.description))
        }
        parts.append(caps.supportedStillFormats.map { $0.rawValue.uppercased() }.joined(separator: " / "))
        return parts.joined(separator: " · ")
    }
}
