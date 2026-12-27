// HTTPDecompressor.swift
// RetroProxy
//
// Zero-dependency pure-Swift decompressor implementing:
// - RFC 1951 (DEFLATE Compressed Data Format Specification v1.3)
// - RFC 1950 (ZLIB Compressed Data Format Specification v3.3)
// - RFC 1952 (GZIP File Format Specification v4.3, including concatenated multi-member streams)
//
// Runs identically on macOS, Linux, and WebAssembly (WASI) with no C zlib modulemap
// dependencies, ensuring Classic Mac browsers (which do not support HTTP compression)
// always receive uncompressed response bodies.

public import Foundation

/// Errors thrown by ``HTTPDecompressor`` when inflating gzip, zlib, or raw DEFLATE
/// HTTP response bodies (RFC 9110 §8.4).
public enum HTTPDecompressionError: Error, LocalizedError, Equatable, Sendable {
    /// Gzip (RFC 1952 §2.3) or zlib (RFC 1950 §2.2) framing header was truncated or invalid.
    case invalidHeader
    /// Encountered an unsupported `Content-Encoding` token (e.g. `br` or `zstd`).
    case unsupportedEncoding(String)
    /// Malformed DEFLATE block header, invalid Huffman code, or out-of-range LZ77 back-reference (RFC 1951 §3.2).
    case corruptedStream
    /// Inflated byte count exceeded the configured decompression bomb guard (`maxOutputBytes`).
    case outputLimitExceeded

    public var errorDescription: String? {
        switch self {
        case .invalidHeader: return "Invalid compressed stream header"
        case .unsupportedEncoding(let enc): return "Unsupported Content-Encoding: \(enc)"
        case .corruptedStream: return "Corrupted DEFLATE compressed data"
        case .outputLimitExceeded: return "Decompressed body exceeds safety limit"
        }
    }
}

/// Pure-Swift HTTP `Content-Encoding` decompressor (RFC 9110 §8.4) supporting `gzip`,
/// `x-gzip`, `deflate` (both RFC 1950 zlib-wrapped and raw RFC 1951 DEFLATE), and
/// `identity`.
public enum HTTPDecompressor {
    /// Default safety ceiling (64 MiB) preventing zip-bomb memory exhaustion.
    public static let defaultMaxOutputBytes = 64 * 1024 * 1024

    /// Decompresses `data` according to an HTTP `Content-Encoding` header value
    /// (RFC 9110 §8.4). When multiple comma-separated encodings are listed, they are
    /// undone in reverse application order per RFC 9110 §8.4.
    public static func decompress(
        _ data: Data,
        contentEncoding: String?,
        maxOutputBytes: Int = defaultMaxOutputBytes
    ) throws -> Data {
        guard let rawEncoding = contentEncoding?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawEncoding.isEmpty else {
            return data
        }

        let encodings = rawEncoding
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty && $0 != "identity" }

        guard !encodings.isEmpty else { return data }

