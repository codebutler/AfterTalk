// HTTPDecompressor.swift
// RetroProxy
//
// Pure-Swift RFC 1951 (DEFLATE), RFC 1950 (zlib), and RFC 1952 (gzip) decompressor.
// Works identically on macOS, Linux, and WebAssembly with zero C dependencies so
// vintage Mac browsers always receive uncompressed HTTP response bodies.

import Foundation

public enum HTTPDecompressionError: Error, LocalizedError, Equatable, Sendable {
    case invalidHeader
    case unsupportedEncoding(String)
    case corruptedStream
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

public enum HTTPDecompressor {
    public static let defaultMaxOutputBytes = 64 * 1024 * 1024

    /// Decompresses an HTTP body according to its `Content-Encoding` header value.
    /// Supports `identity`, `gzip` / `x-gzip`, and `deflate` (zlib or raw DEFLATE).
    public static func decompress(
        _ data: Data,
        contentEncoding: String?,
        maxOutputBytes: Int = defaultMaxOutputBytes
    ) throws -> Data {
        guard let rawEncoding = contentEncoding?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawEncoding.isEmpty else {
            return data
        }

        // Content-Encoding can be comma-separated; reverse order to undo encodings.
        let encodings = rawEncoding
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty && $0 != "identity" }

        guard !encodings.isEmpty else { return data }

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

    /// Decompresses an RFC 1952 gzip stream.
    public static func gunzip(_ data: Data, maxOutputBytes: Int = defaultMaxOutputBytes) throws -> Data {
        let bytes = [UInt8](data)
        guard bytes.count >= 18 else { throw HTTPDecompressionError.invalidHeader }
        guard bytes[0] == 0x1F, bytes[1] == 0x8B, bytes[2] == 0x08 else {
            throw HTTPDecompressionError.invalidHeader
        }
        let flags = bytes[3]
        var offset = 10

        // FEXTRA
        if (flags & 0x04) != 0 {
            guard offset + 2 <= bytes.count else { throw HTTPDecompressionError.invalidHeader }
            let xlen = Int(bytes[offset]) | (Int(bytes[offset + 1]) << 8)
            offset += 2 + xlen
        }
        // FNAME (null-terminated)
        if (flags & 0x08) != 0 {
            while offset < bytes.count && bytes[offset] != 0 { offset += 1 }
            offset += 1
        }
        // FCOMMENT (null-terminated)
        if (flags & 0x10) != 0 {
            while offset < bytes.count && bytes[offset] != 0 { offset += 1 }
            offset += 1
        }
        // FHCRC
        if (flags & 0x02) != 0 {
            offset += 2
        }

        guard offset < bytes.count - 8 else {
            throw HTTPDecompressionError.invalidHeader
        }

        let payload = Array(bytes[offset..<(bytes.count - 8)])
        let inflated = try inflateRaw(payload, maxOutputBytes: maxOutputBytes)
        return Data(inflated)
    }

    /// Decompresses an RFC 1950 zlib stream, falling back to raw RFC 1951 DEFLATE
    /// (many HTTP servers send raw DEFLATE for `Content-Encoding: deflate`).
    public static func inflateZlibOrRaw(_ data: Data, maxOutputBytes: Int = defaultMaxOutputBytes) throws -> Data {
        let bytes = [UInt8](data)
        guard !bytes.isEmpty else { return Data() }

        if bytes.count >= 6 {
            let cmf = bytes[0]
            let flg = bytes[1]
            let isDeflate = (cmf & 0x0F) == 8
            let headerCheck = (UInt16(cmf) * 256 + UInt16(flg)) % 31 == 0
            if isDeflate && headerCheck {
                let hasDict = (flg & 0x20) != 0
                let startOffset = hasDict ? 6 : 2
                if startOffset < bytes.count {
                    let payload = Array(bytes[startOffset...])
                    if let out = try? inflateRaw(payload, maxOutputBytes: maxOutputBytes) {
                        return Data(out)
                    }
                }
            }
        }
        let inflated = try inflateRaw(bytes, maxOutputBytes: maxOutputBytes)
        return Data(inflated)
    }

