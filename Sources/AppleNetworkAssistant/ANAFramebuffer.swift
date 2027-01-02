// ANAFramebuffer.swift
// AppleNetworkAssistant
//
// Pure-Swift, cross-platform (macOS / Linux / WASI-safe) authentic `NetCommander`
// remote screen compositor, 32×32 adaptive-palette RGB555 tile encoder/decoder,
// 4,001-slot tile cache, Classic 1/2/4/8-bit + dynamic CLUT rect decoder, and
// 32-packet selective-repeat ARQ receiver (`0x03` / `0x05`).
//
// Authoritative reverse-engineered specifications (`docs/specs/appletalk/Apple_Network_Assistant_Protocol.md`):
// - 32×32 Adaptive-Palette Tile Stream & 4,001-Slot Cache:
//   - `Remote Desktop.app` (ARD 1.2 GM) `FUN_00003244 @ 0x00003244` (tile stream decoder),
//     `FUN_00003bb0 @ 0x00003bb0` (tile index -> rect geometry),
//     `FUN_0000b8c8 @ 0x0000b8c8` (`word1 == 0` bit-15 2-pixel RLE RGB555)
//   - `ARD Agent` `FUN_0003c514` (encoder)
// - Classic Scanline Rects (`sub = 2/3`) & Dynamic CLUT (`sub = 5`):
//   - `Remote Desktop Startup` (`PROC` ID `501`, PPC PEF) `0x1000034c`, `0x10002004`
//   - `ARD Agent` `Handler_0x03 @ 0x00020b20`
// - 32-Packet Sliding-Window Selective-Repeat ARQ (`0x05`):
//   - `ARD Agent` `FUN_00035ea0` (receiver ACK/NACK bitmask builder),
//     `FUN_0003d89c @ 0x0003d89c` / `FUN_00006fb4` (sender retransmit)
// - *Inside Macintosh: Imaging with QuickDraw* (1994), Ch. 4:
//   - 1/2/4/8-bit indexed pixels, `clut` ID 8 standard Mac 256-color palette, 16-bit BE RGB555

public import Foundation
import Utilities

// MARK: - Classic Mac OS Standard 256-Color System Palette (`clut` ID 8)

/// Classic Mac OS 8-bit standard system color lookup table (`clut` ID 8;
/// *Inside Macintosh: Imaging with QuickDraw*, Ch. 4 "Color QuickDraw").
///
/// Used as the default initial CLUT for Classic 1/2/4/8-bit screen streams (`0x03 sub=2/3`)
/// before dynamic palette overrides arrive via `0x03 sub=5`.
public enum ANAMacSystemPalette {
    /// RGB triplet for an entry in a Classic Mac CLUT.
    public struct RGB: Sendable, Equatable {
        public let r: UInt8
        public let g: UInt8
        public let b: UInt8

        public init(_ r: UInt8, _ g: UInt8, _ b: UInt8) {
            self.r = r
            self.g = g
            self.b = b
        }
    }

    /// Precomputed 256-entry Classic Mac OS System 7/8/9 standard CLUT (`clut` ID 8).
    public static let entries: [RGB] = {
        var palette = [RGB](repeating: RGB(0, 0, 0), count: 256)
        // Indices 0...214: 6x6x6 color cube (step 51 = 0x33), descending from white (0).
        for i in 0..<215 {
            let r = UInt8((5 - (i / 36)) * 51)
            let g = UInt8((5 - ((i / 6) % 6)) * 51)
            let b = UInt8((5 - (i % 6)) * 51)
            palette[i] = RGB(r, g, b)
        }
        // Indices 215...254: 10-step primary & gray ramps omitting cube multiples of 0x33.
        let ramp: [UInt8] = [238, 221, 187, 170, 136, 119, 85, 68, 34, 17]
        for i in 0..<10 {
            palette[215 + i] = RGB(ramp[i], 0, 0)
            palette[225 + i] = RGB(0, ramp[i], 0)
            palette[235 + i] = RGB(0, 0, ramp[i])
            palette[245 + i] = RGB(ramp[i], ramp[i], ramp[i])
        }
        palette[255] = RGB(0, 0, 0)
        return palette
    }()

    /// Convert 8-bit `(r, g, b)` to 15-bit big-endian QuickDraw `RGB555` (`0RRRRRGGGGGBBBBB`).
    @inline(__always)
    public static func packRGB555(r: UInt8, g: UInt8, b: UInt8) -> UInt16 {
        (UInt16(r >> 3) << 10) | (UInt16(g >> 3) << 5) | UInt16(b >> 3)
    }

    /// Expand 15-bit QuickDraw `RGB555` (`0RRRRRGGGGGBBBBB`) to full-range 8-bit `(r, g, b)`.
    @inline(__always)
    public static func unpackRGB555(_ word: UInt16) -> (r: UInt8, g: UInt8, b: UInt8) {
        let r5 = UInt8((word >> 10) & 0x1F)
        let g5 = UInt8((word >> 5) & 0x1F)
        let b5 = UInt8(word & 0x1F)
        return ((r5 << 3) | (r5 >> 2), (g5 << 3) | (g5 >> 2), (b5 << 3) | (b5 >> 2))
    }

    /// Find the nearest 8-bit Classic Mac CLUT index for `(r, g, b)` in O(1) time.
    @inline(__always)
    public static func nearestIndex(r: UInt8, g: UInt8, b: UInt8) -> UInt8 {
        let ri = Int(r), gi = Int(g), bi = Int(b)
        let rq = (ri + 25) / 51
        let gq = (gi + 25) / 51
        let bq = (bi + 25) / 51
        let cubeRaw = (5 - rq) * 36 + (5 - gq) * 6 + (5 - bq)
        var bestIdx: UInt8 = (cubeRaw == 215) ? 255 : UInt8(cubeRaw)
        let cr = rq * 51, cg = gq * 51, cb = bq * 51
        var bestDist = (ri - cr) * (ri - cr) + (gi - cg) * (gi - cg) + (bi - cb) * (bi - cb)
        if bestDist == 0 { return bestIdx }

        let maxC = max(ri, max(gi, bi))
        let minC = min(ri, min(gi, bi))
        let palette = entries
        if (maxC - minC) <= 34 {
            for idx in 245...254 {
                let c = palette[idx]
                let d = (ri - Int(c.r)) * (ri - Int(c.r)) + (gi - Int(c.g)) * (gi - Int(c.g)) + (bi - Int(c.b)) * (bi - Int(c.b))
                if d < bestDist { bestDist = d; bestIdx = UInt8(idx) }
            }
        }
        return bestIdx
    }
}

// MARK: - 4,001-Slot 32×32 RGB555 Tile Cache

/// Authentic 4,001-slot (`0...4000`) 32×32 RGB555 tile cache maintained identically by
/// sender (`ARD Agent` `FUN_0003c514`) and receiver (`Remote Desktop` `FUN_00003244`).
///
/// Each slot stores tightly-packed `tileH * tileW` RGB555 pixels (up to `32 * 32 = 1024` words = 2,048 B).
/// Per `FUN_00003244`:
/// - Solid fills (`word0 & 0x8000` or `word1 == 1`) are **never** cached.
/// - Cache hits (`word1 & 0x8000`) read from `slots[cacheSlot]` without overwriting it.
/// - Decoded tiles with `word1 == 0` or `word1 >= 2` write their pixels into `slots[cacheSlot]`.
public struct ANATileCache: Sendable, Equatable {
    private var storage: [Int: [UInt16]] = [:]

