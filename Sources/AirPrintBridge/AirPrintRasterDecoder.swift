// AirPrintRasterDecoder.swift
// AirPrintBridge
//
// Pure-Swift, WASI-safe, strict-memory-safe decoders (and reference encoders) for
// Apple Raster (`image/urf` / UNIRAST) and PWG Raster (`image/pwg-raster` / PWG 5102.4),
// allowing iOS, iPadOS, macOS, and Linux driverless AirPrint/IPP Everywhere print jobs
// to render to `[RasterPage]` with zero CUPS or external binary dependencies.
//
// Authoritative specifications:
// - Apple Raster / UNIRAST (`image/urf`, Apple AirPrint 1.4+ / CUPS `raster-stream.c`):
//   - 12-byte file header: `"UNIRAST\0"` (8B) + `pageCount` (UInt32BE; 0 = stream until EOF)
//   - 32-byte big-endian page header:
//     - offset 0: `bitsPerPixel` (1, 8, 16, 24, 32, 48)
//     - offset 1: `colorSpace` (0=sGray, 1=sRGB, 2=CIELab, 3=AdobeRGB, 4=DeviceW, 5=DeviceRGB, 6=DeviceCMYK)
//     - offset 2: `duplex` (0=none, 1=no-tumble, 2=tumble)
//     - offset 3: `quality` (3=draft, 4=normal, 5=high)
//     - offsets 12..15: `width` (UInt32BE), 16..19: `height` (UInt32BE), 20..23: `dpi` (UInt32BE)
//   - Line-based PackBits RLE:
//     - 1-byte `lineRepeat` (`0..255` -> emit line `lineRepeat + 1` times)
//     - Pixel control byte `code`:
//       - `0...127`: repeat next pixel `code + 1` times
//       - `128` (`0x80`): fill remainder of scanline with white (0xFF for W/RGB, 0x00 for CMYK)
//       - `129...255`: copy next `257 - code` literal pixels verbatim
// - PWG 5102.4-2012 (PWG Raster Format, Printer Working Group Candidate Standard):
//   - §4.2 Sync Word: `"RaS2"` (`0x52615332` BE) or `"2SaR"` (`0x32536152` LE)
//   - §4.3 Table 1: 1796-octet Page Header (`cups_page_header2_t`):
//     - offsets 276..283: `HWResolution[2]` (dpiX, dpiY)
//     - offsets 372..375: `cupsWidth`, 376..379: `cupsHeight`
//     - offsets 384..387: `cupsBitsPerColor`, 388..391: `cupsBitsPerPixel`
//     - offsets 392..395: `cupsBytesPerLine`, 396..399: `cupsColorOrder`, 400..403: `cupsColorSpace`
//   - §4.3.2 PackBits-like Compression:
//     - 1-byte `lineRepeat` (`0..255` -> repeat scanline `lineRepeat + 1` times)
//     - Control byte `code`:
//       - `0...127`: repeat next unit (`max(1, bpp/8)` bytes) `code + 1` times
//       - `128...255`: copy next `257 - code` literal units verbatim

#if os(WASI)
public import FoundationEssentials
import WASILibc
#else
public import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
#endif
public import PAPProtocol

// MARK: - Raster Decoding Errors

/// Errors raised while decoding malformed Apple URF (`image/urf`) or PWG-Raster (`image/pwg-raster`) streams.
public enum AirPrintRasterError: Error, Equatable, Sendable, CustomStringConvertible {
    case invalidMagic(expected: String)
    case truncatedHeader
    case truncatedData
    case invalidDimensions(width: Int, height: Int)
    case unsupportedColorFormat(colorSpace: UInt32, bitsPerPixel: Int)
    /// The job has more pages or pixels than its ``RasterJobLimits`` allow.
    case jobTooLarge

    public var description: String {
        switch self {
        case .invalidMagic(let expected):
            return "Invalid raster stream magic (expected \(expected))."
        case .truncatedHeader:
            return "Raster stream truncated inside file or page header."
        case .truncatedData:
            return "Raster stream truncated inside compressed scanline payload."
        case .invalidDimensions(let w, let h):
            return "Invalid or out-of-bounds raster page dimensions \(w)x\(h)."
        case .unsupportedColorFormat(let cs, let bpp):
            return "Unsupported raster color format (colorSpace=\(cs), bitsPerPixel=\(bpp))."
        case .jobTooLarge:
            return "Raster print job has too many pages or pixels."
        }
    }
}

#if !os(WASI)
extension AirPrintRasterError: LocalizedError {
    public var errorDescription: String? { description }
}
#endif

// MARK: - Apple URF (`image/urf`) Color Space & Decoder

/// Apple URF (`UNIRAST`) page header color space byte (offset 1 of the 32-byte URF page header).
public enum URFColorSpace: UInt8, Equatable, Sendable {
    /// 8-bit or 16-bit sGray luminance (`0` = black, `255` = white).
    case sGray = 0
    /// 24-bit or 48-bit sRGB.
    case sRGB = 1
    /// 24-bit CIE L*a*b*.
    case cieLab = 2
    /// 24-bit Adobe RGB.
    case adobeRGB = 3
    /// 8-bit Device Gray / White (`0` = black, `255` = white).
    case deviceGray = 4
    /// 24-bit Device RGB.
    case deviceRGB = 5
    /// 32-bit Device CMYK (`0` = no ink/white, `255` = full ink).
    case deviceCMYK = 6
}

