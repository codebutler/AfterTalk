// RasterPageImage.swift
// PAPProtocol
//
// Pure-Swift, WASI-safe RGBA page raster canvas, subtractive CMYK/ribbon ink blending,
// optional classic green-bar tractor-feed paper rendering, built-in 8x8 ASCII/MacRoman
// bitmap font, pure-Swift RFC 1950/1951 zlib encoder, PNG encoder (ISO/IEC 15948 /
// RFC 2083), and multi-page PDF 1.4 writer (ISO 32000-1).
//
// Specification references:
// - PNG (Portable Network Graphics) Specification, ISO/IEC 15948 / RFC 2083:
//   8-byte signature (§5.2), chunk layout Length/Type/Data/CRC-32 (§5.3),
//   IHDR (§11.2.2), pHYs (§11.3.5.3), IDAT (§11.2.4), IEND (§11.2.5),
//   CRC-32 polynomial 0xEDB88320 (Annex D).
// - ZLIB Compressed Data Format Specification, RFC 1950:
//   2-byte header (CMF=0x78, FLG=0x01; §2.2) + DEFLATE payload + 4-byte Adler-32 (§2.2, §9).
// - DEFLATE Compressed Data Format Specification, RFC 1951:
//   Fixed Huffman coding (§3.2.6) and stored blocks (§3.2.4).
// - Document Management — Portable Document Format (PDF 1.4), ISO 32000-1:
//   Header (§7.5.2), Indirect Objects (§7.3.10), Page Tree & MediaBox (§7.7.3),
//   Image XObject /DeviceRGB + /FlateDecode (§8.9.5), Cross-Reference Table (§7.5.4),
//   File Trailer (§7.5.5).

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
#if canImport(zlib)
import zlib
#endif
#endif
public import Utilities

// MARK: - RGBA Color & Subtractive Blending

/// Straight-alpha 8-bit RGBA color used by ``RasterPage`` and vintage printer decoders.
public struct RasterColor: Equatable, Sendable {
    public var r: UInt8
    public var g: UInt8
    public var b: UInt8
    public var a: UInt8

    /// Create an RGBA color (defaults to opaque alpha `255`).
    public init(r: UInt8, g: UInt8, b: UInt8, a: UInt8 = 255) {
        self.r = r
        self.g = g
        self.b = b
        self.a = a
    }

    public static let white = RasterColor(r: 255, g: 255, b: 255)
    public static let black = RasterColor(r: 24, g: 24, b: 24)
    public static let pureBlack = RasterColor(r: 0, g: 0, b: 0)
    /// ImageWriter II / LQ & PCL3 Cyan ink (`ESC K 3` / CMY plane C).
    public static let cyan = RasterColor(r: 0, g: 174, b: 239)
    /// ImageWriter II / LQ & PCL3 Magenta ink (`ESC K 2` / CMY plane M).
    public static let magenta = RasterColor(r: 236, g: 0, b: 140)
    /// ImageWriter II / LQ & PCL3 Yellow ink (`ESC K 1` / CMY plane Y).
    public static let yellow = RasterColor(r: 255, g: 242, b: 0)
    /// ImageWriter II / LQ Orange composite (`ESC K 4`: Yellow + Magenta).
    public static let orange = RasterColor(r: 242, g: 101, b: 34)
    /// ImageWriter II / LQ Green composite (`ESC K 5`: Yellow + Cyan).
    public static let green = RasterColor(r: 0, g: 166, b: 81)
    /// ImageWriter II / LQ Purple composite (`ESC K 6`: Magenta + Cyan).
    public static let purple = RasterColor(r: 102, g: 45, b: 145)

    /// Subtractive multiply blend representing physical ribbon or inkjet overprinting on paper:
    /// `out = (dst * src) / 255`.
    ///
    /// Overprinting Yellow (`255, 242, 0`) onto Cyan (`0, 174, 239`) produces Green (`0, 165, 0`),
    /// matching physical 4-color ImageWriter CMYK ribbon and HP DeskWriter CMY ink mixing.
    @inline(__always)
    public static func multiply(paper: RasterColor, ink: RasterColor) -> RasterColor {
        RasterColor(
            r: UInt8((UInt16(paper.r) * UInt16(ink.r)) / 255),
            g: UInt8((UInt16(paper.g) * UInt16(ink.g)) / 255),
            b: UInt8((UInt16(paper.b) * UInt16(ink.b)) / 255),
            a: 255
        )
    }
}

// MARK: - Raster Page Canvas

/// A single rendered printer page stored as packed top-to-bottom 8-bit RGBA pixels.
///
/// Used as the common intermediate representation for ``ImageWriterDecoder``,
/// ``PCL3Decoder``, and ``StyleWriterDecoder``, and encoded directly to PNG or
/// multi-page PDF via ``RasterPageEncoder``.
public struct RasterPage: Equatable, Sendable {
    /// Page width in pixels.
    public let width: Int
    /// Page height in pixels.
    public let height: Int
    /// Horizontal physical resolution in dots per inch (used for PNG `pHYs` and PDF `MediaBox`).
    public let dpiX: Int
    /// Vertical physical resolution in dots per inch (used for PNG `pHYs` and PDF `MediaBox`).
    public let dpiY: Int
    /// Tightly packed row-major RGBA buffer (`width * height * 4` bytes, row 0 = top of page).
    public var rgba: [UInt8]
    /// True once at least one ink dot or text glyph has been deposited on this page.
    public var hasInk: Bool

    /// Create a blank white page of `width x height` pixels at `(dpiX, dpiY)`.
    public init(
        width: Int,
        height: Int,
        dpiX: Int,
        dpiY: Int,
        background: RasterColor = .white
    ) {
        let safeW = max(1, width)
        let safeH = max(1, height)
        self.width = safeW
        self.height = safeH
        self.dpiX = max(1, dpiX)
        self.dpiY = max(1, dpiY)
        self.hasInk = false

        let byteCount = safeW * safeH * 4
        #if os(WASI)
        var buffer = [UInt8](repeating: 255, count: byteCount)
        #else
        // Use C `memset` to white-fill multi-megabyte 300-DPI canvases in <1 ms instead of
        // Swift's unoptimized Debug byte-by-byte `Array(repeating:count:)` loop (~150 ms/page).
        var buffer = unsafe [UInt8](unsafeUninitializedCapacity: byteCount) { dst, initializedCount in
            if let base = dst.baseAddress {
                unsafe memset(base, 0xFF, byteCount)
            }
            initializedCount = byteCount
        }
        #endif
        if background != .white {
            unsafe withMutableBufferPointerCompat(&buffer) { dst in
                guard let base = dst.baseAddress else { return }
                var i = 0
                while i < byteCount {
                    unsafe base[i] = background.r
                    unsafe base[i + 1] = background.g
                    unsafe base[i + 2] = background.b
                    unsafe base[i + 3] = background.a
                    i += 4
                }
            }
        }
        self.rgba = buffer
    }

    /// A decoded PNG on white paper. The hidden color of transparent areas is usually black.
    public init(onPaper image: DecodedPNGImage, dpi: Int) {
        self.init(width: image.width, height: image.height, dpiX: dpi, dpiY: dpi)
        rgba = image.rgba
        for i in stride(from: 0, to: rgba.count - 3, by: 4) where rgba[i + 3] != 255 {
            let alpha = Int(rgba[i + 3])
            for channel in i..<(i + 3) {
                rgba[channel] = UInt8((Int(rgba[channel]) * alpha + 255 * (255 - alpha) + 127) / 255)
            }
            rgba[i + 3] = 255
        }
        hasInk = true
    }