    public init() {}

    /// Store decoded RGB555 pixels in cache slot `0...4000`.
    public mutating func store(_ pixels: [UInt16], at slot: Int) throws {
        guard slot >= 0, slot < ANAConstants.tileCacheSlotCount else {
            throw ANAWireError.invalidTileBounds("Tile cache slot \(slot) out of range 0...\(ANAConstants.tileCacheSlotCount - 1)")
        }
        storage[slot] = pixels
    }

    /// Retrieve cached RGB555 pixels from slot `0...4000`.
    public func lookup(slot: Int) throws -> [UInt16] {
        guard slot >= 0, slot < ANAConstants.tileCacheSlotCount else {
            throw ANAWireError.invalidTileBounds("Tile cache slot \(slot) out of range 0...\(ANAConstants.tileCacheSlotCount - 1)")
        }
        guard let pixels = storage[slot] else {
            throw ANAWireError.invalidTileBounds("Tile cache miss on uninitialized slot \(slot)")
        }
        return pixels
    }

    /// Clear all cached tile slots (e.g., on display resize or new screen-share session).
    public mutating func reset() {
        storage.removeAll()
    }

    /// Number of currently populated cache slots.
    public var populatedCount: Int { storage.count }
}

// MARK: - 32×32 Adaptive-Palette RGB555 Tile Codec (`0x03 sub = 0x0D / 0x0E`)

/// Decoded single 32×32 (or clipped right/bottom edge) RGB555 tile record.
public struct ANADecodedTile: Sendable, Equatable {
    /// Linear tile index (`row * tilesPerRow + col`).
    public let tileIndex: Int
    /// Clipped pixel origin X (`col * 32`).
    public let x: Int
    /// Clipped pixel origin Y (`row * 32`).
    public let y: Int
    /// Clipped width (`1...32`).
    public let width: Int
    /// Clipped height (`1...32`).
    public let height: Int
    /// Row-major `width * height` RGB555 pixels (`0RRRRRGGGGGBBBBB`).
    public let rgb555: [UInt16]
    /// Encoding mode tag for diagnostics/testing.
    public let mode: Mode

    public enum Mode: Sendable, Equatable {
        case fastSolid
        case explicitSolid
        case cacheHit(slot: Int)
        case rawBit15RLE(slot: Int)
        case palettized1bpp(slot: Int)
        case palettized2bpp(slot: Int, colors: Int)
        case palettized4bpp(slot: Int, colors: Int)
        case palettized7bitRLE(slot: Int, colors: Int)
    }
}

/// Pure-Swift encoder and decoder for the authentic ARD 1.0–1.2 / ANA 4.0 32×32
/// adaptive-palette RGB555 tile stream (`Remote Desktop` `FUN_00003244 @ 0x00003244`,
/// `FUN_00003bb0 @ 0x00003bb0`, `FUN_0000b8c8 @ 0x0000b8c8`).
public enum ANATileCodec {
    /// Compute clipped pixel rect for `tileIndex` on a `screenWidth`×`screenHeight` display
    /// (`Remote Desktop` `FUN_00003bb0 @ 0x00003bb0`).
    public static func tileGeometry(
        tileIndex: Int,
        screenWidth: Int,
        screenHeight: Int
    ) throws -> (x: Int, y: Int, width: Int, height: Int) {
        guard screenWidth > 0, screenHeight > 0 else {
            throw ANAWireError.invalidTileBounds("Invalid screen dimensions \(screenWidth)x\(screenHeight)")
        }
        let tilesPerRow = (screenWidth + 31) / 32
        let tilesPerCol = (screenHeight + 31) / 32
        let maxTiles = tilesPerRow * tilesPerCol
        guard tileIndex >= 0, tileIndex < maxTiles else {
            throw ANAWireError.invalidTileBounds("Tile index \(tileIndex) exceeds grid size \(maxTiles) for \(screenWidth)x\(screenHeight)")
        }
        let row = tileIndex / tilesPerRow
        let col = tileIndex % tilesPerRow
        let x = col * 32
        let y = row * 32
        let w = min(32, screenWidth - x)
        let h = min(32, screenHeight - y)
        return (x, y, w, h)
    }

