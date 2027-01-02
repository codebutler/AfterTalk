// MacPICTEncoder.swift
// ClassicMacFormats
//
// Pure-Swift, cross-platform (macOS / Linux / WASI), strict-memory-safe QuickDraw PICT v2
// (Extended Version 2) encoder for converting host RGBA8888 / PNG images into authentic
// Classic Macintosh Scrap Manager `'PICT'` payloads or standalone `.pict` files.
//
// Authoritative specifications:
// - *Inside Macintosh: Imaging with QuickDraw* (Apple Computer, 1994):
//   - Appendix A "Picture Opcodes":
//     - "The Picture Header" (p. A-4): 10-byte `Picture` record (`picSize` + `picFrame`)
//     - "Extended Version 2 Picture Format" (pp. A-15–A-17): `VersionOp` (`0x0011`),
//       `Version2` (`0x02FF`), `HeaderOp` (`0x0C00`, 24-byte extended header with `0xFFFE` marker
//       and 72 dpi fixed-point resolution), `Clip` (`0x0001`), `OpEndPic` (`0x00FF`)
//     - `DirectBitsRect` (`0x009A`, pp. A-18–A-20): 50-byte `PixMap` (`baseAddr = 0x000000FF`,
//       `rowBytes = 0x8000 | (width * 4)`, `pixelType = 16` `RGBDirect`, `pixelSize = 32`,
//       `cmpCount = 3`, `cmpSize = 8`, `packType = 4` planar R/G/B PackBits for `rowBytes >= 8`
//       or `packType = 1` uncompressed xRGB for `rowBytes < 8`)
// - *Inside Macintosh: Imaging with QuickDraw*, Chapter 3 (PackBits RLE encoding) & Chapter 4
//   (`PixMap` record layout, pp. 4-51–4-55)
// - Apple Technical Note QD 14 "QuickDraw's Internal Picture Definition" (optional 512-byte file header)

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif

/// Pure-Swift, strict-memory-safe QuickDraw Extended Version 2 `PICT` encoder.
///
/// Produces authentic Classic Mac OS `PICT` streams accepted by System 7–Mac OS 9.2.2
/// QuickDraw (`DrawPicture`), Scrap Manager (`PutScrap('PICT')`), SimpleText, Scrapbook,
/// and ``MacPICTDecoder``.
///
/// Binary layout (*Inside Macintosh: Imaging with QuickDraw*, Appendix A):
/// 1. Optional 512 zero bytes when `includeFileHeader == true` (Technical Note QD 14; **must**
///    be `false` for Scrap Manager / clipboard `'PICT'` payloads and resource fork `'PICT'` data).
/// 2. 10-byte `Picture` record: `picSize` (`0x0000`), `picFrame` (`top=0, left=0, bottom=h, right=w`).
/// 3. `VersionOp` (`0x0011`) + `Version2` (`0x02FF`).
/// 4. `HeaderOp` (`0x0C00`) + 24-byte Extended Version 2 header (`0xFFFE`, `0x0000`, `72.0` hRes,
///    `72.0` vRes, `srcRect = picFrame`, `0x00000000`).
/// 5. `DefHilite` (`0x001E`) + `Clip` (`0x0001`, 10-byte rectangular clip region matching `picFrame`).
/// 6. `DirectBitsRect` (`0x009A`) carrying the 50-byte Color QuickDraw `PixMap` (`32-bit RGBDirect`,
///    `cmpCount = 3`, `cmpSize = 8`, `packType = 4` planar PackBits when `width >= 2` or
///    `packType = 1` uncompressed when `width == 1`), `srcRect`, `dstRect`, `srcCopy` (`0`), and
///    encoded scanlines.
/// 7. Optional 1-byte pad so `OpEndPic` (`0x00FF`) sits on an even word offset relative to the
///    start of the `Picture` record (Appendix A, p. A-4).
public enum MacPICTEncoder {
    /// Maximum width supported by a 32-bit `DirectBitsRect` `PixMap` (`rowBytes = width * 4 <= 0x3FFF`).
    public static let maxWidth: Int = 4095
    /// Maximum height supported by QuickDraw `Int16` coordinates (clamped to ``MacPICTDecoder/maxDimension``).
    public static let maxHeight: Int = 4096

