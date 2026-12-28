// DeflateCodec.swift
// ClassicMacArchives
//
// Pure-Swift, zero-dependency RFC 1951 DEFLATE Inflate and Deflate codec.
// Runs identically on macOS, Linux, and WebAssembly (WASI) under Swift 6.2 strict memory safety.

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif

/// Pure-Swift RFC 1951 DEFLATE compressor and decompressor for ZIP (method 8) payloads.
///
/// Implements the complete raw DEFLATE bitstream format specified in **RFC 1951**
/// (*DEFLATE Compressed Data Format Specification version 1.3*, May 1996):
/// - **Inflate (decompression)**: decodes all three valid block types defined in RFC 1951 §3.2.3:
///   - `BTYPE = 00` (§3.2.4): non-compressed stored blocks (`LEN` / `NLEN` complement check).
///   - `BTYPE = 01` (§3.2.6): fixed canonical Huffman tables.
///   - `BTYPE = 10` (§3.2.7): dynamic RLE-encoded canonical Huffman tables.
/// - **Deflate (compression)**: encodes raw streams using a 32 KiB sliding-window LZ77 3-byte
///   hash-chain matcher paired with RFC 1951 §3.2.6 fixed Huffman codes, automatically verifying
///   that compression improves size before callers choose Method 8 over Method 0 (Store).
///
/// Enforces a configurable `maxOutputBytes` decompression bomb guard on every literal and
/// LZ77 back-reference copy so malformed archives cannot exhaust host or browser memory.
public enum DeflateCodec {
    /// Default safety ceiling (128 MiB) for a single inflated entry to guard against zip bombs.
    public static let defaultMaxOutputBytes = 128 * 1024 * 1024

    // MARK: - RFC 1951 §3.2.5 Length & Distance Tables

    /// Base copy lengths for literal/length symbols `257...285` (RFC 1951 §3.2.5).
    private static let lengthBase: [Int] = [
        3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31,
        35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258,
    ]

    /// Extra bit widths paired with ``lengthBase`` for symbols `257...285` (RFC 1951 §3.2.5).
    private static let lengthExtraBits: [Int] = [
        0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2,
        3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0,
    ]

    /// Base backward distances for distance symbols `0...29` (RFC 1951 §3.2.5).
    private static let distBase: [Int] = [
        1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193,
        257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577,
    ]

    /// Extra bit widths paired with ``distBase`` for symbols `0...29` (RFC 1951 §3.2.5).
    private static let distExtraBits: [Int] = [
        0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6,
        7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13,
    ]

    /// Code-length alphabet permutation order for dynamic Huffman headers (RFC 1951 §3.2.7).
    private static let codeLengthOrder: [Int] = [
        16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15,
    ]

    /// Precomputed fixed literal/length canonical Huffman tree (RFC 1951 §3.2.6).
    private static let fixedLitLenTree: HuffmanTree = {
        var lengths = [Int](repeating: 0, count: 288)
        for i in 0...143 { lengths[i] = 8 }
        for i in 144...255 { lengths[i] = 9 }
        for i in 256...279 { lengths[i] = 7 }
        for i in 280...287 { lengths[i] = 8 }
        return try! HuffmanTree(codeLengths: lengths)
    }()

    /// Precomputed fixed 5-bit uniform distance Huffman tree (RFC 1951 §3.2.6).
    private static let fixedDistTree: HuffmanTree = {
        let lengths = [Int](repeating: 5, count: 32)
        return try! HuffmanTree(codeLengths: lengths)
    }()

    // MARK: - Public Inflate API (RFC 1951 §3.2)