    /// Encode a single tile (`width * height` RGB555 pixels, `1...32` each) using the most
    /// compact authentic `FUN_00003244` representation, appending the mandatory `0xFFFF` trailer.
    ///
    /// Encoding selection matches `ARD Agent` `FUN_0003c514`:
    /// - If `cacheHitSlot != nil`: emits `word0 = tileIndex`, `word1 = 0x8000 | slot`, `tileIndex`, `0xFFFF`.
    /// - Else counts distinct RGB555 colors in the tile:
    ///   - `1` color: fast solid (`word0 = 0x8000 | tileIndex`, `color`, `0xFFFF`; not cached).
    ///   - `2` colors: 1-bpp (`word1 = 2`, `cacheSlot`, 2-color palette, `h` × 4 B MSB-first).
    ///   - `3...4` colors: 2-bpp (`word1 = count`, `cacheSlot`, palette, `h` × 8 B MSB-first).
    ///   - `5...16` colors: 4-bpp (`word1 = count`, `cacheSlot`, palette, `h` × 16 B MSB-first).
    ///   - `17...128` colors: 7-bit index + bit-7 repeat-2x RLE (`word1 = count`, `cacheSlot`, palette, byte stream).
    ///   - `> 128` colors: raw bit-15 2-pixel RLE RGB555 (`word1 = 0`, `cacheSlot`, `UInt16` word stream).
    public static func encodeTile(
        tileIndex: Int,
        width: Int,
        height: Int,
        rgb555: [UInt16],
        cacheSlot: UInt16 = 0,
        cacheHitSlot: UInt16? = nil,
        forceExplicitSolid: Bool = false
    ) throws -> Data {
        guard tileIndex >= 0, tileIndex <= 0x7FFF else {
            throw ANAWireError.invalidTileBounds("Tile index \(tileIndex) out of 15-bit range")
        }
        guard width > 0, width <= 32, height > 0, height <= 32, rgb555.count == width * height else {
            throw ANAWireError.invalidTileBounds("Tile pixel buffer count \(rgb555.count) != \(width)x\(height)")
        }

        var out = Data()
        let idx16 = UInt16(tileIndex)

        // Mode A: Cache Hit (`word1 & 0x8000 != 0` + `expectedTileIdx` + `0xFFFF`).
        if let hitSlot = cacheHitSlot {
            guard Int(hitSlot) < ANAConstants.tileCacheSlotCount else {
                throw ANAWireError.invalidTileBounds("Cache slot \(hitSlot) out of bounds")
            }
            ANAWireCodec.appendBE16(&out, idx16)
            ANAWireCodec.appendBE16(&out, 0x8000 | hitSlot)
            ANAWireCodec.appendBE16(&out, idx16)
            ANAWireCodec.appendBE16(&out, ANAConstants.tileRecordTrailer)
            return out
        }

        // Gather distinct RGB555 colors (up to 129 to decide palette vs raw bit-15 RLE).
        var palette: [UInt16] = []
        var colorToIndex: [UInt16: Int] = [:]
        var tooManyFor7Bit = false
        for rawPx in rgb555 {
            let px = rawPx & 0x7FFF
            if colorToIndex[px] == nil {
                if palette.count == 128 {
                    tooManyFor7Bit = true
                    break
                }
                colorToIndex[px] = palette.count
                palette.append(px)
            }
        }

        // Mode B: Solid Color (1 distinct color — never cached).
        if !tooManyFor7Bit && palette.count == 1 {
            if forceExplicitSolid {
                ANAWireCodec.appendBE16(&out, idx16)
                ANAWireCodec.appendBE16(&out, 1)
                ANAWireCodec.appendBE16(&out, palette[0])
            } else {
                ANAWireCodec.appendBE16(&out, 0x8000 | idx16)
                ANAWireCodec.appendBE16(&out, palette[0])
            }
            ANAWireCodec.appendBE16(&out, ANAConstants.tileRecordTrailer)
            return out
        }

        guard Int(cacheSlot) < ANAConstants.tileCacheSlotCount else {
            throw ANAWireError.invalidTileBounds("Cache slot \(cacheSlot) out of bounds")
        }

        ANAWireCodec.appendBE16(&out, idx16)

        if tooManyFor7Bit {
            // Mode G (`word1 == 0`): Raw bit-15 2-pixel RLE RGB555 (`FUN_0000b8c8`).
            ANAWireCodec.appendBE16(&out, 0)
            ANAWireCodec.appendBE16(&out, cacheSlot)
            var i = 0
            while i < rgb555.count {
                let px = rgb555[i] & 0x7FFF
                if i + 1 < rgb555.count && (rgb555[i + 1] & 0x7FFF) == px {
                    // Bit 15 set -> emit 2 identical pixels.
                    ANAWireCodec.appendBE16(&out, 0x8000 | px)
                    i += 2
                } else {
                    ANAWireCodec.appendBE16(&out, px)
                    i += 1
                }
            }
        } else if palette.count == 2 {
            // Mode C (`word1 == 2`): 1-bpp palettized (4 B / row, MSB-first bit 31 - col).
            ANAWireCodec.appendBE16(&out, 2)
            ANAWireCodec.appendBE16(&out, cacheSlot)
            for c in palette { ANAWireCodec.appendBE16(&out, c) }
            for row in 0..<height {
                var w: UInt32 = 0
                let base = row * width
                for col in 0..<width {
                    if colorToIndex[rgb555[base + col] & 0x7FFF] == 1 {
                        w |= (1 << (31 - col))
                    }
                }
                ANAWireCodec.appendBE32(&out, w)
            }
        } else if palette.count <= 4 {
            // Mode D (`word1 == 3..4`): 2-bpp palettized (8 B / row, MSB-first).
            ANAWireCodec.appendBE16(&out, UInt16(palette.count))
            ANAWireCodec.appendBE16(&out, cacheSlot)
            for c in palette { ANAWireCodec.appendBE16(&out, c) }
            for row in 0..<height {
                var w0: UInt32 = 0
                var w1: UInt32 = 0
                let base = row * width
                for col in 0..<width {
                    let idx = UInt32(colorToIndex[rgb555[base + col] & 0x7FFF] ?? 0) & 0x03
                    if col < 16 {
                        w0 |= idx << (30 - 2 * col)
                    } else {
                        w1 |= idx << (30 - 2 * (col - 16))
                    }
                }
                ANAWireCodec.appendBE32(&out, w0)
                ANAWireCodec.appendBE32(&out, w1)
            }
        } else if palette.count <= 16 {
            // Mode E (`word1 == 5..16`): 4-bpp palettized (16 B / row, MSB-first nibbles).
            ANAWireCodec.appendBE16(&out, UInt16(palette.count))
            ANAWireCodec.appendBE16(&out, cacheSlot)
            for c in palette { ANAWireCodec.appendBE16(&out, c) }
            for row in 0..<height {
                var words: [UInt32] = [0, 0, 0, 0]
                let base = row * width
                for col in 0..<width {
                    let idx = UInt32(colorToIndex[rgb555[base + col] & 0x7FFF] ?? 0) & 0x0F
                    let wIdx = col >> 3
                    let nib = col & 7
                    words[wIdx] |= idx << (28 - 4 * nib)
                }
                for w in words { ANAWireCodec.appendBE32(&out, w) }
            }
        } else {
            // Mode F (`word1 == 17..128`): 7-bit palette index + bit-7 repeat-2x RLE across rows.
            ANAWireCodec.appendBE16(&out, UInt16(palette.count))
            ANAWireCodec.appendBE16(&out, cacheSlot)
            for c in palette { ANAWireCodec.appendBE16(&out, c) }
            var i = 0
            while i < rgb555.count {
                let idx = UInt8(colorToIndex[rgb555[i] & 0x7FFF] ?? 0) & 0x7F
                if i + 1 < rgb555.count, UInt8(colorToIndex[rgb555[i + 1] & 0x7FFF] ?? 0) == idx {
                    out.append(0x80 | idx)
                    i += 2
                } else {
                    out.append(idx)
                    i += 1
                }
            }
        }

        ANAWireCodec.appendBE16(&out, ANAConstants.tileRecordTrailer)
        return out
    }

    /// Decode a concatenated stream of 32×32 RGB555 tile records from an opcode `0x03 sub=0x0D/0x0E`
    /// datagram, updating `cache` in place (`Remote Desktop` `FUN_00003244 @ 0x00003244`).
    public static func decodeTileStream(
        _ data: Data,
        screenWidth: Int,
        screenHeight: Int,
        cache: inout ANATileCache
    ) throws -> [ANADecodedTile] {
        var tiles: [ANADecodedTile] = []
        var reader = TileReader(data: data)
        while !reader.isAtEnd {
            let word0 = try reader.readU16()
            let tileIndex = Int(word0 & 0x7FFF)
            let geom = try tileGeometry(tileIndex: tileIndex, screenWidth: screenWidth, screenHeight: screenHeight)
            let pixelCount = geom.width * geom.height

            // Fast Solid Shorthand (`word0 & 0x8000 != 0`): RGB555 color + 0xFFFF, NOT cached.
            if (word0 & 0x8000) != 0 {
                let color = try reader.readU16() & 0x7FFF
                try reader.expectTrailer()
                tiles.append(ANADecodedTile(
                    tileIndex: tileIndex,
                    x: geom.x, y: geom.y, width: geom.width, height: geom.height,
                    rgb555: [UInt16](repeating: color, count: pixelCount),
                    mode: .fastSolid
                ))
                continue
            }

            let word1 = try reader.readU16()

            // Cache Hit (`word1 & 0x8000 != 0`): cacheSlot + expectedTileIdx + 0xFFFF.
            if (word1 & 0x8000) != 0 {
                let slot = Int(word1 & 0x7FFF)
                _ = try reader.readU16() // expectedTileIdx verification word always present on wire
                try reader.expectTrailer()
                let cached = try cache.lookup(slot: slot)
                guard cached.count >= pixelCount else {
                    throw ANAWireError.invalidTileBounds("Cached tile at slot \(slot) has \(cached.count) px < \(pixelCount)")
                }
                let pixels = cached.count == pixelCount ? cached : Array(cached.prefix(pixelCount))
                tiles.append(ANADecodedTile(
                    tileIndex: tileIndex,
                    x: geom.x, y: geom.y, width: geom.width, height: geom.height,
                    rgb555: pixels,
                    mode: .cacheHit(slot: slot)
                ))
                continue
            }

            // Explicit Solid (`word1 == 1`): RGB555 color + 0xFFFF, NOT cached.
            if word1 == 1 {
                let color = try reader.readU16() & 0x7FFF
                try reader.expectTrailer()
                tiles.append(ANADecodedTile(
                    tileIndex: tileIndex,
                    x: geom.x, y: geom.y, width: geom.width, height: geom.height,
                    rgb555: [UInt16](repeating: color, count: pixelCount),
                    mode: .explicitSolid
                ))
                continue
            }

            // All remaining modes (`word1 == 0` or `word1 in 2...256`) carry a cacheSlot and write to cache.
            let cacheSlot = Int(try reader.readU16())
            let (pixels, mode) = try reader.readPixels(
                word1: word1, width: geom.width, height: geom.height, slot: cacheSlot
            )
            try reader.expectTrailer()
            try cache.store(pixels, at: cacheSlot)
            tiles.append(ANADecodedTile(
                tileIndex: tileIndex,
                x: geom.x, y: geom.y, width: geom.width, height: geom.height,
                rgb555: pixels,
                mode: mode
            ))
        }

        return tiles
    }

