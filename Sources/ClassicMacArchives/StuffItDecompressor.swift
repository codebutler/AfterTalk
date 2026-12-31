// StuffItDecompressor.swift
// ClassicMacArchives
//
// Pure-Swift decompressors for Classic StuffIt (.sit) compression methods:
//   - Method 0:  None (Stored)
//   - Method 1:  RLE90
//   - Method 2:  LZW (Unix compress, 14-bit, LSB-first)
//   - Method 3:  Static Huffman (MSB-first pre-order tree)
//   - Method 13: LZSS + Dynamic/Static Huffman (64 KB sliding window)
//   - Method 15: Arsenic (Arithmetic coding + MTF + Zero-RLE + Inverse BWT + RLE4)
// (WASI/Linux/macOS safe).

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
import Utilities

/// Compression method identifiers defined across StuffIt Classic (1.5–4.x) and StuffIt 5.
///
/// Method IDs appear in the low 4 bits of bytes `0` and `1` in StuffIt Classic 112-byte entry
/// headers and in the full method byte of StuffIt 5 entry headers.
public enum StuffItCompressionMethod: UInt8, Equatable, Sendable {
    /// Method 0: Stored / uncompressed raw bytes.
    case none = 0
    /// Method 1: `0x90`-escaped run-length encoding (identical to RFC 1741 BinHex 4.0 RLE90).
    case rle90 = 1
    /// Method 2: 14-bit LSB-first LZW with block-clear mode (Unix `compress` compatible).
    case lzw = 2
    /// Method 3: MSB-first static pre-order serialized binary Huffman tree.
    case huffman = 3
    /// Method 5: LZ77 + adaptive Huffman (rare, legacy StuffIt 2.x).
    case lzahr = 5
    /// Method 6: Fixed Huffman (rare, legacy StuffIt 2.x).
    case fixedHuffman = 6
    /// Method 8: Miller-Wegman (rare, legacy StuffIt 2.x).
    case mw = 8
    /// Method 13: StuffIt Deluxe / StuffIt 3–5 LZSS + dynamic/static canonical Huffman.
    case method13 = 13
    /// Method 14: Unreleased/rare StuffIt method.
    case method14 = 14
    /// Method 15: StuffIt 5 "Arsenic" (Burrows-Wheeler Transform + MTF + Zero-RLE + 26-bit Arithmetic + RLE4).
    case arsenic = 15

    /// Human-readable compression algorithm name for diagnostics and error alerts.
    public var displayName: String {
        switch self {
        case .none: return "None (Uncompressed)"
        case .rle90: return "RLE90"
        case .lzw: return "LZW (14-bit)"
        case .huffman: return "Huffman"
        case .lzahr: return "LZAH"
        case .fixedHuffman: return "Fixed Huffman"
        case .mw: return "Miller-Wegman"
        case .method13: return "Method 13 (LZSS + Huffman)"
        case .method14: return "Method 14"
        case .arsenic: return "Arsenic (BWT)"
        }
    }
}

/// Pure-Swift decompression engine for StuffIt Classic and StuffIt 5 forks.
///
/// Implements deterministic binary decoders for the six core StuffIt algorithms:
/// - **Method 0 (Stored):** Direct uncompressed copy.
/// - **Method 1 (RLE90):** `0x90` escape RLE (RFC 1741 / Raymond Lau StuffIt 1.5).
/// - **Method 2 (LZW-14):** Welch (1984) / Unix `compress` (`-b 14`) LSB-first variable-width LZW
///   with clear code `256` and 8-code block alignment on bit-width increase and dictionary reset.
/// - **Method 3 (Huffman):** MSB-first pre-order tree serialization (`1` + 8-bit leaf, `0` + left/right).
/// - **Method 13 (LZSS + Huffman):** LSB-first canonical Huffman prefix codes with 64 KB sliding
///   window back-references (dynamic 37-symbol meta-code tables or built-in preset tables).
/// - **Method 15 (Arsenic):** StuffIt 5 block-sorting compressor combining 26-bit MSB range
///   arithmetic coding, 7-bucket Move-to-Front coding, bijective base-2 zero-run encoding, O(n)
///   LF-mapping Inverse Burrows-Wheeler Transform (Burrows & Wheeler, 1994), optional 256-entry
///   de-randomization XOR table, 4-byte RLE4 expansion, and IEEE 802.3 CRC-32 verification.
public enum StuffItDecompressor {
    /// Default upper bound (256 MB) on uncompressed fork allocation to guard against malformed/bomb headers.
    public static let defaultMaxOutputBytes = 256 * 1024 * 1024

    /// Decompress a StuffIt fork payload using the specified method ID and expected uncompressed size.
    ///
    /// Enforces `maxOutputBytes` before dispatching or allocating any output buffer.
    ///
    /// - Throws: ``ClassicMacArchiveError/unsupportedCompressionMethod(_:name:)`` for legacy/exotic
    ///   methods outside `{0, 1, 2, 3, 13, 15}`, or ``ClassicMacArchiveError/truncatedData(_:)`` /
    ///   ``ClassicMacArchiveError/corruptedStructure(_:)`` / ``ClassicMacArchiveError/checksumMismatch(context:expected:actual:)``.
    public static func decompress(
        _ input: Data,
        method: UInt8,
        uncompressedLength: Int,
        maxOutputBytes: Int = defaultMaxOutputBytes
    ) throws -> Data {
        guard uncompressedLength >= 0 else {
            throw ClassicMacArchiveError.corruptedStructure("Negative uncompressed length")
        }
        guard uncompressedLength <= maxOutputBytes else {
            throw ClassicMacArchiveError.corruptedStructure(
                "Decompressed length \(uncompressedLength) exceeds maximum allowed limit (\(maxOutputBytes) bytes)"
            )
        }
        if uncompressedLength == 0 {
            return Data()
        }

        switch method {
        case 0:
            return try decompressNone(input, expectedLength: uncompressedLength)
        case 1:
            return try decompressRLE90(input, expectedLength: uncompressedLength, maxOutputBytes: maxOutputBytes)
        case 2:
            return try decompressLZW14(input, expectedLength: uncompressedLength, maxOutputBytes: maxOutputBytes)
        case 3:
            return try decompressHuffman(input, expectedLength: uncompressedLength, maxOutputBytes: maxOutputBytes)
        case 13:
            return try decompressMethod13(input, expectedLength: uncompressedLength, maxOutputBytes: maxOutputBytes)
        case 15:
            return try decompressArsenic(input, expectedLength: uncompressedLength, maxOutputBytes: maxOutputBytes)
        default:
            let name = StuffItCompressionMethod(rawValue: method)?.displayName ?? "Unknown"
            throw ClassicMacArchiveError.unsupportedCompressionMethod(method, name: name)
        }
    }