/// Pure-Swift Apple Raster (`image/urf` / `UNIRAST`) decoder and reference encoder.
public enum AppleURFCodec {
    /// 8-byte `"UNIRAST\0"` file signature (Apple AirPrint URF).
    public static let fileMagic: [UInt8] = [0x55, 0x4E, 0x49, 0x52, 0x41, 0x53, 0x54, 0x00]
    /// Fixed 12-byte global file header (`"UNIRAST\0"` + 4-byte BE page count).
    public static let fileHeaderLength = 12
    /// Fixed 32-byte per-page header preceding each PackBits-compressed URF page.
    public static let pageHeaderLength = 32
    /// Maximum single-page dimension accepted to prevent OOM on corrupt headers.
    public static let maxDimension = 20_000
    /// Maximum total pixel count per page: 11 x 17 inches at 600 dpi. The largest page the
    /// bridge advertises (`media-supported`, `printer-resolution-supported`) is US Legal at 300 dpi.
    public static let maxPixelsPerPage = 6_600 * 10_200

    /// Returns `true` when `data` begins with the 8-byte `"UNIRAST\0"` magic.
    public static func isURF(_ data: Data) -> Bool {
        data.count >= fileMagic.count && data.starts(with: fileMagic)
    }

    /// Decode an Apple Raster (`image/urf`) byte stream into one or more RGBA ``RasterPage`` values.
    ///
    /// All pages stay in memory, so this throws ``AirPrintRasterError/jobTooLarge`` beyond
    /// `RasterJobLimits.collected`. Use ``decode(_:limits:onPage:)`` for untrusted jobs.
    public static func decode(_ data: Data) throws -> [RasterPage] {
        var pages: [RasterPage] = []
        try decode(data, limits: .collected) { pages.append($0) }
        return pages
    }

    /// Decode an Apple Raster (`image/urf`) byte stream one page at a time.
    ///
    /// PackBits repeat codes describe a whole blank page in a few bytes, so the stream length
    /// does not bound the decoded size; `limits` does.
    public static func decode(
        _ data: Data,
        limits: RasterJobLimits,
        onPage: (RasterPage) throws -> Void
    ) throws {
        let bytes = Array(data)
        guard bytes.count >= fileHeaderLength else {
            throw AirPrintRasterError.truncatedHeader
        }
        guard Array(bytes[0..<8]) == fileMagic else {
            throw AirPrintRasterError.invalidMagic(expected: "UNIRAST\\0")
        }

        let rawDeclaredPages = readUInt32BE(bytes, at: 8)
        let declaredPages = Int(exactly: rawDeclaredPages) ?? Int.max
        var cursor = fileHeaderLength
        var budget = RasterJobBudget(limits: limits)

        while cursor < bytes.count {
            if declaredPages > 0 && budget.pageCount >= declaredPages {
                break
            }
            guard cursor + pageHeaderLength <= bytes.count else {
                throw AirPrintRasterError.truncatedHeader
            }

            // Parse 32-byte big-endian Apple URF page header (32-bit `wasm32`-safe UInt32 bounds).
            let bpp = Int(bytes[cursor + 0])
            let rawColorSpace = bytes[cursor + 1]
            let rawWidth = readUInt32BE(bytes, at: cursor + 12)
            let rawHeight = readUInt32BE(bytes, at: cursor + 16)
            let rawDPI = readUInt32BE(bytes, at: cursor + 20)
            cursor += pageHeaderLength

            guard rawWidth > 0, rawHeight > 0,
                  rawWidth <= UInt32(maxDimension), rawHeight <= UInt32(maxDimension),
                  let width = Int(exactly: rawWidth),
                  let height = Int(exactly: rawHeight),
                  UInt64(rawWidth) * UInt64(rawHeight) <= UInt64(maxPixelsPerPage) else {
                throw AirPrintRasterError.invalidDimensions(
                    width: Int(exactly: rawWidth) ?? Int.max,
                    height: Int(exactly: rawHeight) ?? Int.max
                )
            }
            let dpi = max(72, Int(min(rawDPI, 9600)))

            guard let colorSpace = URFColorSpace(rawValue: rawColorSpace) else {
                throw AirPrintRasterError.unsupportedColorFormat(colorSpace: UInt32(rawColorSpace), bitsPerPixel: bpp)
            }

            let bytesPerPixel: Int
            switch (colorSpace, bpp) {
            case (.sGray, 8), (.deviceGray, 8): bytesPerPixel = 1
            case (.sGray, 16), (.deviceGray, 16): bytesPerPixel = 2
            case (.sRGB, 24), (.adobeRGB, 24), (.deviceRGB, 24), (.cieLab, 24): bytesPerPixel = 3
            case (.sRGB, 48), (.adobeRGB, 48), (.deviceRGB, 48): bytesPerPixel = 6
            case (.deviceCMYK, 32): bytesPerPixel = 4
            default:
                throw AirPrintRasterError.unsupportedColorFormat(colorSpace: UInt32(rawColorSpace), bitsPerPixel: bpp)
            }

            // White fill byte for `0x80` EOL marker: 0x00 (no ink) for CMYK, 0xFF (full white) for luminance/RGB.
            let whiteFillByte: UInt8 = (colorSpace == .deviceCMYK) ? 0x00 : 0xFF
            guard budget.reservePage(width: width, height: height) else {
                throw AirPrintRasterError.jobTooLarge
            }
            var page = RasterPage(width: width, height: height, dpiX: dpi, dpiY: dpi)
            var scanline = [UInt8](repeating: whiteFillByte, count: width * bytesPerPixel)

            var y = 0
            while y < height {
                guard cursor < bytes.count else {
                    throw AirPrintRasterError.truncatedData
                }
                // First byte of every URF scanline is the line-repeat count (`repeat + 1` rows).
                let lineRepeat = Int(bytes[cursor]) + 1
                cursor += 1

                var pixelX = 0
                while pixelX < width {
                    guard cursor < bytes.count else {
                        throw AirPrintRasterError.truncatedData
                    }
                    let code = bytes[cursor]
                    cursor += 1

                    if code == 0x80 {
                        // URF EOL marker: fill all remaining pixels on this scanline with white.
                        let startByte = pixelX * bytesPerPixel
                        for idx in startByte..<scanline.count {
                            scanline[idx] = whiteFillByte
                        }
                        pixelX = width
                    } else if code < 0x80 {
                        // Repeat next single pixel (`code + 1` times).
                        let count = min(Int(code) + 1, width - pixelX)
                        guard cursor + bytesPerPixel <= bytes.count else {
                            throw AirPrintRasterError.truncatedData
                        }
                        for _ in 0..<count {
                            let dst = pixelX * bytesPerPixel
                            for b in 0..<bytesPerPixel {
                                scanline[dst + b] = bytes[cursor + b]
                            }
                            pixelX += 1
                        }
                        cursor += bytesPerPixel
                    } else {
                        // Literal run: copy `257 - code` verbatim pixels.
                        let rawCount = 257 - Int(code)
                        let byteLen = rawCount * bytesPerPixel
                        guard cursor + byteLen <= bytes.count else {
                            throw AirPrintRasterError.truncatedData
                        }
                        let copyPixels = min(rawCount, width - pixelX)
                        let dst = pixelX * bytesPerPixel
                        for i in 0..<(copyPixels * bytesPerPixel) {
                            scanline[dst + i] = bytes[cursor + i]
                        }
                        pixelX += copyPixels
                        cursor += byteLen
                    }
                }

                // Convert decoded scanline into RGBA and emit `lineRepeat` rows.
                let rowsToEmit = min(lineRepeat, height - y)
                let rgbaRow = convertURFScanlineToRGBA(
                    scanline,
                    width: width,
                    colorSpace: colorSpace,
                    bitsPerPixel: bpp
                )
                let rowBytes = width * 4
                for rep in 0..<rowsToEmit {
                    let rowStart = (y + rep) * rowBytes
                    page.rgba.replaceSubrange(rowStart..<(rowStart + rowBytes), with: rgbaRow)
                }
                page.hasInk = true
                y += rowsToEmit
            }

            try onPage(page)
        }
    }