    /// Reads the numbers and the pixels of a tile stream.
    private struct TileReader {
        private let data: Data
        private let total: Int
        private var pos = 0

        init(data: Data) {
            self.data = data
            total = data.count
        }

        var isAtEnd: Bool { pos >= total }

        @inline(__always)
        mutating func readU16() throws -> UInt16 {
            guard pos + 2 <= total else {
                throw ANAWireError.truncatedData(expected: pos + 2, available: total)
            }
            let val = ANAWireCodec.readBE16(data, at: pos)
            pos += 2
            return val
        }

        @inline(__always)
        mutating func readU32() throws -> UInt32 {
            guard pos + 4 <= total else {
                throw ANAWireError.truncatedData(expected: pos + 4, available: total)
            }
            let val = ANAWireCodec.readBE32(data, at: pos)
            pos += 4
            return val
        }

        @inline(__always)
        mutating func readU8() throws -> UInt8 {
            guard pos < total else {
                throw ANAWireError.truncatedData(expected: pos + 1, available: total)
            }
            let val = data[data.startIndex + pos]
            pos += 1
            return val
        }

        @inline(__always)
        mutating func expectTrailer() throws {
            let trailer = try readU16()
            guard trailer == ANAConstants.tileRecordTrailer else {
                throw ANAWireError.missingTileTrailer(trailer)
            }
        }

        /// The pixels of a tile that is neither solid nor cached. `word1` says how they are packed.
        mutating func readPixels(
            word1: UInt16,
            width: Int,
            height: Int,
            slot: Int
        ) throws -> (pixels: [UInt16], mode: ANADecodedTile.Mode) {
            let pixelCount = width * height
            var pixels = [UInt16](repeating: 0, count: pixelCount)
            if word1 == 0 {
                // Bit-15 2-pixel RLE RGB555 (`Remote Desktop` `FUN_0000b8c8 @ 0x0000b8c8`).
                var written = 0
                while written < pixelCount {
                    let w = try readU16()
                    let c = w & 0x7FFF
                    pixels[written] = c
                    written += 1
                    if (w & 0x8000) != 0 && written < pixelCount {
                        pixels[written] = c
                        written += 1
                    }
                }
                return (pixels, .rawBit15RLE(slot: slot))
            } else if word1 == 2 {
                // 1-bpp palettized (4 B / row MSB-first even on partial right-edge tiles).
                let p0 = try readU16() & 0x7FFF
                let p1 = try readU16() & 0x7FFF
                for row in 0..<height {
                    let bits = try readU32()
                    let rowBase = row * width
                    for col in 0..<width {
                        let bit = (bits >> (31 - col)) & 1
                        pixels[rowBase + col] = (bit == 1) ? p1 : p0
                    }
                }
                return (pixels, .palettized1bpp(slot: slot))
            } else if word1 <= 4 {
                // 2-bpp palettized (8 B / row MSB-first).
                let count = Int(word1)
                var pal = [UInt16](repeating: 0, count: 4)
                for i in 0..<count { pal[i] = try readU16() & 0x7FFF }
                for row in 0..<height {
                    let w0 = try readU32()
                    let w1 = try readU32()
                    let rowBase = row * width
                    for col in 0..<width {
                        let idx: Int
                        if col < 16 {
                            idx = Int((w0 >> (30 - 2 * col)) & 3)
                        } else {
                            idx = Int((w1 >> (30 - 2 * (col - 16))) & 3)
                        }
                        pixels[rowBase + col] = pal[idx]
                    }
                }
                return (pixels, .palettized2bpp(slot: slot, colors: count))
            } else if word1 <= 16 {
                // 4-bpp palettized (16 B / row MSB-first nibbles).
                let count = Int(word1)
                var pal = [UInt16](repeating: 0, count: 16)
                for i in 0..<count { pal[i] = try readU16() & 0x7FFF }
                for row in 0..<height {
                    let w0 = try readU32()
                    let w1 = try readU32()
                    let w2 = try readU32()
                    let w3 = try readU32()
                    let words = [w0, w1, w2, w3]
                    let rowBase = row * width
                    for col in 0..<width {
                        let w = words[col >> 3]
                        let idx = Int((w >> (28 - 4 * (col & 7))) & 0x0F)
                        pixels[rowBase + col] = pal[idx]
                    }
                }
                return (pixels, .palettized4bpp(slot: slot, colors: count))
            } else if word1 <= 256 {
                // 7-bit palette index + bit-7 repeat-2x RLE persisting across row boundaries.
                let count = Int(word1)
                var pal = [UInt16](repeating: 0, count: max(128, count))
                for i in 0..<count { pal[i] = try readU16() & 0x7FFF }
                var repeatByte: UInt8 = 0
                for idx in 0..<pixelCount {
                    if (repeatByte & 0x80) == 0 {
                        let b = try readU8()
                        repeatByte = b
                        pixels[idx] = pal[Int(b & 0x7F)]
                    } else {
                        pixels[idx] = pal[Int(repeatByte & 0x7F)]
                        repeatByte = 0
                    }
                }
                return (pixels, .palettized7bitRLE(slot: slot, colors: count))
            } else {
                throw ANAWireError.invalidField("Invalid 32x32 tile palette count \(word1)")
            }
        }
    }
}

// MARK: - 32-Packet Sliding-Window Selective-Repeat ARQ Receiver (`0x05`)

/// Authentic 32-packet sliding-window selective-repeat ARQ receiver matching
/// `ARD Agent` `FUN_00035ea0` / `FUN_0003d89c` and `Remote Desktop` `FUN_00007b1c`.
///
/// Buffers out-of-order `0x03 sub=0x0D/0x0E` packets up to `32` ahead of `lastInOrderSeq`,
/// delivers contiguous packets strictly in sequence order (preserving tile-cache determinism!),
/// and emits authentic 22-byte `0x05` ACK (`0x10`) and selective NACK (`0x12`) packets
/// where bit `d` (`1 << d`) marks sequence `windowTop - d` missing.
/// Buffered tile-stream packet stored by `ANAScreenARQReceiver` until all preceding
/// sequences arrive, preserving cross-packet split-tile header metadata (`PROC_501.bin` `FUN_10007164`).
public struct ANABufferedTilePacket: Sendable, Equatable {
    public let sequence: UInt32
    public let data: Data
    public let splitContinueBytes: UInt16
    public let splitTailOffset: Int16
    public let cursor: ANAQuickDrawPoint

