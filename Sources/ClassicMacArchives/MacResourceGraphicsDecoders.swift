// MacResourceGraphicsDecoders.swift
// ClassicMacArchives
//
// Pure-Swift, WASI-safe, strict-memory-safe structured ResEdit decoders for
// Classic Mac OS Graphics, Color Palette, and Bitmap Font resource types:
// - Cursors: 'CURS' (16x16 1-bit + mask + hotspot), 'crsr' (color cursor)
// - Patterns: 'PAT ' (8x8 1-bit), 'ppat' (color PixPat)
// - Color Icons: 'cicn' (PixMap + 1-bit mask + 1-bit fallback + ColorTable)
// - Bitmap Fonts: 'NFNT' / 'FONT' (FontRec strike bitmap, glyph metrics, sample renderer)
// - Color Palettes: 'clut' (ColorTable), 'pltt' (Palette Manager entries)
//
// Authoritative specifications:
// - Inside Macintosh: Imaging With QuickDraw (Ch. 1 Palette Manager / pltt,
//   Ch. 3 QuickDraw Drawing / PAT , Ch. 4 Color QuickDraw / clut, ppat, cicn,
//   Ch. 8 Cursor Utilities / CURS, crsr)
// - Inside Macintosh: Text (Ch. 4 Font Manager / FONT, NFNT)
// - Apple Universal Interfaces 3.4.2 RIncludes (Quickdraw.r, Icons.r, Fonts.r, Palettes.r)

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
public import ClassicMacFormats
import Utilities

// MARK: - 'clut' Color Lookup Table & 'pltt' Palette

/// Decoded Classic Mac `'clut'` (Color Lookup Table / `ColorTable`) resource.
///
/// Wire layout (*Inside Macintosh: Imaging With QuickDraw*, Ch. 4 p. 4-103;
/// Universal Interfaces 3.4.2 `RIncludes/Quickdraw.r` lines 68–87):
/// - `0..3`: `ctSeed` (`UInt32`)
/// - `4..5`: `ctFlags` (`UInt16`, bit 15 = device table)
/// - `6..7`: `ctSize` (`UInt16`, number of entries minus 1)
/// - `8..`: `(ctSize + 1)` × 8-byte `ColorSpec` (`value: UInt16, r: UInt16, g: UInt16, b: UInt16`).
public struct MacCLUTResource: Sendable, Equatable, Codable {
    /// One `ColorSpec` entry inside a Color QuickDraw `ColorTable`.
    public struct Entry: Sendable, Equatable, Codable {
        /// Palette pixel value / index (`ColorSpec.value`).
        public let value: UInt16
        /// 48-bit QuickDraw RGB color.
        public let color: MacRGBColor
    }

    /// Unique seed identifier (`ctSeed`).
    public let seed: UInt32
    /// Table flags (`ctFlags`; bit 15 = `0x8000` for GDevice table).
    public let flags: UInt16
    /// Ordered `ColorSpec` entries.
    public let entries: [Entry]

    /// Parses a `'clut'` / `ColorTable` record starting at `offset` in `data`, returning
    /// both the parsed table and the next byte offset immediately after the table.
    public static func decode(from data: Data, at offset: Int = 0) -> (table: MacCLUTResource, nextOffset: Int)? {
        guard offset >= 0, data.count - offset >= 8 else { return nil }
        let seed = data.readUInt32(at: offset)
        let flags = data.readUInt16(at: offset + 4)
        let ctSize = Int(data.readUInt16(at: offset + 6))
        let count = ctSize + 1
        guard count > 0, count <= 1024 else { return nil }

        var entries: [Entry] = []
        entries.reserveCapacity(count)
        var pos = offset + 8
        for _ in 0..<count {
            guard pos + 8 <= data.count,
                  let rgb = MacRGBColor.read(from: data, at: pos + 2) else {
                break
            }
            let val = data.readUInt16(at: pos)
            entries.append(Entry(value: val, color: rgb))
            pos += 8
        }
        guard !entries.isEmpty else { return nil }
        return (MacCLUTResource(seed: seed, flags: flags, entries: entries), pos)
    }

    /// Convenience entry point for a standalone `'clut'` resource payload.
    public static func decode(_ data: Data) -> MacCLUTResource? {
        decode(from: data, at: 0)?.table
    }

    /// Resolves a pixel index to an 8-bit RGB triple, checking `ColorSpec.value` for non-device
    /// tables and falling back to positional indexing.
    public func colorForPixelIndex(_ index: Int) -> (r: UInt8, g: UInt8, b: UInt8) {
        if (flags & 0x8000) == 0, let matched = entries.first(where: { Int($0.value) == index }) {
            return (matched.color.r, matched.color.g, matched.color.b)
        }
        if index >= 0 && index < entries.count {
            let c = entries[index].color
            return (c.r, c.g, c.b)
        }
        return (0, 0, 0)
    }
}

/// Decoded Classic Mac `'pltt'` (Palette Manager Color Palette) resource.
///
/// Wire layout (*Inside Macintosh: Imaging With QuickDraw*, Ch. 1 pp. 1-38–1-40;
/// Universal Interfaces 3.4.2 `RIncludes/Palettes.r` lines 26–42):
/// - `0..1`: `count` (`UInt16`)
/// - `2..15`: 14 reserved header bytes
/// - `16..`: `count` × 16-byte `ColorInfo` (`r: UInt16, g: UInt16, b: UInt16, usage: UInt16, tolerance: UInt16, privateFlags: UInt16, private: UInt32`).
public struct MacPLTTResource: Sendable, Equatable, Codable {
    /// One `ColorInfo` entry inside a Palette Manager `'pltt'` resource.
    public struct Entry: Sendable, Equatable, Codable {
        /// 0-based palette index.
        public let index: Int
        /// 48-bit QuickDraw RGB color.
        public let color: MacRGBColor
        /// Raw Palette Manager `ciUsage` bitmask (`pmCourteous=0`, `pmDithered=1`, `pmTolerant=2`, `pmAnimated=4`, `pmExplicit=8`).
        public let usage: UInt16
        /// Color matching tolerance (`0..0xFFFF`).
        public let tolerance: UInt16

