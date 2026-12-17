import Foundation
import LinkTransport
import Observation
import QuartzCore

/// The Stillframe Camera iOS app, reached over LinkTransport (USB via usbmuxd, or Wi-Fi).
/// Full manual control: whatever the phone reports in its `CapabilityReport`.
///
/// Reliability rules (PHASE0_PLAN §4):
/// - The link counts as alive while any message arrives (heartbeats every 500 ms; a large photo
///   transfer can delay heartbeats on the same stream, so photo chunks and video count too).
///   After `heartbeatTimeout` (2 s) of silence the state shows `.reconnecting`; after
///   `deadLinkTimeout` the connection is dropped and re-opened with backoff while the camera
///   is still discovered.
/// - A capture is never half-taken: a photo is returned only once its byte count and SHA-256
///   match the header, and then it is acknowledged. On a mismatch the Mac sends
///   `PhotoAck(accepted: false)` and the phone re-sends; after `maxChecksumFailures` the
///   capture fails.
/// - The phone keeps every photo until acknowledged and re-sends it after a reconnect. A
///   re-sent photo that no pending `capturePhoto` call is waiting for (it timed out, or the app
///   stopped the source) is published on `orphanedPhotos`, never dropped.
@MainActor
@Observable
public final class CompanionCameraSource: CameraSource {
    struct Timing: Sendable {
        var captureTimeout: Duration = .seconds(20)
        var applyTimeout: Duration = .seconds(5)
        var connectTimeout: Duration = .seconds(10)
        var heartbeatInterval: Duration = .milliseconds(500)
        var heartbeatTimeout: Duration = .seconds(2)
        var deadLinkTimeout: Duration = .seconds(6)
        var watchdogInterval: Duration = .milliseconds(250)
        var backoffBase: Duration = .milliseconds(250)
        var backoffMax: Duration = .seconds(5)
        var maxChecksumFailures = 3
        static let standard = Timing()
    }

    public let id: String
    public private(set) var displayName: String
    public let kind: CameraSourceKind = .companion
    public private(set) var camera: DiscoveredCamera

    public private(set) var connectionState: CameraConnectionState = .disconnected
    public private(set) var capabilities: CameraCapabilities = .none
    public private(set) var settings = CameraSettings()
    public private(set) var capabilityReport: CapabilityReport?
    public private(set) var deviceStatus: DeviceStatus?
    public private(set) var transport: LinkTransportKind
    /// The phone's Hello, once received on the current connection.
    public private(set) var remoteHello: Hello?
    /// False while the browser no longer lists this camera; reconnect attempts pause until it returns.
    public private(set) var isDiscovered = true

    /// Photos the phone delivered that no `capturePhoto` call was waiting for. Single consumer.
    public let orphanedPhotos: AsyncStream<CapturedPhoto>

    public var previewLayer: CALayer { preview.layer }

    // MARK: Internals

    @ObservationIgnored let timing: Timing
    @ObservationIgnored private let connectionFactory: @MainActor (DiscoveredCamera) -> any LinkConnection
    @ObservationIgnored private let orphanContinuation: AsyncStream<CapturedPhoto>.Continuation
    @ObservationIgnored let preview = CompanionPreviewRenderer()

    @ObservationIgnored private var isRunning = false
    @ObservationIgnored private var connection: (any LinkConnection)?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var connectionTasks: [Task<Void, Never>] = []
    @ObservationIgnored private var watchdogTask: Task<Void, Never>?
    @ObservationIgnored private var reconnectTask: Task<Void, Never>?
    @ObservationIgnored private var reconnectAttempt = 0
    @ObservationIgnored private var lastInbound = ContinuousClock.now
    @ObservationIgnored private var connectionOpenedAt = ContinuousClock.now
    @ObservationIgnored private var sendChain: Task<Void, Error>?
    @ObservationIgnored private var heartbeatQueued = false
    @ObservationIgnored private var fatalReason: String?

    private struct PendingCapture {
        var continuation: CheckedContinuation<CapturedPhoto, Error>
        var timeout: Task<Void, Never>?
        var checksumFailures = 0
    }

    private struct IncomingPhoto {
        var header: PhotoHeader
        var data: Data
    }

    private struct ApplyWaiter {
        var token: UUID
        var continuation: CheckedContinuation<[String: String], Error>
        var timeout: Task<Void, Never>?
    }

    @ObservationIgnored private var pendingCaptures: [UUID: PendingCapture] = [:]
    @ObservationIgnored private var incoming: [UUID: IncomingPhoto] = [:]
    @ObservationIgnored private var deliveredPhotoIDs: Set<UUID> = []
    @ObservationIgnored private var applyWaiters: [ApplyWaiter] = []
    @ObservationIgnored private var staleControlResults = 0