    public init(
        sequence: UInt32,
        data: Data,
        splitContinueBytes: UInt16 = 0,
        splitTailOffset: Int16 = 0,
        cursor: ANAQuickDrawPoint = .hidden
    ) {
        self.sequence = sequence
        self.data = data
        self.splitContinueBytes = splitContinueBytes
        self.splitTailOffset = splitTailOffset
        self.cursor = cursor
    }
}

/// Puts screen-sharing packets back in order and says which ones to ask for again.
public struct ANAScreenARQReceiver: Sendable {
    public let sessionID: UInt16
    public private(set) var lastInOrderSeq: UInt32 = 0
    private var highestSeenSeq: UInt32 = 0
    private var outOfOrderBuffer: [UInt32: ANABufferedTilePacket] = [:]

    public init(sessionID: UInt16) {
        self.sessionID = sessionID
    }

    /// Ingest an incoming tile packet `(seq, tileData)`, returning any newly contiguous
    /// payloads in strict sequence order plus an optional `0x05` ACK/NACK response to transmit.
    public mutating func receive(
        sequence seq: UInt32,
        tileData: Data
    ) -> (orderedPayloads: [(seq: UInt32, data: Data)], response: ANAARQPacket?) {
        let (ordered, reply) = receiveTilePacket(
            sequence: seq,
            tileData: tileData,
            splitContinueBytes: 0,
            splitTailOffset: 0,
            cursor: .hidden
        )
        return (ordered.map { ($0.sequence, $0.data) }, reply)
    }

    /// Ingest an incoming `0x03 sub=0x0D/0x0E` tile packet with full cross-packet split metadata,
    /// returning contiguous packets in strict sequence order plus the `0x05` ACK/NACK response.
    public mutating func receiveTilePacket(
        sequence seq: UInt32,
        tileData: Data,
        splitContinueBytes: UInt16,
        splitTailOffset: Int16,
        cursor: ANAQuickDrawPoint
    ) -> (orderedPackets: [ANABufferedTilePacket], response: ANAARQPacket?) {
        guard seq > 0 else { return ([], nil) }

        // Duplicate or already-delivered packet -> immediately ACK current in-order sequence.
        if seq <= lastInOrderSeq {
            let ack = ANAARQPacket(sessionID: sessionID, sequence: lastInOrderSeq, status: .ack)
            return ([], ack)
        }

        if seq > highestSeenSeq {
            highestSeenSeq = seq
        }

        // Only buffer within the 32-packet sliding window ahead of lastInOrderSeq.
        if seq <= lastInOrderSeq &+ UInt32(ANAConstants.arqWindowSize) {
            outOfOrderBuffer[seq] = ANABufferedTilePacket(
                sequence: seq,
                data: tileData,
                splitContinueBytes: splitContinueBytes,
                splitTailOffset: splitTailOffset,
                cursor: cursor
            )
        }

        // Drain contiguous run starting at lastInOrderSeq + 1.
        var delivered: [ANABufferedTilePacket] = []
        while let nextPkt = outOfOrderBuffer.removeValue(forKey: lastInOrderSeq &+ 1) {
            lastInOrderSeq &+= 1
            delivered.append(nextPkt)
        }

        // Build ACK if caught up, or selective NACK bitmask if gaps remain.
        let reply = makeStatusPacket()
        return (delivered, reply)
    }

    /// Handle an incoming `0x03 sub=0x0F` ARQ sync probe by building an immediate `0x05` ACK/NACK.
    public mutating func handleProbe(latestSeq: UInt32) -> ANAARQPacket {
        if latestSeq != 0xFFFF_FFFF && latestSeq > highestSeenSeq {
            highestSeenSeq = latestSeq
        }
        return makeStatusPacket()
    }

    /// Build the current `0x05` ACK (`0x10`) or selective NACK (`0x12`) packet.
    ///
    /// Bit `d` (`1 << d`, `0 <= d <= 31`) represents packet `windowTop - d` (`FUN_00035ea0`).
    public func makeStatusPacket() -> ANAARQPacket {
        if highestSeenSeq <= lastInOrderSeq {
            return ANAARQPacket(
                sessionID: sessionID,
                sequence: lastInOrderSeq,
                status: .ack,
                missingBitmask: 0
            )
        }
        let windowTop = min(highestSeenSeq, lastInOrderSeq &+ UInt32(ANAConstants.arqWindowSize))
        var mask: UInt32 = 0
        for d in UInt32(0)..<32 {
            if windowTop < d { break }
            let candidate = windowTop - d
            if candidate <= lastInOrderSeq { break }
            if outOfOrderBuffer[candidate] == nil {
                mask |= (1 << d)
            }
        }
        if mask == 0 {
            return ANAARQPacket(sessionID: sessionID, sequence: lastInOrderSeq, status: .ack)
        }
        return ANAARQPacket(
            sessionID: sessionID,
            sequence: windowTop,
            status: .nack,
            missingBitmask: mask
        )
    }
}

// MARK: - Thumbnail & RGBA8888 Remote Screen Framebuffer

/// Downscaled RGBA8888 thumbnail produced from an `ANAFramebuffer` for the
/// Network Assistant Observe Thumbnail Grid.
public struct ANAThumbnail: Sendable, Equatable {
    public let width: Int
    public let height: Int
    public let rgba: [UInt8]

    public init(width: Int, height: Int, rgba: [UInt8]) {
        self.width = width
        self.height = height
        self.rgba = rgba
    }
}

/// Incremental RGBA8888 framebuffer compositor for authentic `NetCommander` screen sharing.
///
/// Decodes and composites:
/// 1. Modern ARD 1.0–1.2 / ANA 4.0 32×32 adaptive-palette RGB555 tile streams (`0x03 sub=0x0D/0x0E`)
///    with the full 4,001-slot `ANATileCache` and `0xFFFF` trailer validation.
/// 2. Classic ANA 3.x/4.0 1/2/4/8-bit scanline rectangle updates (`0x03 sub=2/3`) using a
///    live 256-entry CLUT dynamically updated by `0x03 sub=5` CLUT packets (defaulting to
///    Classic Mac OS `clut` ID 8).
/// 3. Remote cursor position and visibility (`0x03 sub=0x0B/0x0C` & tile header cursor `Point`).
public struct ANAFramebuffer: Sendable, Equatable {
    /// Current framebuffer width in pixels.
    public private(set) var width: Int
    /// Current framebuffer height in pixels.
    public private(set) var height: Int
    /// Straight-alpha RGBA8888 pixels (`width * height * 4` bytes, top-down scanline order).
    public private(set) var rgba: [UInt8]
    /// 4,001-slot 32×32 RGB555 tile cache for `0x03 sub=0x0D/0x0E`.
    public private(set) var tileCache: ANATileCache = ANATileCache()
    /// Live 256-entry CLUT used by Classic 1/2/4/8-bit rect updates (`0x03 sub=2/3`),
    /// initialized to Classic Mac OS `clut` ID 8 and updated by `0x03 sub=5`.
    public private(set) var clut: [ANAMacSystemPalette.RGB] = ANAMacSystemPalette.entries
    /// Raw 768-byte planar CLUT staging buffer (`R[0..<N]`, `G[0..<N]`, `B[0..<N]`, verified
    /// live on Mac OS 8.1 ANA 4.0.3 `0x03 sub=5`: chunk 0 carries `R[0..255]` + `G[0..255]`,
    /// chunk 1 carries `B[0..255]`).
    private var clutStagingBytes: [UInt8] = {
        var raw = [UInt8](repeating: 0, count: 768)
        for (idx, c) in ANAMacSystemPalette.entries.enumerated() {
            raw[idx] = c.r
            raw[256 + idx] = c.g
            raw[512 + idx] = c.b
        }
        return raw
    }()
    /// Current Classic bit depth (`1`, `2`, `4`, `8`, or `16`).
    public private(set) var bitDepth: UInt16 = 16
    /// Last reported remote cursor position (`h == -10000` means hidden/unchanged).
    public private(set) var cursorPosition: ANAQuickDrawPoint = .hidden
    /// Whether the remote cursor is visible.
    public private(set) var cursorVisible: Bool = true
    /// Monotonic generation counter incremented whenever the framebuffer changes.
    public private(set) var generation: UInt64 = 0
    /// Sequence number of the last applied packet.
    public private(set) var lastSequence: UInt32 = 0
    /// Whether the remote Screen Curtain is active.
    public var isScreenLocked: Bool = false
    /// Persistent reassembly buffer for a 32×32 tile record split across two consecutive
    /// in-order `0x03 sub=0x0D/0x0E` datagrams (`PROC_501.bin` `FUN_10005df4 @ 0x10005df4`).
    private var pendingSplitTile = Data()