    /// Inflate a raw RFC 1951 DEFLATE byte buffer into uncompressed `Data`.
    ///
    /// - Parameters:
    ///   - data: Raw DEFLATE bitstream (no zlib or gzip wrapper, as stored in ZIP Method 8).
    ///   - maxOutputBytes: Hard safety cap on decompressed bytes (default 128 MiB).
    /// - Returns: Decompressed uncompressed byte buffer.
    /// - Throws: ``ClassicMacArchiveError/corruptedStructure(_:)`` on malformed headers,
    ///   invalid Huffman codes, out-of-range back-references, or output-limit breaches.
    public static func inflateRaw(
        _ data: Data,
        maxOutputBytes: Int = defaultMaxOutputBytes
    ) throws -> Data {
        let bytes = [UInt8](data)
        var reader = BitReader(bytes: bytes)
        var output: [UInt8] = []
        output.reserveCapacity(min(bytes.count * 3, maxOutputBytes))

        while true {
            // RFC 1951 §3.2.3: 3-bit block header (1-bit BFINAL, 2-bit BTYPE).
            let isFinal = try reader.readBits(1)
            let blockType = try reader.readBits(2)

            switch blockType {
            case 0:
                // RFC 1951 §3.2.4: stored block aligns to byte boundary, then LEN and ~LEN.
                reader.alignToByte()
                let len = try reader.readUInt16LE()
                let nlen = try reader.readUInt16LE()
                guard len == ~nlen else {
                    throw ClassicMacArchiveError.corruptedStructure("DEFLATE stored block LEN/NLEN mismatch")
                }
                let count = Int(len)
                guard count <= maxOutputBytes - output.count else {
                    throw ClassicMacArchiveError.corruptedStructure("DEFLATE output exceeds \(maxOutputBytes)-byte safety limit")
                }
                let chunk = try reader.readBytes(count)
                output.append(contentsOf: chunk)

            case 1:
                // RFC 1951 §3.2.6: pre-defined fixed literal/length and distance Huffman tables.
                try decodeHuffmanBlock(
                    reader: &reader,
                    litLenTree: fixedLitLenTree,
                    distTree: fixedDistTree,
                    output: &output,
                    maxOutputBytes: maxOutputBytes
                )

            case 2:
                // RFC 1951 §3.2.7: block-local dynamic Huffman code tables encoded with RLE.
                let (litLenTree, distTree) = try readDynamicTrees(reader: &reader)
                try decodeHuffmanBlock(
                    reader: &reader,
                    litLenTree: litLenTree,
                    distTree: distTree,
                    output: &output,
                    maxOutputBytes: maxOutputBytes
                )

            default:
                // BTYPE = 11 is reserved / invalid per RFC 1951 §3.2.3.
                throw ClassicMacArchiveError.corruptedStructure("Invalid DEFLATE block type 3")
            }

            if isFinal != 0 {
                break
            }
        }

        return Data(output)
    }

    // MARK: - Public Deflate API (RFC 1951 §3.2.6 Fixed Huffman + LZ77 Hash Chains)

    /// Compress raw bytes into a standards-compliant raw RFC 1951 DEFLATE bitstream.
    ///
    /// Uses a 32 KiB sliding-window LZ77 3-byte hash-chain matcher (hash size 32,768 buckets,
    /// bounded probe depth 16 for deterministic linear-time performance) emitting a single
    /// `BFINAL=1`, `BTYPE=01` (Fixed Huffman) block per RFC 1951 §3.2.6.
    ///
    /// - Parameter data: Uncompressed payload bytes.
    /// - Returns: Raw RFC 1951 DEFLATE bitstream suitable for ZIP compression method `8`.
    public static func deflateRaw(_ data: Data) -> Data {
        let bytes = [UInt8](data)
        let count = bytes.count

        var writer = BitWriter()
        // RFC 1951 §3.2.3: BFINAL = 1 (1 bit), BTYPE = 01 (Fixed Huffman, 2 bits).
        writer.writeBits(1, count: 1)
        writer.writeBits(1, count: 2)

        guard count > 0 else {
            // Empty stream: emit end-of-block symbol 256 and pad to byte boundary.
            emitFixedLiteral(&writer, symbol: 256)
            writer.flushToByteBoundary()
            return Data(writer.bytes)
        }

        // 15-bit hash table over 3-byte sequences, plus 32 KiB circular chain buffer.
        let hashBits = 15
        let hashSize = 1 << hashBits
        let hashMask = hashSize - 1
        let windowSize = 32_768
        let windowMask = windowSize - 1
        let maxChainSteps = 16
        let goodMatchLen = 64

        var head = [Int](repeating: -1, count: hashSize)
        var prev = [Int](repeating: -1, count: windowSize)

        @inline(__always)
        func hash3(at pos: Int) -> Int {
            let b0 = Int(bytes[pos])
            let b1 = Int(bytes[pos + 1])
            let b2 = Int(bytes[pos + 2])
            return ((b0 << 10) ^ (b1 << 5) ^ b2) & hashMask
        }

        @inline(__always)
        func insertHash(at pos: Int) {
            guard pos + 2 < count else { return }
            let h = hash3(at: pos)
            prev[pos & windowMask] = head[h]
            head[h] = pos
        }

        var pos = 0
        while pos < count {
            var bestLen = 0
            var bestDist = 0

            if pos + 2 < count {
                let h = hash3(at: pos)
                var candidate = head[h]
                // Insert current position into the hash chain before walking older positions.
                prev[pos & windowMask] = candidate
                head[h] = pos

                let maxMatchLen = min(258, count - pos)
                var steps = 0
                while candidate >= 0 && steps < maxChainSteps {
                    let dist = pos - candidate
                    if dist <= 0 || dist > windowSize {
                        break
                    }
                    // Quick check on first 3 bytes and current best-end byte before full scan.
                    if bytes[candidate] == bytes[pos]
                        && bytes[candidate + 1] == bytes[pos + 1]
                        && bytes[candidate + 2] == bytes[pos + 2]
                        && (bestLen < 3 || (bestLen < maxMatchLen && bytes[candidate + bestLen] == bytes[pos + bestLen])) {
                        var len = 3
                        while len < maxMatchLen && bytes[candidate + len] == bytes[pos + len] {
                            len += 1
                        }
                        if len > bestLen {
                            bestLen = len
                            bestDist = dist
                            if bestLen >= goodMatchLen || bestLen == maxMatchLen {
                                break
                            }
                        }
                    }
                    let nextCandidate = prev[candidate & windowMask]
                    if nextCandidate >= candidate {
                        break
                    }
                    candidate = nextCandidate
                    steps += 1
                }
            }

            if bestLen >= 3 {
                emitFixedLengthDistance(&writer, length: bestLen, distance: bestDist)
                // Index intermediate positions covered by the match so subsequent matches stay strong.
                let advanceEnd = min(pos + bestLen, count - 2)
                if pos + 1 < advanceEnd {
                    for k in (pos + 1)..<advanceEnd {
                        insertHash(at: k)
                    }
                }
                pos += bestLen
            } else {
                emitFixedLiteral(&writer, symbol: Int(bytes[pos]))
                pos += 1
            }
        }

        // RFC 1951 §3.2.6: End-of-block symbol 256 (7-bit fixed code 0000000).
        emitFixedLiteral(&writer, symbol: 256)
        writer.flushToByteBoundary()
        return Data(writer.bytes)
    }