    /// Statistics, mostly for tests and diagnostics.
    @ObservationIgnored private(set) var checksumFailureCount = 0
    @ObservationIgnored private(set) var connectionCount = 0

    /// Testable core: `connectionFactory` returns a new, not yet started connection to the
    /// camera as currently discovered, each time one is needed.
    init(camera: DiscoveredCamera, timing: Timing = .standard,
         connectionFactory: @escaping @MainActor (DiscoveredCamera) -> any LinkConnection) {
        self.camera = camera
        id = "companion:" + camera.id
        displayName = camera.name
        transport = camera.transport
        self.timing = timing
        self.connectionFactory = connectionFactory
        (orphanedPhotos, orphanContinuation) = AsyncStream.makeStream(of: CapturedPhoto.self,
                                                                      bufferingPolicy: .unbounded)
    }

    deinit {
        orphanContinuation.finish()
    }

    // MARK: Discovery

    /// Called by the registry as the browser's list changes. nil = the camera is no longer listed.
    public func updateDiscovery(_ camera: DiscoveredCamera?) {
        guard let camera else {
            isDiscovered = false
            return
        }
        self.camera = camera
        let wasDiscovered = isDiscovered
        isDiscovered = true
        // Came back while we were waiting for it: retry immediately.
        if !wasDiscovered, isRunning, connection == nil {
            reconnectTask?.cancel()
            reconnectTask = nil
            openConnection()
        }
    }

    // MARK: CameraSource

    public func start() async throws {
        if !isRunning || fatalReason != nil {
            isRunning = true
            fatalReason = nil
            reconnectAttempt = 0
            connectionState = .connecting
            startWatchdog()
            openConnection()
        }
        let deadline = ContinuousClock.now + timing.connectTimeout
        while ContinuousClock.now < deadline {
            if connectionState.isConnected { return }
            if case .failed(let reason) = connectionState { throw CameraError.captureFailed(reason) }
            if !isRunning { throw CameraError.notConnected }
            try await Task.sleep(for: .milliseconds(20))
        }
        // Keeps reconnecting in the background; the UI follows `connectionState`.
        throw CameraError.timeout
    }

    public func stop() async {
        isRunning = false
        watchdogTask?.cancel()
        watchdogTask = nil
        reconnectTask?.cancel()
        reconnectTask = nil
        tearDownConnection()
        // The phone keeps unacknowledged photos and re-sends them on the next connection;
        // they then arrive on `orphanedPhotos`.
        for id in Array(pendingCaptures.keys) { failCapture(id, CameraError.notConnected) }
        connectionState = .disconnected
    }

    public func capturePhoto(format: StillFormat) async throws -> CapturedPhoto {
        guard connectionState.isConnected, connection != nil else { throw CameraError.notConnected }
        if capabilityReport != nil, !capabilities.supportedStillFormats.contains(format) {
            throw CameraError.unsupported("\(format.rawValue) stills")
        }
        let request = CaptureRequest(id: UUID(), format: format, maxDimensions: nil)
        let id = request.id
        return try await withCheckedThrowingContinuation { continuation in
            let timeout = Task { [weak self, timing] in
                try? await Task.sleep(for: timing.captureTimeout)
                guard !Task.isCancelled else { return }
                self?.failCapture(id, CameraError.timeout)
            }
            pendingCaptures[id] = PendingCapture(continuation: continuation, timeout: timeout)
            let send = enqueueSend(.captureRequest(request))
            Task { [weak self] in
                if case .failure = await send.result { self?.failCapture(id, CameraError.notConnected) }
            }
        }
    }

    @discardableResult
    public func apply(_ request: CameraControlRequest) async throws -> [String: String] {
        guard connectionState.isConnected, connection != nil else { throw CameraError.notConnected }
        let token = UUID()
        return try await withCheckedThrowingContinuation { continuation in
            let timeout = Task { [weak self, timing] in
                try? await Task.sleep(for: timing.applyTimeout)
                guard !Task.isCancelled, let self else { return }
                if self.failApply(token, CameraError.timeout) { self.staleControlResults += 1 }
            }
            applyWaiters.append(ApplyWaiter(token: token, continuation: continuation, timeout: timeout))
            let send = enqueueSend(.setControls(request))
            Task { [weak self] in
                if case .failure = await send.result { _ = self?.failApply(token, CameraError.notConnected) }
            }
        }
    }

    // MARK: Connection lifecycle