    /// Physical page width in PostScript/PDF points (1/72 inch, ISO 32000-1 §7.7.3.3).
    public var widthPoints: Double {
        Double(width) * 72.0 / Double(dpiX)
    }

    /// Physical page height in PostScript/PDF points (1/72 inch, ISO 32000-1 §7.7.3.3).
    public var heightPoints: Double {
        Double(height) * 72.0 / Double(dpiY)
    }

    /// Read the RGBA pixel at `(x, y)` (`0 <= x < width`, `0 <= y < height`).
    public func pixel(x: Int, y: Int) -> RasterColor {
        guard x >= 0, x < width, y >= 0, y < height else { return .white }
        let idx = (y * width + x) * 4
        return RasterColor(r: rgba[idx], g: rgba[idx + 1], b: rgba[idx + 2], a: rgba[idx + 3])
    }

    /// Set the RGBA pixel at `(x, y)` directly (overwriting existing color).
    @inline(__always)
    public mutating func setPixel(x: Int, y: Int, color: RasterColor, markInk: Bool = true) {
        guard x >= 0, x < width, y >= 0, y < height else { return }
        let idx = (y * width + x) * 4
        rgba[idx] = color.r
        rgba[idx + 1] = color.g
        rgba[idx + 2] = color.b
        rgba[idx + 3] = color.a
        if markInk {
            hasInk = true
        }
    }

    /// This page at `dpi`, reduced to fit within the limits by averaging pixels. Smaller pages stay as they are.
    public func reduced(maxWidth: Int, maxHeight: Int = .max, dpi: Int) -> RasterPage {
        let factor = min(Double(maxWidth) / Double(width), Double(maxHeight) / Double(height))
        return factor < 1 ? resampled(by: factor, maxWidth: maxWidth, maxHeight: maxHeight, dpi: dpi) : self
    }

    /// This page at `dpi`, as large on paper as it was before, or smaller where it would not fit within the limits.
    public func sized(maxWidth: Int, maxHeight: Int = .max, dpi: Int) -> RasterPage {
        let fit = min(Double(maxWidth) / Double(width), Double(maxHeight) / Double(height))
        let factor = min(fit, Double(dpi) / Double(dpiX))
        return factor == 1 ? self : resampled(by: factor, maxWidth: maxWidth, maxHeight: maxHeight, dpi: dpi)
    }

    private func resampled(by factor: Double, maxWidth: Int, maxHeight: Int, dpi: Int) -> RasterPage {
        let dstW = max(1, min(maxWidth, Int((Double(width) * factor).rounded())))
        let dstH = max(1, min(maxHeight, Int((Double(height) * factor).rounded())))
        var out = RasterPage(width: dstW, height: dstH, dpiX: dpi, dpiY: dpi)

        let scaleX = Double(width) / Double(dstW)
        let scaleY = Double(height) / Double(dstH)

        for dy in 0..<dstH {
            let y0 = Int(Double(dy) * scaleY)
            let y1 = min(height, max(y0 + 1, Int(Double(dy + 1) * scaleY)))
            for dx in 0..<dstW {
                let x0 = Int(Double(dx) * scaleX)
                let x1 = min(width, max(x0 + 1, Int(Double(dx + 1) * scaleX)))
                var sumR = 0, sumG = 0, sumB = 0, count = 0
                for sy in y0..<y1 {
                    let rowOff = sy * width
                    for sx in x0..<x1 {
                        let idx = (rowOff + sx) * 4
                        sumR += Int(rgba[idx])
                        sumG += Int(rgba[idx + 1])
                        sumB += Int(rgba[idx + 2])
                        count += 1
                    }
                }
                if count > 0 {
                    out.setPixel(
                        x: dx,
                        y: dy,
                        color: RasterColor(
                            r: UInt8(sumR / count),
                            g: UInt8(sumG / count),
                            b: UInt8(sumB / count)
                        )
                    )
                }
            }
        }
        return out
    }

    /// Deposit a subtractive ink dot of size `dotWidth x dotHeight` at `(x, y)`.
    ///
    /// Uses multiplicative overprinting (`RasterColor.multiply`) so multiple passes
    /// in different ribbon/ink colors combine accurately (e.g., Yellow + Cyan = Green).
    @inline(__always)
    public mutating func overprintDot(
        x: Int,
        y: Int,
        color: RasterColor,
        dotWidth: Int = 1,
        dotHeight: Int = 1
    ) {
        let w = max(1, dotWidth)
        let h = max(1, dotHeight)
        guard x < width, y < height else { return }
        let startX = max(0, x)
        let startY = max(0, y)
        let (xPlusW, xOverflow) = x.addingReportingOverflow(w)
        let (yPlusH, yOverflow) = y.addingReportingOverflow(h)
        let maxX = xOverflow ? width : min(width, xPlusW)
        let maxY = yOverflow ? height : min(height, yPlusH)
        guard startX < maxX, startY < maxY else { return }

        hasInk = true
        for py in startY..<maxY {
            var idx = (py * width + startX) * 4
            for _ in startX..<maxX {
                rgba[idx] = UInt8((UInt16(rgba[idx]) * UInt16(color.r)) / 255)
                rgba[idx + 1] = UInt8((UInt16(rgba[idx + 1]) * UInt16(color.g)) / 255)
                rgba[idx + 2] = UInt8((UInt16(rgba[idx + 2]) * UInt16(color.b)) / 255)
                rgba[idx + 3] = 255
                idx += 4
            }
        }
    }

    /// Render an 8x8 bitmap glyph from ``VintageBitmapFont`` at `(originX, originY)`
    /// with integer horizontal/vertical dot scaling, optional bold (horizontal +1 dot
    /// double-strike), and optional underline.
    public mutating func drawGlyph(
        byte: UInt8,
        originX: Int,
        originY: Int,
        scaleX: Int,
        scaleY: Int,
        color: RasterColor,
        bold: Bool = false,
        underline: Bool = false
    ) {
        let glyph = VintageBitmapFont.glyph(for: byte)
        let sx = max(1, scaleX)
        let sy = max(1, scaleY)
        for row in 0..<8 {
            let bits = glyph[row]
            guard bits != 0 else { continue }
            for col in 0..<8 {
                if (bits & (0x80 >> col)) != 0 {
                    overprintDot(
                        x: originX + col * sx,
                        y: originY + row * sy,
                        color: color,
                        dotWidth: bold ? sx + 1 : sx,
                        dotHeight: sy
                    )
                }
            }
        }
        if underline {
            let underY = originY + 8 * sy
            overprintDot(
                x: originX,
                y: underY,
                color: color,
                dotWidth: 8 * sx,
                dotHeight: max(1, sy)
            )
        }
    }