    // MARK: - Dynamic Huffman Decoding (RFC 1951 §3.2.7)

    /// Decode block-local dynamic literal/length and distance canonical Huffman trees.
    private static func readDynamicTrees(reader: inout BitReader) throws -> (HuffmanTree, HuffmanTree) {
        let hlit = try reader.readBits(5) + 257
        let hdist = try reader.readBits(5) + 1
        let hclen = try reader.readBits(4) + 4

        guard hlit <= 286, hdist <= 30 else {
            throw ClassicMacArchiveError.corruptedStructure("DEFLATE dynamic tree counts out of range")
        }

        var codeLenLengths = [Int](repeating: 0, count: 19)
        for i in 0..<hclen {
            codeLenLengths[codeLengthOrder[i]] = try reader.readBits(3)
        }
        let codeLenTree = try HuffmanTree(codeLengths: codeLenLengths)

        let totalCodes = hlit + hdist
        var lengths: [Int] = []
        lengths.reserveCapacity(totalCodes)

        while lengths.count < totalCodes {
            let sym = try codeLenTree.decode(reader: &reader)
            if sym < 16 {
                lengths.append(sym)
            } else if sym == 16 {
                // Copy previous code length 3–6 times (2 extra bits).
                guard let prev = lengths.last else {
                    throw ClassicMacArchiveError.corruptedStructure("DEFLATE code-length repeat with no previous symbol")
                }
                let repeatCount = try reader.readBits(2) + 3
                guard lengths.count + repeatCount <= totalCodes else {
                    throw ClassicMacArchiveError.corruptedStructure("DEFLATE dynamic code-length overflow")
                }
                for _ in 0..<repeatCount { lengths.append(prev) }
            } else if sym == 17 {
                // Repeat code length 0 for 3–10 times (3 extra bits).
                let repeatCount = try reader.readBits(3) + 3
                guard lengths.count + repeatCount <= totalCodes else {
                    throw ClassicMacArchiveError.corruptedStructure("DEFLATE dynamic zero-run overflow")
                }
                for _ in 0..<repeatCount { lengths.append(0) }
            } else if sym == 18 {
                // Repeat code length 0 for 11–138 times (7 extra bits).
                let repeatCount = try reader.readBits(7) + 11
                guard lengths.count + repeatCount <= totalCodes else {
                    throw ClassicMacArchiveError.corruptedStructure("DEFLATE dynamic long zero-run overflow")
                }
                for _ in 0..<repeatCount { lengths.append(0) }
            } else {
                throw ClassicMacArchiveError.corruptedStructure("Invalid DEFLATE code-length symbol \(sym)")
            }
        }

        let litLenTree = try HuffmanTree(codeLengths: Array(lengths[0..<hlit]))
        let distTree = try HuffmanTree(codeLengths: Array(lengths[hlit..<totalCodes]))
        return (litLenTree, distTree)
    }