    private func openConnection() {
        guard isRunning, fatalReason == nil else { return }
        tearDownConnection()
        generation += 1
        let gen = generation
        let conn = connectionFactory(camera)
        connection = conn
        connectionCount += 1
        transport = conn.transport
        connectionOpenedAt = .now
        lastInbound = .now

        connectionTasks.append(Task { [weak self] in
            for await message in conn.messages {
                guard let self, self.generation == gen else { return }
                self.handle(message)
            }
            self?.connectionEnded(gen, reason: "Connection closed")
        })
        connectionTasks.append(Task { [weak self] in
            for await state in conn.states {
                guard let self, self.generation == gen else { return }
                switch state {
                case .ready: self.connectionReady(gen)
                case .failed(let reason): self.connectionEnded(gen, reason: reason); return
                case .closed: self.connectionEnded(gen, reason: "Connection closed"); return
                case .connecting: break
                }
            }
        })
        conn.start()
    }

    private func connectionReady(_ gen: Int) {
        guard gen == generation else { return }
        lastInbound = .now
        let hello = Hello(role: .mac, deviceName: HostInfo.computerName, deviceModel: HostInfo.model,
                          osVersion: HostInfo.osVersion, appVersion: HostInfo.appVersion)
        enqueueSend(.hello(hello))
        connectionTasks.append(Task { [weak self, timing] in
            while !Task.isCancelled {
                try? await Task.sleep(for: timing.heartbeatInterval)
                guard let self, self.generation == gen, !Task.isCancelled else { return }
                self.sendHeartbeat()
            }
        })
    }

    private func sendHeartbeat() {
        guard !heartbeatQueued, connection != nil else { return }
        heartbeatQueued = true
        let send = enqueueSend(.heartbeat(Heartbeat()))
        Task { [weak self] in
            _ = await send.result
            self?.heartbeatQueued = false
        }
    }

    /// The current connection closed, failed, or went silent.
    private func connectionEnded(_ gen: Int, reason: String) {
        guard gen == generation, connection != nil else { return }
        tearDownConnection()
        guard isRunning, fatalReason == nil else { return }
        scheduleReconnect()
    }

    private func tearDownConnection() {
        generation += 1
        connectionTasks.forEach { $0.cancel() }
        connectionTasks.removeAll()
        connection?.close()
        connection = nil
        sendChain = nil
        heartbeatQueued = false
        remoteHello = nil
        // Partial transfers are discarded; the phone re-sends the whole photo after reconnecting.
        incoming.removeAll()
        // A settings change may or may not have reached the phone; let the caller retry.
        for waiter in applyWaiters { waiter.timeout?.cancel(); waiter.continuation.resume(throwing: CameraError.notConnected) }
        applyWaiters.removeAll()
        staleControlResults = 0
        preview.reset()
    }