        /// Human-readable Palette Manager usage label.
        public var usageLabel: String {
            var parts: [String] = []
            let base = usage & 0x000F
            if base == 0 {
                parts.append("Courteous")
            } else {
                if (base & 0x01) != 0 { parts.append("Dithered") }
                if (base & 0x02) != 0 { parts.append("Tolerant") }
                if (base & 0x04) != 0 { parts.append("Animated") }
                if (base & 0x08) != 0 { parts.append("Explicit") }
            }
            // `pmWhite`, `pmBlack` and `pmInhibitG2` to `pmInhibitC8` (Universal Interfaces 3.4.2 `Palettes.h`).
            if (usage & 0x0010) != 0 { parts.append("White") }
            if (usage & 0x0020) != 0 { parts.append("Black") }
            if (usage & 0x0100) != 0 { parts.append("InhibitG2") }
            if (usage & 0x0200) != 0 { parts.append("InhibitC2") }
            if (usage & 0x0400) != 0 { parts.append("InhibitG4") }
            if (usage & 0x0800) != 0 { parts.append("InhibitC4") }
            if (usage & 0x1000) != 0 { parts.append("InhibitG8") }
            if (usage & 0x2000) != 0 { parts.append("InhibitC8") }
            return parts.joined(separator: " | ")
        }
    }

    /// Ordered palette entries.
    public let entries: [Entry]

    /// Parses a Classic Mac `'pltt'` resource payload.
    public static func decode(_ data: Data) -> MacPLTTResource? {
        guard data.count >= 16 else { return nil }
        let count = Int(data.readUInt16(at: 0))
        guard count <= 1024 else { return nil }
        var entries: [Entry] = []
        entries.reserveCapacity(count)
        for i in 0..<count {
            let off = 16 + i * 16
            guard off + 16 <= data.count,
                  let rgb = MacRGBColor.read(from: data, at: off) else {
                break
            }
            let usage = data.readUInt16(at: off + 6)
            let tolerance = data.readUInt16(at: off + 8)
            entries.append(Entry(index: i, color: rgb, usage: usage, tolerance: tolerance))
        }
        return MacPLTTResource(entries: entries)
    }
}

// MARK: - Internal Color QuickDraw PixMap Pixel Unpacker

/// Shared Color QuickDraw `PixMap` header parser and indexed/direct pixel unpacker used by
/// `'crsr'`, `'ppat'`, and `'cicn'`.
///
/// Reference: *Inside Macintosh: Imaging With QuickDraw*, Ch. 4 "Color QuickDraw" (pp. 4-46–4-52).
internal struct MacPixMapHeader {
    let rowBytes: Int
    let bounds: MacRect
    let pixelType: UInt16
    let pixelSize: Int
    let pmTableOffset: Int

    var width: Int { bounds.width }
    var height: Int { bounds.height }

    /// Parses a 50-byte Color QuickDraw `PixMap` record at `offset`.
    static func parse(from data: Data, at offset: Int) -> MacPixMapHeader? {
        guard offset >= 0, data.count - offset >= 50,
              let bounds = MacRect.read(from: data, at: offset + 6) else {
            return nil
        }
        // Quickdraw.r: top bit (0x8000) is the PixMap flag; low 13 bits (0x1FFF) are rowBytes.
        let rawRowBytes = data.readUInt16(at: offset + 4)
        let rowBytes = Int(rawRowBytes & 0x1FFF)
        let pixelType = data.readUInt16(at: offset + 30)
        let pixelSize = Int(data.readUInt16(at: offset + 32))
        let pmTableOffset = data.readLength(at: offset + 42)
        return MacPixMapHeader(
            rowBytes: rowBytes,
            bounds: bounds,
            pixelType: pixelType,
            pixelSize: pixelSize,
            pmTableOffset: pmTableOffset
        )
    }

    /// Decodes chunky indexed (1/2/4/8-bit) or direct (16/32-bit) pixel data into RGBA8888.
    static func decodePixels(
        from data: Data,
        pixelOffset: Int,
        rowBytes: Int,
        width: Int,
        height: Int,
        pixelSize: Int,
        colorTable: MacCLUTResource?
    ) -> [UInt8]? {
        guard width > 0, height > 0, width <= 512, height <= 512, rowBytes > 0 else { return nil }
        guard pixelOffset >= 0, data.count - pixelOffset >= rowBytes * height else { return nil }

        var rgba = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            let rowStart = pixelOffset + y * rowBytes
            for x in 0..<width {
                let dst = (y * width + x) * 4
                let r: UInt8
                let g: UInt8
                let b: UInt8

                switch pixelSize {
                case 1:
                    let byte = data.byte(at: rowStart + (x / 8)) ?? 0
                    let bit = Int((byte >> (7 - (x % 8))) & 0x01)
                    if let ct = colorTable {
                        (r, g, b) = ct.colorForPixelIndex(bit)
                    } else {
                        let v: UInt8 = bit == 1 ? 0 : 255
                        (r, g, b) = (v, v, v)
                    }
                case 2:
                    let byte = data.byte(at: rowStart + (x / 4)) ?? 0
                    let shift = 6 - (x % 4) * 2
                    let idx = Int((byte >> shift) & 0x03)
                    if let ct = colorTable {
                        (r, g, b) = ct.colorForPixelIndex(idx)
                    } else {
                        let v = UInt8(255 - idx * 85)
                        (r, g, b) = (v, v, v)
                    }
                case 4:
                    let byte = data.byte(at: rowStart + (x / 2)) ?? 0
                    let idx = Int((x % 2 == 0) ? (byte >> 4) : (byte & 0x0F))
                    if let ct = colorTable {
                        (r, g, b) = ct.colorForPixelIndex(idx)
                    } else {
                        let v = UInt8(255 - idx * 17)
                        (r, g, b) = (v, v, v)
                    }
                case 8:
                    let idx = Int(data.byte(at: rowStart + x) ?? 0)
                    if let ct = colorTable {
                        (r, g, b) = ct.colorForPixelIndex(idx)
                    } else {
                        let v = UInt8(255 - idx)
                        (r, g, b) = (v, v, v)
                    }
                case 16:
                    // QuickDraw 16-bit direct RGB555 (0rrrrrgggggbbbbb)
                    let px = data.readUInt16(at: rowStart + x * 2)
                    let r5 = UInt8((px >> 10) & 0x1F)
                    let g5 = UInt8((px >> 5) & 0x1F)
                    let b5 = UInt8(px & 0x1F)
                    r = (r5 << 3) | (r5 >> 2)
                    g = (g5 << 3) | (g5 >> 2)
                    b = (b5 << 3) | (b5 >> 2)
                case 32:
                    // QuickDraw 32-bit direct xRGB
                    r = data.byte(at: rowStart + x * 4 + 1) ?? 0
                    g = data.byte(at: rowStart + x * 4 + 2) ?? 0
                    b = data.byte(at: rowStart + x * 4 + 3) ?? 0
                default:
                    return nil
                }

                rgba[dst] = r
                rgba[dst + 1] = g
                rgba[dst + 2] = b
                rgba[dst + 3] = 255
            }
        }
        return rgba
    }
}

