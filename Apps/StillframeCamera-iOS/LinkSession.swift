import Foundation
import Observation
import UIKit
import LinkProtocol
import LinkTransport

/// The phone's side of the Mac link: listens with `LinkServer`, serves one Mac at a time
/// (a new connection replaces the old one), runs the handshake, heartbeat and device status,
/// and drives the capture transaction (plan §4).
///
/// On connect: Hello → capabilities → settings → device status, then the video stream and any
/// pending captures. Captures stay on disk until the Mac acknowledges them; every pending capture
/// is re-sent after a reconnect, and again if the Mac reports a checksum mismatch.
@MainActor @Observable
final class LinkSession {
    enum Status: Equatable {
        case stopped
        case waiting
        case connected(name: String, transport: LinkTransportKind)
        case failed(String)
    }

    private(set) var status: Status = .stopped
    private(set) var pendingCount = 0
    private(set) var lastEvent: String?

    @ObservationIgnored private let camera: CameraController
    @ObservationIgnored private let encoder: PreviewEncoder
    @ObservationIgnored private let store: PendingCaptureStore
    @ObservationIgnored private let identity: DeviceIdentity
    @ObservationIgnored let outbox = Outbox()

    @ObservationIgnored private var server: LinkServer?
    @ObservationIgnored private var acceptTask: Task<Void, Never>?
    @ObservationIgnored private var current: (any LinkConnection)?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var connectionTasks: [Task<Void, Never>] = []
    @ObservationIgnored private var timers: [Timer] = []
    @ObservationIgnored private var statusObservers: [NSObjectProtocol] = []
    @ObservationIgnored private var lastStatus: DeviceStatus?
    @ObservationIgnored private var macName: String?

    init(camera: CameraController, encoder: PreviewEncoder, store: PendingCaptureStore, identity: DeviceIdentity) {
        self.camera = camera
        self.encoder = encoder
        self.store = store
        self.identity = identity
        pendingCount = store.count

        let outbox = outbox
        encoder.onFormat = { format in outbox.enqueueVideo(.videoFormat(format)) }
        encoder.onFrame = { frame in outbox.enqueueVideo(.videoFrame(frame)) }
        outbox.onKeyframeNeeded = { [weak encoder] in encoder?.requestKeyframe() }
        camera.onSettings = { settings in outbox.enqueueControl(.settings(settings)) }
    }

    var serviceName: String { "Stillframe Camera – \(identity.marketingName)" }

    // MARK: - Lifecycle

    func start() {
        guard server == nil else { return }
        let server = LinkServer(serviceName: serviceName)
        do {
            try server.start()
        } catch {
            status = .failed("Cannot listen for the Mac: \(error)")
            return
        }
        self.server = server
        status = .waiting
        acceptTask = Task { [weak self] in
            for await connection in server.connections {
                self?.adopt(connection)
            }
        }
        startTimers()
    }

    func stop() {
        acceptTask?.cancel()
        acceptTask = nil
        server?.stop()
        server = nil
        if let current { drop(current, reason: nil) }
        timers.forEach { $0.invalidate() }
        timers = []
        statusObservers.forEach { NotificationCenter.default.removeObserver($0) }
        statusObservers = []
        status = .stopped
    }

    /// The camera finished configuring after a Mac was already connected: send the real report.
    func cameraConfigured(_ report: CapabilityReport) {
        guard current != nil else { return }
        outbox.enqueueControl(.capabilities(report))
    }

    // MARK: - Connections

    private func adopt(_ connection: any LinkConnection) {
        if let old = current {
            drop(old, reason: "Replaced by a new connection")
        }
        current = connection
        let hello = Hello(role: .camera, deviceName: identity.name, deviceModel: identity.model,
                          osVersion: identity.osVersion, appVersion: identity.appVersion)
        let gen = outbox.reset(open: true, initial: [.hello(hello)])
        generation = gen
        status = .connected(name: connection.remoteName, transport: connection.transport)
        lastEvent = nil

        let outbox = outbox
        let id = connection.id
        let onSendError: @Sendable (String) async -> Void = { [weak self] error in
            await self?.connectionEnded(id, reason: "Send failed: \(error)")
        }
        connectionTasks = [
            Task { [weak self] in
                for await state in connection.states {
                    switch state {
                    case .failed(let reason): self?.connectionEnded(id, reason: reason)
                    case .closed: self?.connectionEnded(id, reason: nil)
                    case .connecting, .ready: break
                    }
                }
            },
            Task { [weak self] in
                for await message in connection.messages {
                    self?.handle(message, from: id)
                }
                self?.connectionEnded(id, reason: nil)
            },
            Task.detached {
                await Self.runWriter(connection: connection, outbox: outbox, generation: gen, onError: onSendError)
            },
            Task { [weak self] in
                guard let self else { return }
                let report = await self.camera.capabilityReport()
                let settings = await self.camera.currentSettings()
                let deviceStatus = DeviceInfo.status()
                self.lastStatus = deviceStatus
                outbox.completeHandshake(generation: gen, with: [
                    .capabilities(report), .settings(settings), .deviceStatus(deviceStatus),
                ])
                guard self.current?.id == id else { return }
                self.encoder.restartStream()
                self.encoder.setEnabled(true)
                for pending in self.store.all() {
                    outbox.enqueueTransfer(pending)
                }
            },
        ]
        connection.start()
    }

