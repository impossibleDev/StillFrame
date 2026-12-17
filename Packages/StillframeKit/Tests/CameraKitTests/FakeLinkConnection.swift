import Foundation
import LinkTransport
import XCTest
@testable import CameraKit

/// In-memory `LinkConnection`. Tests inject inbound messages with `deliver(_:)` and observe
/// outbound ones through `sent` / `onSend`.
final class FakeLinkConnection: LinkConnection, @unchecked Sendable {
    let id = UUID()
    let transport: LinkTransportKind
    let remoteName: String
    let messages: AsyncStream<LinkMessage>
    let states: AsyncStream<LinkConnectionState>

    private let messageContinuation: AsyncStream<LinkMessage>.Continuation
    private let stateContinuation: AsyncStream<LinkConnectionState>.Continuation
    private let lock = NSLock()
    private var _sent: [LinkMessage] = []
    private var _closed = false
    private var _onSend: (@Sendable (LinkMessage) -> Void)?

    init(transport: LinkTransportKind = .usb, remoteName: String = "Test iPhone") {
        self.transport = transport
        self.remoteName = remoteName
        (messages, messageContinuation) = AsyncStream.makeStream(of: LinkMessage.self)
        (states, stateContinuation) = AsyncStream.makeStream(of: LinkConnectionState.self)
    }

    var sent: [LinkMessage] { lock.withLock { _sent } }
    var isClosed: Bool { lock.withLock { _closed } }
    var onSend: (@Sendable (LinkMessage) -> Void)? {
        get { lock.withLock { _onSend } }
        set { lock.withLock { _onSend = newValue } }
    }

    func start() {
        stateContinuation.yield(.connecting)
        stateContinuation.yield(.ready)
    }

    func send(_ message: LinkMessage) async throws {
        let handler: (@Sendable (LinkMessage) -> Void)? = try lock.withLock {
            if _closed { throw LinkTransportError.notConnected }
            _sent.append(message)
            return _onSend
        }
        handler?(message)
    }

    func close() {
        let wasClosed = lock.withLock { () -> Bool in
            defer { _closed = true }
            return _closed
        }
        guard !wasClosed else { return }
        stateContinuation.yield(.closed)
        stateContinuation.finish()
        messageContinuation.finish()
    }

    /// Simulates the phone sending a message.
    func deliver(_ message: LinkMessage) {
        guard !isClosed else { return }
        messageContinuation.yield(message)
    }

    /// Simulates the link failing underneath (cable pulled, Wi-Fi lost).
    func fail(_ reason: String = "link lost") {
        let wasClosed = lock.withLock { () -> Bool in
            defer { _closed = true }
            return _closed
        }
        guard !wasClosed else { return }
        stateContinuation.yield(.failed(reason))
        stateContinuation.finish()
        messageContinuation.finish()
    }
}

/// Plays the Stillframe Camera app's side of the protocol against a `FakeLinkConnection`.
@MainActor
final class FakePhone {
    var hello = Hello(role: .camera, deviceName: "Test iPhone 15 Pro", deviceModel: "iPhone16,1",
                      osVersion: "iOS 27.0", appVersion: "1.0")
    var capabilities = CameraCapabilities(
        maxPhotoDimensions: PixelSize(width: 8064, height: 6048),
        supportedPhotoDimensions: [PixelSize(width: 8064, height: 6048), PixelSize(width: 4032, height: 3024)],
        supportedStillFormats: [.heic, .jpeg, .proRAW], supportsProRAW: true,
        isoRange: ControlRange(min: 50, max: 6400), shutterRange: ControlRange(min: 1.0 / 16000, max: 1),
        lensPositionRange: ControlRange(min: 0, max: 1),
        whiteBalanceTemperatureRange: ControlRange(min: 2000, max: 10000),
        exposureBiasRange: ControlRange(min: -8, max: 8), lockableProperties: Set(CameraProperty.allCases))
    var settings = CameraSettings(iso: 100, shutterSeconds: 1.0 / 50, lensPosition: 0.4,
                                  whiteBalanceTemperature: 5200, whiteBalanceTint: 0, exposureBias: 0)
    var status = DeviceStatus(batteryLevel: 0.8, isCharging: true, thermal: .nominal)

    // Behaviour switches.
    var answerHello = true
    /// false: capture, keep the photo, but do not send it (as if the link dropped first).
    var transmitCaptures = true
    var failCaptureReason: String?
    /// Corrupt this many upcoming transmissions (one byte flipped; header checksum is of the real file).
    var corruptNextTransmissions = 0
    var resendOnReject = true
    var rejectFields: [String: String] = [:]
    var photoByteCount = 300_000
    var chunkSize = 64 * 1024

