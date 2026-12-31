// MacPNGDecoder.swift
// Utilities
//
// Pure-Swift, cross-platform (macOS / Linux / WASI), strict-memory-safe PNG decoder
// (ISO/IEC 15948 / RFC 2083 + RFC 1950 zlib + RFC 1951 DEFLATE).
//
// Authoritative specifications:
// - ISO/IEC 15948 / W3C PNG (Second Edition) / RFC 2083:
//   - §5.2 PNG signature, §5.3 Chunk layout, §6 Filter algorithms (0..4), §8.2 Adam7 interlacing,
//     §11.2.2 IHDR, §11.2.3 PLTE, §11.2.4 IDAT, §11.2.5 IEND, §11.3.2.1 tRNS
// - RFC 1950: ZLIB Compressed Data Format Specification v3.3 (§2.2 CMF/FLG header)
// - RFC 1951: DEFLATE Compressed Data Format Specification v1.3 (§3.2.3–§3.2.7 block types 0/1/2)

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif

/// Error thrown when decoding a PNG byte stream fails validation or decompression.
public enum MacPNGDecodeError: Error, Sendable, Equatable, CustomStringConvertible {
    /// Input is not a valid or supported PNG image.
    case invalidPNG(String)

    public var description: String {
        switch self {
        case .invalidPNG(let reason):
            return "Invalid PNG: \(reason)"
        }
    }
}

/// Decoded straight-alpha RGBA8888 bitmap produced by ``MacPNGDecoder``.
public struct DecodedPNGImage: Sendable, Equatable {
    /// Image width in pixels (`> 0`).
    public let width: Int
    /// Image height in pixels (`> 0`).
    public let height: Int
    /// Contiguous straight-alpha RGBA8888 pixel buffer (`width * height * 4` bytes).
    public let rgba: [UInt8]

    /// Creates a decoded RGBA8888 image container.
    public init(width: Int, height: Int, rgba: [UInt8]) {
        self.width = width
        self.height = height
        self.rgba = rgba
    }
}