    // MARK: - Method 0: Stored (Uncompressed)

    /// Copy `expectedLength` raw bytes from an uncompressed (Method 0) fork.
    private static func decompressNone(_ input: Data, expectedLength: Int) throws -> Data {
        guard input.count >= expectedLength else {
            throw ClassicMacArchiveError.truncatedData(
                "Uncompressed fork truncated (expected \(expectedLength) bytes, got \(input.count))"
            )
        }
        return Data(input.prefix(expectedLength))
    }

    // MARK: - Method 1: RLE90

    /// Decompress a StuffIt Method 1 (`RLE90`) fork using ``BinHex4/decodeRLE90(_:maxDecodedBytes:)``.
    private static func decompressRLE90(_ input: Data, expectedLength: Int, maxOutputBytes: Int) throws -> Data {
        let decoded = try BinHex4.decodeRLE90(input, maxDecodedBytes: maxOutputBytes)
        if decoded.count > expectedLength {
            return Data(decoded.prefix(expectedLength))
        }
        guard decoded.count == expectedLength else {
            throw ClassicMacArchiveError.truncatedData(
                "RLE90 output shorter than expected (\(decoded.count) < \(expectedLength))"
            )
        }
        return decoded
    }

    // MARK: - Method 2: LZW (Unix compress, 14-bit LSB-first, block-clear mode)

    /// Decompress a StuffIt Method 2 stream (14-bit LSB-first LZW, Unix `compress` block mode).
    ///
    /// Starts at 9-bit codes (`nextCode = 257`, `clearCode = 256`, `maxBits = 14` -> 16,384 entries).
    /// Matches Unix `compress` (`uncompress.c`) block alignment: codes are packed in 8-code groups
    /// (`codeBits` bytes per group), and any bit-width increase (`nextCode > maxCode`) or `clearCode`
    /// discards remaining unread codes in the current 8-code group to realign on the next byte boundary.
    public static func decompressLZW14(
        _ input: Data,
        expectedLength: Int,
        maxOutputBytes: Int = defaultMaxOutputBytes
    ) throws -> Data {
        guard expectedLength >= 0, expectedLength <= maxOutputBytes else {
            throw ClassicMacArchiveError.corruptedStructure(
                "LZW expected length \(expectedLength) exceeds maximum allowed limit (\(maxOutputBytes) bytes)"
            )
        }
        var reader = BitReaderLSB(data: input)
        var output = Data()
        output.reserveCapacity(expectedLength)

        let maxBits = 14
        let maxTableSize = 1 << maxBits // 16,384 dictionary entries
        let clearCode = 256

        var prefix = [Int](repeating: -1, count: maxTableSize)
        var suffix = [UInt8](repeating: 0, count: maxTableSize)
        for i in 0..<256 {
            suffix[i] = UInt8(i)
        }

        var codeBits = 9
        var nextCode = 257
        var maxCode = (1 << codeBits) - 1
        var codesInBlock = 0
        var prevCode = -1
        var firstByteOfPrev: UInt8 = 0
        var stack = [UInt8]()
        stack.reserveCapacity(4096)

        // Unix compress aligns to the next 8-code group boundary on bit-width bump or clear code.
        func alignToBlockBoundary() {
            if codesInBlock > 0 {
                let remainingCodes = 8 - codesInBlock
                reader.skipBits(remainingCodes * codeBits)
                codesInBlock = 0
            }
        }

        while output.count < expectedLength {
            guard let rawCode = reader.readBits(codeBits) else {
                break
            }
            let code = Int(rawCode)
            codesInBlock = (codesInBlock + 1) & 7

            // Clear code (256): realign current 8-code group and reset dictionary to 9-bit initial state.
            if code == clearCode {
                alignToBlockBoundary()
                codeBits = 9
                nextCode = 257
                maxCode = (1 << codeBits) - 1
                prevCode = -1
                continue
            }

            // First symbol after stream start or clear code must be a literal byte (0..255).
            if prevCode == -1 {
                guard code < 256 else {
                    throw ClassicMacArchiveError.corruptedStructure("Invalid initial LZW code \(code)")
                }
                let byte = UInt8(code)
                output.append(byte)
                prevCode = code
                firstByteOfPrev = byte
                continue
            }

            // Decode dictionary chain onto `stack` (handling the classic LZW KwKwK special case).
            stack.removeAll(keepingCapacity: true)
            var current: Int
            if code < nextCode {
                current = code
            } else if code == nextCode {
                stack.append(firstByteOfPrev)
                current = prevCode
            } else {
                throw ClassicMacArchiveError.corruptedStructure("Out-of-range LZW code \(code) (nextCode=\(nextCode))")
            }

            var guardSteps = 0
            while current >= 256 {
                guardSteps += 1
                if guardSteps > maxTableSize {
                    throw ClassicMacArchiveError.corruptedStructure("Cycle detected in LZW dictionary")
                }
                stack.append(suffix[current])
                current = prefix[current]
                guard current >= 0 else {
                    throw ClassicMacArchiveError.corruptedStructure("Broken LZW prefix chain")
                }
            }

            let firstByte = UInt8(current)
            stack.append(firstByte)
            firstByteOfPrev = firstByte

            for byte in stack.reversed() {
                if output.count < expectedLength {
                    output.append(byte)
                }
            }

            // Insert (prevCode, firstByte) into dictionary and bump code width at power-of-2 boundary.
            if nextCode < maxTableSize {
                prefix[nextCode] = prevCode
                suffix[nextCode] = firstByte
                nextCode += 1

                if nextCode > maxCode && codeBits < maxBits {
                    alignToBlockBoundary()
                    codeBits += 1
                    maxCode = (1 << codeBits) - 1
                }
            }

            prevCode = code
        }

        guard output.count == expectedLength else {
            throw ClassicMacArchiveError.truncatedData(
                "LZW output shorter than expected (\(output.count) < \(expectedLength))"
            )
        }
        return output
    }

    // MARK: - Method 3: Static Huffman (MSB-first pre-order tree)

    /// Binary Huffman tree node parsed from a StuffIt Method 3 stream.
    private indirect enum HuffmanNode {
        case leaf(UInt8)
        case branch(left: HuffmanNode, right: HuffmanNode)
    }

