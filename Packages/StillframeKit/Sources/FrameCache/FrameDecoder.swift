import CoreGraphics
import Foundation
import ImageIO

/// Stateless ImageIO decoding. Safe to call from any thread; never called on the main actor by the cache.
enum FrameDecoder {
    /// Strip thumbnail: orientation-corrected, longest side at most `maxPixel` (never upscaled).
    /// Uses the file's embedded thumbnail when it is big enough (iPhone HEICs carry a 320 px one), else
    /// decodes from the full image. With a `colorSpace`, the result is redrawn into a 32-bit BGRA bitmap
    /// in that space (see `render`).
    static func thumbnail(at url: URL, maxPixel: Int, colorSpace: CGColorSpace? = nil) -> CGImage? {
        guard let decoded = thumbnailDecode(at: url, maxPixel: maxPixel) else { return nil }
        guard let colorSpace else { return decoded.image }
        return render(decoded.image, in: colorSpace) ?? decoded.image
    }

    /// Display rendition: downsampled from the full image, then redrawn into a 32-bit BGRA bitmap so the
    /// pixels are resident and in the native render format (no lazy decode or conversion at draw time).
    /// The bitmap is in `colorSpace` when given (the screen's: Core Animation then has nothing to
    /// colour-match on the main thread), else in the file's own colour space.
    static func displayImage(at url: URL, maxPixel: Int, colorSpace: CGColorSpace? = nil) -> CGImage? {
        guard let source = makeSource(url),
              let image = downsampled(source, maxPixel: maxPixel, allowEmbedded: false) else { return nil }
        return render(image, in: colorSpace) ?? image
    }

    /// The thumbnail, and whether the full image had to be decoded because the embedded thumbnail
    /// was too small (or of another shape).
    ///
    /// One `kCGImageSourceCreateThumbnailFromImageIfAbsent` call returns the embedded thumbnail (scaled
    /// down if larger than `maxPixel`), or decodes from the full image if the file has none. The result
    /// is kept only if it is at least as large as a full decode would be (`min(maxPixel, longest side)`)
    /// and has the image's aspect ratio; otherwise the full image is decoded.
    static func thumbnailDecode(at url: URL, maxPixel: Int) -> (image: CGImage, fellBack: Bool)? {
        guard let source = makeSource(url) else { return nil }
        let maxPixel = max(1, maxPixel)
        let full = pixelSize(of: source)
        if let first = downsampled(source, maxPixel: maxPixel, allowEmbedded: true),
           isUsableEmbeddedThumbnail(first, fullSize: full, maxPixel: maxPixel) {
            return (first, false)
        }
        guard let image = downsampled(source, maxPixel: maxPixel, allowEmbedded: false) else { return nil }
        return (image, true)
    }

    /// Size of the largest embedded thumbnail the file declares (HEIC lists them; tests, diagnostics).
    static func embeddedThumbnailSize(at url: URL) -> (width: Int, height: Int)? {
        guard let source = makeSource(url),
              let properties = CGImageSourceCopyProperties(source, nil) as? [CFString: Any],
              let contents = properties[kCGImagePropertyFileContentsDictionary] as? [CFString: Any],
              let images = contents[kCGImagePropertyImages] as? [[CFString: Any]],
              let thumbnails = images.first?[kCGImagePropertyThumbnailImages] as? [[CFString: Any]] else { return nil }
        let sizes = thumbnails.compactMap { entry -> (width: Int, height: Int)? in
            guard let width = (entry[kCGImagePropertyWidth] as? NSNumber)?.intValue,
                  let height = (entry[kCGImagePropertyHeight] as? NSNumber)?.intValue else { return nil }
            return (width, height)
        }
        return sizes.max { max($0.width, $0.height) < max($1.width, $1.height) }
    }

    private static func isUsableEmbeddedThumbnail(_ image: CGImage, fullSize: (width: Int, height: Int)?, maxPixel: Int) -> Bool {
        let longest = max(image.width, image.height)
        let shortest = min(image.width, image.height)
        guard let fullSize, fullSize.width > 0, fullSize.height > 0, shortest > 0 else {
            return longest >= maxPixel
        }
        let fullLongest = max(fullSize.width, fullSize.height)
        let fullShortest = min(fullSize.width, fullSize.height)
        guard longest >= min(maxPixel, fullLongest) else { return false }
        // Same shape (orientation-independent); a cropped or letterboxed thumbnail is not used.
        let aspect = Double(shortest) / Double(longest)
        let fullAspect = Double(fullShortest) / Double(fullLongest)
        return abs(aspect - fullAspect) <= 0.01 + 1.0 / Double(longest)
    }

    private static func makeSource(_ url: URL) -> CGImageSource? {
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions),
              CGImageSourceGetCount(source) > 0 else { return nil }
        return source
    }

    private static func pixelSize(of source: CGImageSource) -> (width: Int, height: Int)? {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue else { return nil }
        return (width, height)
    }

    /// `allowEmbedded`: return the file's embedded thumbnail if it has one (scaled down to `maxPixel`
    /// if larger, never up), else decode from the full image. Otherwise always decode from the full image.
    private static func downsampled(_ source: CGImageSource, maxPixel: Int, allowEmbedded: Bool) -> CGImage? {
        let options: [CFString: Any] = [
            allowEmbedded ? kCGImageSourceCreateThumbnailFromImageIfAbsent : kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, maxPixel),
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    /// Draws `image` into an 8-bit BGRA bitmap context, premultiplied alpha first, 32-bit little-endian
    /// (Core Animation's native layout; opaque images get alpha 255).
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
        let bitmapInfo = CGImageByteOrderInfo.order32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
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
