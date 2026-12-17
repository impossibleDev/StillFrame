import Foundation

/// Version of the Mac <-> iPhone wire protocol. Bump on any incompatible change.
public let linkProtocolVersion = 1

/// TCP port the companion app listens on. The Mac reaches it over USB through usbmuxd,
/// or over Wi-Fi / peer-to-peer via Bonjour.
public let linkTCPPort: UInt16 = 47_210

/// Bonjour service type advertised by the companion app.
public let linkBonjourServiceType = "_stillframe._tcp"

// MARK: - Wire format
//
// Every frame on the stream:
//   [UInt32 big-endian: length of (type + body)] [UInt8: LinkMessageType] [body]
// Control messages carry a JSON body (the associated Codable value).
// Binary messages (.videoFormat, .videoFrame, .photoChunk) carry a small fixed binary header
// followed by raw bytes, to avoid base64 overhead. See LinkCodec for the exact layout.
// Max frame length: 16 MiB (photos are chunked well below this).

public enum LinkMessageType: UInt8, Sendable {
    case hello = 1
    case capabilities = 2
    case settings = 3
    case setControls = 4
    case captureRequest = 5
    case photoHeader = 6
    case photoChunk = 7
    case photoAck = 8
    case captureFailed = 9
    case videoFormat = 10
    case videoFrame = 11
    case heartbeat = 12
    case deviceStatus = 13
    case controlResult = 14
}

public enum LinkRole: String, Codable, Sendable { case mac, camera }

public struct Hello: Codable, Sendable, Hashable {
    public var protocolVersion: Int
    public var role: LinkRole
    public var deviceName: String
    /// Hardware identifier, e.g. "iPhone12,1".
    public var deviceModel: String
    public var osVersion: String
    public var appVersion: String
    public init(protocolVersion: Int = linkProtocolVersion, role: LinkRole, deviceName: String,
                deviceModel: String, osVersion: String, appVersion: String) {
        self.protocolVersion = protocolVersion
        self.role = role
        self.deviceName = deviceName
        self.deviceModel = deviceModel
        self.osVersion = osVersion
        self.appVersion = appVersion
    }
}

public struct CaptureRequest: Codable, Sendable, Hashable {
    public var id: UUID
    public var format: StillFormat
    /// nil = the camera's maximum.
    public var maxDimensions: PixelSize?
    public init(id: UUID = UUID(), format: StillFormat = .heic, maxDimensions: PixelSize? = nil) {
        self.id = id; self.format = format; self.maxDimensions = maxDimensions
    }
}

/// Sent by the camera once a photo is captured, before its bytes. The phone keeps the file
/// until it receives a `PhotoAck` with the same id, and re-sends it after a reconnect.
public struct PhotoHeader: Codable, Sendable, Hashable {
    public var id: UUID
    public var format: StillFormat
    public var byteCount: Int
    /// Lowercase hex SHA-256 of the complete file.
    public var sha256: String
    public var dimensions: PixelSize
    public var capturedAt: Date
    /// Settings in effect for this exposure (recorded into frame metadata).
    public var settings: CameraSettings
    public init(id: UUID, format: StillFormat, byteCount: Int, sha256: String,
                dimensions: PixelSize, capturedAt: Date, settings: CameraSettings) {
        self.id = id; self.format = format; self.byteCount = byteCount; self.sha256 = sha256
        self.dimensions = dimensions; self.capturedAt = capturedAt; self.settings = settings
    }
}

public struct PhotoChunk: Sendable, Hashable {
    public var id: UUID
    public var offset: Int
    public var data: Data
    public init(id: UUID, offset: Int, data: Data) { self.id = id; self.offset = offset; self.data = data }
}

public struct PhotoAck: Codable, Sendable, Hashable {
    public var id: UUID
    /// false = checksum mismatch; the camera re-sends.
    public var accepted: Bool
    public init(id: UUID, accepted: Bool) { self.id = id; self.accepted = accepted }
}