    /// Paint classic continuous-form **green-bar tractor-feed paper** onto the page background.
    ///
    /// Authentic 1/2-inch alternating soft green (`#E4F2E2`) and cream-white (`#FCFCF9`) bands
    /// (3 lines per band at 6 lpi), thin mint rule lines (`#B9D8B5`), vertical tractor-strip
    /// perforation lines at 0.35 in from left/right edges, and round sprocket holes every 0.5 in.
    /// Call on a fresh blank page before depositing ink (does not set ``hasInk``).
    public mutating func applyGreenBarPaperBackground() {
        let bandHeight = max(1, dpiY / 2) // 0.5 inch bands (3 lines at 6 lpi)
        let marginStrip = max(8, Int((Double(dpiX) * 0.38).rounded()))
        let greenBand = RasterColor(r: 228, g: 242, b: 226)
        let whiteBand = RasterColor(r: 252, g: 252, b: 249)
        let ruleColor = RasterColor(r: 185, g: 216, b: 181)
        let perfColor = RasterColor(r: 205, g: 212, b: 205)
        let holeFill = RasterColor(r: 214, g: 214, b: 214)
        let holeRim = RasterColor(r: 168, g: 168, b: 168)

        let leftStripX = marginStrip
        let rightStripX = max(leftStripX + 1, width - marginStrip)
        let rowByteCount = width * 4
        let perfStep = max(1, dpiY / 24)

        // Prebuild reusable scanline templates (white, green, rule × perforation on/off) so
        // painting a full 144/216 DPI page takes O(height) bulk copies instead of millions of
        // per-pixel `setPixel` calls in Debug builds.
        func makeBandRow(inner: RasterColor, perfOn: Bool) -> [UInt8] {
            var row = [UInt8](repeating: 255, count: rowByteCount)
            unsafe withMutableBufferPointerCompat(&row) { buf in
                guard let base = buf.baseAddress else { return }
                let clampedLeft = min(leftStripX, width)
                let clampedRight = min(rightStripX, width)
                for x in 0..<clampedLeft {
                    let off = x * 4
                    unsafe base[off] = whiteBand.r
                    unsafe base[off + 1] = whiteBand.g
                    unsafe base[off + 2] = whiteBand.b
                }
                for x in clampedLeft..<clampedRight {
                    let off = x * 4
                    unsafe base[off] = inner.r
                    unsafe base[off + 1] = inner.g
                    unsafe base[off + 2] = inner.b
                }
                for x in clampedRight..<width {
                    let off = x * 4
                    unsafe base[off] = whiteBand.r
                    unsafe base[off + 1] = whiteBand.g
                    unsafe base[off + 2] = whiteBand.b
                }
                if perfOn {
                    if leftStripX < width {
                        let off = leftStripX * 4
                        unsafe base[off] = perfColor.r
                        unsafe base[off + 1] = perfColor.g
                        unsafe base[off + 2] = perfColor.b
                    }
                    if rightStripX > 0 && rightStripX - 1 < width {
                        let off = (rightStripX - 1) * 4
                        unsafe base[off] = perfColor.r
                        unsafe base[off + 1] = perfColor.g
                        unsafe base[off + 2] = perfColor.b
                    }
                }
            }
            return row
        }

        let whiteRowPlain = makeBandRow(inner: whiteBand, perfOn: false)
        let whiteRowPerf = makeBandRow(inner: whiteBand, perfOn: true)
        let greenRowPlain = makeBandRow(inner: greenBand, perfOn: false)
        let greenRowPerf = makeBandRow(inner: greenBand, perfOn: true)
        let ruleRowPlain = makeBandRow(inner: ruleColor, perfOn: false)
        let ruleRowPerf = makeBandRow(inner: ruleColor, perfOn: true)

        unsafe withMutableBufferPointerCompat(&rgba) { dstBuf in
            guard let dstBase = dstBuf.baseAddress else { return }
            for y in 0..<height {
                let bandIndex = y / bandHeight
                let posInBand = y % bandHeight
                let isGreen = (bandIndex % 2) == 1
                let isRule = (posInBand == 0 || posInBand == bandHeight - 1) && isGreen
                let perfOn = ((y / perfStep) % 2) == 0

                let srcRow: [UInt8]
                if isRule {
                    srcRow = perfOn ? ruleRowPerf : ruleRowPlain
                } else if isGreen {
                    srcRow = perfOn ? greenRowPerf : greenRowPlain
                } else {
                    srcRow = perfOn ? whiteRowPerf : whiteRowPlain
                }
                unsafe withBufferPointerCompat(srcRow) { srcBuf in
                    guard let srcBase = srcBuf.baseAddress else { return }
                    unsafe dstBase.advanced(by: y * rowByteCount).update(from: srcBase, count: rowByteCount)
                }
            }
        }

        // Pin-feed sprocket holes every 0.5 inch centered in left and right tractor strips.
        let holeStepY = max(1, dpiY / 2)
        let holeRadius = max(2, Int((Double(min(dpiX, dpiY)) * 0.08).rounded()))
        let r2 = holeRadius * holeRadius
        let rimR2 = (holeRadius + 1) * (holeRadius + 1)
        let leftHoleX = leftStripX / 2
        let rightHoleX = width - (leftStripX / 2)

        var cy = holeStepY / 2
        while cy < height {
            for cx in [leftHoleX, rightHoleX] {
                for dy in -(holeRadius + 1)...(holeRadius + 1) {
                    for dx in -(holeRadius + 1)...(holeRadius + 1) {
                        let d2 = dx * dx + dy * dy
                        if d2 <= r2 {
                            setPixel(x: cx + dx, y: cy + dy, color: holeFill, markInk: false)
                        } else if d2 <= rimR2 {
                            setPixel(x: cx + dx, y: cy + dy, color: holeRim, markInk: false)
                        }
                    }
                }
            }
            cy += holeStepY
        }
    }
}

// MARK: - Built-in 8x8 Vintage Bitmap Font

/// Compact, pure-Swift 8×8 monochrome bitmap font covering printable ASCII `0x20...0x7E`
/// (with clean box-glyph fallback for extended MacRoman characters).
///
/// Used by ``ImageWriterDecoder``, ``PCL3Decoder``, and ``StyleWriterDecoder`` to render
/// plain text onto ``RasterPage`` without relying on platform font engines (works identically
/// on macOS, Linux, and WASI).
public enum VintageBitmapFont {
    /// Return the 8 row bytes (top row = index 0, MSB bit 7 = leftmost pixel) for `byte`.
    public static func glyph(for byte: UInt8) -> [UInt8] {
        guard byte >= 0x20 && byte <= 0x7E else {
            // Subtle placeholder box for non-ASCII printable bytes (e.g. MacRoman >= 0x80)
            return byte >= 0x80 ? [0x3C, 0x42, 0x42, 0x42, 0x42, 0x42, 0x3C, 0x00] : [0, 0, 0, 0, 0, 0, 0, 0]
        }
        return asciiTable[Int(byte - 0x20)]
    }