    // MARK: - Pure-Swift RFC 1951 DEFLATE Inflater

    public static func inflateRaw(_ bytes: [UInt8], maxOutputBytes: Int = defaultMaxOutputBytes) throws -> [UInt8] {
        var reader = BitReader(bytes: bytes)
        var output: [UInt8] = []
        output.reserveCapacity(min(bytes.count * 3, maxOutputBytes))

        while true {
            let isFinal = try reader.readBits(1)
            let blockType = try reader.readBits(2)

            switch blockType {
            case 0:
                // Stored (uncompressed) block
                reader.alignToByte()
                let len = try reader.readUInt16LE()
                let nlen = try reader.readUInt16LE()
                guard len == ~nlen else {
                    throw HTTPDecompressionError.corruptedStream
                }
                let count = Int(len)
                guard output.count + count <= maxOutputBytes else {
                    throw HTTPDecompressionError.outputLimitExceeded
                }
                let chunk = try reader.readBytes(count)
                output.append(contentsOf: chunk)

            case 1:
                // Fixed Huffman codes
                try decodeHuffmanBlock(
                    reader: &reader,
                    litLenTree: Self.fixedLitLenTree,
                    distTree: Self.fixedDistTree,
                    output: &output,
                    maxOutputBytes: maxOutputBytes
                )

            case 2:
                // Dynamic Huffman codes
                let (litLenTree, distTree) = try readDynamicTrees(reader: &reader)
                try decodeHuffmanBlock(
                    reader: &reader,
                    litLenTree: litLenTree,
                    distTree: distTree,
                    output: &output,
                    maxOutputBytes: maxOutputBytes
                )

            default:
                throw HTTPDecompressionError.corruptedStream
            }

            if isFinal != 0 {
                break
            }
        }

        return output
    }

    // MARK: - RFC 1951 Tables & Huffman Tree

    private static let lengthBase: [Int] = [
        3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31,
        35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258
    ]
    private static let lengthExtraBits: [Int] = [
        0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2,
        3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0
    ]
    private static let distBase: [Int] = [
        1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193,
        257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577
    ]
    private static let distExtraBits: [Int] = [
        0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6,
        7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13
    ]
    private static let codeLengthOrder: [Int] = [
        16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15
    ]

    private static let fixedLitLenTree: HuffmanTree = {
        var lengths = [Int](repeating: 0, count: 288)
        for i in 0...143 { lengths[i] = 8 }
        for i in 144...255 { lengths[i] = 9 }
        for i in 256...279 { lengths[i] = 7 }
        for i in 280...287 { lengths[i] = 8 }
        return try! HuffmanTree(codeLengths: lengths)
    }()

    private static let fixedDistTree: HuffmanTree = {
        let lengths = [Int](repeating: 5, count: 32)
        return try! HuffmanTree(codeLengths: lengths)
    }()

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
                guard output.count + length <= maxOutputBytes else {
                    throw HTTPDecompressionError.outputLimitExceeded
                }

                // Byte-by-byte copy handles overlapping LZ77 runs correctly
                let copyStart = output.count - distance
                for i in 0..<length {
                    output.append(output[copyStart + i])
                }
            }
        }
    }

    // MARK: - Canonical Huffman Tree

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

    private struct BitReader {
        let bytes: [UInt8]
        var bytePos: Int = 0
        var bitBuf: UInt64 = 0
        var bitCount: Int = 0

        init(bytes: [UInt8]) {
            self.bytes = bytes
        }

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

        mutating func alignToByte() {
            let discard = bitCount & 7
            bitBuf >>= UInt64(discard)
            bitCount -= discard
        }

        mutating func readUInt16LE() throws -> UInt16 {
            let lo = try readBits(8)
            let hi = try readBits(8)
            return UInt16(lo | (hi << 8))
        }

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