    /// Encode one or more RGBA ``RasterPage`` values into an Apple Raster (`image/urf`) stream.
    ///
    /// Useful for loopback integration tests and AirPrint protocol validation.
    public static func encode(
        _ pages: [RasterPage],
        colorSpace: URFColorSpace = .sRGB
    ) -> Data {
        var out = Data()
        out.append(contentsOf: fileMagic)
        appendUInt32BE(&out, UInt32(pages.count))

        let bpp: UInt8
        let bytesPerPixel: Int
        switch colorSpace {
        case .sGray, .deviceGray:
            bpp = 8; bytesPerPixel = 1
        case .deviceCMYK:
            bpp = 32; bytesPerPixel = 4
        case .sRGB, .adobeRGB, .deviceRGB, .cieLab:
            bpp = 24; bytesPerPixel = 3
        }

        for page in pages {
            // 32-byte big-endian URF page header.
            var header = [UInt8](repeating: 0, count: pageHeaderLength)
            header[0] = bpp
            header[1] = colorSpace.rawValue
            header[2] = 0 // simplex
            header[3] = 4 // normal quality
            writeUInt32BE(&header, at: 12, value: UInt32(page.width))
            writeUInt32BE(&header, at: 16, value: UInt32(page.height))
            writeUInt32BE(&header, at: 20, value: UInt32(max(72, page.dpiX)))
            out.append(contentsOf: header)

            // Convert each row and PackBits-compress with line-repeat coalescing.
            var y = 0
            while y < page.height {
                let row = extractURFRow(page: page, y: y, colorSpace: colorSpace)
                var repeatLines = 0
                while y + repeatLines + 1 < page.height && repeatLines < 255 {
                    let nextRow = extractURFRow(page: page, y: y + repeatLines + 1, colorSpace: colorSpace)
                    if nextRow == row {
                        repeatLines += 1
                    } else {
                        break
                    }
                }
                out.append(UInt8(repeatLines))
                encodePackBitsLine(row, width: page.width, bytesPerPixel: bytesPerPixel, useURFEOL: true, whiteByte: colorSpace == .deviceCMYK ? 0x00 : 0xFF, into: &out)
                y += repeatLines + 1
            }
        }

        return out
    }

    private static func extractURFRow(page: RasterPage, y: Int, colorSpace: URFColorSpace) -> [UInt8] {
        var row: [UInt8] = []
        switch colorSpace {
        case .sGray, .deviceGray:
            row.reserveCapacity(page.width)
            for x in 0..<page.width {
                row.append(rgbLuminance(page.pixel(x: x, y: y)))
            }
        case .deviceCMYK:
            row.reserveCapacity(page.width * 4)
            for x in 0..<page.width {
                let px = page.pixel(x: x, y: y)
                let r = Int(px.r), g = Int(px.g), b = Int(px.b)
                let k = 255 - max(r, max(g, b))
                if k == 255 {
                    row.append(contentsOf: [0, 0, 0, 255])
                } else {
                    let denom = 255 - k
                    let c = UInt8(clamping: ((255 - r - k) * 255) / denom)
                    let m = UInt8(clamping: ((255 - g - k) * 255) / denom)
                    let yy = UInt8(clamping: ((255 - b - k) * 255) / denom)
                    row.append(contentsOf: [c, m, yy, UInt8(k)])
                }
            }
        case .sRGB, .adobeRGB, .deviceRGB, .cieLab:
            row.reserveCapacity(page.width * 3)
            for x in 0..<page.width {
                let px = page.pixel(x: x, y: y)
                row.append(contentsOf: [px.r, px.g, px.b])
            }
        }
        return row
    }