    /// Decompress a StuffIt Method 3 stream (MSB-first pre-order static Huffman tree + bitstream).
    ///
    /// Tree header format: pre-order traversal where bit `1` introduces an 8-bit leaf symbol and
    /// bit `0` introduces an internal branch (`left` child followed by `right` child). Encoded
    /// data follows immediately (`0` = left, `1` = right) until `expectedLength` bytes are emitted.
    public static func decompressHuffman(
        _ input: Data,
        expectedLength: Int,
        maxOutputBytes: Int = defaultMaxOutputBytes
    ) throws -> Data {
        guard expectedLength >= 0, expectedLength <= maxOutputBytes else {
            throw ClassicMacArchiveError.corruptedStructure(
                "Huffman expected length \(expectedLength) exceeds maximum allowed limit (\(maxOutputBytes) bytes)"
            )
        }
        var reader = BitReaderMSB(data: input)
        var nodeCount = 0

        func parseNode(depth: Int) throws -> HuffmanNode {
            nodeCount += 1
            // A valid 256-leaf binary tree has at most 511 nodes; cap at 1024/depth 64 to block malformed loops.
            guard depth <= 64, nodeCount <= 1024 else {
                throw ClassicMacArchiveError.corruptedStructure("Huffman tree depth/size limit exceeded")
            }
            guard let bit = reader.readBit() else {
                throw ClassicMacArchiveError.truncatedData("Unexpected EOF while reading Huffman tree")
            }
            if bit == 1 {
                guard let byte = reader.readBits(8) else {
                    throw ClassicMacArchiveError.truncatedData("Unexpected EOF while reading Huffman leaf byte")
                }
                return .leaf(UInt8(byte))
            } else {
                let left = try parseNode(depth: depth + 1)
                let right = try parseNode(depth: depth + 1)
                return .branch(left: left, right: right)
            }
        }

        let root = try parseNode(depth: 0)
        var output = Data()
        output.reserveCapacity(expectedLength)

        while output.count < expectedLength {
            var node = root
            while case .branch(let left, let right) = node {
                guard let bit = reader.readBit() else {
                    throw ClassicMacArchiveError.truncatedData("Unexpected EOF while decoding Huffman stream")
                }
                node = (bit == 0) ? left : right
            }
            if case .leaf(let byte) = node {
                output.append(byte)
            }
        }

        return output
    }

    // MARK: - Method 13: LZSS + Dynamic/Static Huffman

    /// Canonical/explicit LSB-first prefix code tree used by StuffIt Method 13.
    ///
    /// Verified against `StuffIt Expander 5.5` (`UnStuffEnginePPC.pef`, `FUN_10013b94`, `FUN_10013c68`,
    /// `FUN_10013d08`, `FUN_100140cc`). Supports both canonical code-length construction (lengths
    /// `1...31`, `0` = unused) and explicit LSB-first `(code, length)` insertion (used for the fixed
    /// 37-symbol meta Huffman table at `0x10038548`).
    private struct PrefixCodeLSB {
        private struct Entry {
            var left: Int = -1
            var right: Int = -1
            var symbol: Int = -1
        }
        private var nodes: [Entry] = [Entry()]

        /// Build a canonical LSB-first prefix tree from per-symbol bit lengths (`0` = unused).
        ///
        /// Matches `FUN_10013b94` + `FUN_10013c68`: assigns canonical MSB codes in ascending
        /// `(codeLength, symbol)` order and inserts each code bit-reversed into the LSB-first trie.
        init(codeLengths: [Int]) throws {
            let maxLen = codeLengths.max() ?? 0
            guard maxLen <= 31 else {
                throw ClassicMacArchiveError.corruptedStructure("Invalid Method 13 Huffman code length table")
            }
            // Every symbol may be unused, for example the offsets of data without a single match. Such a table
            // is an error only once something is decoded with it.
            guard maxLen > 0 else { return }

            var blCount = [Int](repeating: 0, count: maxLen + 1)
            for len in codeLengths where len > 0 {
                guard len <= 31 else {
                    throw ClassicMacArchiveError.corruptedStructure("Invalid Method 13 Huffman code length \(len)")
                }
                blCount[len] += 1
            }

            var nextCode = [UInt64](repeating: 0, count: maxLen + 1)
            var code: UInt64 = 0
            for bits in 1...maxLen {
                code = (code + UInt64(blCount[bits - 1])) << 1
                nextCode[bits] = code
            }

            for (sym, len) in codeLengths.enumerated() where len > 0 {
                let canonical = nextCode[len]
                nextCode[len] += 1
                var nodeIdx = 0
                // Insert MSB of canonical code at depth 0 so LSB-first reading matches FUN_10013c68 bit-reversal.
                for bitPos in 0..<len {
                    let bit = (canonical >> (len - 1 - bitPos)) & 1
                    if bit == 0 {
                        if nodes[nodeIdx].left == -1 {
                            nodes[nodeIdx].left = nodes.count
                            nodes.append(Entry())
                        }
                        nodeIdx = nodes[nodeIdx].left
                    } else {
                        if nodes[nodeIdx].right == -1 {
                            nodes[nodeIdx].right = nodes.count
                            nodes.append(Entry())
                        }
                        nodeIdx = nodes[nodeIdx].right
                    }
                }
                nodes[nodeIdx].symbol = sym
            }
        }

        /// Build an LSB-first prefix tree directly from explicit `(lsbCode, length)` entries.
        ///
        /// Matches `FUN_100140cc` loading `UnStuffEnginePPC.pef @ 0x10038548`: bit 0 of `lsbCode`
        /// is the first bit consumed from the LSB bitstream.
        init(lsbCodes: [(code: UInt32, length: Int)]) {
            for (sym, entry) in lsbCodes.enumerated() where entry.length > 0 {
                var nodeIdx = 0
                for bitPos in 0..<entry.length {
                    let bit = (entry.code >> bitPos) & 1
                    if bit == 0 {
                        if nodes[nodeIdx].left == -1 {
                            nodes[nodeIdx].left = nodes.count
                            nodes.append(Entry())
                        }
                        nodeIdx = nodes[nodeIdx].left
                    } else {
                        if nodes[nodeIdx].right == -1 {
                            nodes[nodeIdx].right = nodes.count
                            nodes.append(Entry())
                        }
                        nodeIdx = nodes[nodeIdx].right
                    }
                }
                nodes[nodeIdx].symbol = sym
            }
        }

        /// Decode one symbol from an LSB-first bitstream by walking the trie to a leaf.
        func decode(_ reader: inout BitReaderLSB) throws -> Int {
            var nodeIdx = 0
            while true {
                let entry = nodes[nodeIdx]
                if entry.symbol >= 0 {
                    return entry.symbol
                }
                guard let bit = reader.readBit() else {
                    throw ClassicMacArchiveError.truncatedData("Unexpected EOF in Method 13 Huffman stream")
                }
                nodeIdx = (bit == 0) ? entry.left : entry.right
                if nodeIdx < 0 {
                    throw ClassicMacArchiveError.corruptedStructure("Invalid Method 13 prefix code")
                }
            }
        }
    }