    /// Decode literals and LZ77 `(length, distance)` pairs until end-of-block symbol `256`.
    private static func decodeHuffmanBlock(
        reader: inout BitReader,
        litLenTree: HuffmanTree,
        distTree: HuffmanTree,
        output: inout [UInt8],
        maxOutputBytes: Int
    ) throws {
        while true {
            let sym = try litLenTree.decode(reader: &reader)
            if sym < 256 {
                guard output.count < maxOutputBytes else {
                    throw ClassicMacArchiveError.corruptedStructure("DEFLATE output exceeds \(maxOutputBytes)-byte safety limit")
                }
                output.append(UInt8(sym))
            } else if sym == 256 {
                return
            } else {
                let lenIdx = sym - 257
                guard lenIdx >= 0 && lenIdx < lengthBase.count else {
                    throw ClassicMacArchiveError.corruptedStructure("Invalid DEFLATE length symbol \(sym)")
                }
                let length = lengthBase[lenIdx] + (try reader.readBits(lengthExtraBits[lenIdx]))

                let distSym = try distTree.decode(reader: &reader)
                guard distSym >= 0 && distSym < distBase.count else {
                    throw ClassicMacArchiveError.corruptedStructure("Invalid DEFLATE distance symbol \(distSym)")
                }
                let distance = distBase[distSym] + (try reader.readBits(distExtraBits[distSym]))

                guard distance > 0 && distance <= output.count else {
                    throw ClassicMacArchiveError.corruptedStructure("DEFLATE back-reference distance \(distance) exceeds output size \(output.count)")
                }
                guard length <= maxOutputBytes - output.count else {
                    throw ClassicMacArchiveError.corruptedStructure("DEFLATE output exceeds \(maxOutputBytes)-byte safety limit")
                }

                // Byte-by-byte copy preserves overlapping RLE matches (length > distance) per RFC 1951 §3.2.5.
                let copyStart = output.count - distance
                for i in 0..<length {
                    output.append(output[copyStart + i])
                }
            }
        }
    }

    // MARK: - Fixed Huffman Encoding Helpers (RFC 1951 §3.2.6)

