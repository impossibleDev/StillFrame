import Foundation
import QuartzCore
@_exported import LinkProtocol

// Contract every camera source implements. Concrete sources:
//   - MockCameraSource       folder of images, or a synthesised test pattern; can inject faults
//   - ContinuityCameraSource AVFoundation Continuity Camera device on macOS (mode-level locks only)
//   - CompanionCameraSource  the Stillframe Camera iOS app over LinkTransport (full manual control)
// `CameraSourceRegistry` lists all of them and publishes changes.

public enum CameraSourceKind: String, Codable, Sendable {
    case mock, continuity, companion
}

public enum CameraConnectionState: Sendable, Equatable {
    case disconnected
    case connecting
    /// `detail` e.g. "USB", "Wi-Fi", "Continuity", "Mock".
    case connected(detail: String)
    case reconnecting(attempt: Int)
    case failed(String)

    public var isConnected: Bool { if case .connected = self { true } else { false } }
}

/// A full-resolution still, already fully received and checksum-verified, held in memory
/// until ProjectStore writes it atomically.
public struct CapturedPhoto: Sendable {
    public var id: UUID
    public var format: StillFormat
    public var data: Data
    public var dimensions: PixelSize
    public var capturedAt: Date
    public var settings: CameraSettings
    public init(id: UUID, format: StillFormat, data: Data, dimensions: PixelSize,
                capturedAt: Date, settings: CameraSettings) {
        self.id = id; self.format = format; self.data = data; self.dimensions = dimensions
        self.capturedAt = capturedAt; self.settings = settings
    }
}

public enum CameraError: Error, Sendable, Equatable, LocalizedError {
    case notConnected
    case permissionDenied
    case unsupported(String)
    case captureFailed(String)
    case timeout

    public var errorDescription: String? {
        switch self {
        case .notConnected: "The camera is not connected."
        case .permissionDenied: "Camera access was denied. Allow it in System Settings › Privacy & Security › Camera."
        case .unsupported(let s): "Not supported by this camera: \(s)"
        case .captureFailed(let s): "Capture failed: \(s)"
        case .timeout: "The camera did not respond in time."
        }
    }
}

/// All members are main-actor; heavy work happens inside the source on its own queues.
/// Sources are `@Observable` classes so SwiftUI can bind to `connectionState`, `capabilities`
/// and `settings` directly.
@MainActor
public protocol CameraSource: AnyObject {
    var id: String { get }
    var displayName: String { get }
    var kind: CameraSourceKind { get }
    var connectionState: CameraConnectionState { get }
    var capabilities: CameraCapabilities { get }
    var settings: CameraSettings { get }
    /// Latest runtime probe, once connected.
    var capabilityReport: CapabilityReport? { get }

    /// Begin the session and live preview. Safe to call repeatedly.
    func start() async throws
    func stop() async

    /// A layer that shows the live preview, sized by its superlayer (the caller sets frame /
    /// autoresizing). Created once per source; stays valid across reconnects.
    var previewLayer: CALayer { get }

    /// Capture at full native resolution (independent of preview resolution).
    func capturePhoto(format: StillFormat) async throws -> CapturedPhoto

    /// Apply manual values / locks. Returns the properties that could not be applied, with reasons.
    @discardableResult
    func apply(_ request: CameraControlRequest) async throws -> [String: String]
}