    /// Prebuilt LSB-first trie for Method 13's fixed 37-symbol meta Huffman table (`0x10038548`).
    private static let method13MetaTree = PrefixCodeLSB(lsbCodes: method13MetaTable)

    /// Decompress a StuffIt Method 13 stream (LSB-first LZSS + canonical dynamic/static Huffman).
    ///
    /// Verified against `StuffIt Expander 5.5` (`UnStuffEnginePPC.pef`, SHA-256 `3f72716e...`,
    /// `FUN_100143a0`, `FUN_100140cc`, `FUN_10013e3c`, `FUN_10013024`, `FUN_100134c8`):
    /// - Leading `meta` byte:
    ///   - High nibble (`meta >> 4`): `0` = dynamic tables decoded with the built-in 37-symbol meta
    ///     table (`0x10038548`); `1...5` = Aladdin built-in static preset tables (`Pset` ID 128).
    ///   - Bit 3 (`meta & 0x08`, dynamic mode only): `1` = single literal/length table (`second = first`);
    ///     `0` = separate 321-symbol `first` and `second` tables.
    ///   - Low 3 bits (`meta & 0x07`, dynamic mode only): offset alphabet size `(meta & 0x07) + 10` (`10...17`).
    /// - Literal/length alphabet (`321` symbols = `0x141`):
    ///   - `0...255`: literal byte (resets active table to `firstCode`)
    ///   - `256...317`: match length `sym - 253` (`3...64`)
    ///   - `318`: match length `readBits(10) + 65` (`65...1088`)
    ///   - `319`: match length `readBits(15) + 65` (`65...32832`)
    ///   - `320` (`0x140`): end-of-stream marker
    /// - Offset alphabet (`10...17` symbols):
    ///   - `0` -> distance `1`
    ///   - `s >= 1` -> `((1 << (s - 1)) | readBits(s - 1)) + 1`
    public static func decompressMethod13(
        _ input: Data,
        expectedLength: Int,
        maxOutputBytes: Int = defaultMaxOutputBytes
    ) throws -> Data {
        guard expectedLength >= 0, expectedLength <= maxOutputBytes else {
            throw ClassicMacArchiveError.corruptedStructure(
                "Method 13 expected length \(expectedLength) exceeds maximum allowed limit (\(maxOutputBytes) bytes)"
            )
        }
        guard !input.isEmpty else {
            throw ClassicMacArchiveError.truncatedData("Empty Method 13 stream")
        }

        let meta = input[input.startIndex]
        var reader = BitReaderLSB(data: input.dropFirst())

        // FUN_100143a0: high nibble selects preset (0 = dynamic, 1..5 = static Pset tables);
        // bit 3 selects single-table mode only in dynamic mode; low 3 bits + 10 = offset count.
        let preset = Int(meta >> 4)
        let useSingleTable = (preset == 0) && ((meta & 0x08) != 0)

        let firstCode: PrefixCodeLSB
        let secondCode: PrefixCodeLSB
        let offsetCode: PrefixCodeLSB

        if preset == 0 {
            let offsetSymbolCount = Int(meta & 0x07) + 10
            firstCode = try readMethod13DynamicTable(&reader, symbolCount: 321)
            if useSingleTable {
                secondCode = firstCode
            } else {
                secondCode = try readMethod13DynamicTable(&reader, symbolCount: 321)
            }
            offsetCode = try readMethod13DynamicTable(&reader, symbolCount: offsetSymbolCount)
        } else if let (firstLens, secondLens, offsetLens) = Self.method13StaticPresetLengths(preset: preset) {
            firstCode = try PrefixCodeLSB(codeLengths: firstLens)
            secondCode = try PrefixCodeLSB(codeLengths: secondLens)
            offsetCode = try PrefixCodeLSB(codeLengths: offsetLens)
        } else {
            throw ClassicMacArchiveError.corruptedStructure(
                "Unsupported Method 13 preset \(preset) in header byte 0x\(String(meta, radix: 16))"
            )
        }

        var output = Data()
        output.reserveCapacity(expectedLength)
        var useSecond = false

        while output.count < expectedLength {
            let sym = try (useSecond ? secondCode : firstCode).decode(&reader)
            if sym < 256 {
                // Literal byte: emit and switch active table back to firstCode (FUN_10013024).
                output.append(UInt8(sym))
                useSecond = false
            } else if sym == 320 {
                // 0x140: authentic Method 13 end-of-stream marker (FUN_10013024).
                break
            } else {
                // Match length decode (FUN_10013024):
                // 256..317 -> sym - 253 (3..64); 318 -> 10b + 65; 319 -> 15b + 65.
                let matchLen: Int
                if sym <= 317 {
                    matchLen = sym - 253
                } else if sym == 318 {
                    guard let extra = reader.readBits(10) else {
                        throw ClassicMacArchiveError.truncatedData("Unexpected EOF reading Method 13 10-bit length")
                    }
                    matchLen = Int(extra) + 65
                } else if sym == 319 {
                    guard let extra = reader.readBits(15) else {
                        throw ClassicMacArchiveError.truncatedData("Unexpected EOF reading Method 13 15-bit length")
                    }
                    matchLen = Int(extra) + 65
                } else {
                    throw ClassicMacArchiveError.corruptedStructure("Invalid Method 13 symbol \(sym)")
                }

                // Match offset decode (FUN_10013024):
                // 0 -> 1; s >= 1 -> ((1 << (s - 1)) | readBits(s - 1)) + 1.
                let offSym = try offsetCode.decode(&reader)
                let distance: Int
                if offSym == 0 {
                    distance = 1
                } else {
                    let extraBits = offSym - 1
                    guard extraBits <= 16 else {
                        throw ClassicMacArchiveError.corruptedStructure("Invalid Method 13 offset symbol \(offSym)")
                    }
                    let extra: UInt32
                    if extraBits == 0 {
                        extra = 0
                    } else {
                        guard let bits = reader.readBits(extraBits) else {
                            throw ClassicMacArchiveError.truncatedData("Unexpected EOF reading Method 13 match offset")
                        }
                        extra = bits
                    }
                    distance = ((1 << extraBits) | Int(extra)) + 1
                }

                guard distance > 0 && distance <= output.count else {
                    throw ClassicMacArchiveError.corruptedStructure(
                        "Invalid Method 13 back-reference distance \(distance) at output offset \(output.count)"
                    )
                }

                // Copy byte-by-byte to support overlapping LZSS matches (matchLen > distance).
                for _ in 0..<matchLen {
                    if output.count >= expectedLength { break }
                    let byte = output[output.count - distance]
                    output.append(byte)
                }
                useSecond = !useSingleTable
            }
        }

        guard output.count == expectedLength else {
            throw ClassicMacArchiveError.truncatedData(
                "Method 13 output shorter than expected (\(output.count) < \(expectedLength))"
            )
        }
        return output
    }