// MARK: - 'CURS' & 'crsr' Cursor Resources

/// Decoded Classic Mac `'CURS'` (16×16 1-bit monochrome cursor + mask + hotspot) resource.
///
/// Wire layout (*Inside Macintosh: Imaging With QuickDraw*, Ch. 8 p. 8-30;
/// Universal Interfaces 3.4.2 `RIncludes/Quickdraw.r` lines 216–220):
/// - `0..31`: 16×16 1-bit cursor image (2 bytes/row)
/// - `32..63`: 16×16 1-bit cursor mask (2 bytes/row)
/// - `64..67`: `hotspot` (`Point`: `v: Int16, h: Int16`).
public struct MacCURSResource: Sendable, Equatable {
    /// Cursor width in pixels (always 16).
    public let width: Int = 16
    /// Cursor height in pixels (always 16).
    public let height: Int = 16
    /// Click hotspot relative to top-left `(0, 0)` of the 16×16 bitmap.
    public let hotspot: MacPoint
    /// Rendered 16×16 straight-alpha RGBA8888 cursor preview.
    public let rgba: [UInt8]
    /// Rendered 16×16 opaque/transparent 1-bit mask preview (black = mask 1, transparent = mask 0).
    public let maskRGBA: [UInt8]
    /// Count of pixels using the QuickDraw XOR-invert combination (`data == 1, mask == 0`).
    public let invertedPixelCount: Int

    /// Parses a 68-byte Classic Mac `'CURS'` resource payload.
    public static func decode(_ data: Data) -> MacCURSResource? {
        guard data.count >= 68,
              let hotspot = MacPoint.read(from: data, at: 64) else {
            return nil
        }
        return decodeFromPlanes(data: data, dataOffset: 0, maskOffset: 32, hotspot: hotspot)
    }

    /// Decodes a 16×16 1-bit cursor from separate 32-byte `data` and `mask` planes (shared by `CURS` and `crsr`).
    internal static func decodeFromPlanes(
        data: Data,
        dataOffset: Int,
        maskOffset: Int,
        hotspot: MacPoint
    ) -> MacCURSResource? {
        guard dataOffset >= 0, maskOffset >= 0,
              data.count - dataOffset >= 32,
              data.count - maskOffset >= 32 else {
            return nil
        }

        var rgba = [UInt8](repeating: 0, count: 16 * 16 * 4)
        var maskRGBA = [UInt8](repeating: 0, count: 16 * 16 * 4)
        var invertCount = 0

        for y in 0..<16 {
            for x in 0..<16 {
                let byteIdx = y * 2 + (x / 8)
                let shift = 7 - (x % 8)
                let dBit = ((data.byte(at: dataOffset + byteIdx) ?? 0) >> shift) & 1
                let mBit = ((data.byte(at: maskOffset + byteIdx) ?? 0) >> shift) & 1
                let dst = (y * 16 + x) * 4

                // Mask visualization plane
                if mBit == 1 {
                    maskRGBA[dst] = 0
                    maskRGBA[dst + 1] = 0
                    maskRGBA[dst + 2] = 0
                    maskRGBA[dst + 3] = 255
                }

                // QuickDraw cursor truth table (Inside Macintosh: Imaging With QuickDraw, p. 8-7):
                // (data=0, mask=0) => transparent
                // (data=0, mask=1) => white
                // (data=1, mask=1) => black
                // (data=1, mask=0) => invert destination pixel (visualized as 60% dark slate)
                switch (dBit, mBit) {
                case (0, 0):
                    break
                case (0, 1):
                    rgba[dst] = 255; rgba[dst + 1] = 255; rgba[dst + 2] = 255; rgba[dst + 3] = 255
                case (1, 1):
                    rgba[dst] = 0; rgba[dst + 1] = 0; rgba[dst + 2] = 0; rgba[dst + 3] = 255
                default:
                    invertCount += 1
                    rgba[dst] = 48; rgba[dst + 1] = 48; rgba[dst + 2] = 64; rgba[dst + 3] = 180
                }
            }
        }

        return MacCURSResource(
            hotspot: hotspot,
            rgba: rgba,
            maskRGBA: maskRGBA,
            invertedPixelCount: invertCount
        )
    }

    /// Encodes the 16×16 cursor RGBA preview as a pure-Swift PNG.
    public func toPNG() -> Data? {
        MacIconParser.encodePNG(rgba: Data(rgba), width: width, height: height)
    }
}

/// Decoded Classic Mac `'crsr'` (Color Cursor) resource.
///
/// Wire layout (*Inside Macintosh: Imaging With QuickDraw*, Ch. 8 pp. 8-31–8-33;
/// Universal Interfaces 3.4.2 `RIncludes/Quickdraw.r` lines 134–212):
/// - `0..1`: `crsrType` (`0x8000` old / `0x8001` color)
/// - `2..5`: `pixMapOffset`, `6..9`: `pixelDataOffset`
/// - `20..51`: 1-bit fallback data, `52..83`: 1-bit mask, `84..87`: `hotspot`
/// - `PixMap`, pixel data, and `ColorTable` at their respective offsets.
public struct MacCrsrResource: Sendable, Equatable {
    /// Cursor type tag (`0x8000` = old 1-bit, `0x8001` = color cursor).
    public let cursorType: UInt16
    /// Cursor width in pixels (normally 16).
    public let width: Int
    /// Cursor height in pixels (normally 16).
    public let height: Int
    /// Color pixel depth in bits per pixel (`1`, `2`, `4`, `8`, `16`, `32`).
    public let pixelSize: Int
    /// Click hotspot relative to top-left `(0, 0)`.
    public let hotspot: MacPoint
    /// Decoded color cursor RGBA8888 bitmap (with 1-bit mask applied).
    public let rgba: [UInt8]
    /// 1-bit fallback cursor & mask decoded from offsets `20..87`.
    public let monochromeFallback: MacCURSResource
    /// Embedded color table, if present.
    public let colorTable: MacCLUTResource?

