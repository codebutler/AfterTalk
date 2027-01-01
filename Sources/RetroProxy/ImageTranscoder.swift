// ImageTranscoder.swift
// RetroProxy
//
// Transcodes modern web image formats (WebP RFC 9649, AVIF, PNG RFC 2083, HEIC,
// and SVG W3C REC-SVG11) into vintage-compatible JPEG (ISO/IEC 10918-1) or
// GIF89a (CompuServe GIF89a):
// - `image/svg+xml` / `image/svg` are rasterized cross-platform via `SVGRasterizer`
//   into CompuServe GIF89a on macOS, Linux, and WASI.
// - Raster formats (`image/webp`, `image/avif`, `image/png`, `image/heic`, `image/heif`)
//   are transcoded via Apple `ImageIO`/`CoreGraphics` on macOS, with graceful
//   passthrough fallback on Linux and WASI where native codecs are absent.
// - Photos in JPEG that only note how the phone was held are turned upright there, since old browsers
//   don't read that note.

#if !os(WASI)
public import Foundation
import Utilities
#if canImport(ImageIO) && canImport(CoreGraphics)
import ImageIO
import CoreGraphics
#endif

/// Output payload produced by ``RetroImageTranscoder/transcodeIfNeeded(data:contentType:maxWidth:jpegQuality:)``.
public struct ImageTranscodeResult: Sendable, Equatable {
    /// Resulting image bytes (transcoded JPEG/GIF or original bytes on passthrough).
    public let data: Data
    /// Resulting MIME media type (`"image/jpeg"`, `"image/gif"`, or original `Content-Type`).
    public let contentType: String
    /// `true` when the payload was decoded and re-encoded into JPEG or GIF; `false` on passthrough.
    public let wasTranscoded: Bool

    /// Creates a new transcoding result value.
    public init(data: Data, contentType: String, wasTranscoded: Bool) {
        self.data = data
        self.contentType = contentType
        self.wasTranscoded = wasTranscoded
    }
}

/// Platform-adaptive image transcoder converting modern web formats (`image/webp`,
/// `image/avif`, `image/png`, `image/heic`, `image/heif`) into JPEG or GIF89a for
/// Classic Mac OS browsers (Netscape 1–4, MacWeb, IE 3–5) that lack modern image
/// decoders and have limited 68k/early-PPC display resolution and RAM.
///
/// Uses Apple `ImageIO` (`CGImageSource` / `CGImageDestination`) when available on
/// macOS, and degrades gracefully to zero-copy passthrough on Linux and WASI.
public enum RetroImageTranscoder {
    /// MIME media types (RFC 9110 §8.3.1) unsupported or poorly supported by Classic
    /// Mac OS browsers and eligible for JPEG/GIF transcoding in Retro mode.
    public static let modernImageContentTypes: Set<String> = [
        "image/webp",
        "image/avif",
        "image/png",
        "image/heic",
        "image/heif",
        "image/svg+xml",
        "image/svg",
    ]

    /// Returns `true` when native raster image codecs (`ImageIO` + `CoreGraphics`) are
    /// compiled into this platform build. Note that SVG-to-GIF transcoding via
    /// ``SVGRasterizer`` is always available on every platform (macOS, Linux, and WASI).
    public static var isPlatformTranscodingAvailable: Bool {
        #if canImport(ImageIO) && canImport(CoreGraphics)
        return true
        #else
        return false
        #endif
    }

    /// Parses the media-type portion of an HTTP `Content-Type` header (stripping optional
    /// `; parameter=value` suffixes per RFC 9110 §8.3.1) and returns `true` if it belongs
    /// to ``modernImageContentTypes`` and this platform can convert it: SVG everywhere, the rest only
    /// where ``isPlatformTranscodingAvailable``.
    public static func shouldTranscode(contentType: String?) -> Bool {
        let mediaType = normalizedMediaType(from: contentType)
        return modernImageContentTypes.contains(mediaType)
            && (isPlatformTranscodingAvailable || mediaType.hasPrefix("image/svg"))
    }

    /// Whether `data` is a JPEG photo that is stored sideways, upside down or mirrored and only notes that in its
    /// EXIF orientation (EXIF 2.3, Section 4.6.4, tag 274). Browsers of the 1990s don't read it.
    public static func isTurnedPhoto(contentType: String?, data: Data) -> Bool {
        #if canImport(ImageIO) && canImport(CoreGraphics)
        guard isJPEG(contentType: contentType),
              let source = CGImageSourceCreateWithData(data as CFData, nil) else { return false }
        return imageOrientation(of: source) != 1
        #else
        return false
        #endif
    }

    /// Whether an HTTP `Content-Type` names a JPEG picture.
    static func isJPEG(contentType: String?) -> Bool {
        ["image/jpeg", "image/jpg", "image/pjpeg"].contains(normalizedMediaType(from: contentType))
    }