    /// Decode a dynamic Method 13 code-length table of `symbolCount` entries using the fixed 37-symbol
    /// meta Huffman table (`UnStuffEnginePPC.pef` `FUN_10013e3c`).
    ///
    /// Meta symbol semantics (`0...36`):
    /// - `0...30`: explicit bit length `sym + 1` (`1...31`)
    /// - `31` (`0x1F`): unused symbol (`0xFF` in binary, mapped to `0` here)
    /// - `32` (`0x20`): `lastLen + 1`
    /// - `33` (`0x21`): `lastLen - 1`
    /// - `34` (`0x22`): repeat `lastLen` `1 + readBits(1)` times (`1...2`)
    /// - `35` (`0x23`): repeat `lastLen` `3 + readBits(3)` times (`3...10`)
    /// - `36` (`0x24`): repeat `lastLen` `11 + readBits(6)` times (`11...74`)
    private static func readMethod13DynamicTable(
        _ reader: inout BitReaderLSB,
        symbolCount: Int
    ) throws -> PrefixCodeLSB {
        var lengths = [Int](repeating: 0, count: symbolCount)
        var i = 0
        // Mirrors cVar8 (UInt8, where 0xFF represents an unused symbol) in FUN_10013e3c.
        var lastRaw: UInt8 = 0

        func writeRaw(_ raw: UInt8) throws {
            guard i < symbolCount else { return }
            if raw == 0xFF {
                lengths[i] = 0
            } else {
                guard raw >= 1 && raw <= 31 else {
                    throw ClassicMacArchiveError.corruptedStructure("Invalid Method 13 decoded code length \(raw)")
                }
                lengths[i] = Int(raw)
            }
            i += 1
        }

        while i < symbolCount {
            let sym = try method13MetaTree.decode(&reader)
            switch sym {
            case 0...30:
                lastRaw = UInt8(sym + 1)
                try writeRaw(lastRaw)
            case 31:
                lastRaw = 0xFF
                try writeRaw(lastRaw)
            case 32:
                lastRaw = lastRaw &+ 1
                try writeRaw(lastRaw)
            case 33:
                lastRaw = lastRaw &- 1
                try writeRaw(lastRaw)
            case 34:
                guard let extra = reader.readBits(1) else {
                    throw ClassicMacArchiveError.truncatedData("Truncated Method 13 code length RLE (sym 34)")
                }
                let count = min(symbolCount - i, Int(extra) + 1)
                for _ in 0..<count { try writeRaw(lastRaw) }
            case 35:
                guard let extra = reader.readBits(3) else {
                    throw ClassicMacArchiveError.truncatedData("Truncated Method 13 code length RLE (sym 35)")
                }
                let count = min(symbolCount - i, Int(extra) + 3)
                for _ in 0..<count { try writeRaw(lastRaw) }
            case 36:
                guard let extra = reader.readBits(6) else {
                    throw ClassicMacArchiveError.truncatedData("Truncated Method 13 code length RLE (sym 36)")
                }
                let count = min(symbolCount - i, Int(extra) + 11)
                for _ in 0..<count { try writeRaw(lastRaw) }
            default:
                throw ClassicMacArchiveError.corruptedStructure("Invalid Method 13 meta symbol \(sym)")
            }
        }
        return try PrefixCodeLSB(codeLengths: lengths)
    }

    // MARK: - Method 15: Arsenic (Arithmetic + MTF + Zero-RLE + Inverse BWT + RLE4)

    /// Adaptive cumulative-frequency model for StuffIt 5 Arsenic arithmetic coding.
    ///
    /// Increments the decoded symbol's weight by `increment` after every symbol and halves all
    /// frequencies (rounded up to minimum 1) whenever `totalFrequency` exceeds `frequencyLimit`.
    private struct ArsenicModel {
        let firstSymbol: Int
        let lastSymbol: Int
        let increment: Int
        let frequencyLimit: Int
        var frequencies: [Int]
        var totalFrequency: Int

        /// Initialize uniform symbol weights equal to `increment` across `firstSymbol...lastSymbol`.
        init(firstSymbol: Int, lastSymbol: Int, increment: Int, frequencyLimit: Int) {
            self.firstSymbol = firstSymbol
            self.lastSymbol = lastSymbol
            self.increment = increment
            self.frequencyLimit = frequencyLimit
            let count = lastSymbol - firstSymbol + 1
            self.frequencies = [Int](repeating: increment, count: count)
            self.totalFrequency = count * increment
        }

        /// Reset all symbol frequencies back to uniform initial weights at the start of each BWT block.
        mutating func reset() {
            for i in 0..<frequencies.count {
                frequencies[i] = increment
            }
            totalFrequency = frequencies.count * increment
        }

        /// Update symbol weight and rescale the model if `totalFrequency > frequencyLimit`.
        mutating func increaseFrequency(at index: Int) {
            frequencies[index] += increment
            totalFrequency += increment
            if totalFrequency > frequencyLimit {
                totalFrequency = 0
                for i in 0..<frequencies.count {
                    frequencies[i] = (frequencies[i] + 1) >> 1
                    totalFrequency += frequencies[i]
                }
            }
        }
    }

    /// 26-bit MSB range arithmetic decoder matching StuffIt 5's Arsenic specification.
    ///
    /// Precision constants: `numBits = 26`, `one = 1 << 25`, `half = 1 << 24`. Renormalizes
    /// whenever `range <= half` by shifting `range` and `code` left 1 bit and shifting in the next MSB.
    private struct ArsenicArithmeticDecoder {
        private static let numBits = 26
        private static let one: UInt64 = 1 << 25
        private static let half: UInt64 = 1 << 24

        /// Zero bits supplied after the end of the input before it counts as truncated.
        ///
        /// The 26-bit register is filled ahead of the symbols it decodes, and an encoder may drop the
        /// unused tail, so a valid stream can need up to `numBits` bits beyond its last byte. 64 leaves a
        /// margin over that; without a limit a cut-off stream decodes zeros forever.
        private static let maxPaddingBits = 64

        private var reader: BitReaderMSB
        private var range: UInt64
        private var code: UInt64
        private var paddingBits = 0

        /// Prime the 26-bit arithmetic register from the MSB-first input stream.
        init(data: Data) throws {
            self.reader = BitReaderMSB(data: data)
            self.range = Self.one
            self.code = 0
            for _ in 0..<Self.numBits {
                let bit = try nextBit()
                self.code = (self.code << 1) | bit
            }
        }