    /// Parses a Classic Mac `'crsr'` resource payload.
    public static func decode(_ data: Data) -> MacCrsrResource? {
        guard data.count >= 96,
              let hotspot = MacPoint.read(from: data, at: 84),
              let mono = MacCURSResource.decodeFromPlanes(data: data, dataOffset: 20, maskOffset: 52, hotspot: hotspot) else {
            return nil
        }
        let cursorType = data.readUInt16(at: 0)
        let pixMapOffset = data.readLength(at: 2)
        let pixelDataOffset = data.readLength(at: 6)

        if let pm = MacPixMapHeader.parse(from: data, at: pixMapOffset) {
            let ct = MacCLUTResource.decode(from: data, at: pm.pmTableOffset)?.table
            if var colorRGBA = MacPixMapHeader.decodePixels(
                from: data,
                pixelOffset: pixelDataOffset,
                rowBytes: pm.rowBytes,
                width: pm.width,
                height: pm.height,
                pixelSize: pm.pixelSize,
                colorTable: ct
            ) {
                // Apply the 16x16 1-bit cursor mask at offset 52 when dimensions match 16x16.
                if pm.width == 16 && pm.height == 16 {
                    for y in 0..<16 {
                        for x in 0..<16 {
                            let byteIdx = y * 2 + (x / 8)
                            let shift = 7 - (x % 8)
                            let mBit = ((data.byte(at: 52 + byteIdx) ?? 0) >> shift) & 1
                            let dBit = ((data.byte(at: 20 + byteIdx) ?? 0) >> shift) & 1
                            let dst = (y * 16 + x) * 4
                            if mBit == 0 && dBit == 0 {
                                colorRGBA[dst] = 0
                                colorRGBA[dst + 1] = 0
                                colorRGBA[dst + 2] = 0
                                colorRGBA[dst + 3] = 0
                            }
                        }
                    }
                }
                return MacCrsrResource(
                    cursorType: cursorType,
                    width: pm.width,
                    height: pm.height,
                    pixelSize: pm.pixelSize,
                    hotspot: hotspot,
                    rgba: colorRGBA,
                    monochromeFallback: mono,
                    colorTable: ct
                )
            }
        }

        // Fall back gracefully to the 1-bit cursor plane when the PixMap is absent/old.
        return MacCrsrResource(
            cursorType: cursorType,
            width: mono.width,
            height: mono.height,
            pixelSize: 1,
            hotspot: hotspot,
            rgba: mono.rgba,
            monochromeFallback: mono,
            colorTable: nil
        )
    }

    /// Encodes the decoded color cursor RGBA bitmap as a pure-Swift PNG.
    public func toPNG() -> Data? {
        MacIconParser.encodePNG(rgba: Data(rgba), width: width, height: height)
    }
}

// MARK: - 'PAT ' & 'ppat' Pattern Resources

/// Decoded Classic Mac `'PAT '` (8×8 1-bit QuickDraw Pattern) resource.
///
/// Reference: *Inside Macintosh: Imaging With QuickDraw*, Ch. 3 p. 3-139;
/// Universal Interfaces 3.4.2 `RIncludes/Quickdraw.r` lines 224–226.
public struct MacPATResource: Sendable, Equatable {
    /// Raw 8 pattern rows (MSB = leftmost pixel; `1` = black, `0` = white).
    public let rows: [UInt8]
    /// 8×8 single-tile RGBA8888 bitmap.
    public let rgba: [UInt8]

    /// Parses an 8-byte Classic Mac `'PAT '` resource payload.
    public static func decode(_ data: Data) -> MacPATResource? {
        guard data.count >= 8 else { return nil }
        var rows: [UInt8] = []
        rows.reserveCapacity(8)
        var rgba = [UInt8](repeating: 255, count: 8 * 8 * 4)
        for y in 0..<8 {
            let b = data.byte(at: y) ?? 0
            rows.append(b)
            for x in 0..<8 {
                let bit = (b >> (7 - x)) & 1
                let v: UInt8 = bit == 1 ? 0 : 255
                let dst = (y * 8 + x) * 4
                rgba[dst] = v
                rgba[dst + 1] = v
                rgba[dst + 2] = v
                rgba[dst + 3] = 255
            }
        }
        return MacPATResource(rows: rows, rgba: rgba)
    }

    /// Renders a tiled RGBA8888 swatch repeating the 8×8 pattern `tilesX × tilesY` times.
    public func renderTiledRGBA(tilesX: Int = 8, tilesY: Int = 8) -> (width: Int, height: Int, rgba: [UInt8]) {
        let tx = max(1, min(tilesX, 64))
        let ty = max(1, min(tilesY, 64))
        let w = tx * 8
        let h = ty * 8
        var out = [UInt8](repeating: 255, count: w * h * 4)
        for y in 0..<h {
            let sy = y % 8
            for x in 0..<w {
                let sx = x % 8
                let src = (sy * 8 + sx) * 4
                let dst = (y * w + x) * 4
                out[dst] = rgba[src]
                out[dst + 1] = rgba[src + 1]
                out[dst + 2] = rgba[src + 2]
                out[dst + 3] = 255
            }
        }
        return (w, h, out)
    }

    /// Encodes a tiled pattern swatch (default 64×64 = 8×8 tiles) as a pure-Swift PNG.
    public func toPNG(tiles: Int = 8) -> Data? {
        let tiled = renderTiledRGBA(tilesX: tiles, tilesY: tiles)
        return MacIconParser.encodePNG(rgba: Data(tiled.rgba), width: tiled.width, height: tiled.height)
    }
}

