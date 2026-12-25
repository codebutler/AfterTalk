// ImageTranscoder.swift
// RetroProxy
//
// Transcodes modern web image formats (WebP, AVIF, PNG, HEIC) into vintage-friendly
// JPEG or GIF using platform codecs (ImageIO on macOS) with graceful passthrough
// fallback on platforms without native codecs.

import Foundation
#if canImport(ImageIO) && canImport(CoreGraphics)
import ImageIO
import CoreGraphics
#endif

public struct ImageTranscodeResult: Sendable, Equatable {
    public let data: Data
    public let contentType: String
    public let wasTranscoded: Bool

    public init(data: Data, contentType: String, wasTranscoded: Bool) {
        self.data = data
        self.contentType = contentType
        self.wasTranscoded = wasTranscoded
    }
}

public enum RetroImageTranscoder {
    /// Content types considered modern/incompatible with 68k and early PPC Mac browsers.
    public static let modernImageContentTypes: Set<String> = [
        "image/webp",
        "image/avif",
        "image/png",
        "image/heic",
        "image/heif",
    ]

    /// Returns true if the platform has native image transcoding codecs available.
    public static var isPlatformTranscodingAvailable: Bool {
        #if canImport(ImageIO) && canImport(CoreGraphics)
        return true
        #else
        return false
        #endif
    }

    /// Returns true if `contentType` represents a modern image format that should be
    /// converted to GIF/JPEG for Classic Mac browsers.
    public static func shouldTranscode(contentType: String?) -> Bool {
        guard let raw = contentType else { return false }
        let mediaType = raw
            .split(separator: ";", maxSplits: 1)
            .first?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""
        return modernImageContentTypes.contains(mediaType)
    }

    /// Transcodes modern image formats (`image/webp`, `image/avif`, `image/png`) into
    /// GIF (when alpha transparency is present) or JPEG (opaque photos/graphics),
    /// optionally downscaling wider images to `maxWidth`.
    /// Gracefully returns the original payload untouched when platform codecs are
    /// unavailable or decoding fails.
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

        let hasAlpha = imageHasAlpha(cgImage)
        let finalImage: CGImage
        if maxWidth > 0 && cgImage.width > maxWidth {
            let scale = Double(maxWidth) / Double(cgImage.width)
            let newHeight = max(1, Int((Double(cgImage.height) * scale).rounded()))
            finalImage = resize(cgImage, width: maxWidth, height: newHeight, preserveAlpha: hasAlpha) ?? cgImage
        } else {
            finalImage = cgImage
        }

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
    private static func imageHasAlpha(_ image: CGImage) -> Bool {
        switch image.alphaInfo {
        case .first, .last, .premultipliedFirst, .premultipliedLast:
            return true
        default:
            return false
        }
    }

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