    private func scheduleReconnect() {
        reconnectAttempt += 1
        connectionState = .reconnecting(attempt: reconnectAttempt)
        let exponent = min(reconnectAttempt - 1, 16)
        let delay = min(timing.backoffBase * (1 << exponent), timing.backoffMax)
        reconnectTask?.cancel()
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled, self.isRunning else { return }
            self.reconnectTask = nil
            // While the browser does not list the camera, wait; `updateDiscovery` resumes.
            if self.isDiscovered { self.openConnection() }
        }
    }

    private func startWatchdog() {
        watchdogTask?.cancel()
        watchdogTask = Task { [weak self, timing] in
            while !Task.isCancelled {
                try? await Task.sleep(for: timing.watchdogInterval)
                guard let self, !Task.isCancelled else { return }
                self.checkLiveness()
            }
        }
    }

    private func checkLiveness() {
        guard isRunning, connection != nil else { return }
        let now = ContinuousClock.now
        if remoteHello == nil {
            // Still handshaking.
            if now - connectionOpenedAt > timing.connectTimeout {
                connectionEnded(generation, reason: "Handshake timed out")
            }
            return
        }
        let silence = now - lastInbound
        if silence > timing.deadLinkTimeout {
            connectionEnded(generation, reason: "No heartbeat")
        } else if silence > timing.heartbeatTimeout, connectionState.isConnected {
            connectionState = .reconnecting(attempt: reconnectAttempt + 1)
        }
    }

    private var connectedDetail: String {
        switch transport {
        case .usb: "USB"
        case .network: "Wi-Fi"
        }
    }

    // MARK: Sending

    /// Sends are chained so messages leave in order.
    @discardableResult
    private func enqueueSend(_ message: LinkMessage) -> Task<Void, Error> {
        let previous = sendChain
        let conn = connection
        let task = Task<Void, Error> {
            _ = await previous?.result
            guard let conn else { throw CameraError.notConnected }
            try await conn.send(message)
        }
        sendChain = task
        return task
    }

    // MARK: Receiving

    private func handle(_ message: LinkMessage) {
        lastInbound = .now
        if remoteHello != nil, case .reconnecting = connectionState {
            // Link came back from a stall without dropping.
            connectionState = .connected(detail: connectedDetail)
        }
        switch message {
        case .hello(let hello):
            guard hello.protocolVersion == linkProtocolVersion else {
                let reason = "Stillframe Camera uses link protocol \(hello.protocolVersion); this Mac uses \(linkProtocolVersion). Update both apps."
                fatalReason = reason
                connectionState = .failed(reason)
                tearDownConnection()
                return
            }
            remoteHello = hello
            displayName = hello.deviceName
            reconnectAttempt = 0
            connectionState = .connected(detail: connectedDetail)
        case .capabilities(let report):
            capabilityReport = report
            capabilities = report.capabilities
        case .settings(let s):
            settings = s
        case .deviceStatus(let status):
            deviceStatus = status
        case .heartbeat:
            break
        case .videoFormat(let format):
            preview.setFormat(format)
        case .videoFrame(let frame):
            preview.enqueue(frame)
        case .photoHeader(let header):
            receiveHeader(header)
        case .photoChunk(let chunk):
            receiveChunk(chunk)
        case .captureFailed(let failure):
            failCapture(failure.id, CameraError.captureFailed(failure.reason))
        case .controlResult(let result):
            settings = result.settings
            if staleControlResults > 0 {
                staleControlResults -= 1
            } else if !applyWaiters.isEmpty {
                let waiter = applyWaiters.removeFirst()
                waiter.timeout?.cancel()
                waiter.continuation.resume(returning: result.rejected)
            }
        case .setControls, .captureRequest, .photoAck:
            break // Mac → camera messages; ignore if echoed.
        }
    }

    private func receiveHeader(_ header: PhotoHeader) {
        var data = Data()
        data.reserveCapacity(max(0, header.byteCount))
        incoming[header.id] = IncomingPhoto(header: header, data: data)
        if header.byteCount <= 0 { finishIncoming(header.id) }
    }

    private func receiveChunk(_ chunk: PhotoChunk) {
        guard var photo = incoming[chunk.id] else { return } // no header (e.g. from before a reconnect)
        guard chunk.offset == photo.data.count, photo.data.count + chunk.data.count <= photo.header.byteCount else {
            // Out of order or overflowing: the file is corrupt; reject so the phone re-sends.
            incoming[chunk.id] = nil
            rejectPhoto(photo.header)
            return
        }
        photo.data.append(chunk.data)
        incoming[chunk.id] = photo
        if photo.data.count == photo.header.byteCount { finishIncoming(chunk.id) }
    }

    private func finishIncoming(_ id: UUID) {
        guard let photo = incoming.removeValue(forKey: id) else { return }
        let gen = generation
        let data = photo.data
        Task { [weak self] in
            let digest = await Task.detached(priority: .userInitiated) { data.sha256Hex }.value
            guard let self, self.generation == gen else { return } // link dropped; phone re-sends
            let header = photo.header
            if data.count == header.byteCount, digest == header.sha256.lowercased() {
                self.acceptPhoto(header, data: data)
            } else {
                self.rejectPhoto(header)
            }
        }
    }

    private func acceptPhoto(_ header: PhotoHeader, data: Data) {
        enqueueSend(.photoAck(PhotoAck(id: header.id, accepted: true)))
        // A re-send after a lost ack: acknowledge again, deliver once.
        guard deliveredPhotoIDs.insert(header.id).inserted else { return }
        let photo = CapturedPhoto(id: header.id, format: header.format, data: data, dimensions: header.dimensions,
                                  capturedAt: header.capturedAt, settings: header.settings)
        if let pending = pendingCaptures.removeValue(forKey: header.id) {
            pending.timeout?.cancel()
            pending.continuation.resume(returning: photo)
        } else {
            orphanContinuation.yield(photo)
        }
    }

    private func rejectPhoto(_ header: PhotoHeader) {
        checksumFailureCount += 1
        enqueueSend(.photoAck(PhotoAck(id: header.id, accepted: false)))
        guard var pending = pendingCaptures[header.id] else { return }
        pending.checksumFailures += 1
        if pending.checksumFailures >= timing.maxChecksumFailures {
            failCapture(header.id, CameraError.captureFailed(
                "The photo failed verification \(pending.checksumFailures) times"))
        } else {
            pendingCaptures[header.id] = pending // wait for the re-send
        }
    }

    private func failCapture(_ id: UUID, _ error: CameraError) {
        guard let pending = pendingCaptures.removeValue(forKey: id) else { return }
        pending.timeout?.cancel()
        pending.continuation.resume(throwing: error)
    }

    /// Returns true if the waiter was still pending.
    private func failApply(_ token: UUID, _ error: CameraError) -> Bool {
        guard let index = applyWaiters.firstIndex(where: { $0.token == token }) else { return false }
        let waiter = applyWaiters.remove(at: index)
        waiter.timeout?.cancel()
        waiter.continuation.resume(throwing: error)
        return true
    }
}