    // 95 printable ASCII glyphs (0x20 ' ' through 0x7E '~'), 8x8 pixels, bit 7 = left column.
    private static let asciiTable: [[UInt8]] = [
        [0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00], // 0x20 ' '
        [0x18, 0x18, 0x18, 0x18, 0x18, 0x00, 0x18, 0x00], // 0x21 '!'
        [0x6C, 0x6C, 0x24, 0x00, 0x00, 0x00, 0x00, 0x00], // 0x22 '"'
        [0x24, 0x7E, 0x24, 0x24, 0x7E, 0x24, 0x00, 0x00], // 0x23 '#'
        [0x18, 0x3E, 0x58, 0x3C, 0x1A, 0x7C, 0x18, 0x00], // 0x24 '$'
        [0x62, 0x64, 0x08, 0x10, 0x26, 0x46, 0x00, 0x00], // 0x25 '%'
        [0x30, 0x48, 0x30, 0x52, 0x4C, 0x32, 0x00, 0x00], // 0x26 '&'
        [0x18, 0x18, 0x30, 0x00, 0x00, 0x00, 0x00, 0x00], // 0x27 '''
        [0x0C, 0x18, 0x30, 0x30, 0x30, 0x18, 0x0C, 0x00], // 0x28 '('
        [0x30, 0x18, 0x0C, 0x0C, 0x0C, 0x18, 0x30, 0x00], // 0x29 ')'
        [0x00, 0x24, 0x18, 0x7E, 0x18, 0x24, 0x00, 0x00], // 0x2A '*'
        [0x00, 0x18, 0x18, 0x7E, 0x18, 0x18, 0x00, 0x00], // 0x2B '+'
        [0x00, 0x00, 0x00, 0x00, 0x00, 0x18, 0x18, 0x30], // 0x2C ','
        [0x00, 0x00, 0x00, 0x7E, 0x00, 0x00, 0x00, 0x00], // 0x2D '-'
        [0x00, 0x00, 0x00, 0x00, 0x00, 0x18, 0x18, 0x00], // 0x2E '.'
        [0x02, 0x04, 0x08, 0x10, 0x20, 0x40, 0x00, 0x00], // 0x2F '/'
        [0x3C, 0x46, 0x4A, 0x52, 0x62, 0x42, 0x3C, 0x00], // 0x30 '0'
        [0x18, 0x38, 0x18, 0x18, 0x18, 0x18, 0x7E, 0x00], // 0x31 '1'
        [0x3C, 0x42, 0x02, 0x1C, 0x20, 0x40, 0x7E, 0x00], // 0x32 '2'
        [0x3C, 0x42, 0x02, 0x1C, 0x02, 0x42, 0x3C, 0x00], // 0x33 '3'
        [0x08, 0x18, 0x28, 0x48, 0x7E, 0x08, 0x08, 0x00], // 0x34 '4'
        [0x7E, 0x40, 0x7C, 0x02, 0x02, 0x42, 0x3C, 0x00], // 0x35 '5'
        [0x1C, 0x20, 0x40, 0x7C, 0x42, 0x42, 0x3C, 0x00], // 0x36 '6'
        [0x7E, 0x02, 0x04, 0x08, 0x10, 0x10, 0x10, 0x00], // 0x37 '7'
        [0x3C, 0x42, 0x42, 0x3C, 0x42, 0x42, 0x3C, 0x00], // 0x38 '8'
        [0x3C, 0x42, 0x42, 0x3E, 0x02, 0x04, 0x38, 0x00], // 0x39 '9'
        [0x00, 0x18, 0x18, 0x00, 0x18, 0x18, 0x00, 0x00], // 0x3A ':'
        [0x00, 0x18, 0x18, 0x00, 0x18, 0x18, 0x30, 0x00], // 0x3B ';'
        [0x06, 0x0C, 0x18, 0x30, 0x18, 0x0C, 0x06, 0x00], // 0x3C '<'
        [0x00, 0x00, 0x7E, 0x00, 0x7E, 0x00, 0x00, 0x00], // 0x3D '='
        [0x60, 0x30, 0x18, 0x0C, 0x18, 0x30, 0x60, 0x00], // 0x3E '>'
        [0x3C, 0x42, 0x04, 0x18, 0x18, 0x00, 0x18, 0x00], // 0x3F '?'
        [0x3C, 0x42, 0x5E, 0x52, 0x5E, 0x40, 0x3C, 0x00], // 0x40 '@'
        [0x18, 0x24, 0x42, 0x42, 0x7E, 0x42, 0x42, 0x00], // 0x41 'A'
        [0x7C, 0x42, 0x42, 0x7C, 0x42, 0x42, 0x7C, 0x00], // 0x42 'B'
        [0x3C, 0x42, 0x40, 0x40, 0x40, 0x42, 0x3C, 0x00], // 0x43 'C'
        [0x78, 0x44, 0x42, 0x42, 0x42, 0x44, 0x78, 0x00], // 0x44 'D'
        [0x7E, 0x40, 0x40, 0x78, 0x40, 0x40, 0x7E, 0x00], // 0x45 'E'
        [0x7E, 0x40, 0x40, 0x78, 0x40, 0x40, 0x40, 0x00], // 0x46 'F'
        [0x3C, 0x42, 0x40, 0x4E, 0x42, 0x42, 0x3E, 0x00], // 0x47 'G'
        [0x42, 0x42, 0x42, 0x7E, 0x42, 0x42, 0x42, 0x00], // 0x48 'H'
        [0x3C, 0x18, 0x18, 0x18, 0x18, 0x18, 0x3C, 0x00], // 0x49 'I'
        [0x1E, 0x08, 0x08, 0x08, 0x08, 0x48, 0x30, 0x00], // 0x4A 'J'
        [0x42, 0x44, 0x48, 0x70, 0x48, 0x44, 0x42, 0x00], // 0x4B 'K'
        [0x40, 0x40, 0x40, 0x40, 0x40, 0x40, 0x7E, 0x00], // 0x4C 'L'
        [0x42, 0x66, 0x5A, 0x42, 0x42, 0x42, 0x42, 0x00], // 0x4D 'M'
        [0x42, 0x62, 0x52, 0x4A, 0x46, 0x42, 0x42, 0x00], // 0x4E 'N'
        [0x3C, 0x42, 0x42, 0x42, 0x42, 0x42, 0x3C, 0x00], // 0x4F 'O'
        [0x7C, 0x42, 0x42, 0x7C, 0x40, 0x40, 0x40, 0x00], // 0x50 'P'
        [0x3C, 0x42, 0x42, 0x42, 0x4A, 0x44, 0x3A, 0x00], // 0x51 'Q'
        [0x7C, 0x42, 0x42, 0x7C, 0x48, 0x44, 0x42, 0x00], // 0x52 'R'
        [0x3C, 0x42, 0x40, 0x3C, 0x02, 0x42, 0x3C, 0x00], // 0x53 'S'
        [0x7E, 0x18, 0x18, 0x18, 0x18, 0x18, 0x18, 0x00], // 0x54 'T'
        [0x42, 0x42, 0x42, 0x42, 0x42, 0x42, 0x3C, 0x00], // 0x55 'U'
        [0x42, 0x42, 0x42, 0x42, 0x24, 0x24, 0x18, 0x00], // 0x56 'V'
        [0x42, 0x42, 0x42, 0x42, 0x5A, 0x66, 0x42, 0x00], // 0x57 'W'
        [0x42, 0x24, 0x18, 0x18, 0x18, 0x24, 0x42, 0x00], // 0x58 'X'
        [0x42, 0x42, 0x24, 0x18, 0x18, 0x18, 0x18, 0x00], // 0x59 'Y'
        [0x7E, 0x04, 0x08, 0x10, 0x20, 0x40, 0x7E, 0x00], // 0x5A 'Z'
        [0x3C, 0x30, 0x30, 0x30, 0x30, 0x30, 0x3C, 0x00], // 0x5B '['
        [0x40, 0x20, 0x10, 0x08, 0x04, 0x02, 0x00, 0x00], // 0x5C '\'
        [0x3C, 0x0C, 0x0C, 0x0C, 0x0C, 0x0C, 0x3C, 0x00], // 0x5D ']'
        [0x18, 0x24, 0x42, 0x00, 0x00, 0x00, 0x00, 0x00], // 0x5E '^'
        [0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x7E, 0x00], // 0x5F '_'
        [0x30, 0x18, 0x0C, 0x00, 0x00, 0x00, 0x00, 0x00], // 0x60 '`'
        [0x00, 0x00, 0x3C, 0x02, 0x3E, 0x42, 0x3E, 0x00], // 0x61 'a'
        [0x40, 0x40, 0x7C, 0x42, 0x42, 0x42, 0x7C, 0x00], // 0x62 'b'
        [0x00, 0x00, 0x3C, 0x40, 0x40, 0x40, 0x3C, 0x00], // 0x63 'c'
        [0x02, 0x02, 0x3E, 0x42, 0x42, 0x42, 0x3E, 0x00], // 0x64 'd'
        [0x00, 0x00, 0x3C, 0x42, 0x7E, 0x40, 0x3C, 0x00], // 0x65 'e'
        [0x1C, 0x20, 0x78, 0x20, 0x20, 0x20, 0x20, 0x00], // 0x66 'f'
        [0x00, 0x00, 0x3E, 0x42, 0x3E, 0x02, 0x3C, 0x00], // 0x67 'g'
        [0x40, 0x40, 0x7C, 0x42, 0x42, 0x42, 0x42, 0x00], // 0x68 'h'
        [0x18, 0x00, 0x38, 0x18, 0x18, 0x18, 0x3C, 0x00], // 0x69 'i'
        [0x0C, 0x00, 0x1C, 0x0C, 0x0C, 0x4C, 0x38, 0x00], // 0x6A 'j'
        [0x40, 0x40, 0x44, 0x48, 0x70, 0x48, 0x44, 0x00], // 0x6B 'k'
        [0x38, 0x18, 0x18, 0x18, 0x18, 0x18, 0x3C, 0x00], // 0x6C 'l'
        [0x00, 0x00, 0x76, 0x49, 0x49, 0x49, 0x49, 0x00], // 0x6D 'm'
        [0x00, 0x00, 0x7C, 0x42, 0x42, 0x42, 0x42, 0x00], // 0x6E 'n'
        [0x00, 0x00, 0x3C, 0x42, 0x42, 0x42, 0x3C, 0x00], // 0x6F 'o'
        [0x00, 0x00, 0x7C, 0x42, 0x7C, 0x40, 0x40, 0x00], // 0x70 'p'
        [0x00, 0x00, 0x3E, 0x42, 0x3E, 0x02, 0x02, 0x00], // 0x71 'q'
        [0x00, 0x00, 0x5C, 0x62, 0x40, 0x40, 0x40, 0x00], // 0x72 'r'
        [0x00, 0x00, 0x3E, 0x40, 0x3C, 0x02, 0x7C, 0x00], // 0x73 's'
        [0x20, 0x20, 0x78, 0x20, 0x20, 0x22, 0x1C, 0x00], // 0x74 't'
        [0x00, 0x00, 0x42, 0x42, 0x42, 0x46, 0x3A, 0x00], // 0x75 'u'
        [0x00, 0x00, 0x42, 0x42, 0x24, 0x24, 0x18, 0x00], // 0x76 'v'
        [0x00, 0x00, 0x42, 0x42, 0x5A, 0x66, 0x42, 0x00], // 0x77 'w'
        [0x00, 0x00, 0x42, 0x24, 0x18, 0x24, 0x42, 0x00], // 0x78 'x'
        [0x00, 0x00, 0x42, 0x42, 0x3E, 0x02, 0x3C, 0x00], // 0x79 'y'
        [0x00, 0x00, 0x7E, 0x08, 0x10, 0x20, 0x7E, 0x00], // 0x7A 'z'
        [0x0E, 0x18, 0x18, 0x70, 0x18, 0x18, 0x0E, 0x00], // 0x7B '{'
        [0x18, 0x18, 0x18, 0x18, 0x18, 0x18, 0x18, 0x00], // 0x7C '|'
        [0x70, 0x18, 0x18, 0x0E, 0x18, 0x18, 0x70, 0x00], // 0x7D '}'
        [0x32, 0x4C, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00], // 0x7E '~'
    ]
}

