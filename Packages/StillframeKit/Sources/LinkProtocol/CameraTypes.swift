import Foundation

// Platform-neutral camera value types, shared by every camera source and by the
// Mac <-> iPhone link. No AVFoundation types here: this module compiles anywhere.

/// Still image container written to disk. HEIC is the default; others are future options.
public enum StillFormat: String, Codable, Sendable, CaseIterable {
    case heic
    case jpeg
    case proRAW   // DNG; only where `CameraCapabilities.supportsProRAW`

    public var fileExtension: String {
        switch self {
        case .heic: "heic"
        case .jpeg: "jpg"
        case .proRAW: "dng"
        }
    }
}

public struct PixelSize: Codable, Sendable, Hashable, CustomStringConvertible {
    public var width: Int
    public var height: Int
    public init(width: Int, height: Int) { self.width = width; self.height = height }
    public var megapixels: Double { Double(width * height) / 1_000_000 }
    public var description: String { "\(width)×\(height)" }
}

/// A closed range for a numeric camera control.
public struct ControlRange: Codable, Sendable, Hashable {
    public var min: Double
    public var max: Double
    public init(min: Double, max: Double) { self.min = min; self.max = max }
    public func clamp(_ v: Double) -> Double { Swift.min(Swift.max(v, min), max) }
}

/// The individually lockable camera properties.
public enum CameraProperty: String, Codable, Sendable, CaseIterable {
    case exposure      // ISO + shutter together as "exposure" when the source only offers a mode lock
    case iso
    case shutter
    case focus
    case whiteBalance
}

/// What a source can actually do, discovered at runtime. UI greys out anything that is nil/false.
public struct CameraCapabilities: Codable, Sendable, Hashable {
    /// Largest still the source can deliver, plus all supported sizes.
    public var maxPhotoDimensions: PixelSize?
    public var supportedPhotoDimensions: [PixelSize]
    public var supportedStillFormats: [StillFormat]
    public var supportsProRAW: Bool

    /// Numeric manual control. nil = not settable (e.g. every value on Continuity Camera).
    public var isoRange: ControlRange?
    /// Shutter duration range, seconds.
    public var shutterRange: ControlRange?
    /// Lens position 0 (near) … 1 (far).
    public var lensPositionRange: ControlRange?
    /// Colour temperature range, Kelvin, for manual white balance.
    public var whiteBalanceTemperatureRange: ControlRange?
    public var exposureBiasRange: ControlRange?

    /// Properties that can be frozen at their current auto value (mode-level lock).
    public var lockableProperties: Set<CameraProperty>

    public init(
        maxPhotoDimensions: PixelSize? = nil,
        supportedPhotoDimensions: [PixelSize] = [],
        supportedStillFormats: [StillFormat] = [.heic],
        supportsProRAW: Bool = false,
        isoRange: ControlRange? = nil,
        shutterRange: ControlRange? = nil,
        lensPositionRange: ControlRange? = nil,
        whiteBalanceTemperatureRange: ControlRange? = nil,
        exposureBiasRange: ControlRange? = nil,
        lockableProperties: Set<CameraProperty> = []
    ) {
        self.maxPhotoDimensions = maxPhotoDimensions
        self.supportedPhotoDimensions = supportedPhotoDimensions
        self.supportedStillFormats = supportedStillFormats
        self.supportsProRAW = supportsProRAW
        self.isoRange = isoRange
        self.shutterRange = shutterRange
        self.lensPositionRange = lensPositionRange
        self.whiteBalanceTemperatureRange = whiteBalanceTemperatureRange
        self.exposureBiasRange = exposureBiasRange
        self.lockableProperties = lockableProperties
    }

    public static let none = CameraCapabilities()
}

/// Live values reported by the camera (what it is doing right now).
public struct CameraSettings: Codable, Sendable, Hashable {
    public var iso: Double?
    public var shutterSeconds: Double?
    public var lensPosition: Double?
    public var whiteBalanceTemperature: Double?
    public var whiteBalanceTint: Double?
    public var exposureBias: Double?
    public var locked: Set<CameraProperty>
    public var isAdjusting: Bool

    public init(iso: Double? = nil, shutterSeconds: Double? = nil, lensPosition: Double? = nil,
                whiteBalanceTemperature: Double? = nil, whiteBalanceTint: Double? = nil,
                exposureBias: Double? = nil, locked: Set<CameraProperty> = [], isAdjusting: Bool = false) {
        self.iso = iso
        self.shutterSeconds = shutterSeconds
        self.lensPosition = lensPosition
        self.whiteBalanceTemperature = whiteBalanceTemperature
        self.whiteBalanceTint = whiteBalanceTint
        self.exposureBias = exposureBias
        self.locked = locked
        self.isAdjusting = isAdjusting
    }
}

/// A change request. nil fields are left unchanged. `lock`/`unlock` freeze or release properties;
/// setting a numeric value implies locking that property.
public struct CameraControlRequest: Codable, Sendable, Hashable {
    public var iso: Double?
    public var shutterSeconds: Double?
    public var lensPosition: Double?
    public var whiteBalanceTemperature: Double?
    public var whiteBalanceTint: Double?
    public var exposureBias: Double?
    public var lock: Set<CameraProperty>
    public var unlock: Set<CameraProperty>

    public init(iso: Double? = nil, shutterSeconds: Double? = nil, lensPosition: Double? = nil,
                whiteBalanceTemperature: Double? = nil, whiteBalanceTint: Double? = nil,
                exposureBias: Double? = nil, lock: Set<CameraProperty> = [], unlock: Set<CameraProperty> = []) {
        self.iso = iso
        self.shutterSeconds = shutterSeconds
        self.lensPosition = lensPosition
        self.whiteBalanceTemperature = whiteBalanceTemperature
        self.whiteBalanceTint = whiteBalanceTint
        self.exposureBias = exposureBias
        self.lock = lock
        self.unlock = unlock
    }
}

/// Full capability probe, written to the project as `.stillframe/camera-capabilities.json`.
/// Records every raw runtime answer so unsupported features are documented, not guessed.
public struct CapabilityReport: Codable, Sendable {
    public var sourceKind: String
    public var deviceName: String
    public var deviceModel: String
    public var osVersion: String
    public var generatedAt: Date
    public var capabilities: CameraCapabilities
    /// Raw probe results, e.g. "isExposureModeSupported(.locked)": "true".
    public var probes: [String: String]

    public init(sourceKind: String, deviceName: String, deviceModel: String, osVersion: String,
                generatedAt: Date = Date(), capabilities: CameraCapabilities, probes: [String: String]) {
        self.sourceKind = sourceKind
        self.deviceName = deviceName
        self.deviceModel = deviceModel
        self.osVersion = osVersion
        self.generatedAt = generatedAt
        self.capabilities = capabilities
        self.probes = probes
    }
}
