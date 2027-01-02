// ANAPPMDecoder.swift
// AppleNetworkAssistant
//
// Reads PPM pictures, which the Linux programs for screen pictures write.

public import Foundation
import Utilities

// MARK: - Pure-Swift WASI-Safe Binary PPM (`P6`) Decoder (Netpbm `ppm(5)`)

/// Pure-Swift, WASI-safe, strict-memory-safe Netpbm binary PPM (`P6`) decoder (`ppm(5)` spec).
///
/// Format specification (Netpbm `ppm(5)`):
/// 1. Magic number: two ASCII bytes `"P6"` (`0x50 0x36`).
/// 2. Whitespace (one or more of space, TAB, CR, LF, VT, FF) plus optional `# ... \n` comments.
/// 3. ASCII decimal `width` (`> 0`), whitespace/comments, ASCII decimal `height` (`> 0`),
///    whitespace/comments, ASCII decimal `maxval` (`1...65535`).
/// 4. Exactly ONE single whitespace byte terminating the header (comments are NOT allowed
///    after `maxval` before pixel raster data per `ppm(5)`).
/// 5. Raster of `width * height` RGB triplets: 1 byte per component when `maxval < 256`,
///    or 2 big-endian bytes per component when `256 <= maxval <= 65535`.
///
/// Used by Linux Wayland (`grim -t ppm -`) and X11 (`import -window ... ppm:-`) capture
/// pipelines to avoid PNG compression + Inflate CPU overhead (~20× faster, zero disk I/O).
public enum ANAPPMDecoder {
    /// Decode a binary `P6` PPM `Data` buffer into an opaque straight-alpha `ANARGBAImage`.
    public static func decode(_ data: Data) throws -> ANARGBAImage {
        try decode([UInt8](data))
    }

    /// The longest side of a picture that is read. One above ``ANAConstants/maxScreenDimension`` is made smaller.
    private static let maxPictureDimension = 16_384

    /// Decode a binary `P6` PPM `[UInt8]` buffer into an opaque straight-alpha `ANARGBAImage`.
    public static func decode(_ bytes: [UInt8]) throws -> ANARGBAImage {
        guard bytes.count >= 11 else {
            throw ANAHostCaptureError.invalidPPM("PPM buffer too small (\(bytes.count) bytes)")
        }
        // Step 1: Verify "P6" magic number.
        guard bytes[0] == 0x50 && bytes[1] == 0x36 else {
            throw ANAHostCaptureError.invalidPPM("Missing P6 binary PPM signature")
        }
        // Must be followed by whitespace or comment '#' after magic.
        guard isWhitespace(bytes[2]) || bytes[2] == 0x23 else {
            throw ANAHostCaptureError.invalidPPM("Unexpected byte following P6 magic")
        }

        var pos = 2
        let width = try readHeaderInt(bytes, pos: &pos, fieldName: "width")
        let height = try readHeaderInt(bytes, pos: &pos, fieldName: "height")
        let maxval = try readHeaderInt(bytes, pos: &pos, fieldName: "maxval")

        guard width > 0, height > 0,
              width <= maxPictureDimension, height <= maxPictureDimension else {
            throw ANAHostCaptureError.invalidPPM("Unsupported PPM dimensions \(width)x\(height)")
        }
        guard maxval >= 1 && maxval <= 65535 else {
            throw ANAHostCaptureError.invalidPPM("Invalid PPM maxval \(maxval) (must be 1...65535)")
        }

        // Step 4: Per Netpbm `ppm(5)`, exactly ONE single whitespace byte separates `maxval`
        // from binary pixel data (do NOT skip subsequent bytes, which may be pixel values `0x20`/`0x0A`!).
        guard pos < bytes.count, isWhitespace(bytes[pos]) else {
            throw ANAHostCaptureError.invalidPPM("Missing single whitespace separator after PPM maxval")
        }
        pos += 1

        let pixelCount = width * height
        let bytesPerSample = maxval < 256 ? 1 : 2
        let expectedRasterBytes = pixelCount * 3 * bytesPerSample
        guard bytes.count - pos >= expectedRasterBytes else {
            throw ANAHostCaptureError.invalidPPM(
                "Truncated PPM pixel raster: expected \(expectedRasterBytes) bytes, got \(bytes.count - pos)"
            )
        }

        if max(width, height) > ANAConstants.maxScreenDimension {
            return try reduced(
                bytes, rasterStart: pos, width: width, height: height, maxval: maxval, bytesPerSample: bytesPerSample
            )
        }

        var rgba = [UInt8](repeating: 0xFF, count: pixelCount * 4)
        if maxval == 255 {
            // Fast path: 8-bit full-range RGB -> RGBA with zero arithmetic.
            var src = pos
            var dst = 0
            let dstEnd = pixelCount * 4
            while dst < dstEnd {
                rgba[dst]     = bytes[src]
                rgba[dst + 1] = bytes[src + 1]
                rgba[dst + 2] = bytes[src + 2]
                rgba[dst + 3] = 0xFF
                src += 3
                dst += 4
            }
        } else if bytesPerSample == 1 {
            // 8-bit samples scaled from [0...maxval] -> [0...255].
            var src = pos
            var dst = 0
            let dstEnd = pixelCount * 4
            while dst < dstEnd {
                rgba[dst]     = UInt8(min(255, (Int(bytes[src]) * 255) / maxval))
                rgba[dst + 1] = UInt8(min(255, (Int(bytes[src + 1]) * 255) / maxval))
                rgba[dst + 2] = UInt8(min(255, (Int(bytes[src + 2]) * 255) / maxval))
                rgba[dst + 3] = 0xFF
                src += 3
                dst += 4
            }
        } else {
            // 16-bit big-endian samples scaled from [0...maxval] -> [0...255].
            var src = pos
            var dst = 0
            let dstEnd = pixelCount * 4
            while dst < dstEnd {
                let r16 = (Int(bytes[src]) << 8) | Int(bytes[src + 1])
                let g16 = (Int(bytes[src + 2]) << 8) | Int(bytes[src + 3])
                let b16 = (Int(bytes[src + 4]) << 8) | Int(bytes[src + 5])
                rgba[dst]     = UInt8(min(255, (r16 * 255) / maxval))
                rgba[dst + 1] = UInt8(min(255, (g16 * 255) / maxval))
                rgba[dst + 2] = UInt8(min(255, (b16 * 255) / maxval))
                rgba[dst + 3] = 0xFF
                src += 6
                dst += 4
            }
        }

        do {
            return try ANARGBAImage(width: width, height: height, rgba: rgba)
        } catch {
            throw ANAHostCaptureError.invalidPPM("\(error)")
        }
    }