    /// Allocate a blank framebuffer of `width`×`height` pixels filled with Platinum gray `#DDDDDD`.
    public init(width: Int, height: Int) throws {
        guard width > 0, height > 0,
              width <= ANAConstants.maxScreenDimension,
              height <= ANAConstants.maxScreenDimension,
              width * height <= ANAConstants.maxScreenPixels else {
            throw ANAWireError.invalidTileBounds("Invalid framebuffer size \(width)x\(height)")
        }
        self.width = width
        self.height = height
        self.rgba = Self.makeSolidRGBA(width: width, height: height, r: 0xDD, g: 0xDD, b: 0xDD)
    }

    /// Resize the framebuffer if dimensions changed, clearing the tile cache.
    public mutating func resize(width newW: Int, height newH: Int) throws {
        guard newW > 0, newH > 0,
              newW <= ANAConstants.maxScreenDimension,
              newH <= ANAConstants.maxScreenDimension,
              newW * newH <= ANAConstants.maxScreenPixels else {
            throw ANAWireError.invalidTileBounds("Invalid framebuffer size \(newW)x\(newH)")
        }
        if newW != width || newH != height {
            width = newW
            height = newH
            rgba = Self.makeSolidRGBA(width: newW, height: newH, r: 0xDD, g: 0xDD, b: 0xDD)
            tileCache.reset()
            pendingSplitTile.removeAll(keepingCapacity: false)
            generation &+= 1
        }
    }

    /// Replace the entire RGBA8888 buffer directly (used for local synthetic preview rendering).
    public mutating func replaceRGBA(_ pixels: [UInt8], width newW: Int, height newH: Int, isScreenLocked: Bool = false) throws {
        guard newW > 0, newH > 0, pixels.count == newW * newH * 4 else {
            throw ANAWireError.invalidTileBounds("RGBA buffer size \(pixels.count) != \(newW)x\(newH)*4")
        }
        self.width = newW
        self.height = newH
        self.rgba = pixels
        self.isScreenLocked = isScreenLocked
        self.generation &+= 1
    }

    /// Apply any decoded opcode `0x03` `ANAScreenPacket` directly to this framebuffer.
    @discardableResult
    public mutating func apply(_ packet: ANAScreenPacket) throws -> Int {
        switch packet {
        case .tileStream(_, _, let seq, let cursor, let tileData, let splitContinueBytes, let splitTailOffset):
            if cursor.h != ANAConstants.hiddenCursorSentinel {
                cursorPosition = cursor
            }
            var totalApplied = 0
            let base = tileData.startIndex
            let count = tileData.count
            var start = 0

            // Step 1: Complete any tile record split from the preceding in-order packet
            // (`PROC_501.bin` `FUN_10005df4 @ 0x10005df4`, header `+0x18` = `splitContinueBytes`).
            // Note: `FUN_10005df4` does not zero `contLen` (`+0x1b2fa`) on end-of-frame flush,
            // so only consume `splitContinueBytes` when `pendingSplitTile` actually holds a prior head!
            if splitContinueBytes > 0 {
                let cont = Int(splitContinueBytes)
                if !pendingSplitTile.isEmpty {
                    if cont <= count {
                        pendingSplitTile.append(tileData[base..<(base + cont)])
                        let splitBuffer = pendingSplitTile
                        pendingSplitTile.removeAll(keepingCapacity: true)
                        let splitTiles = try ANATileCodec.decodeTileStream(
                            splitBuffer,
                            screenWidth: width,
                            screenHeight: height,
                            cache: &tileCache
                        )
                        for tile in splitTiles {
                            blitRGB555Tile(tile)
                        }
                        totalApplied += splitTiles.count
                        start = cont
                    } else {
                        pendingSplitTile.removeAll(keepingCapacity: true)
                        start = count
                    }
                }
            } else if !pendingSplitTile.isEmpty {
                pendingSplitTile.removeAll(keepingCapacity: true)
            }

            // Step 2: Decode complete middle tiles and stash any trailing split-tile head
            // (`PROC_501.bin` `FUN_10005df4`, header `+0x1A` = `splitTailOffset`:
            // `0` = ends on tile boundary, `>0` = offset of split head, `-1` (`0xFFFF`) = entire payload is split head).
            if splitTailOffset == -1 {
                if start < count {
                    pendingSplitTile = Data(tileData[(base + start)..<(base + count)])
                }
            } else if splitTailOffset > 0 {
                let tailOff = min(Int(splitTailOffset), count)
                if start < tailOff {
                    let middle = Data(tileData[(base + start)..<(base + tailOff)])
                    let tiles = try ANATileCodec.decodeTileStream(
                        middle,
                        screenWidth: width,
                        screenHeight: height,
                        cache: &tileCache
                    )
                    for tile in tiles {
                        blitRGB555Tile(tile)
                    }
                    totalApplied += tiles.count
                }
                if tailOff < count {
                    pendingSplitTile = Data(tileData[(base + tailOff)..<(base + count)])
                }
            } else {
                if start < count {
                    let whole = start == 0 ? tileData : Data(tileData[(base + start)..<(base + count)])
                    let tiles = try ANATileCodec.decodeTileStream(
                        whole,
                        screenWidth: width,
                        screenHeight: height,
                        cache: &tileCache
                    )
                    for tile in tiles {
                        blitRGB555Tile(tile)
                    }
                    totalApplied += tiles.count
                }
            }

            lastSequence = seq
            generation &+= 1
            return totalApplied

        case .legacyRect(_, _, let chunkIndex, let isLargeMTU, let frameSeq, _, _, let rect, let rowBytes, _, let depthShift, let cursor, let pixelData):
            if cursor.h != ANAConstants.hiddenCursorSentinel {
                cursorPosition = cursor
            }
            // Authentic Classic ANA 3.x/4.0 `depthShift` (`Int8` at offset `+0x1B`; verified in
            // `PROC_500.bin @ 0x00001fd4`, `PROC_501.bin @ 0x10002048`, and live Mac OS 8.1):
            // `bytes = pixels >> shift` for `shift >= 0`, `bytes = pixels << (-shift)` for `shift < 0`:
            // - `3` -> 1-bit (`1 bpp`), `2` -> 2-bit, `1` -> 4-bit, `0` -> 8-bit, `-1` (`0xFF`) -> 16-bit, `-2` (`0xFE`) -> 32-bit.
            let signedShift = Int8(bitPattern: depthShift)
            let effectiveDepth: Int = {
                switch signedShift {
                case 3: return 1
                case 2: return 2
                case 1: return 4
                case 0: return 8
                case -1: return 16
                case -2: return 32
                default: return Int(bitDepth)
                }
            }()
            // Byte offset within the rect's packed scanline buffer (`ARD Agent` `Handler_0x03 @ 0x00020b20`):
            // `chunkIndex * 512` over AppleTalk DDP (`isLargeMTU == false`) or `chunkIndex * 1400` over UDP.
            let byteOffset = Int(chunkIndex) * (isLargeMTU ? ANAConstants.udpDefaultChunkSize : ANAConstants.ddpDefaultChunkSize)
            try applyLegacyRect(
                rect: rect,
                rowBytes: Int(rowBytes),
                bitDepth: effectiveDepth,
                pixelData: pixelData,
                byteOffset: byteOffset
            )
            lastSequence = frameSeq
            generation &+= 1
            return 1

        case .clutUpdate(_, _, let chunkIdx, _, let depth, _, _, let rgbBytes):
            bitDepth = depth
            applyCLUTChunk(chunkIndex: Int(chunkIdx), depth: Int(depth), rgbBytes: rgbBytes)
            generation &+= 1
            return 0

        case .monoCursor(_, _, let pos, let visible, _, _),
             .colorCursor(_, _, let pos, let visible, _, _, _, _):
            if pos.h != ANAConstants.hiddenCursorSentinel {
                cursorPosition = pos
            }
            cursorVisible = visible
            return 0

        case .flush, .keepalive, .arqProbe, .stop:
            return 0
        }
    }