    /// Encodes a straight-alpha RGBA8888 pixel buffer into a Classic Mac OS QuickDraw Extended
    /// Version 2 `PICT` stream.
    ///
    /// Semi-transparent pixels are composited onto Classic QuickDraw's white GrafPort background
    /// (`#FFFFFF`) because QuickDraw `DirectBitsRect` (`cmpCount = 3`) is opaque RGB.
    ///
    /// - Parameters:
    ///   - rgba: Straight-alpha RGBA8888 pixel data (at least `width * height * 4` bytes).
    ///   - width: Image width in pixels (`1...maxWidth`).
    ///   - height: Image height in pixels (`1...maxHeight`).
    ///   - includeFileHeader: When `true`, prepends the 512-byte standalone `.pict` file header
    ///     (Technical Note QD 14). Keep `false` (default) for Scrap Manager / clipboard `'PICT'`
    ///     and resource fork payloads.
    /// - Returns: Valid QuickDraw Extended Version 2 `PICT` bytes, or `nil` if dimensions or
    ///   pixel buffer length are invalid.
    public static func encode(
        rgba: [UInt8],
        width: Int,
        height: Int,
        includeFileHeader: Bool = false
    ) -> Data? {
        guard width > 0, height > 0,
              width <= maxWidth, height <= maxHeight else {
            return nil
        }
        let (pixelCount, ov1) = width.multipliedReportingOverflow(by: height)
        guard !ov1 else { return nil }
        let (requiredBytes, ov2) = pixelCount.multipliedReportingOverflow(by: 4)
        guard !ov2, rgba.count >= requiredBytes else { return nil }

        let rowBytes = width * 4
        // DirectBitsRect 14-bit rowBytes limit (`0x3FFF = 16383`, Inside Macintosh: Imaging Ch. 4 p. 4-51).
        guard rowBytes <= 0x3FFF else { return nil }

        var out: [UInt8] = []
        out.reserveCapacity((includeFileHeader ? 512 : 0) + 128 + width * height * 3)

        if includeFileHeader {
            out.append(contentsOf: repeatElement(UInt8(0), count: 512))
        }
        let pictStart = out.count

        // 1. 10-byte Picture record: picSize (UInt16 BE = 0 for v2) + picFrame Rect (top, left, bottom, right).
        appendBE16(&out, 0x0000)
        appendRect(&out, top: 0, left: 0, bottom: Int16(height), right: Int16(width))

        // 2. VersionOp (0x0011) + Version2 (0x02FF) — Inside Macintosh: Imaging, App. A p. A-15.
        appendBE16(&out, 0x0011)
        appendBE16(&out, 0x02FF)

        // 3. HeaderOp (0x0C00) — Extended Version 2 24-byte header (App. A p. A-16):
        //    version = 0xFFFE (-2), reserved = 0x0000, hRes = 72.0 (0x00480000),
        //    vRes = 72.0 (0x00480000), srcRect = picFrame, reserved = 0x00000000.
        appendBE16(&out, 0x0C00)
        appendBE16(&out, 0xFFFE)
        appendBE16(&out, 0x0000)
        appendBE32(&out, 0x0048_0000) // 72.0 Fixed (16.16)
        appendBE32(&out, 0x0048_0000) // 72.0 Fixed (16.16)
        appendRect(&out, top: 0, left: 0, bottom: Int16(height), right: Int16(width))
        appendBE32(&out, 0x0000_0000)

        // 4. DefHilite (0x001E) + Clip (0x0001) rectangular clip region (10 bytes: rgnSize=10 + rgnBBox).
        appendBE16(&out, 0x001E)
        appendBE16(&out, 0x0001)
        appendBE16(&out, 0x000A)
        appendRect(&out, top: 0, left: 0, bottom: Int16(height), right: Int16(width))

        // 5. DirectBitsRect (0x009A) — Inside Macintosh: Imaging, App. A pp. A-18–A-20.
        //    When rowBytes < 8 (width == 1), QuickDraw specifies uncompressed pixels (packType = 1);
        //    otherwise packType = 4 (32-bit component-planar PackBits: [R...][G...][B...]).
        let usePackBits = rowBytes >= 8
        let packType: UInt16 = usePackBits ? 4 : 1

        appendBE16(&out, 0x009A)
        // Full 50-byte PixMap starting with baseAddr sentinel 0x000000FF (App. A p. A-19).
        appendBE32(&out, 0x0000_00FF) // baseAddr
        appendBE16(&out, 0x8000 | UInt16(rowBytes)) // rowBytes (bit 15 = PixMap flag)
        appendRect(&out, top: 0, left: 0, bottom: Int16(height), right: Int16(width)) // bounds
        appendBE16(&out, 0x0000) // pmVersion
        appendBE16(&out, packType) // packType (4 = planar PackBits, 1 = uncompressed)
        appendBE32(&out, 0x0000_0000) // packSize (0 for packType 1/4)
        appendBE32(&out, 0x0048_0000) // hRes = 72 dpi
        appendBE32(&out, 0x0048_0000) // vRes = 72 dpi
        appendBE16(&out, 0x0010) // pixelType = 16 (RGBDirect)
        appendBE16(&out, 0x0020) // pixelSize = 32
        appendBE16(&out, 0x0003) // cmpCount = 3 (R, G, B)
        appendBE16(&out, 0x0008) // cmpSize = 8 bits/component
        appendBE32(&out, 0x0000_0000) // planeBytes
        appendBE32(&out, 0x0000_0000) // pmTable
        appendBE32(&out, 0x0000_0000) // pmReserved

        // srcRect, dstRect, transfer mode (0 = srcCopy).
        appendRect(&out, top: 0, left: 0, bottom: Int16(height), right: Int16(width))
        appendRect(&out, top: 0, left: 0, bottom: Int16(height), right: Int16(width))
        appendBE16(&out, 0x0000) // mode = srcCopy

        // Encode scanlines.
        if !usePackBits {
            // Uncompressed 32-bit big-endian [0x00, R, G, B] per pixel (no line-length prefix).
            for y in 0..<height {
                let rowBase = y * width * 4
                for x in 0..<width {
                    let px = rowBase + x * 4
                    let (r, g, b) = compositeOverWhite(
                        r: rgba[px], g: rgba[px + 1], b: rgba[px + 2], a: rgba[px + 3]
                    )
                    out.append(0x00)
                    out.append(r)
                    out.append(g)
                    out.append(b)
                }
            }
        } else {
            // packType 4: planar [R_0..R_{w-1}, G_0..G_{w-1}, B_0..B_{w-1}] PackBits-compressed
            // per scanline, preceded by 1-byte count if rowBytes <= 250 or 2-byte BE count if > 250.
            var planar = [UInt8](repeating: 0, count: width * 3)
            var packed = [UInt8]()
            packed.reserveCapacity(width * 3 + (width * 3) / 64 + 8)

            for y in 0..<height {
                let rowBase = y * width * 4
                for x in 0..<width {
                    let px = rowBase + x * 4
                    let (r, g, b) = compositeOverWhite(
                        r: rgba[px], g: rgba[px + 1], b: rgba[px + 2], a: rgba[px + 3]
                    )
                    planar[x] = r
                    planar[width + x] = g
                    planar[width * 2 + x] = b
                }

                packed.removeAll(keepingCapacity: true)
                packBits(planar, into: &packed)

                if rowBytes > 250 {
                    guard packed.count <= Int(UInt16.max) else { return nil }
                    appendBE16(&out, UInt16(packed.count))
                } else {
                    guard packed.count <= Int(UInt8.max) else { return nil }
                    out.append(UInt8(packed.count))
                }
                out.append(contentsOf: packed)
            }
        }

        // 6. PICT v2 word alignment before OpEndPic (0x00FF) — Inside Macintosh: Imaging, App. A p. A-4.
        if ((out.count - pictStart) & 1) != 0 {
            out.append(0x00)
        }
        appendBE16(&out, 0x00FF) // OpEndPic

        // Populate legacy 16-bit picSize with low 16 bits of Picture byte length (convention used
        // by QuickDraw ClosePicture on Classic Mac OS).
        let picByteCount = UInt16(truncatingIfNeeded: out.count - pictStart)
        out[pictStart] = UInt8((picByteCount >> 8) & 0xFF)
        out[pictStart + 1] = UInt8(picByteCount & 0xFF)

        return Data(out)
    }

