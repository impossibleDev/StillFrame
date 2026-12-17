import CoreGraphics
import Foundation
import ImageIO

/// Stateless ImageIO decoding. Safe to call from any thread; never called on the main actor by the cache.
enum FrameDecoder {
    /// Downsampled, orientation-corrected image whose longest side is at most `maxPixel`.
    /// Images smaller than `maxPixel` come back at their own size (never upscaled).
    /// With a `colorSpace`, the result is redrawn into a 32-bit BGRA bitmap in that space (see `render`).
    static func thumbnail(at url: URL, maxPixel: Int, colorSpace: CGColorSpace? = nil) -> CGImage? {
        guard let image = downsampled(at: url, maxPixel: maxPixel) else { return nil }
        guard let colorSpace else { return image }
        return render(image, in: colorSpace) ?? image
    }

    /// Display rendition: downsampled like a thumbnail, then redrawn into a 32-bit BGRA bitmap so the
    /// pixels are resident and in the native render format (no lazy decode or conversion at draw time).
    /// The bitmap is in `colorSpace` when given (the screen's: Core Animation then has nothing to
    /// colour-match on the main thread), else in the file's own colour space.
    static func displayImage(at url: URL, maxPixel: Int, colorSpace: CGColorSpace? = nil) -> CGImage? {
        guard let image = downsampled(at: url, maxPixel: maxPixel) else { return nil }
        return render(image, in: colorSpace) ?? image
    }

    private static func downsampled(at url: URL, maxPixel: Int) -> CGImage? {
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions),
              CGImageSourceGetCount(source) > 0 else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, maxPixel),
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    /// Draws `image` into an 8-bit BGRA bitmap context (premultiplied alpha only if the image has alpha).
    /// The context is in `target` if that is an RGB space, else in the image's own RGB space, else sRGB;
    /// drawing converts the colours. Always draws, so the result owns resident pixels in that layout.
    /// Returns nil if no context can be made.
    static func render(_ image: CGImage, in target: CGColorSpace?) -> CGImage? {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else { return nil }
        let space: CGColorSpace
        if let target, target.model == .rgb {
            space = target
        } else if let own = image.colorSpace, own.model == .rgb {
            space = own
        } else if let srgb = CGColorSpace(name: CGColorSpace.sRGB) {
            space = srgb
        } else {
            return nil
        }
        let hasAlpha: Bool
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast: hasAlpha = false
        default: hasAlpha = true
        }
        let alpha: CGImageAlphaInfo = hasAlpha ? .premultipliedFirst : .noneSkipFirst
        let bitmapInfo = CGImageByteOrderInfo.order32Little.rawValue | alpha.rawValue
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: space, bitmapInfo: bitmapInfo
        ) else { return nil }
        context.interpolationQuality = .none
        context.setBlendMode(.copy)
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }

    /// Memory actually held by a decoded image.
    static func byteCost(of image: CGImage) -> Int {
        image.bytesPerRow * image.height
    }
}