    private static func convertURFScanlineToRGBA(
        _ scanline: [UInt8],
        width: Int,
        colorSpace: URFColorSpace,
        bitsPerPixel: Int
    ) -> [UInt8] {
        var rgba = [UInt8](repeating: 255, count: width * 4)
        switch (colorSpace, bitsPerPixel) {
        case (.sGray, 8), (.deviceGray, 8):
            for x in 0..<width {
                let g = scanline[x]
                let o = x * 4
                rgba[o] = g; rgba[o + 1] = g; rgba[o + 2] = g; rgba[o + 3] = 255
            }
        case (.sGray, 16), (.deviceGray, 16):
            for x in 0..<width {
                // High byte of 16-bit big-endian luminance.
                let g = scanline[x * 2]
                let o = x * 4
                rgba[o] = g; rgba[o + 1] = g; rgba[o + 2] = g; rgba[o + 3] = 255
            }
        case (.sRGB, 24), (.adobeRGB, 24), (.deviceRGB, 24):
            for x in 0..<width {
                let s = x * 3
                let o = x * 4
                rgba[o] = scanline[s]; rgba[o + 1] = scanline[s + 1]; rgba[o + 2] = scanline[s + 2]; rgba[o + 3] = 255
            }
        case (.sRGB, 48), (.adobeRGB, 48), (.deviceRGB, 48):
            for x in 0..<width {
                let s = x * 6
                let o = x * 4
                rgba[o] = scanline[s]; rgba[o + 1] = scanline[s + 2]; rgba[o + 2] = scanline[s + 4]; rgba[o + 3] = 255
            }
        case (.deviceCMYK, 32):
            for x in 0..<width {
                let s = x * 4
                let (r, g, b) = cmykToRGB(c: scanline[s], m: scanline[s + 1], y: scanline[s + 2], k: scanline[s + 3])
                let o = x * 4
                rgba[o] = r; rgba[o + 1] = g; rgba[o + 2] = b; rgba[o + 3] = 255
            }
        case (.cieLab, 24):
            for x in 0..<width {
                let s = x * 3
                let (r, g, b) = cieLabToRGB(lByte: scanline[s], aByte: scanline[s + 1], bByte: scanline[s + 2])
                let o = x * 4
                rgba[o] = r; rgba[o + 1] = g; rgba[o + 2] = b; rgba[o + 3] = 255
            }
        default:
            break
        }
        return rgba
    }
}

// MARK: - PWG Raster (`image/pwg-raster`, PWG 5102.4) Decoder & Reference Encoder

/// PWG 5102.4 (`cupsColorSpace`) values supported by ``PWGRasterCodec``.
public enum PWGRasterColorSpace: UInt32, Equatable, Sendable {
    /// DeviceGray luminance (`0` = black, `255` = white).
    case deviceGray = 0
    /// DeviceRGB.
    case deviceRGB = 1
    /// DeviceK black ink (`0` = white / no ink, `1`/`255` = black ink).
    case black = 3
    /// DeviceCMYK (`0` = no ink / white, `255` = full ink).
    case cmyk = 6
    /// sGray gamma 2.2 luminance (`0` = black, `255` = white; PWG 5102.4 §4.3).
    case sGray = 18
    /// sRGB (PWG 5102.4 §4.3).
    case sRGB = 19
    /// AdobeRGB (PWG 5102.4 §4.3).
    case adobeRGB = 20
}

/// Pure-Swift PWG Raster (`image/pwg-raster`, PWG 5102.4-2012) decoder and reference encoder.
public enum PWGRasterCodec {
    /// Big-endian PWG Raster v2 sync word `"RaS2"` (`0x52615332`, PWG 5102.4 §4.2).
    public static let syncBigEndian: [UInt8] = [0x52, 0x61, 0x53, 0x32]
    /// Little-endian PWG Raster v2 sync word `"2SaR"` (`0x32536152`, CUPS Raster v2).
    public static let syncLittleEndian: [UInt8] = [0x32, 0x53, 0x61, 0x52]
    /// Fixed 1796-octet PWG Raster page header (`cups_page_header2_t`, PWG 5102.4 §4.3 Table 1).
    public static let pageHeaderLength = 1796

    /// Returns `true` when `data` begins with `"RaS2"` or `"2SaR"`.
    public static func isPWGRaster(_ data: Data) -> Bool {
        data.count >= 4 && (data.starts(with: syncBigEndian) || data.starts(with: syncLittleEndian))
    }

    /// Decode a PWG 5102.4 (`image/pwg-raster`) byte stream into RGBA ``RasterPage`` values.
    ///
    /// All pages stay in memory, so this throws ``AirPrintRasterError/jobTooLarge`` beyond
    /// `RasterJobLimits.collected`. Use ``decode(_:limits:onPage:)`` for untrusted jobs.
    public static func decode(_ data: Data) throws -> [RasterPage] {
        var pages: [RasterPage] = []
        try decode(data, limits: .collected) { pages.append($0) }
        return pages
    }

