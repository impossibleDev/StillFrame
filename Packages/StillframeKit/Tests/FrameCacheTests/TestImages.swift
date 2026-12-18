import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest

enum TestImages {
    struct RGB { var r: UInt8; var g: UInt8; var b: UInt8 }

    static func makeTempDirectory(_ name: String = #function) throws -> URL {
        let safe = name.replacingOccurrences(of: "[^A-Za-z0-9]", with: "", options: .regularExpression)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("FrameCacheTests-\(safe)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Left half `left`, right half `right` (in image coordinates: x grows to the right, row 0 at the top).
    static func splitImage(width: Int, height: Int, left: RGB, right: RGB) -> CGImage {
        let context = makeContext(width: width, height: height)
        context.setFillColor(color(left))
        context.fill(CGRect(x: 0, y: 0, width: width / 2, height: height))
        context.setFillColor(color(right))
        context.fill(CGRect(x: width / 2, y: 0, width: width - width / 2, height: height))
        return context.makeImage()!
    }

    /// Busy photo-like content (gradients + shapes) so HEIC encode/decode cost is realistic.
    static func busyImage(width: Int, height: Int) -> CGImage {
        let context = makeContext(width: width, height: height)
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let gradient = CGGradient(colorsSpace: space, colors: [
            CGColor(red: 0.9, green: 0.4, blue: 0.1, alpha: 1),
            CGColor(red: 0.1, green: 0.5, blue: 0.9, alpha: 1),
            CGColor(red: 0.2, green: 0.9, blue: 0.3, alpha: 1),
        ] as CFArray, locations: [0, 0.5, 1])!
        context.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: width, y: height), options: [])
        var seed: UInt64 = 0x9E3779B97F4A7C15
        func next() -> CGFloat {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return CGFloat(seed >> 40) / CGFloat(1 << 24)
        }
        for _ in 0..<600 {
            context.setFillColor(CGColor(red: next(), green: next(), blue: next(), alpha: 0.6))
            let size = 20 + next() * CGFloat(width) / 12
            context.fillEllipse(in: CGRect(x: next() * CGFloat(width), y: next() * CGFloat(height), width: size, height: size))
        }
        return context.makeImage()!
    }

    static func write(
        _ image: CGImage, to url: URL, type: UTType, orientation: Int? = nil, quality: Double = 0.8,
        embedThumbnail: Bool = false
    ) throws {
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil) else {
            throw XCTSkip("No ImageIO encoder for \(type.identifier)")
        }
        var properties: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
        if let orientation { properties[kCGImagePropertyOrientation] = orientation }
        if embedThumbnail { properties[kCGImageDestinationEmbedThumbnail] = true }
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            throw XCTSkip("ImageIO could not encode \(type.identifier)")
        }
    }

    static var canEncodeHEIC: Bool {
        let types = CGImageDestinationCopyTypeIdentifiers() as? [String] ?? []
        return types.contains(UTType.heic.identifier)
    }

    /// Pixel at (x, y) with y = 0 the top row, read by redrawing into a known RGBA layout.
    static func pixel(of image: CGImage, x: Int, y: Int) -> RGB {
        let context = CGContext(
            data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        // CG's origin is bottom-left: shift so that image pixel (x, y-from-top) lands on (0, 0).
        context.draw(image, in: CGRect(x: -x, y: -(image.height - 1 - y), width: image.width, height: image.height))
        let bytes = context.data!.assumingMemoryBound(to: UInt8.self)
        return RGB(r: bytes[0], g: bytes[1], b: bytes[2])
    }

    static func isReddish(_ p: RGB) -> Bool { p.r > 150 && p.b < 100 }
    static func isBluish(_ p: RGB) -> Bool { p.b > 150 && p.r < 100 }

    private static func makeContext(width: Int, height: Int) -> CGContext {
        CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!
    }

    private static func color(_ c: RGB) -> CGColor {
        CGColor(red: CGFloat(c.r) / 255, green: CGFloat(c.g) / 255, blue: CGFloat(c.b) / 255, alpha: 1)
    }

    static let red = RGB(r: 255, g: 0, b: 0)
    static let blue = RGB(r: 0, g: 0, b: 255)
}