    /// Blit a decoded 32×32 RGB555 tile into the RGBA8888 framebuffer.
    public mutating func blitRGB555Tile(_ tile: ANADecodedTile) {
        let tx = tile.x
        let ty = tile.y
        let tw = tile.width
        let th = tile.height
        guard tx >= 0, ty >= 0, tx + tw <= width, ty + th <= height else { return }

        for row in 0..<th {
            let srcRow = row * tw
            let dstRow = ((ty + row) * width + tx) * 4
            for col in 0..<tw {
                let (r, g, b) = ANAMacSystemPalette.unpackRGB555(tile.rgb555[srcRow + col])
                let d = dstRow + col * 4
                rgba[d] = r
                rgba[d + 1] = g
                rgba[d + 2] = b
                rgba[d + 3] = 0xFF
            }
        }
    }

    /// Update the live 256-entry CLUT from a `0x03 sub=5` palette chunk (`ARD Agent` `Handler_0x03 case 5`,
    /// verified live against Mac OS 8.1 ANA 4.0.3 `Network Assistant Startup`).
    ///
    /// Wire layout is **planar** (`N = 1 << depth` bytes of Red, followed by `N` bytes of Green,
    /// followed by `N` bytes of Blue):
    /// - For 8-bit (`N = 256`), chunk 0 (`512` B at offset `0x000`) carries `R[0..255]` + `G[0..255]`,
    ///   and chunk 1 (`256` B at offset `0x200`) carries `B[0..255]`.
    /// - For 1/2/4-bit (`N = 2/4/16`), chunk 0 carries all `3 * N` planar bytes (`R[0..<N]`, `G[0..<N]`, `B[0..<N]`).
    public mutating func applyCLUTChunk(chunkIndex: Int, depth: Int, rgbBytes: Data) {
        let baseOffset = (depth == 8 && chunkIndex > 0) ? 512 : chunkIndex * 512
        let maxEntries = depth <= 8 ? min(256, 1 << max(1, depth)) : 256
        let copyLen: Int
        if depth == 8 {
            copyLen = min(chunkIndex == 0 ? 512 : 256, rgbBytes.count)
        } else if depth < 8 {
            copyLen = min(3 * maxEntries, rgbBytes.count)
        } else {
            copyLen = rgbBytes.count
        }
        guard baseOffset >= 0, baseOffset < clutStagingBytes.count else { return }
        let clampedLen = min(copyLen, clutStagingBytes.count - baseOffset)
        let bytes = [UInt8](rgbBytes.prefix(clampedLen))
        for i in 0..<clampedLen {
            clutStagingBytes[baseOffset + i] = bytes[i]
        }
        for entryIdx in 0..<maxEntries {
            clut[entryIdx] = ANAMacSystemPalette.RGB(
                clutStagingBytes[entryIdx],
                clutStagingBytes[maxEntries + entryIdx],
                clutStagingBytes[2 * maxEntries + entryIdx]
            )
        }
        // For 1-bit monochrome without explicit CLUT entries, ensure 0=white, 1=black.
        if depth == 1 && bytes.count < 6 {
            clut[0] = ANAMacSystemPalette.RGB(255, 255, 255)
            clut[1] = ANAMacSystemPalette.RGB(0, 0, 0)
        }
    }