/// Decoded Classic Mac `'ppat'` (Color QuickDraw Pixel Pattern) resource.
///
/// Wire layout (*Inside Macintosh: Imaging With QuickDraw*, Ch. 4 pp. 4-104–4-106;
/// Universal Interfaces 3.4.2 `RIncludes/Quickdraw.r` lines 263–340):
/// - `0..1`: `patType` (`0`=old 1-bit, `1`=full color PixPat, `2`=dithered RGB)
/// - `2..5`: `pixMapOffset`, `6..9`: `pixelDataOffset`
/// - `20..27`: 8-byte 1-bit fallback `PAT `
/// - `PixMap`, pixel data, and `ColorTable` at their offsets.
public struct MacPpatResource: Sendable, Equatable {
    /// Pattern type (`0`=old 1-bit, `1`=color PixPat, `2`=dithered RGB).
    public let patternType: UInt16
    /// Pattern tile width in pixels.
    public let width: Int
    /// Pattern tile height in pixels.
    public let height: Int
    /// Color pixel depth in bits per pixel.
    public let pixelSize: Int
    /// Single-tile RGBA8888 bitmap (`width × height × 4`).
    public let rgba: [UInt8]
    /// 1-bit fallback 8×8 pattern from offset 20.
    public let fallbackPattern: MacPATResource?
    /// Embedded `ColorTable`, if present.
    public let colorTable: MacCLUTResource?

    /// Parses a Classic Mac `'ppat'` resource payload.
    public static func decode(_ data: Data) -> MacPpatResource? {
        guard data.count >= 28 else { return nil }
        let patType = data.readUInt16(at: 0)
        let pixMapOffset = data.readLength(at: 2)
        let pixelDataOffset = data.readLength(at: 6)
        let fallback = data.safeSubdata(offset: 20, length: 8).flatMap { MacPATResource.decode($0) }

        if patType != 0, let pm = MacPixMapHeader.parse(from: data, at: pixMapOffset) {
            let ct = MacCLUTResource.decode(from: data, at: pm.pmTableOffset)?.table
            if let pixels = MacPixMapHeader.decodePixels(
                from: data,
                pixelOffset: pixelDataOffset,
                rowBytes: pm.rowBytes,
                width: pm.width,
                height: pm.height,
                pixelSize: pm.pixelSize,
                colorTable: ct
            ) {
                return MacPpatResource(
                    patternType: patType,
                    width: pm.width,
                    height: pm.height,
                    pixelSize: pm.pixelSize,
                    rgba: pixels,
                    fallbackPattern: fallback,
                    colorTable: ct
                )
            }
        }

        // Fallback to 1-bit pattern when patType == 0 or PixMap cannot be decoded.
        guard let fb = fallback else { return nil }
        return MacPpatResource(
            patternType: patType,
            width: 8,
            height: 8,
            pixelSize: 1,
            rgba: fb.rgba,
            fallbackPattern: fb,
            colorTable: nil
        )
    }

    /// Renders a tiled RGBA8888 swatch targeting roughly `targetSize × targetSize` pixels.
    public func renderTiledRGBA(targetWidth: Int = 96, targetHeight: Int = 96) -> (width: Int, height: Int, rgba: [UInt8]) {
        let outW = max(width, min(512, targetWidth))
        let outH = max(height, min(512, targetHeight))
        var out = [UInt8](repeating: 255, count: outW * outH * 4)
        for y in 0..<outH {
            let sy = y % height
            for x in 0..<outW {
                let sx = x % width
                let src = (sy * width + sx) * 4
                let dst = (y * outW + x) * 4
                out[dst] = rgba[src]
                out[dst + 1] = rgba[src + 1]
                out[dst + 2] = rgba[src + 2]
                out[dst + 3] = 255
            }
        }
        return (outW, outH, out)
    }

    /// Encodes the color pattern tile (or a tiled 64×64 swatch if small) as a pure-Swift PNG.
    public func toPNG(tiled: Bool = true) -> Data? {
        if tiled {
            let t = renderTiledRGBA(targetWidth: max(64, width), targetHeight: max(64, height))
            return MacIconParser.encodePNG(rgba: Data(t.rgba), width: t.width, height: t.height)
        }
        return MacIconParser.encodePNG(rgba: Data(rgba), width: width, height: height)
    }
}

// MARK: - 'cicn' Color Icon Resource

/// Decoded Classic Mac `'cicn'` (Color QuickDraw arbitrary-size color icon) resource.
///
/// Wire layout (*Inside Macintosh: Imaging With QuickDraw*, Ch. 4 pp. 4-106–4-109;
/// Universal Interfaces 3.4.2 `RIncludes/Icons.r` lines 268–325):
/// - `0..49`: `iconPMap` (`PixMap`)
/// - `50..63`: `iconMask` (`BitMap`: baseAddr 4B + rowBytes 2B + bounds 8B)
/// - `64..77`: `iconBMap` (`BitMap`: baseAddr 4B + rowBytes 2B + bounds 8B)
/// - `78..81`: `iconData` placeholder handle (4B)
/// - Followed sequentially by: `maskData`, `bmapData`, `ColorTable`, `pixelData`.
public struct MacCicnResource: Sendable, Equatable {
    /// Icon width in pixels.
    public let width: Int
    /// Icon height in pixels.
    public let height: Int
    /// Color pixel depth in bits per pixel (`1`, `2`, `4`, `8`, `16`, `32`).
    public let pixelSize: Int
    /// Rendered RGBA8888 color icon with its 1-bit transparency mask applied.
    public let rgba: [UInt8]
    /// Rendered RGBA8888 visualization of the 1-bit transparency mask.
    public let maskRGBA: [UInt8]
    /// Rendered RGBA8888 visualization of the 1-bit monochrome fallback icon.
    public let monochromeRGBA: [UInt8]
    /// Embedded `ColorTable`, if present.
    public let colorTable: MacCLUTResource?

