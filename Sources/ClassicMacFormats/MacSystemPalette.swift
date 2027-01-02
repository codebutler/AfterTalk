// MacSystemPalette.swift
// ClassicMacFormats
//
// The 256 colors of the classic Mac OS, and pictures drawn in them.

/// Classic Mac OS 8-bit standard system color lookup table (`clut` ID 8;
/// *Inside Macintosh: Imaging with QuickDraw*, Ch. 4 "Color QuickDraw").
///
/// Apple Network Assistant starts a screen with these colors, and a chat room draws pictures in them for old Macs.
public enum MacSystemPalette {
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

    /// The pixels of a straight RGBA8888 picture as entries of this table, with optional Floyd-Steinberg error
    /// diffusion for photographic clarity on 256-color displays.
    public static func indices(rgba: [UInt8], width: Int, height: Int, dither: Bool) -> [UInt8] {
        let count = width * height
        var out = [UInt8](repeating: 0, count: count)
        if !dither {
            for i in 0..<count {
                let p = i * 4
                out[i] = nearestIndex(r: rgba[p], g: rgba[p + 1], b: rgba[p + 2])
            }
            return out
        }

        // Two-row fixed-point (scaled ×16) Floyd-Steinberg error diffusion.
        let palette = entries
        var errR = [Int](repeating: 0, count: width + 2)
        var errG = [Int](repeating: 0, count: width + 2)
        var errB = [Int](repeating: 0, count: width + 2)
        var nextErrR = [Int](repeating: 0, count: width + 2)
        var nextErrG = [Int](repeating: 0, count: width + 2)
        var nextErrB = [Int](repeating: 0, count: width + 2)

        for y in 0..<height {
            for i in 0..<nextErrR.count {
                nextErrR[i] = 0
                nextErrG[i] = 0
                nextErrB[i] = 0
            }
            let rowBase = y * width
            for x in 0..<width {
                let p = (rowBase + x) * 4
                let r = max(0, min(255, Int(rgba[p]) + (errR[x + 1] >> 4)))
                let g = max(0, min(255, Int(rgba[p + 1]) + (errG[x + 1] >> 4)))
                let b = max(0, min(255, Int(rgba[p + 2]) + (errB[x + 1] >> 4)))
                let idx = nearestIndex(r: UInt8(r), g: UInt8(g), b: UInt8(b))
                out[rowBase + x] = idx
                let chosen = palette[Int(idx)]
                let dr = r - Int(chosen.r)
                let dg = g - Int(chosen.g)
                let db = b - Int(chosen.b)
                errR[x + 2] += dr * 7
                errG[x + 2] += dg * 7
                errB[x + 2] += db * 7
                nextErrR[x] += dr * 3
                nextErrG[x] += dg * 3
                nextErrB[x] += db * 3
                nextErrR[x + 1] += dr * 5
                nextErrG[x + 1] += dg * 5
                nextErrB[x + 1] += db * 5
                nextErrR[x + 2] += dr
                nextErrG[x + 2] += dg
                nextErrB[x + 2] += db
            }
            swap(&errR, &nextErrR)
            swap(&errG, &nextErrG)
            swap(&errB, &nextErrB)
        }
        return out
    }
}