    /// Sniffs modern image formats from magic bytes per WHATWG MIME Sniffing Standard §6
    /// (PNG, WebP, ISO BMFF AVIF/HEIC, and XML `<svg>` payloads) when an upstream server
    /// omits `Content-Type` or responds with a generic `application/octet-stream`.
    ///
    /// - Parameters:
    ///   - data: Raw HTTP response payload bytes.
    ///   - pathAndQuery: Optional request URI path used only as a tie-breaker for SVG text.
    /// - Returns: Normalized MIME type from ``modernImageContentTypes``, or `nil`.
    public static func sniffModernImageContentType(data: Data, pathAndQuery: String? = nil) -> String? {
        guard data.count >= 4 else { return nil }
        let bytes = Array(data.prefix(64))

        // PNG signature (RFC 2083 §12.11 / WHATWG MIME Sniffing §6.1): 89 50 4E 47 0D 0A 1A 0A
        if bytes.count >= 8 &&
           bytes[0] == 0x89 && bytes[1] == 0x50 && bytes[2] == 0x4E && bytes[3] == 0x47 &&
           bytes[4] == 0x0D && bytes[5] == 0x0A && bytes[6] == 0x1A && bytes[7] == 0x0A {
            return "image/png"
        }

        // WebP signature (RFC 9649 / WHATWG MIME Sniffing §6.1): "RIFF" <4 bytes> "WEBP"
        if bytes.count >= 12 &&
           bytes[0] == 0x52 && bytes[1] == 0x49 && bytes[2] == 0x46 && bytes[3] == 0x46 &&
           bytes[8] == 0x57 && bytes[9] == 0x45 && bytes[10] == 0x42 && bytes[11] == 0x50 {
            return "image/webp"
        }

        // ISO BMFF `ftyp` box (ISO/IEC 14496-12) for AVIF and HEIC/HEIF.
        if bytes.count >= 12 &&
           bytes[4] == 0x66 && bytes[5] == 0x74 && bytes[6] == 0x79 && bytes[7] == 0x70 {
            let brand = String(decoding: bytes[8..<12], as: UTF8.self).lowercased()
            if brand == "avif" || brand == "avis" { return "image/avif" }
            if brand == "heic" || brand == "heix" || brand == "hevc" || brand == "hevx" || brand == "mif1" || brand == "msf1" {
                return "image/heic"
            }
        }

        // SVG XML signature: optional UTF-8 BOM / whitespace / XML prolog followed by `<svg`.
        let headText = String(decoding: data.prefix(512), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        if headText.hasPrefix("<svg") ||
           ((headText.hasPrefix("<?xml") || headText.hasPrefix("<!doctype svg") || headText.hasPrefix("<!--")) &&
            headText.contains("<svg")) {
            return "image/svg+xml"
        }
        if let path = pathAndQuery?.split(separator: "?", maxSplits: 1).first?.lowercased(),
           path.hasSuffix(".svg"),
           headText.contains("<svg") {
            return "image/svg+xml"
        }

        return nil
    }

    /// Largest SVG text parsed, the same as for HTML pages.
    static let maxSVGBytes = 8 * 1024 * 1024
    /// Largest bitmap decoded, 256 MB in memory at four bytes per pixel. Larger ones are passed on as they are.
    static let maxSourcePixels: Int64 = 64_000_000
    static let maxSourceSide: Int64 = 65_535

    /// Transcodes modern image formats (`image/svg+xml`, `image/webp`, `image/avif`,
    /// `image/png`, `image/heic`) into GIF89a (for SVG vectors and images with alpha
    /// transparency) or baseline JPEG (opaque raster photos), optionally downscaling
    /// wider images to `maxWidth` while preserving aspect ratio. Photos come out upright, also JPEG ones
    /// (see ``isTurnedPhoto(contentType:data:)``).
    ///
    /// - Parameters:
    ///   - data: Raw image bytes from the upstream HTTP response.
    ///   - contentType: Upstream `Content-Type` header value.
    ///   - maxWidth: Maximum output pixel width (`0` disables downscaling; default `640`
    ///     for Classic Mac 640×480 monitors).
    ///   - jpegQuality: Baseline JPEG lossy compression factor (`0.0...1.0`, default `0.80`).
    /// - Returns: An ``ImageTranscodeResult`` containing the converted JPEG/GIF bytes, or
    ///   the original payload untouched if codecs are unavailable or decoding fails.
    public static func transcodeIfNeeded(
        data: Data,
        contentType: String,
        maxWidth: Int = 640,
        jpegQuality: Double = 0.80
    ) -> ImageTranscodeResult {
        guard !data.isEmpty,
              shouldTranscode(contentType: contentType) || isTurnedPhoto(contentType: contentType, data: data) else {
            return ImageTranscodeResult(data: data, contentType: contentType, wasTranscoded: false)
        }

        // Rasterize SVG vector images cross-platform (macOS, Linux, and WASI) into crisp
        // CompuServe GIF89a so Classic Mac browsers never show broken icons or raw XML.
        let mediaType = normalizedMediaType(from: contentType)
        if mediaType == "image/svg+xml" || mediaType == "image/svg" {
            // The parser builds a tree many times the size of the text.
            guard data.count <= maxSVGBytes else {
                return ImageTranscodeResult(data: data, contentType: contentType, wasTranscoded: false)
            }
            if let gifData = SVGRasterizer.rasterizeToGIF(data: data, maxWidth: maxWidth), !gifData.isEmpty {
                return ImageTranscodeResult(data: gifData, contentType: "image/gif", wasTranscoded: true)
            }
            return ImageTranscodeResult(data: data, contentType: contentType, wasTranscoded: false)
        }

        #if canImport(ImageIO) && canImport(CoreGraphics)
        // Read the size first: a small file can announce an image that takes gigabytes once decoded.
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let sourceWidth = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.int64Value,
              let sourceHeight = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.int64Value,
              (1...maxSourceSide).contains(sourceWidth), (1...maxSourceSide).contains(sourceHeight),
              sourceWidth * sourceHeight <= maxSourcePixels,
              // One call of the system's image code can't be stopped, so the time limit is checked between them.
              !WorkLimit.isOver,
              let cgImage = uprightImage(from: source),
              !WorkLimit.isOver else {
            return ImageTranscodeResult(data: data, contentType: contentType, wasTranscoded: false)
        }

        // Inspect source alpha BEFORE downscaling so opaque images do not accidentally
        // pick up an alpha channel during CGContext resampling.
        // Turning a picture can give an opaque one an alpha channel too, so the file decides then.
        let hasAlpha = imageHasAlpha(cgImage)
            && (imageOrientation(of: source) == 1 || (properties[kCGImagePropertyHasAlpha] as? NSNumber)?.boolValue == true)
        let finalImage: CGImage
        if maxWidth > 0 && cgImage.width > maxWidth {
            let scale = Double(maxWidth) / Double(cgImage.width)
            let newHeight = max(1, Int((Double(cgImage.height) * scale).rounded()))
            finalImage = resize(cgImage, width: maxWidth, height: newHeight, preserveAlpha: hasAlpha) ?? cgImage
        } else {
            finalImage = cgImage
        }

        // Use GIF89a for images with transparency (JPEG lacks alpha); JPEG for opaque photos.
        let targetUTI: CFString = hasAlpha ? ("com.compuserve.gif" as CFString) : ("public.jpeg" as CFString)
        let targetMime = hasAlpha ? "image/gif" : "image/jpeg"

        let outData = NSMutableData()
        guard !WorkLimit.isOver,
              let destination = CGImageDestinationCreateWithData(outData, targetUTI, 1, nil) else {
            return ImageTranscodeResult(data: data, contentType: contentType, wasTranscoded: false)
        }

        if hasAlpha {
            CGImageDestinationAddImage(destination, finalImage, nil)
        } else {
            let options: [CFString: Any] = [
                kCGImageDestinationLossyCompressionQuality: jpegQuality,
            ]
            CGImageDestinationAddImage(destination, finalImage, options as CFDictionary)
        }

        guard CGImageDestinationFinalize(destination), outData.length > 0 else {
            return ImageTranscodeResult(data: data, contentType: contentType, wasTranscoded: false)
        }

        return ImageTranscodeResult(
            data: outData as Data,
            contentType: targetMime,
            wasTranscoded: true
        )
        #else
        return ImageTranscodeResult(data: data, contentType: contentType, wasTranscoded: false)
        #endif
    }

    /// Extracts the lowercased `type/subtype` media type from an HTTP `Content-Type` header
    /// value per RFC 9110 §8.3.1.
    private static func normalizedMediaType(from contentType: String?) -> String {
        guard let raw = contentType else { return "" }
        return raw
            .split(separator: ";", maxSplits: 1)
            .first?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""
    }

    #if canImport(ImageIO) && canImport(CoreGraphics)
    /// Returns `true` when the `CGImage`'s pixel layout carries an active alpha channel
    /// (excluding `none`, `noneSkipFirst`, and `noneSkipLast` opaque formats).
    private static func imageHasAlpha(_ image: CGImage) -> Bool {
        switch image.alphaInfo {
        case .first, .last, .premultipliedFirst, .premultipliedLast:
            return true
        default:
            return false
        }
    }

    /// Resamples `image` to `(width, height)` in DeviceRGB, preserving opaque vs. alpha
    /// pixel format so downstream JPEG/GIF selection stays accurate.
    private static func resize(_ image: CGImage, width: Int, height: Int, preserveAlpha: Bool) -> CGImage? {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let alphaInfo: CGImageAlphaInfo = preserveAlpha ? .premultipliedLast : .noneSkipLast
        let bitmapInfo = CGBitmapInfo(rawValue: alphaInfo.rawValue)
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo.rawValue
        ) else {
            return nil
        }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()
    }
    #endif
}
#endif
