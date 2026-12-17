import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import SystemConfiguration
import UniformTypeIdentifiers

// Small shared helpers for the camera sources. Internal to CameraKit.

/// `CGImage` is immutable and thread-safe; this box lets one cross a concurrency boundary.
struct SendableImage: @unchecked Sendable {
    let cgImage: CGImage
}

extension Data {
    /// Lowercase hex SHA-256, the form used by `PhotoHeader.sha256`.
    var sha256Hex: String {
        SHA256.hash(data: self).map { String(format: "%02x", $0) }.joined()
    }
}

enum StillEncoding {
    enum EncodeError: Error { case destination, finalize }

    static func utType(for format: StillFormat) -> UTType? {
        switch format {
        case .heic: .heic
        case .jpeg: .jpeg
        case .proRAW: nil
        }
    }

    /// Encodes `image` as a single-image HEIC or JPEG file.
    static func encode(_ image: CGImage, as format: StillFormat, quality: Double = 0.9) throws -> Data {
        guard let type = utType(for: format) else {
            throw CameraError.unsupported("\(format.rawValue) encoding")
        }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else {
            throw CameraError.captureFailed("Could not create a \(format.rawValue) encoder")
        }
        let props: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
        CGImageDestinationAddImage(dest, image, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw CameraError.captureFailed("Could not encode \(format.rawValue)")
        }
        return data as Data
    }

    /// Pixel size of an encoded image, read from its header without decoding it.
    static func pixelSize(of data: Data) -> PixelSize? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int,
              let h = props[kCGImagePropertyPixelHeight] as? Int else { return nil }
        return PixelSize(width: w, height: h)
    }
}

/// Facts about this Mac, for `Hello` and capability reports.
enum HostInfo {
    static var osVersion: String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return "macOS \(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
    }

    /// Hardware model identifier, e.g. "Mac14,2".
    static var model: String {
        var size = 0
        guard sysctlbyname("hw.model", nil, &size, nil, 0) == 0, size > 0 else { return "Mac" }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname("hw.model", &buffer, &size, nil, 0) == 0 else { return "Mac" }
        return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    static var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
    }

    /// The name set in System Settings › General › Sharing.
    static var computerName: String {
        (SCDynamicStoreCopyComputerName(nil, nil) as String?) ?? ProcessInfo.processInfo.hostName
    }
}

extension Duration {
    var seconds: Double {
        let c = components
        return Double(c.seconds) + Double(c.attoseconds) / 1e18
    }
}
