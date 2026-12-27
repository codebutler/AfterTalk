// HostScreenCapture.swift
// AppleNetworkAssistant
//
// Cross-platform PNG decoder (pure-Swift, WASI-safe, strict-memory-safe RFC 2083 + RFC 1950/1951
// Inflate) and host display capture source (macOS `screencapture` & Linux Wayland `grim` / X11
// `import`) for Apple Network Assistant Share Screen.
//
// Concurrency safety (`AGENTS.md`):
// - Subprocess capture (`Process.waitUntilExit()`) NEVER executes on Swift's cooperative thread
//   pool; it runs strictly on a dedicated serial `DispatchQueue` bridged via
//   `withCheckedThrowingContinuation`.

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif

#if os(macOS)
import CoreGraphics
#endif

// MARK: - Capture & Image Decode Errors

/// Errors raised when decoding PNG/image files or capturing a host display for ANA Share Screen.
public enum ANAHostCaptureError: Error, Sendable, Equatable, CustomStringConvertible {
    case unsupportedPlatform(String)
    case permissionDenied(String)
    case captureFailed(String)
    case invalidPNG(String)
    case fileReadFailed(String)

    public var description: String {
        switch self {
        case .unsupportedPlatform(let msg): return "Screen capture unsupported: \(msg)"
        case .permissionDenied(let msg): return "Screen capture permission required: \(msg)"
        case .captureFailed(let msg): return "Screen capture failed: \(msg)"
        case .invalidPNG(let msg): return "Invalid PNG image: \(msg)"
        case .fileReadFailed(let msg): return "Could not read image file: \(msg)"
        }
    }
}

// MARK: - Host Display Descriptor

/// Metadata describing an available host display for ANA Share Screen.
public struct ANAHostDisplay: Sendable, Equatable, Identifiable, Codable {
    /// 1-based display index (`1` = main display, matching macOS `screencapture -D`).
    public let index: Int
    /// Human-readable label shown in CLI/GUI/MCP pickers (e.g., `"Main Display (1440×900)"`).
    public let name: String
    /// Native display width in pixels (`0` if unknown on headless Linux).
    public let width: Int
    /// Native display height in pixels (`0` if unknown on headless Linux).
    public let height: Int

    public var id: Int { index }

    public init(index: Int, name: String, width: Int, height: Int) {
        self.index = index
        self.name = name
        self.width = width
        self.height = height
    }
}

// MARK: - Pure-Swift Strict-Memory-Safe PNG Decoder (RFC 2083 + RFC 1950/1951)