        // RFC 9110 §8.4: unwind stacked content-codings from last-applied to first-applied.
        var current = data
        for encoding in encodings.reversed() {
            switch encoding {
            case "gzip", "x-gzip":
                current = try gunzip(current, maxOutputBytes: maxOutputBytes)
            case "deflate":
                current = try inflateZlibOrRaw(current, maxOutputBytes: maxOutputBytes)
            default:
                throw HTTPDecompressionError.unsupportedEncoding(encoding)
            }
        }
        return current
    }

    /// Decompresses a single or concatenated multi-member RFC 1952 gzip stream.
    ///
    /// Per RFC 1952 §2.2, a gzip file/stream consists of a series of one or more
    /// concatenated members ("multiple members appear one after the other"). Each member
    /// has a 10-byte fixed header (`ID1=0x1F`, `ID2=0x8B`, `CM=0x08` DEFLATE, `FLG`,
    /// `MTIME`, `XFL`, `OS`), optional `FEXTRA`/`FNAME`/`FCOMMENT`/`FHCRC` fields
    /// (RFC 1952 §2.3.1), a DEFLATE payload, and an 8-byte `CRC32` + `ISIZE` trailer.
    /// The combined `maxOutputBytes` safety limit is enforced across all members.
    public static func gunzip(_ data: Data, maxOutputBytes: Int = defaultMaxOutputBytes) throws -> Data {
        let bytes = [UInt8](data)
        guard bytes.count >= 18 else { throw HTTPDecompressionError.invalidHeader }

        var offset = 0
        var combined: [UInt8] = []

        while offset < bytes.count {
            // Minimum valid gzip member: 10-byte header + 8-byte CRC32/ISIZE trailer.
            guard bytes.count - offset >= 18 else { throw HTTPDecompressionError.invalidHeader }
            // RFC 1952 §2.3.1: ID1 = 0x1F, ID2 = 0x8B, CM = 8 (DEFLATE).
            guard bytes[offset] == 0x1F, bytes[offset + 1] == 0x8B, bytes[offset + 2] == 0x08 else {
                throw HTTPDecompressionError.invalidHeader
            }
            let flags = bytes[offset + 3]
            offset += 10

            // Bit 2 (0x04): FEXTRA — 2-byte little-endian XLEN followed by XLEN extra bytes.
            if (flags & 0x04) != 0 {
                guard offset + 2 <= bytes.count else { throw HTTPDecompressionError.invalidHeader }
                let xlen = Int(bytes[offset]) | (Int(bytes[offset + 1]) << 8)
                guard xlen <= bytes.count - (offset + 2) else { throw HTTPDecompressionError.invalidHeader }
                offset += 2 + xlen
            }
            // Bit 3 (0x08): FNAME — NUL-terminated original filename (ISO-8859-1).
            if (flags & 0x08) != 0 {
                while offset < bytes.count && bytes[offset] != 0 { offset += 1 }
                guard offset < bytes.count else { throw HTTPDecompressionError.invalidHeader }
                offset += 1
            }
            // Bit 4 (0x10): FCOMMENT — NUL-terminated file comment.
            if (flags & 0x10) != 0 {
                while offset < bytes.count && bytes[offset] != 0 { offset += 1 }
                guard offset < bytes.count else { throw HTTPDecompressionError.invalidHeader }
                offset += 1
            }
            // Bit 1 (0x02): FHCRC — 2-byte CRC16 of the gzip header.
            if (flags & 0x02) != 0 {
                guard offset + 2 <= bytes.count else { throw HTTPDecompressionError.invalidHeader }
                offset += 2
            }

            // Ensure at least 8 trailer bytes remain after the compressed payload.
            guard offset <= bytes.count - 8 else {
                throw HTTPDecompressionError.invalidHeader
            }

            let remainingBudget = maxOutputBytes - combined.count
            let (memberOutput, consumed) = try inflateRawWithConsumed(
                bytes,
                startOffset: offset,
                maxOutputBytes: remainingBudget
            )
            combined.append(contentsOf: memberOutput)

            // Advance past the DEFLATE bitstream and the 8-byte RFC 1952 CRC32 + ISIZE trailer.
            let afterMember = offset + consumed + 8
            guard afterMember <= bytes.count else {
                throw HTTPDecompressionError.invalidHeader
            }
            offset = afterMember
        }

        return Data(combined)
    }

    /// Decompresses an HTTP `Content-Encoding: deflate` payload.
    ///
    /// Per RFC 9110 §8.4.2, `deflate` specifies a zlib-wrapped stream (RFC 1950 §2.2),
    /// yet many legacy HTTP servers erroneously emit raw RFC 1951 DEFLATE without the
    /// 2-byte zlib header (`CMF`/`FLG`). This decoder validates the RFC 1950 header
    /// check (`(CMF*256 + FLG) % 31 == 0`) first and seamlessly falls back to raw
    /// DEFLATE if absent.
    public static func inflateZlibOrRaw(_ data: Data, maxOutputBytes: Int = defaultMaxOutputBytes) throws -> Data {
        let bytes = [UInt8](data)
        guard !bytes.isEmpty else { return Data() }

        // RFC 1950 §2.2: 2-byte CMF/FLG header + 4-byte Adler-32 trailer minimum = 6 bytes.
        if bytes.count >= 6 {
            let cmf = bytes[0]
            let flg = bytes[1]
            let isDeflate = (cmf & 0x0F) == 8
            let headerCheck = (UInt16(cmf) * 256 + UInt16(flg)) % 31 == 0
            if isDeflate && headerCheck {
                // Bit 5 (0x20): FDICT indicates a 4-byte preset dictionary ID after FLG.
                let hasDict = (flg & 0x20) != 0
                let startOffset = hasDict ? 6 : 2
                if startOffset < bytes.count {
                    if let (out, _) = try? inflateRawWithConsumed(bytes, startOffset: startOffset, maxOutputBytes: maxOutputBytes) {
                        return Data(out)
                    }
                }
            }
        }
        // Fallback: raw RFC 1951 DEFLATE stream without zlib wrapper.
        let inflated = try inflateRaw(bytes, maxOutputBytes: maxOutputBytes)
        return Data(inflated)
    }

    // MARK: - Pure-Swift RFC 1951 DEFLATE Inflater

    /// Inflates a raw RFC 1951 DEFLATE bitstream supporting all three valid block types:
    /// - `BTYPE = 00` (RFC 1951 §3.2.4): non-compressed stored block (`LEN` / `NLEN` complemented check).
    /// - `BTYPE = 01` (RFC 1951 §3.2.6): compressed with fixed Huffman codes.
    /// - `BTYPE = 10` (RFC 1951 §3.2.7): compressed with dynamic Huffman codes.
    public static func inflateRaw(_ bytes: [UInt8], maxOutputBytes: Int = defaultMaxOutputBytes) throws -> [UInt8] {
        try inflateRawWithConsumed(bytes, startOffset: 0, maxOutputBytes: maxOutputBytes).output
    }

    /// Inflates a raw RFC 1951 DEFLATE stream beginning at `startOffset` and returns both
    /// the inflated bytes and the exact byte count consumed (byte-aligned after `BFINAL`),
    /// enabling concatenated multi-member gzip framing per RFC 1952 §2.2.
    public static func inflateRawWithConsumed(
        _ bytes: [UInt8],
        startOffset: Int = 0,
        maxOutputBytes: Int = defaultMaxOutputBytes
    ) throws -> (output: [UInt8], bytesConsumed: Int) {
        var reader = BitReader(bytes: bytes, startOffset: startOffset)
        var output: [UInt8] = []
        output.reserveCapacity(min(max(0, bytes.count - startOffset) * 3, maxOutputBytes))

        while true {
            // RFC 1951 §3.2.3: 3-bit block header (1-bit BFINAL, 2-bit BTYPE).
            let isFinal = try reader.readBits(1)
            let blockType = try reader.readBits(2)

            switch blockType {
            case 0:
                // RFC 1951 §3.2.4: stored block aligns to byte boundary, then reads LEN and ~LEN.
                reader.alignToByte()
                let len = try reader.readUInt16LE()
                let nlen = try reader.readUInt16LE()
                guard len == ~nlen else {
                    throw HTTPDecompressionError.corruptedStream
                }
                let count = Int(len)
                guard count <= maxOutputBytes - output.count else {
                    throw HTTPDecompressionError.outputLimitExceeded
                }
                let chunk = try reader.readBytes(count)
                output.append(contentsOf: chunk)

            case 1:
                // RFC 1951 §3.2.6: pre-defined fixed literal/length and distance Huffman tables.
                try decodeHuffmanBlock(
                    reader: &reader,
                    litLenTree: Self.fixedLitLenTree,
                    distTree: Self.fixedDistTree,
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
                throw HTTPDecompressionError.corruptedStream
            }

            if isFinal != 0 {
                break
            }
        }

        // Discard remaining padding bits in the final byte so the consumed byte count points
        // directly at the start of the gzip CRC32/ISIZE trailer (RFC 1952 §2.3.1).
        reader.alignToByte()
        let consumed = reader.bytesConsumed(from: startOffset)
        return (output, consumed)
    }

    // MARK: - RFC 1951 Tables & Huffman Tree

    /// Base copy lengths for literal/length symbols 257...285 (RFC 1951 §3.2.5).
    private static let lengthBase: [Int] = [
        3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31,
        35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258
    ]
    /// Extra bit widths paired with ``lengthBase`` (RFC 1951 §3.2.5).
    private static let lengthExtraBits: [Int] = [
        0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2,
        3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0
    ]
    /// Base backward distances for distance symbols 0...29 (RFC 1951 §3.2.5).
    private static let distBase: [Int] = [
        1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193,
        257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577
    ]
    /// Extra bit widths paired with ``distBase`` (RFC 1951 §3.2.5).
    private static let distExtraBits: [Int] = [
        0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6,
        7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13
    ]
    /// Permutation order of the 19 code-length alphabet symbols (RFC 1951 §3.2.7).
    private static let codeLengthOrder: [Int] = [
        16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15
    ]

    /// Fixed literal/length canonical Huffman tree (RFC 1951 §3.2.6).
    private static let fixedLitLenTree: HuffmanTree = {
        var lengths = [Int](repeating: 0, count: 288)
        for i in 0...143 { lengths[i] = 8 }
        for i in 144...255 { lengths[i] = 9 }
        for i in 256...279 { lengths[i] = 7 }
        for i in 280...287 { lengths[i] = 8 }
        return try! HuffmanTree(codeLengths: lengths)
    }()

    /// Fixed 5-bit uniform distance Huffman tree (RFC 1951 §3.2.6).
    private static let fixedDistTree: HuffmanTree = {
        let lengths = [Int](repeating: 5, count: 32)
        return try! HuffmanTree(codeLengths: lengths)
    }()

    /// Decodes the dynamic literal/length and distance Huffman trees per RFC 1951 §3.2.7.
    private static func readDynamicTrees(reader: inout BitReader) throws -> (HuffmanTree, HuffmanTree) {
        let hlit = try reader.readBits(5) + 257
        let hdist = try reader.readBits(5) + 1
        let hclen = try reader.readBits(4) + 4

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
                guard let prev = lengths.last else { throw HTTPDecompressionError.corruptedStream }
                let repeatCount = try reader.readBits(2) + 3
                guard lengths.count + repeatCount <= totalCodes else {
                    throw HTTPDecompressionError.corruptedStream
                }
                for _ in 0..<repeatCount { lengths.append(prev) }
            } else if sym == 17 {
                let repeatCount = try reader.readBits(3) + 3
                guard lengths.count + repeatCount <= totalCodes else {
                    throw HTTPDecompressionError.corruptedStream
                }
                for _ in 0..<repeatCount { lengths.append(0) }
            } else if sym == 18 {
                let repeatCount = try reader.readBits(7) + 11
                guard lengths.count + repeatCount <= totalCodes else {
                    throw HTTPDecompressionError.corruptedStream
                }
                for _ in 0..<repeatCount { lengths.append(0) }
            } else {
                throw HTTPDecompressionError.corruptedStream
            }
        }

        let litLenTree = try HuffmanTree(codeLengths: Array(lengths[0..<hlit]))
        let distTree = try HuffmanTree(codeLengths: Array(lengths[hlit..<totalCodes]))
        return (litLenTree, distTree)
    }

    /// Decodes literal bytes and LZ77 `(length, distance)` back-references until
    /// end-of-block symbol `256` (RFC 1951 §3.2.5).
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
                    throw HTTPDecompressionError.outputLimitExceeded
                }
                output.append(UInt8(sym))
            } else if sym == 256 {
                return
            } else {
                let lenIdx = sym - 257
                guard lenIdx >= 0 && lenIdx < lengthBase.count else {
                    throw HTTPDecompressionError.corruptedStream
                }
                let length = lengthBase[lenIdx] + (try reader.readBits(lengthExtraBits[lenIdx]))

                let distSym = try distTree.decode(reader: &reader)
                guard distSym >= 0 && distSym < distBase.count else {
                    throw HTTPDecompressionError.corruptedStream
                }
                let distance = distBase[distSym] + (try reader.readBits(distExtraBits[distSym]))

                guard distance > 0 && distance <= output.count else {
                    throw HTTPDecompressionError.corruptedStream
                }
                guard length <= maxOutputBytes - output.count else {
                    throw HTTPDecompressionError.outputLimitExceeded
                }

                // Byte-by-byte copy handles overlapping LZ77 runs (`length > distance`) per RFC 1951 §3.2.5.
                let copyStart = output.count - distance
                for i in 0..<length {
                    output.append(output[copyStart + i])
                }
            }
        }
    }

    // MARK: - Canonical Huffman Tree

    /// Canonical Huffman prefix-code decoder constructed from bit-length arrays per
    /// RFC 1951 §3.2.2.
    private struct HuffmanTree: Sendable {
        let counts: [Int]
        let symbols: [Int]
        let maxBits: Int

        init(codeLengths: [Int]) throws {
            let maxLen = codeLengths.max() ?? 0
            if maxLen > 15 { throw HTTPDecompressionError.corruptedStream }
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

        /// Reads bits MSB-first into a canonical prefix code until a bucket match is found.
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
            throw HTTPDecompressionError.corruptedStream
        }
    }

    // MARK: - LSB-first Bit Reader

    /// LSB-first bitstream reader per RFC 1951 §3.1.1 with exact byte-offset accounting
    /// for multi-member gzip framing.
    private struct BitReader {
        let bytes: [UInt8]
        var bytePos: Int
        var bitBuf: UInt64 = 0
        var bitCount: Int = 0

        init(bytes: [UInt8], startOffset: Int = 0) {
            self.bytes = bytes
            self.bytePos = startOffset
        }

        /// Reads `count` bits (LSB-first) as an unsigned integer.
        mutating func readBits(_ count: Int) throws -> Int {
            guard count > 0 else { return 0 }
            while bitCount < count {
                guard bytePos < bytes.count else {
                    throw HTTPDecompressionError.corruptedStream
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

        /// Discards remaining padding bits in the current partial byte (RFC 1951 §3.2.4).
        mutating func alignToByte() {
            let discard = bitCount & 7
            bitBuf >>= UInt64(discard)
            bitCount -= discard
        }

        /// Returns the exact number of input bytes consumed from `startOffset` (accounting
        /// for any unread whole bytes still buffered in `bitBuf`).
        func bytesConsumed(from startOffset: Int) -> Int {
            let unreadBufferedBytes = bitCount / 8
            return (bytePos - unreadBufferedBytes) - startOffset
        }

        /// Reads a 16-bit unsigned little-endian integer (used for stored block `LEN`/`NLEN`).
        mutating func readUInt16LE() throws -> UInt16 {
            let lo = try readBits(8)
            let hi = try readBits(8)
            return UInt16(lo | (hi << 8))
        }

        /// Reads `count` byte-aligned raw bytes directly into a slice.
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
                throw HTTPDecompressionError.corruptedStream
            }
            if remaining > 0 {
                out.append(contentsOf: bytes[bytePos..<(bytePos + remaining)])
                bytePos += remaining
            }
            return out
        }
    }
}