    /// Decode a PWG 5102.4 (`image/pwg-raster`) byte stream one page at a time, within `limits`.
    public static func decode(
        _ data: Data,
        limits: RasterJobLimits,
        onPage: (RasterPage) throws -> Void
    ) throws {
        let bytes = Array(data)
        guard bytes.count >= 4 else {
            throw AirPrintRasterError.truncatedHeader
        }

        let littleEndian: Bool
        if Array(bytes[0..<4]) == syncBigEndian {
            littleEndian = false
        } else if Array(bytes[0..<4]) == syncLittleEndian {
            littleEndian = true
        } else {
            throw AirPrintRasterError.invalidMagic(expected: "RaS2")
        }

        var cursor = 4
        var budget = RasterJobBudget(limits: limits)

        while cursor < bytes.count {
            guard cursor + pageHeaderLength <= bytes.count else {
                throw AirPrintRasterError.truncatedHeader
            }

            // PWG 5102.4 §4.3 Table 1 (`cups_page_header2_t`) fixed byte offsets (32-bit `wasm32`-safe).
            let rawDpiX = readUInt32(bytes, at: cursor + 276, littleEndian: littleEndian)
            let rawDpiY = readUInt32(bytes, at: cursor + 280, littleEndian: littleEndian)
            let rawWidth = readUInt32(bytes, at: cursor + 372, littleEndian: littleEndian)
            let rawHeight = readUInt32(bytes, at: cursor + 376, littleEndian: littleEndian)
            let rawBitsPerColor = readUInt32(bytes, at: cursor + 384, littleEndian: littleEndian)
            let rawBitsPerPixel = readUInt32(bytes, at: cursor + 388, littleEndian: littleEndian)
            let rawBytesPerLine = readUInt32(bytes, at: cursor + 392, littleEndian: littleEndian)
            let rawColorSpace = readUInt32(bytes, at: cursor + 400, littleEndian: littleEndian)
            cursor += pageHeaderLength

            guard rawWidth > 0, rawHeight > 0,
                  rawWidth <= UInt32(AppleURFCodec.maxDimension),
                  rawHeight <= UInt32(AppleURFCodec.maxDimension),
                  let width = Int(exactly: rawWidth),
                  let height = Int(exactly: rawHeight),
                  UInt64(rawWidth) * UInt64(rawHeight) <= UInt64(AppleURFCodec.maxPixelsPerPage),
                  rawBytesPerLine > 0,
                  let bytesPerLine = Int(exactly: rawBytesPerLine),
                  bytesPerLine <= AppleURFCodec.maxDimension * 8 else {
                throw AirPrintRasterError.invalidDimensions(
                    width: Int(exactly: rawWidth) ?? Int.max,
                    height: Int(exactly: rawHeight) ?? Int.max
                )
            }
            let dpiX = max(72, Int(min(rawDpiX, 9600)))
            let dpiY = max(72, Int(min(rawDpiY, 9600)))
            let bitsPerColor = Int(min(rawBitsPerColor, 64))
            let bitsPerPixel = Int(min(rawBitsPerPixel, 256))

            guard let colorSpace = PWGRasterColorSpace(rawValue: rawColorSpace) else {
                throw AirPrintRasterError.unsupportedColorFormat(colorSpace: rawColorSpace, bitsPerPixel: bitsPerPixel)
            }

            // Validate supported (colorSpace, bitsPerColor, bitsPerPixel) combinations per PWG 5102.4 §4.3.
            let unitBytes: Int
            switch (colorSpace, bitsPerColor, bitsPerPixel) {
            case (.black, 1, 1), (.deviceGray, 1, 1), (.sGray, 1, 1):
                unitBytes = 1
            case (.black, 8, 8), (.deviceGray, 8, 8), (.sGray, 8, 8):
                unitBytes = 1
            case (.black, 16, 16), (.deviceGray, 16, 16), (.sGray, 16, 16):
                unitBytes = 2
            case (.deviceRGB, 8, 24), (.sRGB, 8, 24), (.adobeRGB, 8, 24):
                unitBytes = 3
            case (.deviceRGB, 16, 48), (.sRGB, 16, 48), (.adobeRGB, 16, 48):
                unitBytes = 6
            case (.cmyk, 8, 32):
                unitBytes = 4
            default:
                throw AirPrintRasterError.unsupportedColorFormat(colorSpace: rawColorSpace, bitsPerPixel: bitsPerPixel)
            }

            guard budget.reservePage(width: width, height: height) else {
                throw AirPrintRasterError.jobTooLarge
            }
            var page = RasterPage(width: width, height: height, dpiX: dpiX, dpiY: dpiY)
            var lineBuf = [UInt8](repeating: 0, count: bytesPerLine)

            var y = 0
            while y < height {
                guard cursor < bytes.count else {
                    throw AirPrintRasterError.truncatedData
                }
                // PWG 5102.4 §4.3.2: 1-octet line repeat count (`repeat + 1` rows).
                let lineRepeat = Int(bytes[cursor]) + 1
                cursor += 1

                var bytePos = 0
                while bytePos < bytesPerLine {
                    guard cursor < bytes.count else {
                        throw AirPrintRasterError.truncatedData
                    }
                    let code = bytes[cursor]
                    cursor += 1

                    if code < 0x80 {
                        // Repeat next `unitBytes` pixel/byte unit `code + 1` times.
                        let repeatUnits = Int(code) + 1
                        guard cursor + unitBytes <= bytes.count else {
                            throw AirPrintRasterError.truncatedData
                        }
                        for _ in 0..<repeatUnits {
                            let remain = bytesPerLine - bytePos
                            guard remain > 0 else { break }
                            let copyLen = min(unitBytes, remain)
                            for b in 0..<copyLen {
                                lineBuf[bytePos + b] = bytes[cursor + b]
                            }
                            bytePos += copyLen
                        }
                        cursor += unitBytes
                    } else {
                        // PWG 5102.4 §4.3.2: `128...255` copies `257 - code` literal units verbatim.
                        let literalUnits = 257 - Int(code)
                        let totalBytes = literalUnits * unitBytes
                        guard cursor + totalBytes <= bytes.count else {
                            throw AirPrintRasterError.truncatedData
                        }
                        let copyLen = min(totalBytes, bytesPerLine - bytePos)
                        for i in 0..<copyLen {
                            lineBuf[bytePos + i] = bytes[cursor + i]
                        }
                        bytePos += copyLen
                        cursor += totalBytes
                    }
                }

                let rowsToEmit = min(lineRepeat, height - y)
                let rgbaRow = convertPWGLineToRGBA(
                    lineBuf,
                    width: width,
                    colorSpace: colorSpace,
                    bitsPerColor: bitsPerColor,
                    littleEndian: littleEndian
                )
                let rowBytes = width * 4
                for rep in 0..<rowsToEmit {
                    let rowStart = (y + rep) * rowBytes
                    page.rgba.replaceSubrange(rowStart..<(rowStart + rowBytes), with: rgbaRow)
                }
                page.hasInk = true
                y += rowsToEmit
            }

            try onPage(page)
        }
    }