    // Records.
    private(set) var captureRequests: [CaptureRequest] = []
    private(set) var acks: [PhotoAck] = []
    private(set) var controlRequests: [CameraControlRequest] = []
    private(set) var transmissions = 0
    private(set) var connections: [FakeLinkConnection] = []
    /// Photos kept until acknowledged, as the real app does.
    private(set) var unacknowledged: [UUID: (PhotoHeader, Data)] = [:]

    var connection: FakeLinkConnection? { connections.last }

    /// A connection factory for `CompanionCameraSource`'s internal init.
    func makeConnection(_ camera: DiscoveredCamera) -> any LinkConnection {
        let conn = FakeLinkConnection(transport: camera.transport, remoteName: camera.name)
        connections.append(conn)
        conn.onSend = { [weak self, weak conn] message in
            Task { @MainActor in
                guard let self, let conn else { return }
                self.receive(message, on: conn)
            }
        }
        return conn
    }

    static func photoData(count: Int, seed: UInt8 = 7) -> Data {
        Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ Int(seed)) })
    }

    private func receive(_ message: LinkMessage, on conn: FakeLinkConnection) {
        switch message {
        case .hello:
            guard answerHello else { return }
            conn.deliver(.hello(hello))
            conn.deliver(.capabilities(CapabilityReport(
                sourceKind: "companion", deviceName: hello.deviceName, deviceModel: hello.deviceModel,
                osVersion: hello.osVersion, capabilities: capabilities, probes: ["test": "true"])))
            conn.deliver(.settings(settings))
            conn.deliver(.deviceStatus(status))
            // After a reconnect the phone re-sends everything not yet acknowledged.
            for id in unacknowledged.keys.sorted(by: { $0.uuidString < $1.uuidString }) { transmit(id, on: conn) }
        case .captureRequest(let request):
            captureRequests.append(request)
            if let reason = failCaptureReason {
                conn.deliver(.captureFailed(CaptureFailed(id: request.id, reason: reason)))
                return
            }
            let data = Self.photoData(count: photoByteCount, seed: UInt8(truncatingIfNeeded: captureRequests.count))
            let header = PhotoHeader(id: request.id, format: request.format, byteCount: data.count,
                                     sha256: data.sha256Hex, dimensions: PixelSize(width: 8064, height: 6048),
                                     capturedAt: Date(timeIntervalSince1970: 1_800_000_000), settings: settings)
            unacknowledged[request.id] = (header, data)
            if transmitCaptures { transmit(request.id, on: conn) }
        case .photoAck(let ack):
            acks.append(ack)
            if ack.accepted {
                unacknowledged[ack.id] = nil
            } else if resendOnReject {
                transmit(ack.id, on: conn)
            }
        case .setControls(let request):
            controlRequests.append(request)
            if let iso = request.iso, rejectFields["iso"] == nil { settings.iso = iso; settings.locked.insert(.iso) }
            settings.locked.formUnion(request.lock)
            settings.locked.subtract(request.unlock)
            conn.deliver(.controlResult(ControlResult(rejected: rejectFields, settings: settings)))
        default:
            break
        }
    }

    func transmit(_ id: UUID, on conn: FakeLinkConnection? = nil) {
        guard let conn = conn ?? connection, let (header, original) = unacknowledged[id] else { return }
        transmissions += 1
        var data = original
        if corruptNextTransmissions > 0 {
            corruptNextTransmissions -= 1
            data[data.startIndex + data.count / 2] ^= 0xFF
        }
        conn.deliver(.photoHeader(header))
        var offset = 0
        while offset < data.count {
            let end = min(offset + chunkSize, data.count)
            conn.deliver(.photoChunk(PhotoChunk(id: id, offset: offset, data: data.subdata(in: offset..<end))))
            offset = end
        }
    }

    func sendHeartbeat() { connection?.deliver(.heartbeat(Heartbeat())) }
}

@MainActor
func waitUntil(timeout: TimeInterval = 3, _ message: String = "condition",
               file: StaticString = #filePath, line: UInt = #line,
               _ condition: () -> Bool) async {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() {
        if Date() > deadline {
            XCTFail("Timed out waiting for \(message)", file: file, line: line)
            return
        }
        try? await Task.sleep(for: .milliseconds(10))
    }
}