// MARK: - Raster Job Limits

/// Resource limits applied while a printer byte stream is rendered into ``RasterPage`` values.
///
/// A one-byte form feed (`0x0C`) ejects a full page, so an unauthenticated PAP client
/// (*Inside AppleTalk* Ch. 10) could otherwise turn a few kilobytes into terabytes of pixels.
/// Decoders stop at the first page that would exceed a limit and report `isTruncated`.
public struct RasterJobLimits: Sendable, Equatable {
    /// Maximum number of pages rendered from one job.
    public var maxPages: Int
    /// Maximum number of pixels rendered from one job, over all of its pages.
    /// `Int64`, because `Int` is 32 bits wide in the browser build.
    public var maxTotalPixels: Int64

    /// Create raster job limits.
    public init(maxPages: Int, maxTotalPixels: Int64) {
        self.maxPages = max(1, maxPages)
        self.maxTotalPixels = max(1, maxTotalPixels)
    }

    /// Limits for page-by-page decoding, where only one page is in memory at a time:
    /// 1,000 pages and as many pixels as 1,000 US Letter pages at 300 dpi.
    public static let streaming = RasterJobLimits(maxPages: 1_000, maxTotalPixels: 1_000 * 2_550 * 3_300)
    /// Limits for decoders that return every page at once: at most 1.5 GiB of RGBA pixels.
    public static let collected = RasterJobLimits(maxPages: 1_000, maxTotalPixels: 384 * 1_048_576)
}

/// Running count of the pages and pixels one job has used against its ``RasterJobLimits``.
public struct RasterJobBudget: Sendable {
    /// Limits being enforced.
    public let limits: RasterJobLimits
    /// Pages accepted so far.
    public private(set) var pageCount = 0
    /// Pixels accepted so far.
    private var pixelCount: Int64 = 0
    /// True once a page was refused, or the job did too much drawing.
    public private(set) var isExhausted = false
    /// Pixels drawn or decoded so far (see ``chargeWork(_:)``).
    private var work: Int64 = 0
    private var workAtLastCancellationCheck: Int64 = 0
    /// How often a job may paint every pixel of its pages. Four-color printing in several passes needs
    /// fewer than 10; repeat and delta-row commands could otherwise ask for hours of work in a few megabytes.
    private static let maxWorkPerPixel: Int64 = 64

    /// Create an unused budget.
    public init(limits: RasterJobLimits) {
        self.limits = limits
    }

    /// Reserve one `width` × `height` page. Returns `false` when a limit is reached. The first
    /// page is always accepted, so one oversized page still prints.
    public mutating func reservePage(width: Int, height: Int) -> Bool {
        let pixels = pixelCount + Int64(width) * Int64(height)
        guard pageCount == 0 || (pageCount < limits.maxPages && pixels <= limits.maxTotalPixels) else {
            isExhausted = true
            return false
        }
        pageCount += 1
        pixelCount = pixels
        return true
    }

    /// Count `amount` pixels (or bytes) of drawing. Returns `false`, and ends the job, when the job has drawn far
    /// more than its pages can hold or was cancelled.
    public mutating func chargeWork(_ amount: Int) -> Bool {
        guard !isExhausted else { return false }
        work += Int64(max(0, amount))
        // At least a letter page's worth, because decoding can start before the first page is reserved.
        let allowance = max(pixelCount, 612 * 792) * Self.maxWorkPerPixel
        if work > allowance { isExhausted = true }
        #if !os(WASI)
        if work - workAtLastCancellationCheck > 1_000_000 {
            workAtLastCancellationCheck = work
            if SubprocessRunner.cancellation?.isCancelled == true { isExhausted = true }
        }
        #endif
        return !isExhausted
    }
}

// MARK: - Pure-Swift PNG & Multi-Page PDF Encoder