    /// Emit a literal (`0...255`) or length/EOB (`256...285`) symbol using RFC 1951 §3.2.6 fixed codes.
    @inline(__always)
    private static func emitFixedLiteral(_ writer: inout BitWriter, symbol: Int) {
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

    /// Emit an LZ77 `(length, distance)` back-reference (`length` in `3...258`, `distance` in `1...32768`).
    private static func emitFixedLengthDistance(_ writer: inout BitWriter, length: Int, distance: Int) {
        var lenIdx = 28
        if length < 258 {
            for idx in 0..<28 {
                if length < lengthBase[idx + 1] {
                    lenIdx = idx
                    break
                }
            }
        }
        emitFixedLiteral(&writer, symbol: 257 + lenIdx)
        let lExtra = lengthExtraBits[lenIdx]
        if lExtra > 0 {
            writer.writeBits(UInt32(length - lengthBase[lenIdx]), count: lExtra)
        }

        // Fixed Huffman distance symbols 0..29 are 5-bit codes written MSB-first (RFC 1951 §3.2.6).
        var distIdx = 29
        for idx in 0..<29 {
            if distance < distBase[idx + 1] {
                distIdx = idx
                break
            }
        }
        writer.writeHuffmanCode(UInt32(distIdx), bitLength: 5)
        let dExtra = distExtraBits[distIdx]
        if dExtra > 0 {
            writer.writeBits(UInt32(distance - distBase[distIdx]), count: dExtra)
        }
    }

    // MARK: - Canonical Huffman Tree (RFC 1951 §3.2.2)

    /// Canonical Huffman prefix-code decoder constructed from bit-length arrays per RFC 1951 §3.2.2.
    private struct HuffmanTree: Sendable {
        let counts: [Int]
        let symbols: [Int]
        let maxBits: Int

        init(codeLengths: [Int]) throws {
            let maxLen = codeLengths.max() ?? 0
            guard maxLen <= 15 else {
                throw ClassicMacArchiveError.corruptedStructure("DEFLATE Huffman code length \(maxLen) exceeds 15 bits")
            }
            self.maxBits = maxLen

            var blCount = [Int](repeating: 0, count: 16)
            for len in codeLengths where len > 0 {
                blCount[len] += 1
            }

            var offsets = [Int](repeating: 0, count: 16)
            var total = 0
            for bits in 1...15 {
                offsets[bits] = total
                total += blCount[bits]
            }

            var syms = [Int](repeating: 0, count: total)
            for (symbol, len) in codeLengths.enumerated() where len > 0 {
                syms[offsets[len]] = symbol
                offsets[len] += 1
            }

            self.counts = blCount
            self.symbols = syms
        }

        /// Decode the next canonical Huffman symbol by reading bits MSB-first into prefix buckets.
        func decode(reader: inout BitReader) throws -> Int {
            var code = 0
            var first = 0
            var index = 0
            for len in 1...max(1, maxBits) {
                code |= try reader.readBits(1)
                let count = counts[len]
                if code - count < first {
                    return symbols[index + (code - first)]
                }
                index += count
                first = (first + count) << 1
                code <<= 1
            }
            throw ClassicMacArchiveError.corruptedStructure("Invalid DEFLATE Huffman code")
        }
    }

    // MARK: - Bitstream Readers & Writers (RFC 1951 §3.1.1)

    /// LSB-first bitstream reader per RFC 1951 §3.1.1.
    private struct BitReader {
        let bytes: [UInt8]
        var bytePos: Int = 0
        var bitBuf: UInt64 = 0
        var bitCount: Int = 0

        /// Read `count` LSB-first bits as an integer.
        mutating func readBits(_ count: Int) throws -> Int {
            guard count > 0 else { return 0 }
            while bitCount < count {
                guard bytePos < bytes.count else {
                    throw ClassicMacArchiveError.truncatedData("Unexpected end of DEFLATE bitstream")
                }
                bitBuf |= UInt64(bytes[bytePos]) << UInt64(bitCount)
                bytePos += 1
                bitCount += 8
            }
            let value = Int(bitBuf & ((UInt64(1) << UInt64(count)) - 1))
            bitBuf >>= UInt64(count)
            bitCount -= count
            return value
        }

        /// Discard remaining padding bits in the current partial byte (RFC 1951 §3.2.4).
        mutating func alignToByte() {
            let discard = bitCount & 7
            bitBuf >>= UInt64(discard)
            bitCount -= discard
        }

        /// Read a 16-bit little-endian unsigned integer (`LEN`/`NLEN`).
        mutating func readUInt16LE() throws -> UInt16 {
            let lo = try readBits(8)
            let hi = try readBits(8)
            return UInt16(lo | (hi << 8))
        }

        /// Read `count` byte-aligned raw bytes.
        mutating func readBytes(_ count: Int) throws -> [UInt8] {
            alignToByte()
            var out: [UInt8] = []
            out.reserveCapacity(count)
            var remaining = count
            while bitCount >= 8 && remaining > 0 {
                out.append(UInt8(bitBuf & 0xFF))
                bitBuf >>= 8
                bitCount -= 8
                remaining -= 1
            }
            guard bytePos + remaining <= bytes.count else {
                throw ClassicMacArchiveError.truncatedData("Unexpected end of DEFLATE stored block")
            }
            if remaining > 0 {
                out.append(contentsOf: bytes[bytePos..<(bytePos + remaining)])
                bytePos += remaining
            }
            return out
        }
    }

    /// LSB-first bitstream writer per RFC 1951 §3.1.1.
    private struct BitWriter {
        var bytes: [UInt8] = []
        private var bitBuf: UInt64 = 0
        private var bitCount: Int = 0

        /// Append `count` LSB-first bits (block headers and LZ77 extra bits).
        mutating func writeBits(_ value: UInt32, count: Int) {
            bitBuf |= UInt64(value) << UInt64(bitCount)
            bitCount += count
            while bitCount >= 8 {
                bytes.append(UInt8(bitBuf & 0xFF))
                bitBuf >>= 8
                bitCount -= 8
            }
        }

        /// Append a canonical Huffman code MSB-first into the LSB-first bitstream (RFC 1951 §3.1.1).
        mutating func writeHuffmanCode(_ code: UInt32, bitLength: Int) {
            var reversed: UInt32 = 0
            for bit in 0..<bitLength {
                if ((code >> (bitLength - 1 - bit)) & 1) != 0 {
                    reversed |= (1 << bit)
                }
            }
            writeBits(reversed, count: bitLength)
        }

        /// Flush remaining buffered bits as a zero-padded trailing byte.
        mutating func flushToByteBoundary() {
            if bitCount > 0 {
                bytes.append(UInt8(bitBuf & 0xFF))
                bitBuf = 0
                bitCount = 0
            }
        }
    }
}