    /// Composite a Classic ANA 3.x/4.0 scanline rectangle chunk (`0x03 sub=2/3`) in 1, 2, 4, 8, 16, or 32-bit depth.
    ///
    /// Handles multi-chunk rectangles split across 512 B (DDP) or 1400 B (UDP) datagrams where a
    /// chunk may start or end mid-scanline (`ARD Agent` `Handler_0x03 @ 0x00020b20`:
    /// `startRow = byteOffset / rowBytes`, `startColByte = byteOffset % rowBytes`).
    public mutating func applyLegacyRect(
        rect: ANAQuickDrawRect,
        rowBytes: Int,
        bitDepth: Int,
        pixelData: Data,
        byteOffset: Int = 0
    ) throws {
        let tx = Int(rect.left)
        let ty = Int(rect.top)
        let tw = rect.width
        let th = rect.height
        guard tw > 0, th > 0, tx >= 0, ty >= 0, tx + tw <= width, ty + th <= height else {
            throw ANAWireError.invalidTileBounds(
                "Legacy rect (\(tx),\(ty) \(tw)x\(th)) exceeds framebuffer \(width)x\(height)"
            )
        }
        let strideBytes = rowBytes > 0 ? rowBytes : max(1, (tw * bitDepth + 7) / 8)
        guard strideBytes > 0, byteOffset >= 0 else { return }
        let src = [UInt8](pixelData)
        guard !src.isEmpty else { return }

        var srcPos = 0
        var curRow = byteOffset / strideBytes
        var curColByte = byteOffset % strideBytes

        while srcPos < src.count && curRow < th {
            let bytesLeftInRow = strideBytes - curColByte
            let runLen = min(bytesLeftInRow, src.count - srcPos)
            let dstRowBase = ((ty + curRow) * width + tx) * 4

            switch bitDepth {
            case 1:
                for i in 0..<runLen {
                    let b = src[srcPos + i]
                    let baseCol = (curColByte + i) * 8
                    for bitIdx in 0..<8 {
                        let col = baseCol + bitIdx
                        guard col < tw else { break }
                        let bit = (b >> (7 - bitIdx)) & 1
                        let lum: UInt8 = (bit == 1) ? 0x00 : 0xFF
                        let d = dstRowBase + col * 4
                        rgba[d] = lum; rgba[d + 1] = lum; rgba[d + 2] = lum; rgba[d + 3] = 0xFF
                    }
                }
            case 2:
                for i in 0..<runLen {
                    let b = src[srcPos + i]
                    let baseCol = (curColByte + i) * 4
                    for p in 0..<4 {
                        let col = baseCol + p
                        guard col < tw else { break }
                        let idx = Int((b >> (6 - 2 * p)) & 0x03)
                        let rgb = clut[idx]
                        let d = dstRowBase + col * 4
                        rgba[d] = rgb.r; rgba[d + 1] = rgb.g; rgba[d + 2] = rgb.b; rgba[d + 3] = 0xFF
                    }
                }
            case 4:
                for i in 0..<runLen {
                    let b = src[srcPos + i]
                    let baseCol = (curColByte + i) * 2
                    if baseCol < tw {
                        let rgb0 = clut[Int(b >> 4)]
                        let d0 = dstRowBase + baseCol * 4
                        rgba[d0] = rgb0.r; rgba[d0 + 1] = rgb0.g; rgba[d0 + 2] = rgb0.b; rgba[d0 + 3] = 0xFF
                    }
                    if baseCol + 1 < tw {
                        let rgb1 = clut[Int(b & 0x0F)]
                        let d1 = dstRowBase + (baseCol + 1) * 4
                        rgba[d1] = rgb1.r; rgba[d1 + 1] = rgb1.g; rgba[d1 + 2] = rgb1.b; rgba[d1 + 3] = 0xFF
                    }
                }
            case 8:
                let maxCols = min(runLen, max(0, tw - curColByte))
                for i in 0..<maxCols {
                    let rgb = clut[Int(src[srcPos + i])]
                    let d = dstRowBase + (curColByte + i) * 4
                    rgba[d] = rgb.r; rgba[d + 1] = rgb.g; rgba[d + 2] = rgb.b; rgba[d + 3] = 0xFF
                }
            case 16:
                let startPair = (curColByte + 1) & ~1
                var relByte = startPair - curColByte
                while relByte + 1 < runLen {
                    let col = (curColByte + relByte) >> 1
                    guard col < tw else { break }
                    let word = (UInt16(src[srcPos + relByte]) << 8) | UInt16(src[srcPos + relByte + 1])
                    let (r, g, b) = ANAMacSystemPalette.unpackRGB555(word)
                    let d = dstRowBase + col * 4
                    rgba[d] = r; rgba[d + 1] = g; rgba[d + 2] = b; rgba[d + 3] = 0xFF
                    relByte += 2
                }
            case 32:
                let startQuad = (curColByte + 3) & ~3
                var relByte = startQuad - curColByte
                while relByte + 3 < runLen {
                    let col = (curColByte + relByte) >> 2
                    guard col < tw else { break }
                    let d = dstRowBase + col * 4
                    rgba[d] = src[srcPos + relByte + 1]
                    rgba[d + 1] = src[srcPos + relByte + 2]
                    rgba[d + 2] = src[srcPos + relByte + 3]
                    rgba[d + 3] = 0xFF
                    relByte += 4
                }
            default:
                throw ANAWireError.invalidField("Unsupported Classic bit depth \(bitDepth)")
            }

            srcPos += runLen
            curColByte += runLen
            if curColByte >= strideBytes {
                curColByte = 0
                curRow += 1
            }
        }
    }

    /// Read a single RGBA8888 pixel at `(x, y)`.
    public func pixel(x: Int, y: Int) -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8)? {
        guard x >= 0, y >= 0, x < width, y < height else { return nil }
        let idx = (y * width + x) * 4
        return (rgba[idx], rgba[idx + 1], rgba[idx + 2], rgba[idx + 3])
    }

    /// Encode the current RGBA8888 framebuffer as an 8-bit RGBA PNG (ISO/IEC 15948).
    ///
    /// Uses `MacIconParser.IconImage.toPNG()` so PNG encoding works across macOS
    /// (CoreGraphics), Linux, and WASI without platform-specific dependencies.
    public func toPNG() -> Data? {
        MacIconParser.MacIcon(width: width, height: height, rgba: Data(rgba)).toPNG()
    }

    /// Generate an aspect-preserving box-filtered RGBA8888 thumbnail fitting within
    /// `maxWidth`×`maxHeight` for the Network Assistant Observe Thumbnail Grid.
    public func makeThumbnail(maxWidth: Int, maxHeight: Int) -> ANAThumbnail {
        let clampedMaxW = max(1, maxWidth)
        let clampedMaxH = max(1, maxHeight)
        let scale = min(1.0, min(Double(clampedMaxW) / Double(width), Double(clampedMaxH) / Double(height)))
        let outW = max(1, Int((Double(width) * scale).rounded(.down)))
        let outH = max(1, Int((Double(height) * scale).rounded(.down)))
        var out = [UInt8](repeating: 0xFF, count: outW * outH * 4)

        for dy in 0..<outH {
            let srcY0 = (dy * height) / outH
            let srcY1 = max(srcY0 + 1, ((dy + 1) * height) / outH)
            for dx in 0..<outW {
                let srcX0 = (dx * width) / outW
                let srcX1 = max(srcX0 + 1, ((dx + 1) * width) / outW)
                var rSum = 0, gSum = 0, bSum = 0, count = 0
                for sy in srcY0..<min(srcY1, height) {
                    let rowBase = sy * width * 4
                    for sx in srcX0..<min(srcX1, width) {
                        let idx = rowBase + sx * 4
                        rSum += Int(rgba[idx])
                        gSum += Int(rgba[idx + 1])
                        bSum += Int(rgba[idx + 2])
                        count += 1
                    }
                }
                let dst = (dy * outW + dx) * 4
                if count > 0 {
                    out[dst] = UInt8(rSum / count)
                    out[dst + 1] = UInt8(gSum / count)
                    out[dst + 2] = UInt8(bSum / count)
                    out[dst + 3] = 0xFF
                }
            }
        }
        return ANAThumbnail(width: outW, height: outH, rgba: out)
    }

    /// Extract a 32×32 (or edge-clipped) RGB555 tile array from an RGBA8888 source buffer.
    public static func extractRGB555Tile(
        fromRGBA source: [UInt8],
        sourceWidth: Int,
        sourceHeight: Int,
        tileIndex: Int
    ) throws -> (x: Int, y: Int, width: Int, height: Int, rgb555: [UInt16]) {
        let geom = try ANATileCodec.tileGeometry(
            tileIndex: tileIndex,
            screenWidth: sourceWidth,
            screenHeight: sourceHeight
        )
        var pixels = [UInt16](repeating: 0, count: geom.width * geom.height)
        for row in 0..<geom.height {
            let srcRow = (geom.y + row) * sourceWidth * 4
            let dstRow = row * geom.width
            for col in 0..<geom.width {
                let s = srcRow + (geom.x + col) * 4
                pixels[dstRow + col] = ANAMacSystemPalette.packRGB555(
                    r: source[s], g: source[s + 1], b: source[s + 2]
                )
            }
        }
        return (geom.x, geom.y, geom.width, geom.height, pixels)
    }

    private static func makeSolidRGBA(width: Int, height: Int, r: UInt8, g: UInt8, b: UInt8) -> [UInt8] {
        var buf = [UInt8](repeating: 0xFF, count: width * height * 4)
        var i = 0
        while i < buf.count {
            buf[i] = r; buf[i + 1] = g; buf[i + 2] = b; buf[i + 3] = 0xFF
            i += 4
        }
        return buf
    }
}