/// Pure-Swift, cross-platform (macOS, Linux, WASI) encoder turning ``RasterPage`` values into
/// standard PNG images (ISO/IEC 15948 / RFC 2083) and multi-page PDF 1.4 documents (ISO 32000-1).
public enum RasterPageEncoder {
    /// PNG 8-byte file signature per ISO/IEC 15948 §5.2 (`\x89PNG\r\n\x1A\n`).
    public static let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]

    /// Encode a single ``RasterPage`` as an 8-bit RGBA PNG (ISO/IEC 15948 / RFC 2083).
    ///
    /// Writes:
    /// - 8-byte PNG signature (§5.2)
    /// - `IHDR` chunk: width, height, bit depth 8, color type 6 (RGBA), compression 0, filter 0, interlace 0 (§11.2.2)
    /// - `pHYs` chunk: physical pixels-per-meter derived from `dpiX`/`dpiY` (§11.3.5.3)
    /// - `IDAT` chunk: RFC 1950 zlib stream containing filtered scanlines (filter type 0 = None, §9.2)
    /// - `IEND` chunk (§11.2.5)
    public static func encodePNG(_ page: RasterPage) -> Data {
        var out = Data()
        out.append(contentsOf: pngSignature)

        // IHDR: 13 bytes (ISO/IEC 15948 §11.2.2)
        var ihdr = Data(capacity: 13)
        appendBE32(&ihdr, UInt32(page.width))
        appendBE32(&ihdr, UInt32(page.height))
        ihdr.append(8) // Bit depth = 8
        ihdr.append(6) // Color type = 6 (Truecolor with alpha / RGBA)
        ihdr.append(0) // Compression method = 0 (deflate/inflate)
        ihdr.append(0) // Filter method = 0 (adaptive filtering with 5 basic types)
        ihdr.append(0) // Interlace method = 0 (no interlace)
        appendPNGChunk(&out, type: [0x49, 0x48, 0x44, 0x52], data: ihdr) // "IHDR"

        // pHYs: 9 bytes (pixels per meter X, Y, unit specifier = 1 meter; ISO/IEC 15948 §11.3.5.3)
        let ppmX = UInt32(max(1, Int((Double(page.dpiX) / 0.0254).rounded())))
        let ppmY = UInt32(max(1, Int((Double(page.dpiY) / 0.0254).rounded())))
        var phys = Data(capacity: 9)
        appendBE32(&phys, ppmX)
        appendBE32(&phys, ppmY)
        phys.append(1) // Unit = meter
        appendPNGChunk(&out, type: [0x70, 0x48, 0x59, 0x73], data: phys) // "pHYs"

        // Build raw PNG scanlines: 1 filter byte (0 = None) + width * 4 RGBA bytes per row (§9.2).
        let rowBytes = page.width * 4
        var scanlines = [UInt8]()
        scanlines.reserveCapacity(page.height * (1 + rowBytes))
        for y in 0..<page.height {
            scanlines.append(0) // Filter type 0 (None)
            let start = y * rowBytes
            scanlines.append(contentsOf: page.rgba[start..<(start + rowBytes)])
        }

        // Compress scanlines into a standard RFC 1950 zlib stream (Fixed Huffman RLE/LZ77).
        let compressed = zlibCompress(scanlines, pixelStride: 4)
        appendPNGChunk(&out, type: [0x49, 0x44, 0x41, 0x54], data: compressed) // "IDAT"

        // IEND: 0 bytes (§11.2.5)
        appendPNGChunk(&out, type: [0x49, 0x45, 0x4E, 0x44], data: Data()) // "IEND"
        return out
    }

    /// Encode one or more ``RasterPage`` pages into a self-contained multi-page PDF 1.4 document
    /// (ISO 32000-1) via ``RasterPDFWriter``.
    public static func encodePDF(_ pages: [RasterPage], title: String? = nil) -> Data {
        var writer = RasterPDFWriter()
        for page in pages {
            writer.append(page)
        }
        return writer.finish(title: title)
    }

    /// Incremental PDF 1.4 writer (ISO 32000-1) that needs only one uncompressed page in memory.
    ///
    /// Each page is embedded as a `/Subtype /Image` XObject (`/ColorSpace /DeviceRGB`,
    /// `/BitsPerComponent 8`, `/Filter /FlateDecode`) scaled to exact physical page dimensions
    /// (`width * 72 / dpiX` by `height * 72 / dpiY` points) inside its `/MediaBox`.
    struct RasterPDFWriter {
        /// Document bytes written so far.
        private var pdf = Data()
        /// Byte offset of each written object, for the cross-reference table (§7.5.4).
        private var offsets: [Int: Int] = [:]
        /// Number of pages appended.
        private(set) var pageCount = 0

        /// Start a document with the ISO 32000-1 §7.5.2 header and binary comment
        /// (> 4 high-bit bytes).
        init() {
            pdf.append(contentsOf: Array("%PDF-1.4\n%\u{00E2}\u{00E3}\u{00CF}\u{00D3}\n".utf8))
        }

        // Object numbering:
        // 1 = Catalog
        // 2 = Pages tree
        // 3 = Info dictionary
        // For page i (0..<N):
        //   4 + 3*i     = Page object
        //   4 + 3*i + 1 = Image XObject (FlateDecode RGB)
        //   4 + 3*i + 2 = Content stream (`q w 0 0 h 0 0 cm /Im0 Do Q`)
        // Objects may appear in any order in the file (§7.5.4), so 1-3 are written last,
        // when the page count is known.

        /// Record the offset of object `id` and open it (ISO 32000-1 §7.3.10).
        private mutating func beginObj(_ id: Int) {
            offsets[id] = pdf.count
            pdf.append(contentsOf: Array("\(id) 0 obj\n".utf8))
        }

        /// Append one page as its Page, Image XObject and Content Stream objects.
        mutating func append(_ page: RasterPage) {
            let pageObjID = 4 + pageCount * 3
            pageCount += 1
            let imgObjID = pageObjID + 1
            let contentObjID = pageObjID + 2

            let wPt = formatPDFNumber(page.widthPoints)
            let hPt = formatPDFNumber(page.heightPoints)

            // Page object (ISO 32000-1 §7.7.3.3)
            beginObj(pageObjID)
            let pageDict = """
            << /Type /Page /Parent 2 0 R /MediaBox [0 0 \(wPt) \(hPt)] \
            /Resources << /XObject << /Im0 \(imgObjID) 0 R >> >> \
            /Contents \(contentObjID) 0 R >>
            endobj

            """
            pdf.append(contentsOf: Array(pageDict.utf8))

            // Convert RGBA -> RGB for PDF /DeviceRGB Image XObject (ISO 32000-1 §8.9.5)
            // using contiguous buffer pointers to avoid millions of `Array.append` calls in Debug builds.
            let pixelCount = page.width * page.height
            let rgb = unsafe [UInt8](unsafeUninitializedCapacity: pixelCount * 3) { dstBuf, initializedCount in
                unsafe withBufferPointerCompat(page.rgba) { srcBuf in
                    guard let src = srcBuf.baseAddress, let dst = dstBuf.baseAddress else {
                        initializedCount = 0
                        return
                    }
                    var s = 0
                    var d = 0
                    let srcLimit = min(srcBuf.count, pixelCount * 4)
                    while s + 2 < srcLimit {
                        unsafe dst[d] = unsafe src[s]
                        unsafe dst[d + 1] = unsafe src[s + 1]
                        unsafe dst[d + 2] = unsafe src[s + 2]
                        s += 4
                        d += 3
                    }
                    initializedCount = d
                }
            }
            let compressedRGB = zlibCompress(rgb, pixelStride: 3)

            // Image XObject with /FlateDecode stream
            beginObj(imgObjID)
            let imgHeader = """
            << /Type /XObject /Subtype /Image /Width \(page.width) /Height \(page.height) \
            /ColorSpace /DeviceRGB /BitsPerComponent 8 /Filter /FlateDecode \
            /Length \(compressedRGB.count) >>
            stream

            """
            pdf.append(contentsOf: Array(imgHeader.utf8))
            pdf.append(compressedRGB)
            pdf.append(contentsOf: Array("\nendstream\nendobj\n".utf8))

            // Content stream drawing /Im0 across the full MediaBox
            let contentStr = "q\n\(wPt) 0 0 \(hPt) 0 0 cm\n/Im0 Do\nQ\n"
            let contentBytes = Array(contentStr.utf8)
            beginObj(contentObjID)
            let contentHeader = "<< /Length \(contentBytes.count) >>\nstream\n"
            pdf.append(contentsOf: Array(contentHeader.utf8))
            pdf.append(contentsOf: contentBytes)
            pdf.append(contentsOf: Array("endstream\nendobj\n".utf8))
        }

        /// Write the catalog, page tree, info dictionary, cross-reference table and trailer,
        /// and return the finished document. A job without pages gets one blank US Letter page.
        mutating func finish(title: String?) -> Data {
            if pageCount == 0 {
                append(RasterPage(width: 612, height: 792, dpiX: 72, dpiY: 72))
            }
            let pages = pageCount
            let totalObjects = 3 + pages * 3

            // Object 1: Document Catalog (ISO 32000-1 §7.7.2)
            beginObj(1)
            pdf.append(contentsOf: Array("<< /Type /Catalog /Pages 2 0 R >>\nendobj\n".utf8))

            // Object 2: Pages Tree Root (ISO 32000-1 §7.7.3)
            beginObj(2)
            let kids = (0..<pages).map { "\(4 + $0 * 3) 0 R" }.joined(separator: " ")
            pdf.append(contentsOf: Array("<< /Type /Pages /Kids [\(kids)] /Count \(pages) >>\nendobj\n".utf8))

            // Object 3: Document Information Dictionary (ISO 32000-1 §14.3.3)
            beginObj(3)
            let escapedTitle = escapePDFString(title ?? "AfterTalk Print Job")
            pdf.append(contentsOf: Array("<< /Title (\(escapedTitle)) /Producer (AfterTalk PAPProtocol) >>\nendobj\n".utf8))

            // Cross-reference table (ISO 32000-1 §7.5.4): 20-byte fixed-width entries
            let xrefOffset = pdf.count
            pdf.append(contentsOf: Array("xref\n0 \(totalObjects + 1)\n".utf8))
            pdf.append(contentsOf: Array("0000000000 65535 f \n".utf8))
            for id in 1...totalObjects {
                let entry = "\(padTenDigits(offsets[id] ?? 0)) 00000 n \n"
                pdf.append(contentsOf: Array(entry.utf8))
            }

            // Trailer & startxref (ISO 32000-1 §7.5.5)
            let trailer = """
            trailer
            << /Size \(totalObjects + 1) /Root 1 0 R /Info 3 0 R >>
            startxref
            \(xrefOffset)
            %%EOF

            """
            pdf.append(contentsOf: Array(trailer.utf8))
            return pdf
        }
    }

    // MARK: - Pure-Swift RFC 1950 Zlib + RFC 1951 Fixed-Huffman RLE DEFLATE

    /// Compress `bytes` into a valid RFC 1950 zlib stream (`CMF=0x78`, `FLG=0x01`,
    /// single final RFC 1951 §3.2.6 fixed-Huffman DEFLATE block, trailing big-endian Adler-32).
    ///
    /// Uses fast run-length matching at distance `1` (identical byte runs) and `pixelStride`
    /// (identical RGBA/RGB pixel runs, e.g. white or green-bar paper bands), achieving
    /// 20×–100× compression on printer pages while remaining 100% pure Swift and WASI-safe.
    public static func zlibCompress(_ bytes: [UInt8], pixelStride: Int = 4) -> Data {
        #if canImport(zlib)
        // Native RFC 1950 zlib stream via system libz (`Z_BEST_SPEED`), avoiding multi-second
        // pure-Swift DEFLATE loops over multi-megabyte 144/216 DPI pages in Debug builds.
        if !bytes.isEmpty {
            let bound = Int(compressBound(uLong(bytes.count)))
            var destLen = uLongf(bound)
            var out = Data(count: bound)
            let status: Int32 = unsafe withBufferPointerCompat(bytes) { srcBuf in
                unsafe out.withUnsafeMutableBytes { dstRaw in
                    guard let srcPtr = srcBuf.baseAddress,
                          let dstPtr = unsafe dstRaw.bindMemory(to: Bytef.self).baseAddress else {
                        return Z_BUF_ERROR
                    }
                    return unsafe compress2(dstPtr, &destLen, srcPtr, uLong(bytes.count), Z_BEST_SPEED)
                }
            }
            if status == Z_OK {
                out.count = Int(destLen)
                return out
            }
        }
        #endif

        var out = Data()
        // RFC 1950 §2.2: CMF = 0x78 (Deflate, 32K window), FLG = 0x01 (FCHECK makes 0x7801 % 31 == 0)
        out.append(0x78)
        out.append(0x01)

        var writer = DeflateBitWriter()
        // RFC 1951 §3.2.3: BFINAL = 1 (1 bit), BTYPE = 01 (fixed Huffman, 2 bits -> LSB first: 1, 0)
        writer.writeBits(1, count: 1) // BFINAL = 1
        writer.writeBits(1, count: 2) // BTYPE = 01 (Fixed Huffman)

        let count = bytes.count
        let stride = max(1, min(32, pixelStride))
        var i = 0

        while i < count {
            // Check repeat match at distance 1 (same byte) or distance `stride` (same pixel)
            var bestLen = 0
            var bestDist = 0

            if i >= 1 && bytes[i] == bytes[i - 1] {
                var len = 1
                let maxLen = min(258, count - i)
                while len < maxLen && bytes[i + len] == bytes[i - 1] {
                    len += 1
                }
                if len >= 3 {
                    bestLen = len
                    bestDist = 1
                }
            }

            if stride > 1 && i >= stride && bestLen < 258 {
                var len = 0
                let maxLen = min(258, count - i)
                while len < maxLen && bytes[i + len] == bytes[i + len - stride] {
                    len += 1
                }
                if len >= 3 && len > bestLen {
                    bestLen = len
                    bestDist = stride
                }
            }

            if bestLen >= 3 {
                emitFixedLengthDistance(&writer, length: bestLen, distance: bestDist)
                i += bestLen
            } else {
                emitFixedLiteral(&writer, symbol: Int(bytes[i]))
                i += 1
            }
        }

        // RFC 1951 §3.2.6: End-of-block symbol 256 (7-bit fixed code 0000000)
        emitFixedLiteral(&writer, symbol: 256)
        writer.flushToByteBoundary()

        out.append(contentsOf: writer.bytes)

        // RFC 1950 §2.2 / §9: Trailing 4-byte big-endian Adler-32 checksum over uncompressed bytes
        let checksum = adler32(bytes)
        appendBE32(&out, checksum)
        return out
    }

    // MARK: - DEFLATE Fixed-Huffman Helpers (RFC 1951 §3.2.5–3.2.6)

    private struct DeflateBitWriter {
        var bytes: [UInt8] = []
        private var bitBuffer: UInt32 = 0
        private var bitCount: Int = 0

        /// Append `count` LSB-first bits (used for header fields and extra bits per RFC 1951 §3.1.1).
        mutating func writeBits(_ value: UInt32, count: Int) {
            bitBuffer |= (value << bitCount)
            bitCount += count
            while bitCount >= 8 {
                bytes.append(UInt8(bitBuffer & 0xFF))
                bitBuffer >>= 8
                bitCount -= 8
            }
        }

        /// Append a Huffman code MSB-first (per RFC 1951 §3.1.1, Huffman codes are packed
        /// most-significant bit first into the LSB-first bitstream).
        mutating func writeHuffmanCode(_ code: UInt32, bitLength: Int) {
            var reversed: UInt32 = 0
            for bit in 0..<bitLength {
                if ((code >> (bitLength - 1 - bit)) & 1) != 0 {
                    reversed |= (1 << bit)
                }
            }
            writeBits(reversed, count: bitLength)
        }

        mutating func flushToByteBoundary() {
            if bitCount > 0 {
                bytes.append(UInt8(bitBuffer & 0xFF))
                bitBuffer = 0
                bitCount = 0
            }
        }
    }

    /// Emit a literal (0..255) or length/EOB (256..285) code using RFC 1951 §3.2.6 fixed tables.
    @inline(__always)
    private static func emitFixedLiteral(_ writer: inout DeflateBitWriter, symbol: Int) {
        if symbol <= 143 {
            // 0..143: 8 bits, 00110000 (0x30) .. 10111111 (0xBF)
            writer.writeHuffmanCode(UInt32(0x30 + symbol), bitLength: 8)
        } else if symbol <= 255 {
            // 144..255: 9 bits, 110010000 (0x190) .. 111111111 (0x1FF)
            writer.writeHuffmanCode(UInt32(0x190 + (symbol - 144)), bitLength: 9)
        } else if symbol <= 279 {
            // 256..279: 7 bits, 0000000 (0x00) .. 0010111 (0x17)
            writer.writeHuffmanCode(UInt32(symbol - 256), bitLength: 7)
        } else {
            // 280..287: 8 bits, 11000000 (0xC0) .. 11000111 (0xC7)
            writer.writeHuffmanCode(UInt32(0xC0 + (symbol - 280)), bitLength: 8)
        }
    }

    /// RFC 1951 §3.2.5 length base table for codes 257..285.
    private static let lengthBases: [Int] = [
        3, 4, 5, 6, 7, 8, 9, 10,
        11, 13, 15, 17, 19, 23, 27, 31,
        35, 43, 51, 59, 67, 83, 99, 115,
        131, 163, 195, 227, 258,
    ]
    /// RFC 1951 §3.2.5 extra bits for length codes 257..285.
    private static let lengthExtraBits: [Int] = [
        0, 0, 0, 0, 0, 0, 0, 0,
        1, 1, 1, 1, 2, 2, 2, 2,
        3, 3, 3, 3, 4, 4, 4, 4,
        5, 5, 5, 5, 0,
    ]
    /// RFC 1951 §3.2.5 distance base table for codes 0..29.
    private static let distBases: [Int] = [
        1, 2, 3, 4, 5, 7, 9, 13,
        17, 25, 33, 49, 65, 97, 129, 193,
        257, 385, 513, 769, 1025, 1537, 2049, 3073,
        4097, 6145, 8193, 12289, 16385, 24577,
    ]
    /// RFC 1951 §3.2.5 extra bits for distance codes 0..29.
    private static let distExtraBits: [Int] = [
        0, 0, 0, 0, 1, 1, 2, 2,
        3, 3, 4, 4, 5, 5, 6, 6,
        7, 7, 8, 8, 9, 9, 10, 10,
        11, 11, 12, 12, 13, 13,
    ]

    /// Emit a length (`3...258`) + distance (`1...32768`) back-reference per RFC 1951 §3.2.5–3.2.6.
    private static func emitFixedLengthDistance(_ writer: inout DeflateBitWriter, length: Int, distance: Int) {
        // Locate length symbol (257..285)
        var lenIdx = 0
        if length == 258 {
            lenIdx = 28
        } else {
            for idx in 0..<28 {
                let nextBase = lengthBases[idx + 1]
                if length < nextBase {
                    lenIdx = idx
                    break
                }
            }
        }
        emitFixedLiteral(&writer, symbol: 257 + lenIdx)
        let lExtra = lengthExtraBits[lenIdx]
        if lExtra > 0 {
            writer.writeBits(UInt32(length - lengthBases[lenIdx]), count: lExtra)
        }

        // Locate distance code (0..29); fixed Huffman distance codes are 5-bit integers MSB-first.
        var distIdx = 0
        for idx in 0..<29 {
            if distance < distBases[idx + 1] {
                distIdx = idx
                break
            }
            distIdx = idx + 1
        }
        writer.writeHuffmanCode(UInt32(distIdx), bitLength: 5)
        let dExtra = distExtraBits[distIdx]
        if dExtra > 0 {
            writer.writeBits(UInt32(distance - distBases[distIdx]), count: dExtra)
        }
    }

    // MARK: - Checksums & Framing Helpers

    private static func appendPNGChunk(_ out: inout Data, type: [UInt8], data: Data) {
        appendBE32(&out, UInt32(data.count))
        out.append(contentsOf: type)
        out.append(data)
        appendBE32(&out, CRC32.pngChunk(type: type, data: data))
    }

    private static func appendBE32(_ out: inout Data, _ value: UInt32) {
        out.append(UInt8((value >> 24) & 0xFF))
        out.append(UInt8((value >> 16) & 0xFF))
        out.append(UInt8((value >> 8) & 0xFF))
        out.append(UInt8(value & 0xFF))
    }

    private static func escapePDFString(_ string: String) -> String {
        var out = ""
        out.reserveCapacity(string.count)
        for scalar in string.unicodeScalars {
            switch scalar {
            case "\\": out += "\\\\"
            case "(": out += "\\("
            case ")": out += "\\)"
            default:
                if scalar.value >= 0x20 && scalar.value < 0x7F {
                    out.unicodeScalars.append(scalar)
                } else {
                    out.append("?")
                }
            }
        }
        return out
    }

    private static func formatPDFNumber(_ value: Double) -> String {
        let hundredths = Int((value * 100.0).rounded())
        if hundredths % 100 == 0 {
            return "\(hundredths / 100)"
        }
        let whole = hundredths / 100
        let frac = abs(hundredths % 100)
        if frac % 10 == 0 {
            return "\(whole).\(frac / 10)"
        }
        return frac < 10 ? "\(whole).0\(frac)" : "\(whole).\(frac)"
    }

    private static func padTenDigits(_ value: Int) -> String {
        let s = String(max(0, value))
        if s.count >= 10 { return s }
        return String(repeating: "0", count: 10 - s.count) + s
    }
}

/// Cross-Swift-version (6.2/6.3 & 6.4+) strict-memory-safety wrapper for `Array.withUnsafeBufferPointer`.
@unsafe
private func withBufferPointerCompat<T, R>(
    _ array: [T],
    _ body: (UnsafeBufferPointer<T>) throws -> R
) rethrows -> R {
    #if compiler(>=6.4)
    return try array.withUnsafeBufferPointer { buf in
        try unsafe body(buf)
    }
    #else
    return try unsafe array.withUnsafeBufferPointer { buf in
        try unsafe body(buf)
    }
    #endif
}

/// Cross-Swift-version (6.2/6.3 & 6.4+) strict-memory-safety wrapper for `Array.withUnsafeMutableBufferPointer`.
@unsafe
private func withMutableBufferPointerCompat<T, R>(
    _ array: inout [T],
    _ body: (UnsafeMutableBufferPointer<T>) throws -> R
) rethrows -> R {
    #if compiler(>=6.4)
    return try array.withUnsafeMutableBufferPointer { buf in
        try unsafe body(buf)
    }
    #else
    return try unsafe array.withUnsafeMutableBufferPointer { buf in
        try unsafe body(buf)
    }
    #endif
}