    /// Encode one or more RGBA ``RasterPage`` values into a big-endian PWG 5102.4 (`RaS2`) stream.
    public static func encode(
        _ pages: [RasterPage],
        colorSpace: PWGRasterColorSpace = .sRGB,
        bitsPerColor: Int = 8
    ) -> Data {
        var out = Data(syncBigEndian)
        for page in pages {
            let numColors: Int
            switch colorSpace {
            case .black, .deviceGray, .sGray: numColors = 1
            case .deviceRGB, .sRGB, .adobeRGB: numColors = 3
            case .cmyk: numColors = 4
            }
            let bpp = numColors * bitsPerColor
            let bytesPerLine = (page.width * bpp + 7) / 8
            let unitBytes = max(1, bpp / 8)
            let unitsPerLine = bytesPerLine / unitBytes

            var header = [UInt8](repeating: 0, count: pageHeaderLength)
            // MediaClass[64] = "PwgRaster" (PWG 5102.4 §4.3)
            let mediaClass = Array("PwgRaster".utf8)
            header.replaceSubrange(0..<mediaClass.count, with: mediaClass)
            writeUInt32BE(&header, at: 276, value: UInt32(max(72, page.dpiX)))
            writeUInt32BE(&header, at: 280, value: UInt32(max(72, page.dpiY)))
            writeUInt32BE(&header, at: 372, value: UInt32(page.width))
            writeUInt32BE(&header, at: 376, value: UInt32(page.height))
            writeUInt32BE(&header, at: 384, value: UInt32(bitsPerColor))
            writeUInt32BE(&header, at: 388, value: UInt32(bpp))
            writeUInt32BE(&header, at: 392, value: UInt32(bytesPerLine))
            writeUInt32BE(&header, at: 396, value: 0) // chunked
            writeUInt32BE(&header, at: 400, value: colorSpace.rawValue)
            writeUInt32BE(&header, at: 420, value: UInt32(numColors))
            out.append(contentsOf: header)

            var y = 0
            while y < page.height {
                let row = extractPWGRow(page: page, y: y, colorSpace: colorSpace, bitsPerColor: bitsPerColor, bytesPerLine: bytesPerLine)
                var repeatLines = 0
                while y + repeatLines + 1 < page.height && repeatLines < 255 {
                    let nextRow = extractPWGRow(page: page, y: y + repeatLines + 1, colorSpace: colorSpace, bitsPerColor: bitsPerColor, bytesPerLine: bytesPerLine)
                    if nextRow == row {
                        repeatLines += 1
                    } else {
                        break
                    }
                }
                out.append(UInt8(repeatLines))
                encodePackBitsLine(row, width: unitsPerLine, bytesPerPixel: unitBytes, useURFEOL: false, whiteByte: 0xFF, into: &out)
                y += repeatLines + 1
            }
        }
        return out
    }

    private static func extractPWGRow(
        page: RasterPage,
        y: Int,
        colorSpace: PWGRasterColorSpace,
        bitsPerColor: Int,
        bytesPerLine: Int
    ) -> [UInt8] {
        if bitsPerColor == 1 {
            var row = [UInt8](repeating: 0, count: bytesPerLine)
            for x in 0..<page.width {
                let luma = Int(rgbLuminance(page.pixel(x: x, y: y)))
                let bitIsSet = (colorSpace == .black) ? (luma < 128) : (luma >= 128)
                if bitIsSet {
                    row[x >> 3] |= (0x80 >> (x & 7))
                }
            }
            return row
        }
        var row: [UInt8] = []
        row.reserveCapacity(bytesPerLine)
        for x in 0..<page.width {
            let px = page.pixel(x: x, y: y)
            switch colorSpace {
            case .black:
                row.append(255 - rgbLuminance(px))
            case .deviceGray, .sGray:
                row.append(rgbLuminance(px))
            case .deviceRGB, .sRGB, .adobeRGB:
                row.append(contentsOf: [px.r, px.g, px.b])
            case .cmyk:
                let r = Int(px.r), g = Int(px.g), b = Int(px.b)
                let k = 255 - max(r, max(g, b))
                if k == 255 {
                    row.append(contentsOf: [0, 0, 0, 255])
                } else {
                    let denom = 255 - k
                    row.append(UInt8(clamping: ((255 - r - k) * 255) / denom))
                    row.append(UInt8(clamping: ((255 - g - k) * 255) / denom))
                    row.append(UInt8(clamping: ((255 - b - k) * 255) / denom))
                    row.append(UInt8(k))
                }
            }
        }
        return row
    }