        /// Next input bit, or up to ``maxPaddingBits`` zeros once the input is used up.
        private mutating func nextBit() throws -> UInt64 {
            if let bit = reader.readBit() {
                return UInt64(bit)
            }
            paddingBits += 1
            guard paddingBits <= Self.maxPaddingBits else {
                throw ClassicMacArchiveError.truncatedData("Arsenic stream ended before its end-of-blocks marker")
            }
            return 0
        }

        /// Decode one symbol from `model`, renormalize the range, and adapt `model`'s frequencies.
        mutating func readSymbol(model: inout ArsenicModel) throws -> Int {
            let total = UInt64(model.totalFrequency)
            guard total > 0 else {
                throw ClassicMacArchiveError.corruptedStructure("Arsenic arithmetic model has zero frequency")
            }
            let renormFactor = range / total
            guard renormFactor > 0 else {
                throw ClassicMacArchiveError.corruptedStructure("Arsenic arithmetic decoder underflow")
            }
            let target = code / renormFactor

            // When the last symbol absorbed the division remainder (range % total), target can
            // reach or exceed total; stop at the final index BEFORE advancing `cumulative` so
            // `cumulative` holds `total - frequencies.last` and `cumulative + symFreq == total`.
            var cumulative: UInt64 = 0
            let lastIndex = model.frequencies.count - 1
            var chosenIndex = lastIndex
            for i in 0..<lastIndex {
                let next = cumulative + UInt64(model.frequencies[i])
                if next > target {
                    chosenIndex = i
                    break
                }
                cumulative = next
            }

            let symFreq = UInt64(model.frequencies[chosenIndex])
            code &-= renormFactor &* cumulative
            // StuffIt Expander 5.5 (UnStuffEnginePPC.pef FUN_1002b9d4): the last symbol in the model
            // absorbs the integer-division remainder (range % total) rather than truncating range!
            if cumulative + symFreq == total {
                range &-= renormFactor &* cumulative
            } else {
                range = renormFactor &* symFreq
            }

            // Renormalize until range exceeds half (1 << 24).
            while range <= Self.half {
                range <<= 1
                let bit = try nextBit()
                code = (code << 1) | bit
            }

            model.increaseFrequency(at: chosenIndex)
            return model.firstSymbol + chosenIndex
        }

        /// Decode a `bitCount`-bit LSB-first unsigned integer using a binary arithmetic model.
        mutating func readBitString(model: inout ArsenicModel, bitCount: Int) throws -> UInt32 {
            var value: UInt32 = 0
            for i in 0..<bitCount {
                let bit = try readSymbol(model: &model)
                if bit != 0 {
                    value |= (UInt32(1) << i)
                }
            }
            return value
        }
    }

    /// Authentic 256-entry Arsenic randomization interval table (toggles bit 0 when `randomized == 1`).
    ///
    /// Verified entry-for-entry against `StuffIt Expander 5.5` (`UnStuffEnginePPC.pef`, SHA-256
    /// `3f72716e...`, table at `0x1003BE6C`, applied in `FUN_1002d970`).
    internal static let arsenicRandomTable: [Int] = [
        0xee, 0x56, 0xf8, 0xc3, 0x9d, 0x9f, 0xae, 0x2c,
        0xad, 0xcd, 0x24, 0x9d, 0xa6, 0x101, 0x18, 0xb9,
        0xa1, 0x82, 0x75, 0xe9, 0x9f, 0x55, 0x66, 0x6a,
        0x86, 0x71, 0xdc, 0x84, 0x56, 0x96, 0x56, 0xa1,
        0x84, 0x78, 0xb7, 0x32, 0x6a, 0x03, 0xe3, 0x02,
        0x11, 0x101, 0x08, 0x44, 0x83, 0x100, 0x43, 0xe3,
        0x1c, 0xf0, 0x86, 0x6a, 0x6b, 0x0f, 0x03, 0x2d,
        0x86, 0x17, 0x7b, 0x10, 0xf6, 0x80, 0x78, 0x7a,
        0xa1, 0xe1, 0xef, 0x8c, 0xf6, 0x87, 0x4b, 0xa7,
        0xe2, 0x77, 0xfa, 0xb8, 0x81, 0xee, 0x77, 0xc0,
        0x9d, 0x29, 0x20, 0x27, 0x71, 0x12, 0xe0, 0x6b,
        0xd1, 0x7c, 0x0a, 0x89, 0x7d, 0x87, 0xc4, 0x101,
        0xc1, 0x31, 0xaf, 0x38, 0x03, 0x68, 0x1b, 0x76,
        0x79, 0x3f, 0xdb, 0xc7, 0x1b, 0x36, 0x7b, 0xe2,
        0x63, 0x81, 0xee, 0x0c, 0x63, 0x8b, 0x78, 0x38,
        0x97, 0x9b, 0xd7, 0x8f, 0xdd, 0xf2, 0xa3, 0x77,
        0x8c, 0xc3, 0x39, 0x20, 0xb3, 0x12, 0x11, 0x0e,
        0x17, 0x42, 0x80, 0x2c, 0xc4, 0x92, 0x59, 0xc8,
        0xdb, 0x40, 0x76, 0x64, 0xb4, 0x55, 0x1a, 0x9e,
        0xfe, 0x5f, 0x06, 0x3c, 0x41, 0xef, 0xd4, 0xaa,
        0x98, 0x29, 0xcd, 0x1f, 0x02, 0xa8, 0x87, 0xd2,
        0xa0, 0x93, 0x98, 0xef, 0x0c, 0x43, 0xed, 0x9d,
        0xc2, 0xeb, 0x81, 0xe9, 0x64, 0x23, 0x68, 0x1e,
        0x25, 0x57, 0xde, 0x9a, 0xcf, 0x7f, 0xe5, 0xba,
        0x41, 0xea, 0xea, 0x36, 0x1a, 0x28, 0x79, 0x20,
        0x5e, 0x18, 0x4e, 0x7c, 0x8e, 0x58, 0x7a, 0xef,
        0x91, 0x02, 0x93, 0xbb, 0x56, 0xa1, 0x49, 0x1b,
        0x79, 0x92, 0xf3, 0x58, 0x4f, 0x52, 0x9c, 0x02,
        0x77, 0xaf, 0x2a, 0x8f, 0x49, 0xd0, 0x99, 0x4d,
        0x98, 0x101, 0x60, 0x93, 0x100, 0x75, 0x31, 0xce,
        0x49, 0x20, 0x56, 0x57, 0xe2, 0xf5, 0x26, 0x2b,
        0x8a, 0xbf, 0xde, 0xd0, 0x83, 0x34, 0xf4, 0x17,
    ]