    /// Sends whatever the outbox hands out, in order, until the generation ends or a send fails.
    private nonisolated static func runWriter(
        connection: any LinkConnection, outbox: Outbox, generation: Int,
        onError: @escaping @Sendable (String) async -> Void
    ) async {
        while let item = await outbox.next(generation: generation) {
            do {
                switch item {
                case .message(let message):
                    try await connection.send(message)
                case .transfer(let transfer):
                    let message: LinkMessage?
                    do {
                        message = try transfer.nextMessage()
                    } catch {
                        // File unreadable: give up on this transfer for this connection.
                        outbox.finishTransfer(transfer, generation: generation)
                        outbox.enqueueControl(.captureFailed(CaptureFailed(id: transfer.id, reason: "Cannot read pending photo: \(error.localizedDescription)")))
                        continue
                    }
                    if let message { try await connection.send(message) }
                    if message == nil || transfer.isFinished {
                        outbox.finishTransfer(transfer, generation: generation)
                    }
                }
            } catch {
                await onError(String(describing: error))
                return
            }
        }
    }

    private func connectionEnded(_ id: UUID, reason: String?) {
        guard let current, current.id == id else { return }
        drop(current, reason: reason)
        status = server == nil ? .stopped : .waiting
    }

    private func drop(_ connection: any LinkConnection, reason: String?) {
        if current?.id == connection.id {
            current = nil
            encoder.setEnabled(false)
            outbox.reset(open: false)
            connectionTasks.forEach { $0.cancel() }
            connectionTasks = []
            macName = nil
        }
        connection.close()
        if let reason { lastEvent = reason }
    }

    // MARK: - Incoming

    private func handle(_ message: LinkMessage, from id: UUID) {
        guard current?.id == id else { return }
        switch message {
        case .hello(let hello):
            macName = hello.deviceName
            if let current { status = .connected(name: hello.deviceName, transport: current.transport) }
            if hello.protocolVersion != linkProtocolVersion {
                lastEvent = "Mac speaks protocol v\(hello.protocolVersion), this app v\(linkProtocolVersion)"
            }
        case .captureRequest(let request):
            capture(request)
        case .setControls(let request):
            let outbox = outbox
            Task {
                let result = await camera.apply(request)
                outbox.enqueueControl(.controlResult(result))
                outbox.enqueueControl(.settings(result.settings))
            }
        case .photoAck(let ack):
            if ack.accepted {
                store.remove(ack.id)
                pendingCount = store.count
            } else if let pending = store.get(ack.id) {
                lastEvent = "Mac rejected a photo (checksum); re-sending"
                outbox.enqueueTransfer(pending)
            }
        case .heartbeat, .deviceStatus, .settings, .capabilities, .controlResult:
            break
        case .photoHeader, .photoChunk, .captureFailed, .videoFormat, .videoFrame:
            break   // camera → Mac only
        }
    }

    private func capture(_ request: CaptureRequest) {
        // A retried request for a capture we still hold: just send it again, don't re-shoot.
        if let existing = store.get(request.id) {
            outbox.enqueueTransfer(existing)
            return
        }
        let camera = camera
        let store = store
        let outbox = outbox
        Task {
            do {
                let still = try await camera.capture(request)
                let pending = try await Task.detached(priority: .userInitiated) { try store.save(still) }.value
                self.pendingCount = store.count
                outbox.enqueueTransfer(pending)
            } catch {
                self.lastEvent = error.localizedDescription
                outbox.enqueueControl(.captureFailed(CaptureFailed(id: request.id, reason: error.localizedDescription)))
            }
        }
    }

    // MARK: - Heartbeat and device status

    private func startTimers() {
        guard timers.isEmpty else { return }
        let heartbeat = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.sendHeartbeat() }
        }
        let status = Timer(timeInterval: 5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.sendDeviceStatus(force: true) }
        }
        for timer in [heartbeat, status] {
            timer.tolerance = 0.05
            RunLoop.main.add(timer, forMode: .common)
        }
        timers = [heartbeat, status]

        UIDevice.current.isBatteryMonitoringEnabled = true
        let center = NotificationCenter.default
        let names: [Notification.Name] = [
            UIDevice.batteryLevelDidChangeNotification,
            UIDevice.batteryStateDidChangeNotification,
            ProcessInfo.thermalStateDidChangeNotification,
        ]
        statusObservers = names.map { name in
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.sendDeviceStatus(force: false) }
            }
        }
    }

    private func sendHeartbeat() {
        guard current != nil else { return }
        outbox.enqueueControl(.heartbeat(Heartbeat()))
    }

    private func sendDeviceStatus(force: Bool) {
        let status = DeviceInfo.status()
        guard current != nil, force || status != lastStatus else { return }
        lastStatus = status
        outbox.enqueueControl(.deviceStatus(status))
    }
}
