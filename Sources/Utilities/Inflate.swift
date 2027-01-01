// Inflate.swift
// Utilities
//
// Pure-Swift decompression of DEFLATE data (RFC 1951), the same on macOS, Linux and WebAssembly.

/// Decompressor for raw DEFLATE streams (RFC 1951), as found inside ZIP, gzip, zlib and PNG.
///
/// It reads all three block types of RFC 1951 §3.2.3: stored (§3.2.4), fixed Huffman codes (§3.2.6)
/// and dynamic Huffman codes (§3.2.7). Callers handle the surrounding format and its checksum.
public enum Inflate {
    /// Why a stream could not be decompressed.
    public enum Failure: Error, Equatable, Sendable {
        /// The stream breaks a rule of RFC 1951, or ends too early.
        case corrupted(String)
        /// The output would exceed the caller's limit.
        case outputLimitExceeded
    }

    /// Inflate the raw DEFLATE stream that begins at `startOffset`.
    ///
    /// - Parameters:
    ///   - maxOutputBytes: DEFLATE can expand about 1000:1, so every caller must set a limit.
    ///   - stopsAtLimit: Stop without an error once `maxOutputBytes` bytes exist, for a caller that
    ///     knows the exact size and ignores surplus data. The output may then exceed the limit by
    ///     less than one maximum-length match (258 bytes, RFC 1951 §3.2.5).
    /// - Returns: The output, and the number of input bytes used, rounded up to a whole byte. A
    ///   gzip trailer (RFC 1952 §2.3.1) starts there. Not meaningful after an early stop.
    public static func raw(
        _ bytes: [UInt8],
        startOffset: Int = 0,
        maxOutputBytes: Int,
        stopsAtLimit: Bool = false
    ) throws -> (output: [UInt8], bytesConsumed: Int) {
        var reader = BitReader(bytes: bytes, startOffset: startOffset)
        var output: [UInt8] = []
        output.reserveCapacity(min(max(0, bytes.count - startOffset) * 3, maxOutputBytes))

        while !(stopsAtLimit && output.count >= maxOutputBytes) {
            // Blocks can be empty, so the limit for the output alone does not end a stream of them.
            try WorkLimit.check()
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
                    throw Failure.corrupted("stored block length does not match its complement")
                }
                var count = Int(len)
                if count > maxOutputBytes - output.count {
                    guard stopsAtLimit else { throw Failure.outputLimitExceeded }
                    count = maxOutputBytes - output.count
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
                    maxOutputBytes: maxOutputBytes,
                    stopsAtLimit: stopsAtLimit
                )

            case 2:
                // RFC 1951 §3.2.7: block-local dynamic Huffman code tables encoded with RLE.
                let (litLenTree, distTree) = try readDynamicTrees(reader: &reader)
                try decodeHuffmanBlock(
                    reader: &reader,
                    litLenTree: litLenTree,
                    distTree: distTree,
                    output: &output,
                    maxOutputBytes: maxOutputBytes,
                    stopsAtLimit: stopsAtLimit
                )

            default:
                // BTYPE = 11 is reserved / invalid per RFC 1951 §3.2.3.
                throw Failure.corrupted("invalid block type 3")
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
    public static let lengthBase: [Int] = [
        3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31,
        35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258
    ]
    /// Extra bit widths paired with ``lengthBase`` (RFC 1951 §3.2.5).
    public static let lengthExtraBits: [Int] = [
        0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2,
        3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0
    ]
    /// Base backward distances for distance symbols 0...29 (RFC 1951 §3.2.5).
    public static let distanceBase: [Int] = [
        1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193,
        257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577
    ]
    /// Extra bit widths paired with ``distanceBase`` (RFC 1951 §3.2.5).
    public static let distanceExtraBits: [Int] = [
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
        // There are 286 literal/length codes and 30 distance codes; 5 bits could ask for more.
        guard hlit <= 286, hdist <= 30 else { throw Failure.corrupted("too many codes") }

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
                guard let prev = lengths.last else { throw Failure.corrupted("repeat without a previous code length") }
                let repeatCount = try reader.readBits(2) + 3
                guard lengths.count + repeatCount <= totalCodes else {
                    throw Failure.corrupted("too many code lengths")
                }
                for _ in 0..<repeatCount { lengths.append(prev) }
            } else if sym == 17 {
                let repeatCount = try reader.readBits(3) + 3
                guard lengths.count + repeatCount <= totalCodes else {
                    throw Failure.corrupted("too many code lengths")
                }
                for _ in 0..<repeatCount { lengths.append(0) }
            } else if sym == 18 {
                let repeatCount = try reader.readBits(7) + 11
                guard lengths.count + repeatCount <= totalCodes else {
                    throw Failure.corrupted("too many code lengths")
                }
                for _ in 0..<repeatCount { lengths.append(0) }
            } else {
                throw Failure.corrupted("invalid code-length symbol \(sym)")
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
        maxOutputBytes: Int,
        stopsAtLimit: Bool
    ) throws {
        while !(stopsAtLimit && output.count >= maxOutputBytes) {
            let sym = try litLenTree.decode(reader: &reader)
            if sym < 256 {
                guard output.count < maxOutputBytes else {
                    throw Failure.outputLimitExceeded
                }
                output.append(UInt8(sym))
            } else if sym == 256 {
                return
            } else {
                let lenIdx = sym - 257
                guard lenIdx >= 0 && lenIdx < lengthBase.count else {
                    throw Failure.corrupted("invalid length symbol \(sym)")
                }
                let length = lengthBase[lenIdx] + (try reader.readBits(lengthExtraBits[lenIdx]))

                let distSym = try distTree.decode(reader: &reader)
                guard distSym >= 0 && distSym < distanceBase.count else {
                    throw Failure.corrupted("invalid distance symbol \(distSym)")
                }
                let distance = distanceBase[distSym] + (try reader.readBits(distanceExtraBits[distSym]))

                guard distance > 0 && distance <= output.count else {
                    throw Failure.corrupted("distance \(distance) reaches before the start of the output")
                }
                guard stopsAtLimit || length <= maxOutputBytes - output.count else {
                    throw Failure.outputLimitExceeded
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
            if maxLen > 15 { throw Failure.corrupted("code length \(maxLen) is over 15 bits") }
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
            throw Failure.corrupted("invalid Huffman code")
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
                    throw Failure.corrupted("unexpected end of data")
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
                throw Failure.corrupted("unexpected end of data")
            }
            if remaining > 0 {
                out.append(contentsOf: bytes[bytePos..<(bytePos + remaining)])
                bytePos += remaining
            }
            return out
        }
    }
}