    private static func convertPWGLineToRGBA(
        _ line: [UInt8],
        width: Int,
        colorSpace: PWGRasterColorSpace,
        bitsPerColor: Int,
        littleEndian: Bool
    ) -> [UInt8] {
        var rgba = [UInt8](repeating: 255, count: width * 4)
        let highByteOffset = littleEndian ? 1 : 0
        switch (colorSpace, bitsPerColor) {
        case (.black, 1):
            // 1-bit K: bit 1 = black ink (0), bit 0 = white paper (255), MSB first.
            for x in 0..<width {
                let byteIdx = x >> 3
                let bit = (byteIdx < line.count) ? ((line[byteIdx] & (0x80 >> (x & 7))) != 0) : false
                let v: UInt8 = bit ? 0 : 255
                let o = x * 4
                rgba[o] = v; rgba[o + 1] = v; rgba[o + 2] = v; rgba[o + 3] = 255
            }
        case (.deviceGray, 1), (.sGray, 1):
            // 1-bit W: bit 1 = white (255), bit 0 = black (0), MSB first.
            for x in 0..<width {
                let byteIdx = x >> 3
                let bit = (byteIdx < line.count) ? ((line[byteIdx] & (0x80 >> (x & 7))) != 0) : true
                let v: UInt8 = bit ? 255 : 0
                let o = x * 4
                rgba[o] = v; rgba[o + 1] = v; rgba[o + 2] = v; rgba[o + 3] = 255
            }
        case (.black, 8):
            for x in 0..<width where x < line.count {
                let v = 255 &- line[x]
                let o = x * 4
                rgba[o] = v; rgba[o + 1] = v; rgba[o + 2] = v; rgba[o + 3] = 255
            }
        case (.deviceGray, 8), (.sGray, 8):
            for x in 0..<width where x < line.count {
                let v = line[x]
                let o = x * 4
                rgba[o] = v; rgba[o + 1] = v; rgba[o + 2] = v; rgba[o + 3] = 255
            }
        case (.black, 16):
            for x in 0..<width where (x * 2 + 1) < line.count {
                let v = 255 &- line[x * 2 + highByteOffset]
                let o = x * 4
                rgba[o] = v; rgba[o + 1] = v; rgba[o + 2] = v; rgba[o + 3] = 255
            }
        case (.deviceGray, 16), (.sGray, 16):
            for x in 0..<width where (x * 2 + 1) < line.count {
                let v = line[x * 2 + highByteOffset]
                let o = x * 4
                rgba[o] = v; rgba[o + 1] = v; rgba[o + 2] = v; rgba[o + 3] = 255
            }
        case (.deviceRGB, 8), (.sRGB, 8), (.adobeRGB, 8):
            for x in 0..<width where (x * 3 + 2) < line.count {
                let s = x * 3
                let o = x * 4
                rgba[o] = line[s]; rgba[o + 1] = line[s + 1]; rgba[o + 2] = line[s + 2]; rgba[o + 3] = 255
            }
        case (.deviceRGB, 16), (.sRGB, 16), (.adobeRGB, 16):
            for x in 0..<width where (x * 6 + 5) < line.count {
                let s = x * 6
                let o = x * 4
                rgba[o] = line[s + highByteOffset]
                rgba[o + 1] = line[s + 2 + highByteOffset]
                rgba[o + 2] = line[s + 4 + highByteOffset]
                rgba[o + 3] = 255
            }
        case (.cmyk, 8):
            for x in 0..<width where (x * 4 + 3) < line.count {
                let s = x * 4
                let (r, g, b) = cmykToRGB(c: line[s], m: line[s + 1], y: line[s + 2], k: line[s + 3])
                let o = x * 4
                rgba[o] = r; rgba[o + 1] = g; rgba[o + 2] = b; rgba[o + 3] = 255
            }
        default:
            break
        }
        return rgba
    }
}

// MARK: - Shared PackBits Compression & Color Conversion Helpers

