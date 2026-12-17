@preconcurrency import AVFoundation
import Foundation
import LinkTransport
import Observation

/// Lists every camera source and keeps the list current as devices come and go.
/// Order: companion cameras, then Continuity cameras, then the mock source (always present).
///
/// Source instances are stable: a camera that disappears and returns gets the same object back,
/// and a source that is in use (not `.disconnected`) stays listed while it reconnects.
@MainActor
@Observable
public final class CameraSourceRegistry {
    public private(set) var sources: [any CameraSource] = []
    public let mock: MockCameraSource
    /// Also list built-in / desk cameras as Continuity sources (development only).
    public let includeBuiltIn: Bool
    public private(set) var isRunning = false

    @ObservationIgnored private let browser: LinkBrowser
    @ObservationIgnored private var companions: [String: CompanionCameraSource] = [:]
    @ObservationIgnored private var discoveredCameraIDs: [String] = []
    @ObservationIgnored private var continuity: [String: ContinuityCameraSource] = [:]
    @ObservationIgnored private var continuityOrder: [String] = []
    @ObservationIgnored private var discoverySession: AVCaptureDevice.DiscoverySession?
    @ObservationIgnored private var browseTask: Task<Void, Never>?
    @ObservationIgnored private var pruneTask: Task<Void, Never>?
    @ObservationIgnored private nonisolated(unsafe) var observers: [NSObjectProtocol] = []

    public init(mockFolder: URL? = nil, includeBuiltIn: Bool = false) {
        mock = MockCameraSource(folder: mockFolder)
        self.includeBuiltIn = includeBuiltIn
        browser = LinkBrowser()
        rebuild()
    }

    deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
    }

    public func source(withID id: String) -> (any CameraSource)? {
        sources.first { $0.id == id }
    }

    /// Starts discovery: companion cameras over USB and Bonjour, Continuity devices via AVFoundation.
    public func start() {
        guard !isRunning else { return }
        isRunning = true

        browseTask = Task { [weak self, browser] in
            for await cameras in browser.cameras {
                guard let self, !Task.isCancelled else { return }
                self.updateCompanions(cameras)
            }
        }
        browser.start()

        discoverySession = ContinuityCameraSource.makeDiscoverySession(includeBuiltIn: includeBuiltIn)
        let center = NotificationCenter.default
        for name in [AVCaptureDevice.wasConnectedNotification, AVCaptureDevice.wasDisconnectedNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshContinuity() }
            })
        }
        refreshContinuity()

        // Sources kept while in use are dropped once they are stopped and their device is gone.
        pruneTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                self?.rebuild()
            }
        }
    }

    public func stop() {
        guard isRunning else { return }
        isRunning = false
        browseTask?.cancel()
        browseTask = nil
        pruneTask?.cancel()
        pruneTask = nil
        browser.stop()
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
        discoverySession = nil
    }

    // MARK: Companion

    private func updateCompanions(_ cameras: [DiscoveredCamera]) {
        discoveredCameraIDs = cameras.map(\.id)
        let listed = Set(discoveredCameraIDs)
        for camera in cameras {
            if let existing = companions[camera.id] {
                existing.updateDiscovery(camera)
            } else {
                companions[camera.id] = CompanionCameraSource(camera: camera, browser: browser)
            }
        }
        for (id, source) in companions where !listed.contains(id) {
            source.updateDiscovery(nil)
        }
        rebuild()
    }

    // MARK: Continuity

    private func refreshContinuity() {
        guard let discoverySession else { return }
        let devices = discoverySession.devices.filter {
            ContinuityCameraSource.isOffered($0, includeBuiltIn: includeBuiltIn)
        }
        continuityOrder = devices.map(\.uniqueID)
        for device in devices where continuity[device.uniqueID] == nil {
            continuity[device.uniqueID] = ContinuityCameraSource(device: device)
        }
        rebuild()
    }

    // MARK: List

    private func rebuild() {
        let listedCompanions = Set(discoveredCameraIDs)
        // Forget idle sources whose device is gone; keep in-use ones (they are reconnecting).
        for (id, source) in companions where !listedCompanions.contains(id) && source.connectionState == .disconnected {
            companions[id] = nil
        }
        let listedContinuity = Set(continuityOrder)
        for (id, source) in continuity where !listedContinuity.contains(id) && source.connectionState == .disconnected {
            continuity[id] = nil
        }

        var list: [any CameraSource] = []
        let companionIDs = discoveredCameraIDs + companions.keys.filter { !listedCompanions.contains($0) }.sorted()
        list += companionIDs.compactMap { companions[$0] }
        let continuityIDs = continuityOrder + continuity.keys.filter { !listedContinuity.contains($0) }.sorted()
        list += continuityIDs.compactMap { continuity[$0] }
        list.append(mock)

        if list.map(\.id) != sources.map(\.id) { sources = list }
    }
}