    /// Parses a Classic Mac `'cicn'` resource payload.
    public static func decode(_ data: Data) -> MacCicnResource? {
        guard data.count >= 82,
              let pm = MacPixMapHeader.parse(from: data, at: 0),
              let maskBounds = MacRect.read(from: data, at: 56),
              let bmapBounds = MacRect.read(from: data, at: 70) else {
            return nil
        }
        // The upper bits of `rowBytes` are flags (*Inside Macintosh: Imaging With QuickDraw*, p. 4-46).
        let maskRowBytes = Int(data.readUInt16(at: 54) & 0x1FFF)
        let bmapRowBytes = Int(data.readUInt16(at: 68) & 0x1FFF)

        let width = pm.width > 0 ? pm.width : max(maskBounds.width, bmapBounds.width)
        let height = pm.height > 0 ? pm.height : max(maskBounds.height, bmapBounds.height)
        guard width > 0, height > 0, width <= 256, height <= 256 else { return nil }

        let maskHeight = maskBounds.height > 0 ? maskBounds.height : height
        let bmapHeight = bmapBounds.height > 0 ? bmapBounds.height : height

        // Like the icon itself. `Int` has 32 bits in the browser, where larger products would overflow.
        guard maskHeight <= 256, bmapHeight <= 256 else { return nil }

        let maskOffset = 82
        let maskSize = maskRowBytes * maskHeight
        let bmapOffset = maskOffset + maskSize
        let bmapSize = bmapRowBytes * bmapHeight
        let ctOffset = bmapOffset + bmapSize
        guard ctOffset <= data.count else { return nil }

        // Decode 1-bit mask and 1-bit monochrome fallback planes
        var maskRGBA = [UInt8](repeating: 0, count: width * height * 4)
        var monoRGBA = [UInt8](repeating: 0, count: width * height * 4)
        var maskBits = [UInt8](repeating: 1, count: width * height)

        for y in 0..<height {
            for x in 0..<width {
                let dst = (y * width + x) * 4
                let mBit: UInt8
                if maskRowBytes > 0 && y < maskHeight && (x / 8) < maskRowBytes {
                    let b = data.byte(at: maskOffset + y * maskRowBytes + (x / 8)) ?? 0
                    mBit = (b >> (7 - (x % 8))) & 1
                } else {
                    mBit = 1
                }
                maskBits[y * width + x] = mBit
                if mBit == 1 {
                    maskRGBA[dst] = 0; maskRGBA[dst + 1] = 0; maskRGBA[dst + 2] = 0; maskRGBA[dst + 3] = 255
                }

                if bmapRowBytes > 0 && y < bmapHeight && (x / 8) < bmapRowBytes {
                    let b = data.byte(at: bmapOffset + y * bmapRowBytes + (x / 8)) ?? 0
                    let bit = (b >> (7 - (x % 8))) & 1
                    if mBit == 1 {
                        let v: UInt8 = bit == 1 ? 0 : 255
                        monoRGBA[dst] = v; monoRGBA[dst + 1] = v; monoRGBA[dst + 2] = v; monoRGBA[dst + 3] = 255
                    }
                }
            }
        }

        // Decode embedded ColorTable + PixMap pixel data when present
        var colorTable: MacCLUTResource? = nil
        var rgba: [UInt8] = monoRGBA
        if pm.rowBytes > 0 && pm.pixelSize > 0,
           let parsedCT = MacCLUTResource.decode(from: data, at: ctOffset) {
            colorTable = parsedCT.table
            if var decoded = MacPixMapHeader.decodePixels(
                from: data,
                pixelOffset: parsedCT.nextOffset,
                rowBytes: pm.rowBytes,
                width: width,
                height: height,
                pixelSize: pm.pixelSize,
                colorTable: parsedCT.table
            ) {
                for i in 0..<(width * height) where maskBits[i] == 0 {
                    let dst = i * 4
                    decoded[dst] = 0; decoded[dst + 1] = 0; decoded[dst + 2] = 0; decoded[dst + 3] = 0
                }
                rgba = decoded
            }
        }

        return MacCicnResource(
            width: width,
            height: height,
            pixelSize: max(1, pm.pixelSize),
            rgba: rgba,
            maskRGBA: maskRGBA,
            monochromeRGBA: monoRGBA,
            colorTable: colorTable
        )
    }

    /// Encodes the decoded color icon RGBA bitmap as a pure-Swift PNG.
    public func toPNG() -> Data? {
        MacIconParser.encodePNG(rgba: Data(rgba), width: width, height: height)
    }
}

/// Helper to extract a visualization RGBA buffer for the 1-bit mask half of `ICN#` (32×32) or `ics#` (16×16).
public enum MacIconMaskDecoder {
    /// Decodes the 1-bit mask plane from an `ICN#` (256B, mask at offset 128) or `ics#` (64B, mask at offset 32).
    public static func decodeMaskRGBA(from data: Data, type: String) -> (width: Int, height: Int, rgba: [UInt8])? {
        let effective = ResourceDecompression.isCompressed(data)
            ? (ResourceDecompression.decompress(data) ?? data)
            : data
        let dim: Int
        let maskOffset: Int
        let rowBytes: Int
        if type == "ICN#", effective.count >= 256 {
            dim = 32; maskOffset = 128; rowBytes = 4
        } else if type == "ics#", effective.count >= 64 {
            dim = 16; maskOffset = 32; rowBytes = 2
        } else {
            return nil
        }

        var rgba = [UInt8](repeating: 0, count: dim * dim * 4)
        for y in 0..<dim {
            for x in 0..<dim {
                let b = effective.byte(at: maskOffset + y * rowBytes + (x / 8)) ?? 0
                let bit = (b >> (7 - (x % 8))) & 1
                if bit == 1 {
                    let dst = (y * dim + x) * 4
                    rgba[dst] = 0; rgba[dst + 1] = 0; rgba[dst + 2] = 0; rgba[dst + 3] = 255
                }
            }
        }
        return (dim, dim, rgba)
    }
}

// MARK: - 'NFNT' / 'FONT' Bitmap Font Resource