public struct CaptureFailed: Codable, Sendable, Hashable {
    public var id: UUID
    public var reason: String
    public init(id: UUID, reason: String) { self.id = id; self.reason = reason }
}

public struct ControlResult: Codable, Sendable, Hashable {
    /// Properties the camera could not apply, with reasons; empty = all applied.
    public var rejected: [String: String]
    public var settings: CameraSettings
    public init(rejected: [String: String], settings: CameraSettings) {
        self.rejected = rejected; self.settings = settings
    }
}

public enum VideoCodec: UInt8, Sendable { case h264 = 1, hevc = 2 }

/// Codec configuration for the preview stream: parameter sets without start codes
/// (H.264: SPS, PPS; HEVC: VPS, SPS, PPS). Sent before the first frame and on every change.
public struct VideoFormat: Sendable, Hashable {
    public var codec: VideoCodec
    public var dimensions: PixelSize
    public var parameterSets: [Data]
    public init(codec: VideoCodec, dimensions: PixelSize, parameterSets: [Data]) {
        self.codec = codec; self.dimensions = dimensions; self.parameterSets = parameterSets
    }
}

/// One encoded preview frame in AVCC layout (4-byte big-endian NAL lengths).
public struct VideoFrame: Sendable, Hashable {
    /// Presentation time, seconds, on the camera's clock.
    public var presentationTime: Double
    public var isKeyframe: Bool
    public var data: Data
    public init(presentationTime: Double, isKeyframe: Bool, data: Data) {
        self.presentationTime = presentationTime; self.isKeyframe = isKeyframe; self.data = data
    }
}

public struct Heartbeat: Codable, Sendable, Hashable {
    public var sentAt: Date
    public init(sentAt: Date = Date()) { self.sentAt = sentAt }
}

public enum ThermalLevel: String, Codable, Sendable { case nominal, fair, serious, critical }

public struct DeviceStatus: Codable, Sendable, Hashable {
    /// 0…1, nil if unknown.
    public var batteryLevel: Double?
    public var isCharging: Bool
    public var thermal: ThermalLevel
    public init(batteryLevel: Double?, isCharging: Bool, thermal: ThermalLevel) {
        self.batteryLevel = batteryLevel; self.isCharging = isCharging; self.thermal = thermal
    }
}

/// Every message that can cross the link.
public enum LinkMessage: Sendable, Hashable {
    case hello(Hello)
    case capabilities(CapabilityReport)
    case settings(CameraSettings)
    case setControls(CameraControlRequest)
    case captureRequest(CaptureRequest)
    case photoHeader(PhotoHeader)
    case photoChunk(PhotoChunk)
    case photoAck(PhotoAck)
    case captureFailed(CaptureFailed)
    case videoFormat(VideoFormat)
    case videoFrame(VideoFrame)
    case heartbeat(Heartbeat)
    case deviceStatus(DeviceStatus)
    case controlResult(ControlResult)

    public var type: LinkMessageType {
        switch self {
        case .hello: .hello
        case .capabilities: .capabilities
        case .settings: .settings
        case .setControls: .setControls
        case .captureRequest: .captureRequest
        case .photoHeader: .photoHeader
        case .photoChunk: .photoChunk
        case .photoAck: .photoAck
        case .captureFailed: .captureFailed
        case .videoFormat: .videoFormat
        case .videoFrame: .videoFrame
        case .heartbeat: .heartbeat
        case .deviceStatus: .deviceStatus
        case .controlResult: .controlResult
        }
    }
}

extension CapabilityReport: Hashable {
    public static func == (a: Self, b: Self) -> Bool {
        a.sourceKind == b.sourceKind && a.deviceName == b.deviceName && a.deviceModel == b.deviceModel
            && a.osVersion == b.osVersion && a.generatedAt == b.generatedAt
            && a.capabilities == b.capabilities && a.probes == b.probes
    }
    public func hash(into h: inout Hasher) { h.combine(deviceModel); h.combine(generatedAt) }
}