    /// Reads a picture that is too large for the protocol, such as that of a 5K display, and makes it smaller.
    private static func reduced(
        _ bytes: [UInt8], rasterStart: Int, width: Int, height: Int, maxval: Int, bytesPerSample: Int
    ) throws -> ANARGBAImage {
        let size = ANAPixelConverter.computeCaptureSize(
            sourceWidth: width, sourceHeight: height, maxWidth: nil, maxHeight: nil
        )
        var rgba = [UInt8](repeating: 0xFF, count: size.width * size.height * 4)
        for y in 0..<size.height {
            let row = rasterStart + y * height / size.height * width * 3 * bytesPerSample
            for x in 0..<size.width {
                let source = row + x * width / size.width * 3 * bytesPerSample
                for channel in 0..<3 {
                    let at = source + channel * bytesPerSample
                    let sample = bytesPerSample == 1 ? Int(bytes[at]) : Int(bytes[at]) << 8 | Int(bytes[at + 1])
                    rgba[(y * size.width + x) * 4 + channel] = UInt8(min(255, sample * 255 / maxval))
                }
            }
        }
        do {
            return try ANARGBAImage(width: size.width, height: size.height, rgba: rgba)
        } catch {
            throw ANAHostCaptureError.invalidPPM("\(error)")
        }
    }

    @inline(__always)
    private static func isWhitespace(_ b: UInt8) -> Bool {
        // ASCII SP (0x20), HT (0x09), LF (0x0A), VT (0x0B), FF (0x0C), CR (0x0D)
        b == 0x20 || (b >= 0x09 && b <= 0x0D)
    }

    /// Skip whitespace and `# ... \n` comments, then parse a positive ASCII decimal integer.
    private static func readHeaderInt(_ bytes: [UInt8], pos: inout Int, fieldName: String) throws -> Int {
        while pos < bytes.count {
            let b = bytes[pos]
            if isWhitespace(b) {
                pos += 1
            } else if b == 0x23 { // '#'
                // Comment runs until LF (0x0A) or CR (0x0D) or EOF.
                pos += 1
                while pos < bytes.count && bytes[pos] != 0x0A && bytes[pos] != 0x0D {
                    pos += 1
                }
            } else {
                break
            }
        }
        guard pos < bytes.count else {
            throw ANAHostCaptureError.invalidPPM("Unexpected EOF reading PPM \(fieldName)")
        }
        var value = 0
        var digits = 0
        while pos < bytes.count {
            let b = bytes[pos]
            guard b >= 0x30 && b <= 0x39 else { break }
            let digit = Int(b - 0x30)
            // Prevent Int overflow on malicious headers.
            if value > 1_000_000 {
                throw ANAHostCaptureError.invalidPPM("PPM \(fieldName) exceeds maximum range")
            }
            value = value * 10 + digit
            digits += 1
            pos += 1
        }
        guard digits > 0 else {
            throw ANAHostCaptureError.invalidPPM("Expected integer for PPM \(fieldName)")
        }
        return value
    }
}
