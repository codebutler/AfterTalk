// ImageTranscoder.swift
// RetroProxy
//
// Transcodes modern web image formats (WebP RFC 9649, AVIF, PNG RFC 2083, HEIC)
// into vintage-compatible JPEG (ISO/IEC 10918-1) or GIF89a (CompuServe GIF89a)
// using Apple ImageIO/CoreGraphics on macOS, with graceful passthrough fallback
// on Linux and WASI where native codecs are absent.

import Foundation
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
    ]

    /// Returns `true` when native image codecs (`ImageIO` + `CoreGraphics`) are compiled
    /// into this platform build.
    public static var isPlatformTranscodingAvailable: Bool {
        #if canImport(ImageIO) && canImport(CoreGraphics)
        return true
        #else
        return false
        #endif
    }

    /// Parses the media-type portion of an HTTP `Content-Type` header (stripping optional
    /// `; parameter=value` suffixes per RFC 9110 §8.3.1) and returns `true` if it belongs
    /// to ``modernImageContentTypes``.
    public static func shouldTranscode(contentType: String?) -> Bool {
        guard let raw = contentType else { return false }
        let mediaType = raw
            .split(separator: ";", maxSplits: 1)
            .first?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""
        return modernImageContentTypes.contains(mediaType)
    }

    /// Transcodes modern image formats (`image/webp`, `image/avif`, `image/png`,
    /// `image/heic`) into GIF89a (when alpha transparency is present) or baseline JPEG
    /// (opaque graphics/photos), optionally downscaling wider images to `maxWidth` while
    /// preserving aspect ratio.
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
        guard shouldTranscode(contentType: contentType), !data.isEmpty else {
            return ImageTranscodeResult(data: data, contentType: contentType, wasTranscoded: false)
        }

        #if canImport(ImageIO) && canImport(CoreGraphics)
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return ImageTranscodeResult(data: data, contentType: contentType, wasTranscoded: false)
        }

        // Inspect source alpha BEFORE downscaling so opaque images do not accidentally
        // pick up an alpha channel during CGContext resampling.
        let hasAlpha = imageHasAlpha(cgImage)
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
        guard let destination = CGImageDestinationCreateWithData(outData, targetUTI, 1, nil) else {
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