/// Decoded Classic Mac `'NFNT'` / `'FONT'` bitmapped font resource (`FontRec`).
///
/// Wire layout (*Inside Macintosh: Text*, Ch. 4 "Font Manager", pp. 4-66–4-74;
/// Universal Interfaces 3.4.2 `RIncludes/Fonts.r` lines 200–287):
/// - `0..25`: 26-byte `FontRec` header (`fontType`, `firstChar`, `lastChar`, `widMax`, `kernMax`,
///   `nDescent`, `fRectWidth`, `fRectHeight`, `owTLoc`, `ascent`, `descent`, `leading`, `rowWords`)
/// - `26..`: Bit strike image (`rowWords * 2 * fRectHeight` bytes for 1-bit depth)
/// - Next: Location table (`(lastChar - firstChar + 3)` × `UInt16` pixel X offsets into strike)
/// - At `16 + fullOWTLoc * 2`: Offset/Width table (`(lastChar - firstChar + 2)` × `(offset: UInt8, width: UInt8)`).
public struct MacFontResource: Sendable, Equatable {
    /// Metrics and strike coordinates for a single character glyph.
    public struct Glyph: Sendable, Equatable {
        /// MacRoman character code (`firstChar...lastChar`, or `nil` for the missing-character glyph).
        public let charCode: Int?
        /// Starting horizontal pixel coordinate in the bit-strike image.
        public let strikeX: Int
        /// Width of the glyph image in the strike bitmap (`nextStrikeX - strikeX`).
        public let imageWidth: Int
        /// Horizontal offset relative to `kernMax` (`0xFF` when missing).
        public let glyphOffset: UInt8
        /// Character advance width in pixels (`0xFF` when missing).
        public let advanceWidth: UInt8
        /// Whether this entry is the `0xFFFF` missing-glyph sentinel.
        public let isMissing: Bool
    }

    /// Raw 16-bit `fontType` flags word.
    public let fontType: UInt16
    /// First character code present in the font (typically 0 or 32).
    public let firstChar: Int
    /// Last character code present in the font (typically 255).
    public let lastChar: Int
    /// Maximum character advance width in pixels.
    public let widMax: Int
    /// Maximum negative kerning (`<= 0`).
    public let kernMax: Int
    /// Negative of descent (or high word of `owTLoc` when positive).
    public let nDescent: Int
    /// Maximum glyph rectangle width.
    public let fRectWidth: Int
    /// Font rectangle height (equals strike image height in pixels).
    public let fRectHeight: Int
    /// Ascent above baseline in pixels.
    public let ascent: Int
    /// Descent below baseline in pixels.
    public let descent: Int
    /// Recommended line leading in pixels.
    public let leading: Int
    /// Width of the bit-strike image in 16-bit words (`strikeWidth = rowWords * 16` for 1-bit).
    public let rowWords: Int
    /// Pixel bit depth (`1`, `2`, `4`, or `8`).
    public let bitDepth: Int
    /// Whether the font is fixed-width (`(fontType & 0x2000) != 0`).
    public let isFixedWidth: Bool
    /// Strike bitmap width in pixels.
    public let strikeWidth: Int
    /// Raw bit-strike image bytes (`rowBytes * fRectHeight`).
    public let strikeBytes: Data
    /// Bytes per row of `strikeBytes`.
    public let strikeRowBytes: Int
    /// Decoded glyphs (`firstChar...lastChar` plus final missing-character glyph).
    public let glyphs: [Glyph]

    /// Count of non-missing defined glyphs in the font.
    public var definedGlyphCount: Int {
        glyphs.dropLast().filter { !$0.isMissing && ($0.imageWidth > 0 || $0.advanceWidth > 0) }.count
    }

    /// Parses a Classic Mac `'NFNT'` or `'FONT'` resource payload.
    public static func decode(_ data: Data) -> MacFontResource? {
        guard data.count >= 26 else { return nil }
        let fontType = data.readUInt16(at: 0)
        let firstChar = Int(Int16(bitPattern: data.readUInt16(at: 2)))
        let lastChar = Int(Int16(bitPattern: data.readUInt16(at: 4)))
        let widMax = Int(Int16(bitPattern: data.readUInt16(at: 6)))
        let kernMax = Int(Int16(bitPattern: data.readUInt16(at: 8)))
        let nDescent = Int(Int16(bitPattern: data.readUInt16(at: 10)))
        let fRectWidth = Int(Int16(bitPattern: data.readUInt16(at: 12)))
        let fRectHeight = Int(Int16(bitPattern: data.readUInt16(at: 14)))
        let owTLocLow = UInt32(data.readUInt16(at: 16))
        let ascent = Int(Int16(bitPattern: data.readUInt16(at: 18)))
        let descent = Int(Int16(bitPattern: data.readUInt16(at: 20)))
        let leading = Int(Int16(bitPattern: data.readUInt16(at: 22)))
        let rowWords = Int(data.readUInt16(at: 24))

        guard firstChar >= 0, lastChar >= firstChar, lastChar <= 255,
              fRectHeight > 0, fRectHeight <= 256,
              rowWords > 0, rowWords <= 4096 else {
            return nil
        }

        let depthBits = Int((fontType >> 2) & 0x03)
        let bitDepth = 1 << depthBits // 1, 2, 4, or 8
        let isFixedWidth = (fontType & 0x2000) != 0

        let strikeRowBytes = rowWords * 2
        let strikeByteCount = strikeRowBytes * fRectHeight
        let strikeOffset = 26
        guard strikeOffset + strikeByteCount <= data.count,
              let strikeBytes = data.safeSubdata(offset: strikeOffset, length: strikeByteCount) else {
            return nil
        }

        // Location table immediately follows the bit strike (`glyphCount + 1` UInt16 entries).
        let charCount = lastChar - firstChar + 1
        let totalGlyphs = charCount + 1 // +1 for missing-glyph entry
        let locTableOffset = strikeOffset + strikeByteCount
        let locTableBytes = (totalGlyphs + 1) * 2
        guard locTableOffset + locTableBytes <= data.count else { return nil }

        // Offset/width table is at `16 + owTLoc * 2` (with high word in `nDescent` if `nDescent > 0`).
        let fullOWTLoc: Int
        if nDescent > 0 {
            fullOWTLoc = Int((UInt32(nDescent) << 16) | owTLocLow)
        } else {
            fullOWTLoc = Int(owTLocLow)
        }
        let owTableOffset = (fullOWTLoc > 0 && fullOWTLoc <= (data.count - 16 - totalGlyphs * 2) / 2)
            ? (16 + fullOWTLoc * 2)
            : (locTableOffset + locTableBytes)

        let strikeWidth = (strikeRowBytes * 8) / bitDepth
        var glyphs: [Glyph] = []
        glyphs.reserveCapacity(totalGlyphs)

        for i in 0..<totalGlyphs {
            let loc0 = Int(data.readUInt16(at: locTableOffset + i * 2))
            let loc1 = Int(data.readUInt16(at: locTableOffset + (i + 1) * 2))
            let imgW = max(0, min(strikeWidth, loc1) - min(strikeWidth, loc0))

            let owOff = owTableOffset + i * 2
            let owWord: UInt16 = (owOff + 2 <= data.count) ? data.readUInt16(at: owOff) : 0xFFFF
            let isMissing = (owWord == 0xFFFF)
            let gOff = UInt8((owWord >> 8) & 0xFF)
            let gAdv = UInt8(owWord & 0xFF)
            let code: Int? = (i < charCount) ? (firstChar + i) : nil

            glyphs.append(Glyph(
                charCode: code,
                strikeX: loc0,
                imageWidth: imgW,
                glyphOffset: gOff,
                advanceWidth: gAdv,
                isMissing: isMissing
            ))
        }

        return MacFontResource(
            fontType: fontType,
            firstChar: firstChar,
            lastChar: lastChar,
            widMax: widMax,
            kernMax: kernMax,
            nDescent: nDescent,
            fRectWidth: fRectWidth,
            fRectHeight: fRectHeight,
            ascent: ascent,
            descent: descent,
            leading: leading,
            rowWords: rowWords,
            bitDepth: bitDepth,
            isFixedWidth: isFixedWidth,
            strikeWidth: strikeWidth,
            strikeBytes: strikeBytes,
            strikeRowBytes: strikeRowBytes,
            glyphs: glyphs
        )
    }