    /// Decompress a StuffIt 5 Arsenic (Method 15) stream and verify its trailing IEEE 802.3 CRC-32.
    ///
    /// Stream structure:
    /// 1. Arithmetically coded header: `'A'` (`0x41`), `'s'` (`0x73`), 4-bit `blockBits - 9` (`9..24`),
    ///    and 1-bit `endOfBlocks` flag.
    /// 2. Per block: 1-bit `randomized` flag, `blockBits`-bit BWT primary `transformIndex`, MTF +
    ///    bijective base-2 zero-RLE symbols terminated by selector `10`, and next `endOfBlocks` bit.
    /// 3. Per-block reconstruction: O(n) LF-mapping Inverse BWT -> optional de-randomization -> RLE4
    ///    post-pass (4 identical bytes followed by 8-bit extra repeat count).
    /// 4. Trailing 32-bit CRC verified against `ClassicMacCRC.crc32(output)`.
    public static func decompressArsenic(
        _ input: Data,
        expectedLength: Int,
        maxOutputBytes: Int = defaultMaxOutputBytes
    ) throws -> Data {
        guard expectedLength >= 0, expectedLength <= maxOutputBytes else {
            throw ClassicMacArchiveError.corruptedStructure(
                "Arsenic expected length \(expectedLength) exceeds maximum allowed limit (\(maxOutputBytes) bytes)"
            )
        }
        var decoder = try ArsenicArithmeticDecoder(data: input)
        // Exact adaptive model parameters from StuffIt 5 Arsenic specification.
        var initialModel = ArsenicModel(firstSymbol: 0, lastSymbol: 1, increment: 1, frequencyLimit: 256)
        var selectorModel = ArsenicModel(firstSymbol: 0, lastSymbol: 10, increment: 8, frequencyLimit: 1024)
        var mtfModels = [
            ArsenicModel(firstSymbol: 2, lastSymbol: 3, increment: 8, frequencyLimit: 1024),
            ArsenicModel(firstSymbol: 4, lastSymbol: 7, increment: 4, frequencyLimit: 1024),
            ArsenicModel(firstSymbol: 8, lastSymbol: 15, increment: 4, frequencyLimit: 1024),
            ArsenicModel(firstSymbol: 16, lastSymbol: 31, increment: 4, frequencyLimit: 1024),
            ArsenicModel(firstSymbol: 32, lastSymbol: 63, increment: 2, frequencyLimit: 1024),
            ArsenicModel(firstSymbol: 64, lastSymbol: 127, increment: 2, frequencyLimit: 1024),
            ArsenicModel(firstSymbol: 128, lastSymbol: 255, increment: 1, frequencyLimit: 1024),
        ]

        // Stream magic signature: ASCII 'A' (0x41), 's' (0x73).
        let sig0 = try decoder.readBitString(model: &initialModel, bitCount: 8)
        let sig1 = try decoder.readBitString(model: &initialModel, bitCount: 8)
        guard sig0 == 0x41 && sig1 == 0x73 else {
            throw ClassicMacArchiveError.invalidFormat(
                "Invalid Arsenic header signature (expected 'As', got 0x\(String(sig0, radix: 16)) 0x\(String(sig1, radix: 16)))"
            )
        }

        let blockBits = Int(try decoder.readBitString(model: &initialModel, bitCount: 4)) + 9
        guard blockBits >= 9 && blockBits <= 24 else {
            throw ClassicMacArchiveError.corruptedStructure("Invalid Arsenic block size bits \(blockBits)")
        }
        let declaredBlockSize = 1 << blockBits

        var endOfBlocks = try decoder.readSymbol(model: &initialModel) != 0
        var output = Data()
        output.reserveCapacity(expectedLength)

        // RLE4 final decoder state. It is kept from one block to the next. bzip2 starts afresh in each block,
        // and whether StuffIt does is not known: it matters only for a run of equal bytes across the end of a
        // block, and none of the 26 block ends in 16 real disk images has one. A wrong guess fails the checksum.
        var repeatByte: UInt8 = 0
        var repeatCount = 0
        var expectRepeatCount = false

        func emitFinalByte(_ byte: UInt8) {
            if expectRepeatCount {
                expectRepeatCount = false
                let extra = Int(byte)
                for _ in 0..<extra {
                    if output.count < expectedLength {
                        output.append(repeatByte)
                    }
                }
                repeatCount = 0
                return
            }

            if output.count < expectedLength {
                output.append(byte)
            }
            if repeatCount > 0 && byte == repeatByte {
                repeatCount += 1
                if repeatCount == 4 {
                    expectRepeatCount = true
                }
            } else {
                repeatByte = byte
                repeatCount = 1
            }
        }

        while !endOfBlocks {
            selectorModel.reset()
            for i in 0..<mtfModels.count {
                mtfModels[i].reset()
            }
            var mtf = (0..<256).map { UInt8($0) }

            // RLE4 can shrink a block by at most one byte in five (four equal bytes plus a zero repeat
            // count become four bytes), and a repeat count may be left over from the previous block. A
            // larger block must produce more than `expectedLength` bytes in total, so it is corrupt;
            // refusing it early bounds the work per input byte.
            let remainingOutput = expectedLength - output.count
            let maxBlockSize = min(declaredBlockSize, remainingOutput + remainingOutput / 4 + 2)

            let randomized = try decoder.readSymbol(model: &initialModel) != 0
            let transformIndex = Int(try decoder.readBitString(model: &initialModel, bitCount: blockBits))

            var block = [UInt8]()
            block.reserveCapacity(min(maxBlockSize, max(256, expectedLength)))

            // Bijective base-2 zero-run accumulator: selector 0 adds 1*2^k, selector 1 adds 2*2^k.
            var zeroState = 1
            var zeroCount = 0

            while true {
                let sel = try decoder.readSymbol(model: &selectorModel)
                if sel == 0 || sel == 1 {
                    // Check remaining block capacity BEFORE adding or doubling `zeroState` so 63+
                    // consecutive zero-run selectors cannot trap with signed 64-bit Int overflow.
                    let remaining = maxBlockSize - block.count
                    let available = remaining - zeroCount
                    if sel == 0 {
                        guard zeroState <= available else {
                            throw ClassicMacArchiveError.corruptedStructure("Arsenic zero-run exceeds maximum block size")
                        }
                        zeroCount += zeroState
                    } else {
                        guard zeroState <= available / 2 else {
                            throw ClassicMacArchiveError.corruptedStructure("Arsenic zero-run exceeds maximum block size")
                        }
                        zeroCount += 2 * zeroState
                    }
                    // Safely advance bit weight without ever overflowing Int64.
                    zeroState = (zeroState > remaining) ? (remaining + 1) : (zeroState << 1)
                    continue
                }

                // Flush accumulated zero-run (repeating mtf[0]) before processing non-zero selector.
                if zeroCount > 0 {
                    guard block.count + zeroCount <= maxBlockSize else {
                        throw ClassicMacArchiveError.corruptedStructure("Arsenic block exceeds maximum size")
                    }
                    let zeroSym = mtf[0]
                    for _ in 0..<zeroCount {
                        block.append(zeroSym)
                    }
                    zeroCount = 0
                    zeroState = 1
                }

                if sel == 10 {
                    break // End-of-block sentinel
                }

                // Selector 2 = MTF index 1; selectors 3..9 select bucket models covering indices 2..255.
                let mtfIndex: Int
                if sel == 2 {
                    mtfIndex = 1
                } else {
                    mtfIndex = try decoder.readSymbol(model: &mtfModels[sel - 3])
                }

                guard mtfIndex >= 0 && mtfIndex < 256 else {
                    throw ClassicMacArchiveError.corruptedStructure("Arsenic MTF index out of bounds")
                }

                let byte = mtf[mtfIndex]
                // Move-to-front update
                if mtfIndex > 0 {
                    for k in stride(from: mtfIndex, through: 1, by: -1) {
                        mtf[k] = mtf[k - 1]
                    }
                    mtf[0] = byte
                }

                guard block.count < maxBlockSize else {
                    throw ClassicMacArchiveError.corruptedStructure("Arsenic block overflow")
                }
                block.append(byte)
            }

            endOfBlocks = try decoder.readSymbol(model: &initialModel) != 0

            // O(n) Inverse Burrows-Wheeler Transform via LF-mapping (Burrows & Wheeler, 1994).
            let n = block.count
            if n > 0 {
                guard transformIndex >= 0 && transformIndex < n else {
                    throw ClassicMacArchiveError.corruptedStructure("Arsenic BWT primary index out of bounds")
                }

                var counts = [Int](repeating: 0, count: 256)
                for b in block {
                    counts[Int(b)] += 1
                }
                var cumulative = [Int](repeating: 0, count: 256)
                var sum = 0
                for i in 0..<256 {
                    cumulative[i] = sum
                    sum += counts[i]
                }
                var transform = [Int](repeating: 0, count: n)
                for i in 0..<n {
                    let b = Int(block[i])
                    transform[cumulative[b]] = i
                    cumulative[b] += 1
                }

                var idx = transform[transformIndex]
                var randIdx = 0
                var randCount = arsenicRandomTable[0]

                for _ in 0..<n {
                    var byte = block[idx]
                    idx = transform[idx]

                    // Optional Arsenic/bzip2 de-randomization pass
                    if randomized {
                        if randCount == 0 {
                            byte ^= 1
                            randIdx = (randIdx + 1) & 0xFF
                            randCount = arsenicRandomTable[randIdx]
                        }
                        randCount -= 1
                    }

                    emitFinalByte(byte)
                }
            }
        }

        // Verify trailing 32-bit IEEE 802.3 CRC against reconstructed uncompressed output.
        let expectedCRC = try decoder.readBitString(model: &initialModel, bitCount: 32)
        let actualCRC = ClassicMacCRC.crc32(output)
        if expectedCRC != actualCRC {
            throw ClassicMacArchiveError.checksumMismatch(
                context: "Arsenic (Method 15) stream",
                expected: expectedCRC,
                actual: actualCRC
            )
        }

        guard output.count == expectedLength else {
            throw ClassicMacArchiveError.truncatedData(
                "Arsenic output length mismatch (\(output.count) != \(expectedLength))"
            )
        }
        return output
    }
}