/// Pure-Swift, WASI-safe, strict-memory-safe PNG decoder (RFC 2083 + RFC 1950 zlib + RFC 1951
/// DEFLATE) supporting 1/2/4/8/16-bit Grayscale, Truecolor RGB, Indexed (`PLTE` + `tRNS`),
/// Grayscale+Alpha, and RGBA images (both non-interlaced and Adam7 interlaced).
///
/// Shared across `Utilities`, `AppleNetworkAssistant`, `PPCToolbox`, `TimbuktuProtocol`,
/// `AfterTalkCLI`, `AfterTalkGUI`, and `AfterTalkMCP` with zero C or ImageIO dependencies.
public enum MacPNGDecoder {
    /// Standard 8-byte PNG signature (`ISO/IEC 15948 §5.2`).
    private static let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]

    /// Default maximum permitted width or height in pixels (`4096`, matching ``MacPICTDecoder/maxDimension``).
    public static let defaultMaxDimension: Int = 4096

    /// Returns `true` when `data` begins with the 8-byte PNG signature (`\x89PNG\r\n\x1A\n`).
    public static func looksLikePNG(_ data: Data) -> Bool {
        guard data.count >= 8 else { return false }
        let base = data.startIndex
        for i in 0..<8 {
            if data[base + i] != pngSignature[i] { return false }
        }
        return true
    }

    /// Decodes a PNG byte buffer into a straight-alpha RGBA8888 ``DecodedPNGImage``.
    ///
    /// - Parameters:
    ///   - data: Complete PNG file bytes (`\x89PNG\r\n\x1A\n` ... `IEND`).
    ///   - maxDimension: Maximum width or height allowed (guards against decompression bombs).
    /// - Returns: A decoded ``DecodedPNGImage`` with `width * height * 4` RGBA bytes.
    public static func decode(_ data: Data, maxDimension: Int = defaultMaxDimension) throws -> DecodedPNGImage {
        let bytes = [UInt8](data)
        // Minimum valid PNG: 8-byte signature + 25-byte IHDR + 12-byte IEND (IDAT required too).
        guard bytes.count >= 33 else {
            throw MacPNGDecodeError.invalidPNG("File too small (\(bytes.count) bytes)")
        }
        for i in 0..<8 {
            if bytes[i] != pngSignature[i] {
                throw MacPNGDecodeError.invalidPNG("Missing PNG signature")
            }
        }

        var pos = 8
        var width = 0
        var height = 0
        var bitDepth = 0
        var colorType = 0
        var interlaceMethod = 0
        var sawIHDR = false
        var palette: [(UInt8, UInt8, UInt8)] = []
        var paletteAlpha: [UInt8] = []
        var idatBytes: [UInt8] = []

        // Parse PNG chunk sequence (`ISO/IEC 15948 §5.3`: length[4] + type[4] + data[len] + crc[4]).
        while pos + 12 <= bytes.count {
            let chunkLen = Int(clamping: readBE32(bytes, at: pos))
            let typeStart = pos + 4
            let dataStart = pos + 8
            guard chunkLen >= 0, chunkLen <= bytes.count - dataStart - 4 else {
                throw MacPNGDecodeError.invalidPNG("Truncated PNG chunk at offset \(pos)")
            }
            let c0 = bytes[typeStart]
            let c1 = bytes[typeStart + 1]
            let c2 = bytes[typeStart + 2]
            let c3 = bytes[typeStart + 3]

            // "IHDR" (`ISO/IEC 15948 §11.2.2`)
            if c0 == 0x49 && c1 == 0x48 && c2 == 0x44 && c3 == 0x52 {
                guard chunkLen >= 13 else {
                    throw MacPNGDecodeError.invalidPNG("IHDR chunk too short")
                }
                width = Int(clamping: readBE32(bytes, at: dataStart))
                height = Int(clamping: readBE32(bytes, at: dataStart + 4))
                bitDepth = Int(bytes[dataStart + 8])
                colorType = Int(bytes[dataStart + 9])
                let compression = bytes[dataStart + 10]
                let filter = bytes[dataStart + 11]
                interlaceMethod = Int(bytes[dataStart + 12])
                guard width > 0, height > 0,
                      width <= maxDimension,
                      height <= maxDimension else {
                    throw MacPNGDecodeError.invalidPNG("Unsupported PNG dimensions \(width)x\(height)")
                }
                guard compression == 0, filter == 0, interlaceMethod == 0 || interlaceMethod == 1 else {
                    throw MacPNGDecodeError.invalidPNG("Unsupported PNG compression/filter/interlace method")
                }
                sawIHDR = true
            } else if c0 == 0x50 && c1 == 0x4C && c2 == 0x54 && c3 == 0x45 {
                // "PLTE" (`ISO/IEC 15948 §11.2.3`): 3-byte RGB entries
                let count = chunkLen / 3
                palette.reserveCapacity(count)
                for i in 0..<count {
                    let off = dataStart + i * 3
                    palette.append((bytes[off], bytes[off + 1], bytes[off + 2]))
                }
            } else if c0 == 0x74 && c1 == 0x52 && c2 == 0x4E && c3 == 0x53 {
                // "tRNS" (`ISO/IEC 15948 §11.3.2.1`): palette alpha table, or the one gray or RGB sample value
                // that is transparent
                paletteAlpha = Array(bytes[dataStart..<(dataStart + chunkLen)])
            } else if c0 == 0x49 && c1 == 0x44 && c2 == 0x41 && c3 == 0x54 {
                // "IDAT" (`ISO/IEC 15948 §11.2.4`): concatenated zlib stream chunks
                idatBytes.append(contentsOf: bytes[dataStart..<(dataStart + chunkLen)])
            } else if c0 == 0x49 && c1 == 0x45 && c2 == 0x4E && c3 == 0x44 {
                // "IEND" (`ISO/IEC 15948 §11.2.5`)
                break
            }

            pos = dataStart + chunkLen + 4
        }

        guard sawIHDR, !idatBytes.isEmpty else {
            throw MacPNGDecodeError.invalidPNG("Missing IHDR or IDAT chunks")
        }

        let channels: Int
        switch colorType {
        case 0: channels = 1 // Grayscale
        case 2: channels = 3 // Truecolor RGB
        case 3: channels = 1 // Indexed palette
        case 4: channels = 2 // Grayscale + Alpha
        case 6: channels = 4 // Truecolor RGBA
        default:
            throw MacPNGDecodeError.invalidPNG("Unsupported PNG color type \(colorType)")
        }
        guard bitDepth == 1 || bitDepth == 2 || bitDepth == 4 || bitDepth == 8 || bitDepth == 16 else {
            throw MacPNGDecodeError.invalidPNG("Unsupported PNG bit depth \(bitDepth)")
        }

        let bitsPerPixel = channels * bitDepth
        let raw = try inflateZlib(
            idatBytes,
            expectedCount: filteredByteCount(
                width: width,
                height: height,
                bitsPerPixel: bitsPerPixel,
                interlaced: interlaceMethod == 1
            )
        )
        let filterBpp = max(1, (bitsPerPixel + 7) / 8)
        var rgba = [UInt8](repeating: 0xFF, count: width * height * 4)

        if interlaceMethod == 0 {
            let rowBytes = (width * bitsPerPixel + 7) / 8
            guard raw.count >= height * (rowBytes + 1) else {
                throw MacPNGDecodeError.invalidPNG("Inflated scanlines shorter than expected")
            }
            let unfiltered = try unfilterPass(
                raw: raw,
                startOffset: 0,
                passHeight: height,
                rowBytes: rowBytes,
                bpp: filterBpp
            )
            try decodeScanlines(
                unfiltered: unfiltered.bytes,
                passWidth: width,
                passHeight: height,
                rowBytes: rowBytes,
                colorType: colorType,
                bitDepth: bitDepth,
                palette: palette,
                paletteAlpha: paletteAlpha,
                into: &rgba,
                fullWidth: width,
                xStart: 0,
                xStep: 1,
                yStart: 0,
                yStep: 1
            )
        } else {
            // Adam7 interlacing (RFC 2083 §8.2)
            var offset = 0
            for pass in adam7Passes {
                let pw = (width - pass.xStart + pass.xStep - 1) / pass.xStep
                let ph = (height - pass.yStart + pass.yStep - 1) / pass.yStep
                guard pw > 0, ph > 0 else { continue }
                let rowBytes = (pw * bitsPerPixel + 7) / 8
                let unfiltered = try unfilterPass(
                    raw: raw,
                    startOffset: offset,
                    passHeight: ph,
                    rowBytes: rowBytes,
                    bpp: filterBpp
                )
                offset = unfiltered.nextOffset
                try decodeScanlines(
                    unfiltered: unfiltered.bytes,
                    passWidth: pw,
                    passHeight: ph,
                    rowBytes: rowBytes,
                    colorType: colorType,
                    bitDepth: bitDepth,
                    palette: palette,
                    paletteAlpha: paletteAlpha,
                    into: &rgba,
                    fullWidth: width,
                    xStart: pass.xStart,
                    xStep: pass.xStep,
                    yStart: pass.yStart,
                    yStep: pass.yStep
                )
            }
        }

        return DecodedPNGImage(width: width, height: height, rgba: rgba)
    }

    /// The seven Adam7 interlace passes in transmission order (RFC 2083 §8.2).
    private static let adam7Passes: [(xStart: Int, xStep: Int, yStart: Int, yStep: Int)] = [
        (0, 8, 0, 8), (4, 8, 0, 8), (0, 4, 4, 8), (2, 4, 0, 4), (0, 2, 2, 4), (1, 2, 0, 2), (0, 1, 1, 2),
    ]

    /// Returns the exact size of the inflated `IDAT` stream: one filter-type byte plus the packed
    /// samples of every scanline (RFC 2083 §2.3 and §6.1), summed over the Adam7 passes when interlaced.
    private static func filteredByteCount(width: Int, height: Int, bitsPerPixel: Int, interlaced: Bool) -> Int {
        func passSize(_ w: Int, _ h: Int) -> Int {
            w > 0 && h > 0 ? h * ((w * bitsPerPixel + 7) / 8 + 1) : 0
        }
        guard interlaced else { return passSize(width, height) }
        return adam7Passes.reduce(0) { total, pass in
            total + passSize(
                (width - pass.xStart + pass.xStep - 1) / pass.xStep,
                (height - pass.yStart + pass.yStep - 1) / pass.yStep
            )
        }
    }

    // MARK: PNG Scanline Unfiltering (RFC 2083 §6)

    /// Reconstructs unfiltered scanline bytes from PNG filter types 0–4 (`None`, `Sub`, `Up`,
    /// `Average`, `Paeth`; `RFC 2083 §6`).
    private static func unfilterPass(
        raw: [UInt8],
        startOffset: Int,
        passHeight: Int,
        rowBytes: Int,
        bpp: Int
    ) throws -> (bytes: [UInt8], nextOffset: Int) {
        let needed = passHeight * (rowBytes + 1)
        guard startOffset + needed <= raw.count else {
            throw MacPNGDecodeError.invalidPNG("Truncated filtered scanline data")
        }
        var out = [UInt8](repeating: 0, count: passHeight * rowBytes)
        var inPos = startOffset
        for y in 0..<passHeight {
            let filterType = raw[inPos]
            inPos += 1
            let rowBase = y * rowBytes
            let prevBase = (y - 1) * rowBytes

            switch filterType {
            case 0: // None
                for i in 0..<rowBytes {
                    out[rowBase + i] = raw[inPos + i]
                }
            case 1: // Sub
                for i in 0..<rowBytes {
                    let left: UInt8 = i >= bpp ? out[rowBase + i - bpp] : 0
                    out[rowBase + i] = raw[inPos + i] &+ left
                }
            case 2: // Up
                for i in 0..<rowBytes {
                    let up: UInt8 = y > 0 ? out[prevBase + i] : 0
                    out[rowBase + i] = raw[inPos + i] &+ up
                }
            case 3: // Average
                for i in 0..<rowBytes {
                    let left = i >= bpp ? Int(out[rowBase + i - bpp]) : 0
                    let up = y > 0 ? Int(out[prevBase + i]) : 0
                    out[rowBase + i] = raw[inPos + i] &+ UInt8((left + up) >> 1)
                }
            case 4: // Paeth
                for i in 0..<rowBytes {
                    let a = i >= bpp ? Int(out[rowBase + i - bpp]) : 0
                    let b = y > 0 ? Int(out[prevBase + i]) : 0
                    let c = (i >= bpp && y > 0) ? Int(out[prevBase + i - bpp]) : 0
                    out[rowBase + i] = raw[inPos + i] &+ paethPredictor(a, b, c)
                }
            default:
                throw MacPNGDecodeError.invalidPNG("Invalid PNG scanline filter type \(filterType)")
            }
            inPos += rowBytes
        }
        return (out, inPos)
    }

    /// Computes the Paeth predictor function (`RFC 2083 §6.6`).
    @inline(__always)
    private static func paethPredictor(_ a: Int, _ b: Int, _ c: Int) -> UInt8 {
        let p = a + b - c
        let pa = abs(p - a)
        let pb = abs(p - b)
        let pc = abs(p - c)
        if pa <= pb && pa <= pc { return UInt8(a) }
        if pb <= pc { return UInt8(b) }
        return UInt8(c)
    }

    /// Expands unfiltered PNG scanlines into straight-alpha RGBA8888 pixels.
    private static func decodeScanlines(
        unfiltered: [UInt8],
        passWidth: Int,
        passHeight: Int,
        rowBytes: Int,
        colorType: Int,
        bitDepth: Int,
        palette: [(UInt8, UInt8, UInt8)],
        paletteAlpha: [UInt8],
        into rgba: inout [UInt8],
        fullWidth: Int,
        xStart: Int,
        xStep: Int,
        yStart: Int,
        yStep: Int
    ) throws {
        let maxSample = (1 << bitDepth) - 1
        // Gray and RGB images name one fully transparent sample value, as 16-bit numbers. Compare it with the
        // stored sample, before that is scaled to 8 bits.
        let transparent: [UInt8]? = switch (colorType, paletteAlpha.count) {
        case (0, 2...): Array(paletteAlpha.prefix(2))
        case (2, 6...): Array(paletteAlpha.prefix(6))
        default: nil
        }
        func isTransparent(_ offset: Int) -> Bool {
            guard let transparent else { return false }
            for i in 0..<(transparent.count / 2) {
                if bitDepth == 16 {
                    guard unfiltered[offset + i * 2] == transparent[i * 2],
                          unfiltered[offset + i * 2 + 1] == transparent[i * 2 + 1] else { return false }
                } else {
                    guard unfiltered[offset + i] == transparent[i * 2 + 1] else { return false }
                }
            }
            return true
        }
        for py in 0..<passHeight {
            let y = yStart + py * yStep
            let srcRow = py * rowBytes
            for px in 0..<passWidth {
                let x = xStart + px * xStep
                let dst = (y * fullWidth + x) * 4

                switch (colorType, bitDepth) {
                case (6, 8):
                    let s = srcRow + px * 4
                    rgba[dst] = unfiltered[s]
                    rgba[dst + 1] = unfiltered[s + 1]
                    rgba[dst + 2] = unfiltered[s + 2]
                    rgba[dst + 3] = unfiltered[s + 3]
                case (6, 16):
                    let s = srcRow + px * 8
                    rgba[dst] = unfiltered[s]
                    rgba[dst + 1] = unfiltered[s + 2]
                    rgba[dst + 2] = unfiltered[s + 4]
                    rgba[dst + 3] = unfiltered[s + 6]
                case (2, 8):
                    let s = srcRow + px * 3
                    rgba[dst] = unfiltered[s]
                    rgba[dst + 1] = unfiltered[s + 1]
                    rgba[dst + 2] = unfiltered[s + 2]
                    rgba[dst + 3] = isTransparent(s) ? 0 : 0xFF
                case (2, 16):
                    let s = srcRow + px * 6
                    rgba[dst] = unfiltered[s]
                    rgba[dst + 1] = unfiltered[s + 2]
                    rgba[dst + 2] = unfiltered[s + 4]
                    rgba[dst + 3] = isTransparent(s) ? 0 : 0xFF
                case (4, 8):
                    let s = srcRow + px * 2
                    let g = unfiltered[s]
                    rgba[dst] = g; rgba[dst + 1] = g; rgba[dst + 2] = g
                    rgba[dst + 3] = unfiltered[s + 1]
                case (4, 16):
                    let s = srcRow + px * 4
                    let g = unfiltered[s]
                    rgba[dst] = g; rgba[dst + 1] = g; rgba[dst + 2] = g
                    rgba[dst + 3] = unfiltered[s + 2]
                case (0, 8):
                    let g = unfiltered[srcRow + px]
                    rgba[dst] = g; rgba[dst + 1] = g; rgba[dst + 2] = g
                    rgba[dst + 3] = isTransparent(srcRow + px) ? 0 : 0xFF
                case (0, 16):
                    let g = unfiltered[srcRow + px * 2]
                    rgba[dst] = g; rgba[dst + 1] = g; rgba[dst + 2] = g
                    rgba[dst + 3] = isTransparent(srcRow + px * 2) ? 0 : 0xFF
                case (0, 1), (0, 2), (0, 4):
                    let bitIdx = px * bitDepth
                    let byteVal = unfiltered[srcRow + (bitIdx >> 3)]
                    let shift = 8 - bitDepth - (bitIdx & 7)
                    let sample = Int((byteVal >> shift) & UInt8(maxSample))
                    let g = UInt8((sample * 255) / maxSample)
                    rgba[dst] = g; rgba[dst + 1] = g; rgba[dst + 2] = g
                    rgba[dst + 3] = transparent.map { Int($0[1]) == sample } == true ? 0 : 0xFF
                case (3, 1), (3, 2), (3, 4), (3, 8):
                    let idx: Int
                    if bitDepth == 8 {
                        idx = Int(unfiltered[srcRow + px])
                    } else {
                        let bitIdx = px * bitDepth
                        let byteVal = unfiltered[srcRow + (bitIdx >> 3)]
                        let shift = 8 - bitDepth - (bitIdx & 7)
                        idx = Int((byteVal >> shift) & UInt8(maxSample))
                    }
                    guard idx < palette.count else {
                        throw MacPNGDecodeError.invalidPNG("Palette index \(idx) out of range (\(palette.count))")
                    }
                    let rgb = palette[idx]
                    rgba[dst] = rgb.0
                    rgba[dst + 1] = rgb.1
                    rgba[dst + 2] = rgb.2
                    rgba[dst + 3] = idx < paletteAlpha.count ? paletteAlpha[idx] : 0xFF
                default:
                    throw MacPNGDecodeError.invalidPNG("Unsupported colorType=\(colorType) bitDepth=\(bitDepth)")
                }
            }
        }
    }

    // MARK: RFC 1950 Zlib

    /// Inflates an RFC 1950 zlib wrapper containing RFC 1951 DEFLATE blocks.
    ///
    /// `IHDR` fixes the exact size of the image data (``filteredByteCount``), so inflating stops once
    /// `expectedCount` bytes exist. DEFLATE can expand about 1000:1, and a small image header followed
    /// by a hostile `IDAT` would otherwise exhaust memory. Surplus data is ignored rather than
    /// rejected because it does not affect the picture. The result may overshoot by less than one
    /// maximum-length match (258 bytes, RFC 1951 §3.2.5).
    private static func inflateZlib(_ zlibBytes: [UInt8], expectedCount: Int) throws -> [UInt8] {
        guard zlibBytes.count >= 6 else {
            throw MacPNGDecodeError.invalidPNG("Zlib stream too short")
        }
        let cmf = zlibBytes[0]
        let flg = zlibBytes[1]
        // RFC 1950 §2.2: CM == 8 (deflate) and (CMF * 256 + FLG) % 31 == 0.
        guard (cmf & 0x0F) == 8, ((Int(cmf) * 256 + Int(flg)) % 31) == 0 else {
            throw MacPNGDecodeError.invalidPNG("Invalid zlib header")
        }
        var startOffset = 2
        if (flg & 0x20) != 0 {
            startOffset += 4 // Preset dictionary ID
        }

        do {
            return try Inflate.raw(
                zlibBytes, startOffset: startOffset, maxOutputBytes: expectedCount, stopsAtLimit: true
            ).output
        } catch {
            throw MacPNGDecodeError.invalidPNG("Invalid compressed image data (\(error))")
        }
    }

    @inline(__always)
    private static func readBE32(_ bytes: [UInt8], at offset: Int) -> UInt32 {
        (UInt32(bytes[offset]) << 24)
            | (UInt32(bytes[offset + 1]) << 16)
            | (UInt32(bytes[offset + 2]) << 8)
            | UInt32(bytes[offset + 3])
    }
}
