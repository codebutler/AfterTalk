// RemoteScreenshotEncoder.swift
// ClassicMacFormats
//
// Shared 1x native-resolution PNG screenshot capture and filesystem-safe capture
// filename helpers for Remote Control sessions (Timbuktu Pro and Apple Network
// Assistant / ARD). WASI-safe, Foundation-minimal, and strictly memory-safe.
//
// Authoritative specifications:
// - ISO/IEC 15948 / RFC 2083 (Portable Network Graphics / PNG).

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif

/// Immutable 1x native-resolution RGBA8888 framebuffer snapshot captured directly
/// from a live remote Classic Mac display with zero scaling or interpolation.
public struct RemoteFramebufferSnapshot: Sendable, Equatable {
    /// Native remote display width in pixels.
    public let width: Int
    /// Native remote display height in pixels.
    public let height: Int
    /// Contiguous row-major RGBA8888 pixel buffer (`width * height * 4` bytes).
    public let rgba: Data

    /// Creates a validated 1x framebuffer snapshot, returning `nil` if dimensions
    /// are non-positive or `rgba` contains fewer than `width * height * 4` bytes.
    public init?(width: Int, height: Int, rgba: Data) {
        guard width > 0, height > 0 else { return nil }
        let (pixels, ov1) = width.multipliedReportingOverflow(by: height)
        guard !ov1 else { return nil }
        let (byteCount, ov2) = pixels.multipliedReportingOverflow(by: 4)
        guard !ov2, rgba.count >= byteCount else { return nil }
        self.width = width
        self.height = height
        self.rgba = rgba.count == byteCount ? rgba : Data(rgba.prefix(byteCount))
    }

    /// Encodes this 1x native framebuffer snapshot as a crisp lossless 8-bit RGBA PNG
    /// (ISO/IEC 15948 / RFC 2083) with zero scaling or bilinear filtering.
    public func encodePNG(preferPureSwift: Bool = false) -> Data? {
        RemoteScreenshotEncoder.encodePNG(
            rgba: rgba,
            width: width,
            height: height,
            preferPureSwift: preferPureSwift
        )
    }
}

/// Shared pure-Swift helper for 1x native PNG screenshot encoding and capture filename
/// generation across macOS, Linux, and WebAssembly (WASI).
public enum RemoteScreenshotEncoder {
    /// Encodes an 8-bit RGBA8888 pixel buffer at exact 1x native pixel resolution as a
    /// lossless PNG (ISO/IEC 15948 / RFC 2083).
    ///
    /// On macOS, uses CoreGraphics straight-alpha lossless PNG compression with
    /// `shouldInterpolate: false` unless `preferPureSwift` is `true`; on Linux and WASI,
    /// encodes via pure-Swift ``MacIconParser/encodePNG(rgba:width:height:)``.
    ///
    /// - Parameters:
    ///   - rgba: Row-major RGBA8888 pixel buffer (`>= width * height * 4` bytes).
    ///   - width: Native framebuffer width in pixels (`> 0`).
    ///   - height: Native framebuffer height in pixels (`> 0`).
    ///   - preferPureSwift: When `true`, forces the pure-Swift ISO/IEC 15948 encoder
    ///     even on macOS for deterministic cross-platform byte output.
    /// - Returns: Valid PNG bytes (`\x89PNG\r\n\x1a\n` ... `IEND`), or `nil` on invalid input.
    public static func encodePNG(
        rgba: Data,
        width: Int,
        height: Int,
        preferPureSwift: Bool = false
    ) -> Data? {
        guard width > 0, height > 0 else { return nil }
        let (pixels, ov1) = width.multipliedReportingOverflow(by: height)
        guard !ov1 else { return nil }
        let (requiredBytes, ov2) = pixels.multipliedReportingOverflow(by: 4)
        guard !ov2, rgba.count >= requiredBytes else { return nil }

        let exactBuffer = rgba.count == requiredBytes ? rgba : Data(rgba.prefix(requiredBytes))
        if preferPureSwift {
            return MacIconParser.encodePNG(rgba: exactBuffer, width: width, height: height)
        }
        return MacIconParser.MacIcon(width: width, height: height, rgba: exactBuffer).toPNG()
    }

    /// Generates a clean, filesystem-safe default export filename for a Remote Control
    /// screenshot or screen recording (e.g. `"Quadra-700-20261228-203015.png"`).
    ///
    /// Uses pure UTC Gregorian calendar math rather than `DateFormatter` so formatting
    /// requires zero ICU dependencies and runs identically on WASI.
    public static func defaultFilename(
        computerName: String,
        fileExtension: String,
        date: Date = Date()
    ) -> String {
        let stem = sanitizeComputerName(computerName)
        let ext = String(fileExtension.filter { !$0.isWhitespace && !$0.isNewline && $0 != "." }).lowercased()
        let stamp = formatTimestampUTC(date)
        return "\(stem)-\(stamp).\(ext.isEmpty ? "png" : ext)"
    }

    /// Sanitizes a Classic Mac computer name into a portable filename stem.
    public static func sanitizeComputerName(_ raw: String) -> String {
        var out = ""
        var lastWasDash = false
        for scalar in raw.unicodeScalars {
            let v = scalar.value
            let isAlnum = (v >= 0x30 && v <= 0x39)
                || (v >= 0x41 && v <= 0x5A)
                || (v >= 0x61 && v <= 0x7A)
            if isAlnum {
                out.unicodeScalars.append(scalar)
                lastWasDash = false
            } else if !out.isEmpty && !lastWasDash {
                out.append("-")
                lastWasDash = true
            }
        }
        while out.last == "-" {
            out.removeLast()
        }
        return out.isEmpty ? "Classic-Mac" : String(out.prefix(40))
    }

    /// Formats `date` as `YYYYMMDD-HHMMSS` in UTC using Howard Hinnant's civil-from-days
    /// algorithm (no ICU / `DateFormatter` dependency, WASI-safe).
    public static func formatTimestampUTC(_ date: Date) -> String {
        let totalSeconds = Int64(date.timeIntervalSince1970.rounded(.down))
        let secsPerDay: Int64 = 86_400
        var days = totalSeconds / secsPerDay
        var rem = totalSeconds % secsPerDay
        if rem < 0 {
            rem += secsPerDay
            days -= 1
        }
        let hour = Int(rem / 3600)
        let minute = Int((rem % 3600) / 60)
        let second = Int(rem % 60)

        // Civil calendar conversion from Unix epoch day count (1970-01-01 = day 0).
        let z = days + 719_468
        let era = (z >= 0 ? z : z - 146_096) / 146_097
        let doe = z - era * 146_097
        let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146_096) / 365
        let y = yoe + era * 400
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let day = Int(doy - (153 * mp + 2) / 5 + 1)
        let month = Int(mp + (mp < 10 ? 3 : -9))
        let year = Int(y + (month <= 2 ? 1 : 0))

        func pad2(_ n: Int) -> String { n < 10 ? "0\(n)" : "\(n)" }
        func pad4(_ n: Int) -> String {
            let clamped = max(0, min(9999, n))
            let s = String(clamped)
            return String(repeating: "0", count: max(0, 4 - s.count)) + s
        }
        return "\(pad4(year))\(pad2(month))\(pad2(day))-\(pad2(hour))\(pad2(minute))\(pad2(second))"
    }
}