// MARK: - Bitstream Readers (LSB-first & MSB-first)

/// LSB-first bitstream reader (least-significant bit of each byte consumed first).
///
/// Used by StuffIt Method 2 (14-bit Unix `compress` LZW) and StuffIt Method 13 (LZSS + Huffman).
struct BitReaderLSB {
    private let bytes: [UInt8]
    private var byteIndex: Int = 0
    private var bitBuffer: UInt64 = 0
    private var bitCount: Int = 0

    /// Initialize an LSB-first bit reader over `data`.
    init(data: Data) {
        self.bytes = Array(data)
    }

    /// Read a single bit (`0` or `1`), or `nil` at end of input.
    mutating func readBit() -> UInt32? {
        return readBits(1)
    }

    /// Read `count` bits (`0...32`) LSB-first, returning `nil` if fewer than `count` bits remain.
    mutating func readBits(_ count: Int) -> UInt32? {
        guard count > 0, count <= 32 else { return count == 0 ? 0 : nil }
        while bitCount < count {
            guard byteIndex < bytes.count else { return nil }
            bitBuffer |= UInt64(bytes[byteIndex]) << bitCount
            byteIndex += 1
            bitCount += 8
        }
        let mask: UInt64 = (count == 32) ? 0xFFFF_FFFF : ((UInt64(1) << count) - 1)
        let result = UInt32(bitBuffer & mask)
        bitBuffer >>= count
        bitCount -= count
        return result
    }

    /// Discard `count` bits (used to realign Unix `compress` 8-code groups).
    mutating func skipBits(_ count: Int) {
        var remaining = count
        while remaining > 0 {
            let chunk = min(remaining, 16)
            _ = readBits(chunk)
            remaining -= chunk
        }
    }
}

/// MSB-first bitstream reader (most-significant bit of each byte consumed first).
///
/// Used by StuffIt Method 3 (Static Huffman) and StuffIt Method 15 (Arsenic arithmetic decoder).
struct BitReaderMSB {
    private let bytes: [UInt8]
    private var byteIndex: Int = 0
    private var bitBuffer: UInt64 = 0
    private var bitCount: Int = 0

    /// Initialize an MSB-first bit reader over `data`.
    init(data: Data) {
        self.bytes = Array(data)
    }

    /// Read a single bit (`0` or `1`), or `nil` at end of input.
    mutating func readBit() -> UInt32? {
        return readBits(1)
    }

    /// Read `count` bits (`0...32`) MSB-first, returning `nil` if fewer than `count` bits remain.
    mutating func readBits(_ count: Int) -> UInt32? {
        guard count > 0, count <= 32 else { return count == 0 ? 0 : nil }
        while bitCount < count {
            guard byteIndex < bytes.count else { return nil }
            bitBuffer = (bitBuffer << 8) | UInt64(bytes[byteIndex])
            byteIndex += 1
            bitCount += 8
        }
        bitCount -= count
        let mask: UInt64 = (count == 32) ? 0xFFFF_FFFF : ((UInt64(1) << count) - 1)
        return UInt32((bitBuffer >> bitCount) & mask)
    }
}