/// Pure-Swift, WASI-safe, strict-memory-safe PNG decoder (RFC 2083 + RFC 1950 zlib + RFC 1951
/// DEFLATE) supporting 1/2/4/8/16-bit Grayscale, Truecolor RGB, Indexed (`PLTE` + `tRNS`),
/// Grayscale+Alpha, and RGBA images (both non-interlaced and Adam7 interlaced).
///
/// Enables headless `--image <png>` Share Screen everywhere — macOS, Linux Docker, and WASI —
/// with zero C library dependencies and zero `unsafe` pointer usage.
public enum ANAPNGDecoder {
    private static let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]

    /// Decode a PNG byte buffer into a straight-alpha RGBA8888 `ANARGBAImage`.
    public static func decode(_ data: Data) throws -> ANARGBAImage {
        let bytes = [UInt8](data)
        guard bytes.count >= 33 else {
            throw ANAHostCaptureError.invalidPNG("File too small (\(bytes.count) bytes)")
        }
        for i in 0..<8 {
            if bytes[i] != pngSignature[i] {
                throw ANAHostCaptureError.invalidPNG("Missing PNG signature")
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

        while pos + 12 <= bytes.count {
            let chunkLen = Int(readBE32(bytes, at: pos))
            let typeStart = pos + 4
            let dataStart = pos + 8
            guard chunkLen >= 0, dataStart + chunkLen + 4 <= bytes.count else {
                throw ANAHostCaptureError.invalidPNG("Truncated PNG chunk at offset \(pos)")
            }
            let c0 = bytes[typeStart]
            let c1 = bytes[typeStart + 1]
            let c2 = bytes[typeStart + 2]
            let c3 = bytes[typeStart + 3]

            // "IHDR"
            if c0 == 0x49 && c1 == 0x48 && c2 == 0x44 && c3 == 0x52 {
                guard chunkLen >= 13 else {
                    throw ANAHostCaptureError.invalidPNG("IHDR chunk too short")
                }
                width = Int(readBE32(bytes, at: dataStart))
                height = Int(readBE32(bytes, at: dataStart + 4))
                bitDepth = Int(bytes[dataStart + 8])
                colorType = Int(bytes[dataStart + 9])
                let compression = bytes[dataStart + 10]
                let filter = bytes[dataStart + 11]
                interlaceMethod = Int(bytes[dataStart + 12])
                guard width > 0, height > 0,
                      width <= ANAConstants.maxScreenDimension,
                      height <= ANAConstants.maxScreenDimension else {
                    throw ANAHostCaptureError.invalidPNG("Unsupported PNG dimensions \(width)x\(height)")
                }
                guard compression == 0, filter == 0, interlaceMethod == 0 || interlaceMethod == 1 else {
                    throw ANAHostCaptureError.invalidPNG("Unsupported PNG compression/filter/interlace method")
                }
                sawIHDR = true
            } else if c0 == 0x50 && c1 == 0x4C && c2 == 0x54 && c3 == 0x45 {
                // "PLTE"
                let count = chunkLen / 3
                palette.reserveCapacity(count)
                for i in 0..<count {
                    let off = dataStart + i * 3
                    palette.append((bytes[off], bytes[off + 1], bytes[off + 2]))
                }
            } else if c0 == 0x74 && c1 == 0x52 && c2 == 0x4E && c3 == 0x53 {
                // "tRNS"
                paletteAlpha = Array(bytes[dataStart..<(dataStart + chunkLen)])
            } else if c0 == 0x49 && c1 == 0x44 && c2 == 0x41 && c3 == 0x54 {
                // "IDAT"
                idatBytes.append(contentsOf: bytes[dataStart..<(dataStart + chunkLen)])
            } else if c0 == 0x49 && c1 == 0x45 && c2 == 0x4E && c3 == 0x44 {
                // "IEND"
                break
            }

            pos = dataStart + chunkLen + 4
        }

        guard sawIHDR, !idatBytes.isEmpty else {
            throw ANAHostCaptureError.invalidPNG("Missing IHDR or IDAT chunks")
        }

        let channels: Int
        switch colorType {
        case 0: channels = 1 // Grayscale
        case 2: channels = 3 // RGB
        case 3: channels = 1 // Indexed palette
        case 4: channels = 2 // Grayscale + Alpha
        case 6: channels = 4 // RGBA
        default:
            throw ANAHostCaptureError.invalidPNG("Unsupported PNG color type \(colorType)")
        }
        guard bitDepth == 1 || bitDepth == 2 || bitDepth == 4 || bitDepth == 8 || bitDepth == 16 else {
            throw ANAHostCaptureError.invalidPNG("Unsupported PNG bit depth \(bitDepth)")
        }

        let raw = try inflateZlib(idatBytes)
        let bitsPerPixel = channels * bitDepth
        let filterBpp = max(1, (bitsPerPixel + 7) / 8)
        var rgba = [UInt8](repeating: 0xFF, count: width * height * 4)

        if interlaceMethod == 0 {
            let rowBytes = (width * bitsPerPixel + 7) / 8
            guard raw.count >= height * (rowBytes + 1) else {
                throw ANAHostCaptureError.invalidPNG("Inflated scanlines shorter than expected")
            }
            let unfiltered = try unfilterPass(
                raw: raw,
                startOffset: 0,
                passWidth: width,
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
            let xStarts = [0, 4, 0, 2, 0, 1, 0]
            let xSteps  = [8, 8, 4, 4, 2, 2, 1]
            let yStarts = [0, 0, 4, 0, 2, 0, 1]
            let ySteps  = [8, 8, 8, 4, 4, 2, 2]
            var offset = 0
            for pass in 0..<7 {
                let pw = (width - xStarts[pass] + xSteps[pass] - 1) / xSteps[pass]
                let ph = (height - yStarts[pass] + ySteps[pass] - 1) / ySteps[pass]
                guard pw > 0, ph > 0 else { continue }
                let rowBytes = (pw * bitsPerPixel + 7) / 8
                let unfiltered = try unfilterPass(
                    raw: raw,
                    startOffset: offset,
                    passWidth: pw,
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
                    xStart: xStarts[pass],
                    xStep: xSteps[pass],
                    yStart: yStarts[pass],
                    yStep: ySteps[pass]
                )
            }
        }

        do {
            return try ANARGBAImage(width: width, height: height, rgba: rgba)
        } catch {
            throw ANAHostCaptureError.invalidPNG("\(error)")
        }
    }

    // MARK: PNG Scanline Unfiltering (RFC 2083 §6)

    private static func unfilterPass(
        raw: [UInt8],
        startOffset: Int,
        passWidth: Int,
        passHeight: Int,
        rowBytes: Int,
        bpp: Int
    ) throws -> (bytes: [UInt8], nextOffset: Int) {
        let needed = passHeight * (rowBytes + 1)
        guard startOffset + needed <= raw.count else {
            throw ANAHostCaptureError.invalidPNG("Truncated filtered scanline data")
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
                throw ANAHostCaptureError.invalidPNG("Invalid PNG scanline filter type \(filterType)")
            }
            inPos += rowBytes
        }
        return (out, inPos)
    }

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
                    rgba[dst + 3] = 0xFF
                case (2, 16):
                    let s = srcRow + px * 6
                    rgba[dst] = unfiltered[s]
                    rgba[dst + 1] = unfiltered[s + 2]
                    rgba[dst + 2] = unfiltered[s + 4]
                    rgba[dst + 3] = 0xFF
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
                    rgba[dst] = g; rgba[dst + 1] = g; rgba[dst + 2] = g; rgba[dst + 3] = 0xFF
                case (0, 16):
                    let g = unfiltered[srcRow + px * 2]
                    rgba[dst] = g; rgba[dst + 1] = g; rgba[dst + 2] = g; rgba[dst + 3] = 0xFF
                case (0, 1), (0, 2), (0, 4):
                    let bitIdx = px * bitDepth
                    let byteVal = unfiltered[srcRow + (bitIdx >> 3)]
                    let shift = 8 - bitDepth - (bitIdx & 7)
                    let sample = Int((byteVal >> shift) & UInt8(maxSample))
                    let g = UInt8((sample * 255) / maxSample)
                    rgba[dst] = g; rgba[dst + 1] = g; rgba[dst + 2] = g; rgba[dst + 3] = 0xFF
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
                        throw ANAHostCaptureError.invalidPNG("Palette index \(idx) out of range (\(palette.count))")
                    }
                    let rgb = palette[idx]
                    rgba[dst] = rgb.0
                    rgba[dst + 1] = rgb.1
                    rgba[dst + 2] = rgb.2
                    rgba[dst + 3] = idx < paletteAlpha.count ? paletteAlpha[idx] : 0xFF
                default:
                    throw ANAHostCaptureError.invalidPNG("Unsupported colorType=\(colorType) bitDepth=\(bitDepth)")
                }
            }
        }
    }

    // MARK: Pure-Swift RFC 1950 Zlib + RFC 1951 DEFLATE Inflate

    private struct BitReader {
        let bytes: [UInt8]
        var bytePos: Int
        var bitBuf: UInt32 = 0
        var bitCount: Int = 0

        init(bytes: [UInt8], startOffset: Int) {
            self.bytes = bytes
            self.bytePos = startOffset
        }

        mutating func ensure(_ count: Int) throws {
            while bitCount < count {
                guard bytePos < bytes.count else {
                    throw ANAHostCaptureError.invalidPNG("Unexpected EOF in DEFLATE stream")
                }
                bitBuf |= UInt32(bytes[bytePos]) << UInt32(bitCount)
                bytePos += 1
                bitCount += 8
            }
        }

        mutating func readBits(_ count: Int) throws -> Int {
            guard count > 0 else { return 0 }
            try ensure(count)
            let mask = (UInt32(1) << UInt32(count)) - 1
            let val = Int(bitBuf & mask)
            bitBuf >>= UInt32(count)
            bitCount -= count
            return val
        }

        mutating func alignToByte() {
            let drop = bitCount & 7
            bitBuf >>= UInt32(drop)
            bitCount -= drop
        }

        mutating func readAlignedByte() throws -> UInt8 {
            if bitCount >= 8 {
                let b = UInt8(bitBuf & 0xFF)
                bitBuf >>= 8
                bitCount -= 8
                return b
            }
            guard bytePos < bytes.count else {
                throw ANAHostCaptureError.invalidPNG("Unexpected EOF in stored DEFLATE block")
            }
            let b = bytes[bytePos]
            bytePos += 1
            return b
        }
    }

    private struct HuffmanTree {
        var counts: [Int] // length 1...15
        var symbols: [Int]
        var maxBits: Int

        init(codeLengths: [Int]) throws {
            var cnt = [Int](repeating: 0, count: 16)
            var maxLen = 0
            for len in codeLengths {
                guard len >= 0 && len <= 15 else {
                    throw ANAHostCaptureError.invalidPNG("Invalid Huffman code length \(len)")
                }
                if len > 0 {
                    cnt[len] += 1
                    if len > maxLen { maxLen = len }
                }
            }
            var offsets = [Int](repeating: 0, count: 16)
            var total = 0
            for bits in 1...15 {
                offsets[bits] = total
                total += cnt[bits]
            }
            var syms = [Int](repeating: 0, count: total)
            for (sym, len) in codeLengths.enumerated() where len > 0 {
                syms[offsets[len]] = sym
                offsets[len] += 1
            }
            self.counts = cnt
            self.symbols = syms
            self.maxBits = maxLen
        }

        func decode(from reader: inout BitReader) throws -> Int {
            var code = 0
            var first = 0
            var index = 0
            for len in 1...max(1, maxBits) {
                code = (code << 1) | (try reader.readBits(1))
                let count = counts[len]
                if code - count < first {
                    return symbols[index + (code - first)]
                }
                index += count
                first = (first + count) << 1
            }
            throw ANAHostCaptureError.invalidPNG("Invalid Huffman code in DEFLATE stream")
        }
    }

    private static let fixedLiteralTree: HuffmanTree = {
        var lengths = [Int](repeating: 0, count: 288)
        for i in 0...143 { lengths[i] = 8 }
        for i in 144...255 { lengths[i] = 9 }
        for i in 256...279 { lengths[i] = 7 }
        for i in 280...287 { lengths[i] = 8 }
        return (try? HuffmanTree(codeLengths: lengths)) ?? HuffmanTreeFallback()
    }()

    private static let fixedDistanceTree: HuffmanTree = {
        let lengths = [Int](repeating: 5, count: 32)
        return (try? HuffmanTree(codeLengths: lengths)) ?? HuffmanTreeFallback()
    }()

    private static func HuffmanTreeFallback() -> HuffmanTree {
        // Unreachable for valid fixed tables; satisfies non-optional static initializer cleanly.
        try! HuffmanTree(codeLengths: [1])
    }

    private static let lengthBase = [
        3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31,
        35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258,
    ]
    private static let lengthExtra = [
        0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2,
        3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0,
    ]
    private static let distBase = [
        1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193,
        257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577,
    ]
    private static let distExtra = [
        0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6,
        7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13,
    ]
    private static let codeLenOrder = [
        16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15,
    ]

    private static func inflateZlib(_ zlibBytes: [UInt8]) throws -> [UInt8] {
        guard zlibBytes.count >= 6 else {
            throw ANAHostCaptureError.invalidPNG("Zlib stream too short")
        }
        let cmf = zlibBytes[0]
        let flg = zlibBytes[1]
        guard (cmf & 0x0F) == 8, ((Int(cmf) * 256 + Int(flg)) % 31) == 0 else {
            throw ANAHostCaptureError.invalidPNG("Invalid zlib header")
        }
        var startOffset = 2
        if (flg & 0x20) != 0 {
            startOffset += 4 // Preset dictionary ID
        }

        var reader = BitReader(bytes: zlibBytes, startOffset: startOffset)
        var out: [UInt8] = []
        out.reserveCapacity(zlibBytes.count * 4)

        var isFinal = false
        while !isFinal {
            isFinal = (try reader.readBits(1)) != 0
            let btype = try reader.readBits(2)
            switch btype {
            case 0: // Uncompressed stored block
                reader.alignToByte()
                let lo = Int(try reader.readAlignedByte())
                let hi = Int(try reader.readAlignedByte())
                let nlo = Int(try reader.readAlignedByte())
                let nhi = Int(try reader.readAlignedByte())
                let len = lo | (hi << 8)
                let nlen = nlo | (nhi << 8)
                guard (len ^ 0xFFFF) == nlen else {
                    throw ANAHostCaptureError.invalidPNG("Corrupt stored DEFLATE length")
                }
                for _ in 0..<len {
                    out.append(try reader.readAlignedByte())
                }

            case 1: // Fixed Huffman
                try inflateBlock(reader: &reader, litTree: fixedLiteralTree, distTree: fixedDistanceTree, into: &out)

            case 2: // Dynamic Huffman
                let hlit = (try reader.readBits(5)) + 257
                let hdist = (try reader.readBits(5)) + 1
                let hclen = (try reader.readBits(4)) + 4
                var codeLenLengths = [Int](repeating: 0, count: 19)
                for i in 0..<hclen {
                    codeLenLengths[codeLenOrder[i]] = try reader.readBits(3)
                }
                let codeLenTree = try HuffmanTree(codeLengths: codeLenLengths)
                var lengths = [Int](repeating: 0, count: hlit + hdist)
                var idx = 0
                while idx < lengths.count {
                    let sym = try codeLenTree.decode(from: &reader)
                    if sym < 16 {
                        lengths[idx] = sym
                        idx += 1
                    } else if sym == 16 {
                        guard idx > 0 else { throw ANAHostCaptureError.invalidPNG("Invalid repeat in dynamic Huffman") }
                        let rep = (try reader.readBits(2)) + 3
                        let prev = lengths[idx - 1]
                        for _ in 0..<rep {
                            guard idx < lengths.count else { break }
                            lengths[idx] = prev
                            idx += 1
                        }
                    } else if sym == 17 {
                        let rep = (try reader.readBits(3)) + 3
                        idx = min(lengths.count, idx + rep)
                    } else if sym == 18 {
                        let rep = (try reader.readBits(7)) + 11
                        idx = min(lengths.count, idx + rep)
                    } else {
                        throw ANAHostCaptureError.invalidPNG("Unexpected code length symbol \(sym)")
                    }
                }
                let litTree = try HuffmanTree(codeLengths: Array(lengths[0..<hlit]))
                let distTree = try HuffmanTree(codeLengths: Array(lengths[hlit..<(hlit + hdist)]))
                try inflateBlock(reader: &reader, litTree: litTree, distTree: distTree, into: &out)

            default:
                throw ANAHostCaptureError.invalidPNG("Invalid DEFLATE block type \(btype)")
            }
        }
        return out
    }

    private static func inflateBlock(
        reader: inout BitReader,
        litTree: HuffmanTree,
        distTree: HuffmanTree,
        into out: inout [UInt8]
    ) throws {
        while true {
            let sym = try litTree.decode(from: &reader)
            if sym < 256 {
                out.append(UInt8(sym))
            } else if sym == 256 {
                return
            } else {
                let lenIdx = sym - 257
                guard lenIdx >= 0 && lenIdx < lengthBase.count else {
                    throw ANAHostCaptureError.invalidPNG("Invalid DEFLATE length symbol \(sym)")
                }
                let length = lengthBase[lenIdx] + (try reader.readBits(lengthExtra[lenIdx]))
                let distSym = try distTree.decode(from: &reader)
                guard distSym >= 0 && distSym < distBase.count else {
                    throw ANAHostCaptureError.invalidPNG("Invalid DEFLATE distance symbol \(distSym)")
                }
                let distance = distBase[distSym] + (try reader.readBits(distExtra[distSym]))
                guard distance > 0 && distance <= out.count else {
                    throw ANAHostCaptureError.invalidPNG("Invalid DEFLATE back-reference distance \(distance)")
                }
                for _ in 0..<length {
                    out.append(out[out.count - distance])
                }
            }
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

// MARK: - Cross-Platform Host Display & Image Capture Source

/// Cross-platform capture source for ANA Share Screen supporting:
/// 1. Loading PNG image files headlessly on macOS, Linux, and WASI (`loadImageFile(at:)`).
/// 2. Capturing live host displays on macOS (`/usr/sbin/screencapture`) and Linux (Wayland `grim`
///    / X11 `import`) strictly off Swift's cooperative thread pool!
public enum ANAHostScreenCapture {
    #if !os(WASI)
    /// Dedicated non-cooperative queue so blocking subprocess capture never starves Swift concurrency.
    private static let captureQueue = DispatchQueue(
        label: "com.codebutler.aftertalk.ana.hostscreencapture",
        qos: .userInitiated
    )
    #endif

    /// Load and decode a PNG image file from disk into an `ANARGBAImage`.
    public static func loadImageFile(at path: String) throws -> ANARGBAImage {
        let data: Data
        do {
            data = try Data(contentsOf: URL(fileURLWithPath: path))
        } catch {
            throw ANAHostCaptureError.fileReadFailed("\(path): \(error.localizedDescription)")
        }
        return try ANAPNGDecoder.decode(data)
    }

    /// Decode raw PNG bytes (e.g., from MCP `image_base64` or embedded assets) into an `ANARGBAImage`.
    public static func decodePNG(_ data: Data) throws -> ANARGBAImage {
        try ANAPNGDecoder.decode(data)
    }

    /// Enumerate available host displays for Share Screen source pickers.
    public static func listDisplays() -> [ANAHostDisplay] {
        #if os(macOS)
        let mainID = CGMainDisplayID()
        let w = Int(CGDisplayPixelsWide(mainID))
        let h = Int(CGDisplayPixelsHigh(mainID))
        let label = (w > 0 && h > 0) ? "This Screen (\(w)×\(h))" : "This Screen"
        return [ANAHostDisplay(index: 1, name: label, width: w, height: h)]
        #elseif os(Linux)
        let env = ProcessInfo.processInfo.environment
        if env["WAYLAND_DISPLAY"] != nil {
            return [ANAHostDisplay(index: 1, name: "This Screen (Wayland)", width: 0, height: 0)]
        }
        if env["DISPLAY"] != nil {
            return [ANAHostDisplay(index: 1, name: "This Screen (X11)", width: 0, height: 0)]
        }
        return [ANAHostDisplay(index: 1, name: "This Screen", width: 0, height: 0)]
        #else
        return []
        #endif
    }

    /// Capture a single RGBA frame from the host display (`displayIndex` is 1-based; `1` = main display).
    ///
    /// Runs subprocess capture strictly on `captureQueue` (never blocking Swift's cooperative pool).
    public static func captureDisplay(displayIndex: Int = 1) async throws -> ANARGBAImage {
        #if os(macOS)
        if !CGPreflightScreenCaptureAccess() {
            throw ANAHostCaptureError.permissionDenied(
                "Grant Screen Recording access to AfterTalk (or your terminal) in System Settings > Privacy & Security > Screen Recording, or share a PNG image with --image."
            )
        }
        let clampedDisplay = max(1, displayIndex)
        let pngData: Data = try await withCheckedThrowingContinuation { cont in
            captureQueue.async {
                let tmpURL = FileManager.default.temporaryDirectory
                    .appendingPathComponent("aftertalk-ana-cap-\(UUID().uuidString).png")
                defer { try? FileManager.default.removeItem(at: tmpURL) }

                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                proc.arguments = ["-x", "-t", "png", "-D", "\(clampedDisplay)", tmpURL.path]
                let errPipe = Pipe()
                proc.standardError = errPipe
                proc.standardOutput = Pipe()

                do {
                    try proc.run()
                    proc.waitUntilExit()
                    guard proc.terminationStatus == 0 else {
                        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                        let errText = String(data: errData, encoding: .utf8)?
                            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        cont.resume(throwing: ANAHostCaptureError.captureFailed(
                            "screencapture exited \(proc.terminationStatus)\(errText.isEmpty ? "" : ": \(errText)")"
                        ))
                        return
                    }
                    let data = try Data(contentsOf: tmpURL)
                    guard !data.isEmpty else {
                        cont.resume(throwing: ANAHostCaptureError.permissionDenied(
                            "screencapture produced an empty image; verify Screen Recording permission."
                        ))
                        return
                    }
                    cont.resume(returning: data)
                } catch {
                    cont.resume(throwing: ANAHostCaptureError.captureFailed(error.localizedDescription))
                }
            }
        }
        return try ANAPNGDecoder.decode(pngData)

        #elseif os(Linux)
        let pngData: Data = try await withCheckedThrowingContinuation { cont in
            captureQueue.async {
                let env = ProcessInfo.processInfo.environment
                let candidateCommands: [(path: String, args: [String])]
                if env["WAYLAND_DISPLAY"] != nil {
                    candidateCommands = [
                        ("/usr/bin/grim", ["-t", "png", "-"]),
                        ("/usr/local/bin/grim", ["-t", "png", "-"]),
                    ]
                } else {
                    candidateCommands = [
                        ("/usr/bin/import", ["-window", "root", "png:-"]),
                        ("/usr/bin/grim", ["-t", "png", "-"]),
                    ]
                }

                for cmd in candidateCommands where FileManager.default.isExecutableFile(atPath: cmd.path) {
                    let proc = Process()
                    proc.executableURL = URL(fileURLWithPath: cmd.path)
                    proc.arguments = cmd.args
                    let outPipe = Pipe()
                    let errPipe = Pipe()
                    proc.standardOutput = outPipe
                    proc.standardError = errPipe
                    do {
                        try proc.run()
                        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
                        proc.waitUntilExit()
                        if proc.terminationStatus == 0 && !outData.isEmpty {
                            cont.resume(returning: outData)
                            return
                        }
                    } catch {
                        continue
                    }
                }
                cont.resume(throwing: ANAHostCaptureError.unsupportedPlatform(
                    "No Wayland (`grim`) or X11 (`import`) capture tool available; pass --image <png> for headless sharing."
                ))
            }
        }
        return try ANAPNGDecoder.decode(pngData)

        #else
        throw ANAHostCaptureError.unsupportedPlatform(
            "Host display capture is unavailable on WASI; pass a decoded ANARGBAImage or PNG buffer."
        )
        #endif
    }
}