    /// Reads one pixel's ink intensity (`0` = white/background .. `255` = black/ink) from the strike bitmap.
    private func strikeInk(x: Int, y: Int) -> UInt8 {
        guard x >= 0, x < strikeWidth, y >= 0, y < fRectHeight else { return 0 }
        let rowStart = y * strikeRowBytes
        switch bitDepth {
        case 1:
            let b = strikeBytes.byte(at: rowStart + (x / 8)) ?? 0
            return ((b >> (7 - (x % 8))) & 1) == 1 ? 255 : 0
        case 2:
            let b = strikeBytes.byte(at: rowStart + (x / 4)) ?? 0
            let v = (b >> (6 - (x % 4) * 2)) & 0x03
            return UInt8(v) * 85
        case 4:
            let b = strikeBytes.byte(at: rowStart + (x / 2)) ?? 0
            let v = (x % 2 == 0) ? (b >> 4) : (b & 0x0F)
            return UInt8(v) * 17
        default:
            return strikeBytes.byte(at: rowStart + x) ?? 0
        }
    }

    /// Looks up the glyph record for a MacRoman byte, falling back to the missing-character glyph.
    public func glyph(forMacRoman byte: UInt8) -> Glyph? {
        let code = Int(byte)
        if code >= firstChar && code <= lastChar {
            let idx = code - firstChar
            if idx < glyphs.count && !glyphs[idx].isMissing {
                return glyphs[idx]
            }
        }
        return glyphs.last
    }

    /// Renders a multi-line sample text preview using this font's actual bit-strike glyphs into an RGBA8888 bitmap.
    public func renderSampleRGBA(
        lines: [String] = [
            "ABCDEFGHIJKLMNOPQRSTUVWXYZ",
            "abcdefghijklmnopqrstuvwxyz",
            "0123456789 !@#$%&*()+-=.,?",
            "The quick brown fox jumps over the lazy dog.",
        ],
        scale: Int = 2,
        padding: Int = 8
    ) -> (width: Int, height: Int, rgba: [UInt8]) {
        let sc = max(1, min(scale, 4))
        let lineAdvance = max(fRectHeight, ascent + descent) + max(2, leading + 2)

        func measureLine(_ text: String) -> Int {
            let encoded = MacRomanCodec.encodeWithReplacement(text)
            var penX = 0
            for byte in encoded {
                if let g = glyph(forMacRoman: byte) {
                    let adv = g.isMissing ? max(4, g.imageWidth + 1) : Int(g.advanceWidth)
                    penX += max(1, adv)
                } else {
                    penX += max(4, widMax / 2)
                }
            }
            return penX
        }

        let maxLinePx = max(64, lines.map(measureLine).max() ?? 64)
        let logicalW = min(560, maxLinePx + padding * 2)
        let logicalH = min(320, max(fRectHeight + padding * 2, lines.count * lineAdvance + padding * 2))
        let outW = logicalW * sc
        let outH = logicalH * sc

        var rgba = [UInt8](repeating: 255, count: outW * outH * 4)

        for (lineIdx, line) in lines.enumerated() {
            let encoded = MacRomanCodec.encodeWithReplacement(line)
            var penX = padding
            let lineY = padding + lineIdx * lineAdvance
            for byte in encoded {
                guard let g = glyph(forMacRoman: byte) else { continue }
                let drawX = penX + (g.isMissing ? 0 : (Int(g.glyphOffset) + kernMax))
                if g.imageWidth > 0 {
                    for gy in 0..<fRectHeight {
                        let py = lineY + gy
                        guard py >= 0, py < logicalH else { continue }
                        for gx in 0..<g.imageWidth {
                            let ink = strikeInk(x: g.strikeX + gx, y: gy)
                            guard ink > 0 else { continue }
                            let px = drawX + gx
                            guard px >= 0, px < logicalW else { continue }
                            let gray = 255 &- ink
                            for sy in 0..<sc {
                                for sx in 0..<sc {
                                    let dst = ((py * sc + sy) * outW + (px * sc + sx)) * 4
                                    rgba[dst] = gray
                                    rgba[dst + 1] = gray
                                    rgba[dst + 2] = gray
                                    rgba[dst + 3] = 255
                                }
                            }
                        }
                    }
                }
                let adv = g.isMissing ? max(4, g.imageWidth + 1) : Int(g.advanceWidth)
                penX += max(1, adv)
                if penX >= logicalW - padding { break }
            }
        }

        return (outW, outH, rgba)
    }

    /// Encodes the rendered sample text preview as a pure-Swift PNG.
    public func toPNG(scale: Int = 2) -> Data? {
        let rendered = renderSampleRGBA(scale: scale)
        return MacIconParser.encodePNG(rgba: Data(rendered.rgba), width: rendered.width, height: rendered.height)
    }
}