private func encodePackBitsLine(
    _ row: [UInt8],
    width: Int,
    bytesPerPixel: Int,
    useURFEOL: Bool,
    whiteByte: UInt8,
    into out: inout Data
) {
    func pixelEqual(_ a: Int, _ b: Int) -> Bool {
        let oa = a * bytesPerPixel
        let ob = b * bytesPerPixel
        for i in 0..<bytesPerPixel {
            if row[oa + i] != row[ob + i] { return false }
        }
        return true
    }

    var effectiveWidth = width
    if useURFEOL {
        while effectiveWidth > 0 {
            let base = (effectiveWidth - 1) * bytesPerPixel
            var allWhite = true
            for i in 0..<bytesPerPixel where row[base + i] != whiteByte {
                allWhite = false
                break
            }
            if allWhite {
                effectiveWidth -= 1
            } else {
                break
            }
        }
    }

    var x = 0
    while x < effectiveWidth {
        var run = 1
        while x + run < effectiveWidth && run < 128 && pixelEqual(x, x + run) {
            run += 1
        }
        if run >= 2 || x + 1 == effectiveWidth {
            // Repeat run: `0...127` repeats next single pixel `run` times.
            out.append(UInt8(run - 1))
            let base = x * bytesPerPixel
            out.append(contentsOf: row[base..<(base + bytesPerPixel)])
            x += run
        } else {
            // Literal run of 2...128 units: `code = 257 - count` (`129...255`).
            let litStart = x
            var litCount = 0
            while x < effectiveWidth && litCount < 128 {
                if x + 1 < effectiveWidth && pixelEqual(x, x + 1) && litCount >= 2 {
                    break
                }
                x += 1
                litCount += 1
            }
            if litCount == 1 {
                out.append(0)
                let base = litStart * bytesPerPixel
                out.append(contentsOf: row[base..<(base + bytesPerPixel)])
            } else {
                out.append(UInt8(257 - litCount))
                let startByte = litStart * bytesPerPixel
                let endByte = (litStart + litCount) * bytesPerPixel
                out.append(contentsOf: row[startByte..<endByte])
            }
        }
    }

    if useURFEOL && effectiveWidth < width {
        out.append(0x80)
    }
}

private func cmykToRGB(c: UInt8, m: UInt8, y: UInt8, k: UInt8) -> (UInt8, UInt8, UInt8) {
    let invK = 255 - Int(k)
    let r = UInt8(((255 - Int(c)) * invK) / 255)
    let g = UInt8(((255 - Int(m)) * invK) / 255)
    let b = UInt8(((255 - Int(y)) * invK) / 255)
    return (r, g, b)
}

private func cieLabToRGB(lByte: UInt8, aByte: UInt8, bByte: UInt8) -> (UInt8, UInt8, UInt8) {
    // CIE L*a*b* (ICC 8-bit encoding: L* = lByte * 100/255, a* = aByte - 128, b* = bByte - 128) -> D65 sRGB.
    let L = Double(lByte) * (100.0 / 255.0)
    let a = Double(aByte) - 128.0
    let b = Double(bByte) - 128.0
    let fy = (L + 16.0) / 116.0
    let fx = fy + a / 500.0
    let fz = fy - b / 200.0
    func finv(_ t: Double) -> Double {
        let delta = 6.0 / 29.0
        return t > delta ? t * t * t : 3.0 * delta * delta * (t - 4.0 / 29.0)
    }
    let X = 0.95047 * finv(fx)
    let Y = 1.00000 * finv(fy)
    let Z = 1.08883 * finv(fz)
    func toSRGB(_ linear: Double) -> UInt8 {
        let clamped = max(0.0, min(1.0, linear))
        let gamma = clamped <= 0.0031308
            ? 12.92 * clamped
            : 1.055 * doublePow(clamped, 1.0 / 2.4) - 0.055
        return UInt8(max(0, min(255, Int((gamma * 255.0).rounded()))))
    }
    let r = toSRGB(3.2406 * X - 1.5372 * Y - 0.4986 * Z)
    let g = toSRGB(-0.9689 * X + 1.8758 * Y + 0.0415 * Z)
    let bl = toSRGB(0.0557 * X - 0.2040 * Y + 1.0570 * Z)
    return (r, g, bl)
}

private func rgbLuminance(_ px: RasterColor) -> UInt8 {
    let r = Int(px.r) * 299
    let g = Int(px.g) * 587
    let b = Int(px.b) * 114
    let sum = (r + g + b) / 1000
    return UInt8(clamping: sum)
}

private func doublePow(_ base: Double, _ exponent: Double) -> Double {
    #if os(WASI)
    return WASILibc.pow(base, exponent)
    #elseif canImport(Darwin)
    return Darwin.pow(base, exponent)
    #elseif canImport(Glibc)
    return Glibc.pow(base, exponent)
    #else
    return pow(base, exponent)
    #endif
}

private func readUInt32BE(_ bytes: [UInt8], at offset: Int) -> UInt32 {
    (UInt32(bytes[offset]) << 24)
        | (UInt32(bytes[offset + 1]) << 16)
        | (UInt32(bytes[offset + 2]) << 8)
        | UInt32(bytes[offset + 3])
}

private func readUInt32(_ bytes: [UInt8], at offset: Int, littleEndian: Bool) -> UInt32 {
    if littleEndian {
        return UInt32(bytes[offset])
            | (UInt32(bytes[offset + 1]) << 8)
            | (UInt32(bytes[offset + 2]) << 16)
            | (UInt32(bytes[offset + 3]) << 24)
    }
    return readUInt32BE(bytes, at: offset)
}

private func appendUInt32BE(_ out: inout Data, _ value: UInt32) {
    out.append(UInt8((value >> 24) & 0xFF))
    out.append(UInt8((value >> 16) & 0xFF))
    out.append(UInt8((value >> 8) & 0xFF))
    out.append(UInt8(value & 0xFF))
}

private func writeUInt32BE(_ buf: inout [UInt8], at offset: Int, value: UInt32) {
    buf[offset] = UInt8((value >> 24) & 0xFF)
    buf[offset + 1] = UInt8((value >> 16) & 0xFF)
    buf[offset + 2] = UInt8((value >> 8) & 0xFF)
    buf[offset + 3] = UInt8(value & 0xFF)
}