    // MARK: - Helpers

    /// Alpha-composites an RGBA pixel onto Classic QuickDraw's white background (`#FFFFFF`).
    @inline(__always)
    private static func compositeOverWhite(r: UInt8, g: UInt8, b: UInt8, a: UInt8) -> (UInt8, UInt8, UInt8) {
        if a == 255 { return (r, g, b) }
        if a == 0 { return (255, 255, 255) }
        let alpha = Int(a)
        let inv = 255 - alpha
        let outR = UInt8((Int(r) * alpha + 255 * inv + 127) / 255)
        let outG = UInt8((Int(g) * alpha + 255 * inv + 127) / 255)
        let outB = UInt8((Int(b) * alpha + 255 * inv + 127) / 255)
        return (outR, outG, outB)
    }

    /// Compresses `source` bytes using Classic Mac OS QuickDraw `PackBits` byte-level RLE
    /// (*Inside Macintosh: Imaging with QuickDraw*, Ch. 3; Apple Technical Note TN1023):
    /// - Control byte `0..127`: copy `n + 1` literal bytes.
    /// - Control byte `129..255` (`Int8` `-1..-127`): repeat next byte `(1 - Int(Int8(bitPattern: b)))`
    ///   times (i.e. `2..128` copies).
    /// - Control byte `128` (`-128`): no-op (never emitted).
    internal static func packBits(_ source: [UInt8], into out: inout [UInt8]) {
        let count = source.count
        var i = 0
        while i < count {
            // Check for a run of 3+ identical bytes (runs of 2 are cheaper inside a literal span
            // unless at the very end, matching Apple's PackBits reference heuristic).
            var runLen = 1
            while i + runLen < count && runLen < 128 && source[i + runLen] == source[i] {
                runLen += 1
            }
            if runLen >= 3 {
                let header = UInt8(bitPattern: Int8(1 - runLen))
                out.append(header)
                out.append(source[i])
                i += runLen
                continue
            }

            // Accumulate literal bytes until a run of 3+ identical bytes or max literal run (128).
            let litStart = i
            var litLen = 0
            while i < count && litLen < 128 {
                if i + 2 < count && source[i] == source[i + 1] && source[i] == source[i + 2] {
                    break
                }
                i += 1
                litLen += 1
            }
            if litLen > 0 {
                out.append(UInt8(litLen - 1))
                for k in litStart..<(litStart + litLen) {
                    out.append(source[k])
                }
            }
        }
    }

    @inline(__always)
    private static func appendBE16(_ out: inout [UInt8], _ value: UInt16) {
        out.append(UInt8((value >> 8) & 0xFF))
        out.append(UInt8(value & 0xFF))
    }

    @inline(__always)
    private static func appendBE32(_ out: inout [UInt8], _ value: UInt32) {
        out.append(UInt8((value >> 24) & 0xFF))
        out.append(UInt8((value >> 16) & 0xFF))
        out.append(UInt8((value >> 8) & 0xFF))
        out.append(UInt8(value & 0xFF))
    }

    @inline(__always)
    private static func appendRect(_ out: inout [UInt8], top: Int16, left: Int16, bottom: Int16, right: Int16) {
        appendBE16(&out, UInt16(bitPattern: top))
        appendBE16(&out, UInt16(bitPattern: left))
        appendBE16(&out, UInt16(bitPattern: bottom))
        appendBE16(&out, UInt16(bitPattern: right))
    }
}
