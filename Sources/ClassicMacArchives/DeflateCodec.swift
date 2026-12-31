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
import Utilities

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
        do {
            return Data(try Inflate.raw([UInt8](data), maxOutputBytes: maxOutputBytes).output)
        } catch Inflate.Failure.corrupted(let reason) {
            throw ClassicMacArchiveError.corruptedStructure("DEFLATE data: \(reason)")
        } catch Inflate.Failure.outputLimitExceeded {
            throw ClassicMacArchiveError.corruptedStructure("DEFLATE output exceeds \(maxOutputBytes)-byte safety limit")
        }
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
                if length < Inflate.lengthBase[idx + 1] {
                    lenIdx = idx
                    break
                }
            }
        }
        emitFixedLiteral(&writer, symbol: 257 + lenIdx)
        let lExtra = Inflate.lengthExtraBits[lenIdx]
        if lExtra > 0 {
            writer.writeBits(UInt32(length - Inflate.lengthBase[lenIdx]), count: lExtra)
        }

        // Fixed Huffman distance symbols 0..29 are 5-bit codes written MSB-first (RFC 1951 §3.2.6).
        var distIdx = 29
        for idx in 0..<29 {
            if distance < Inflate.distanceBase[idx + 1] {
                distIdx = idx
                break
            }
        }
        writer.writeHuffmanCode(UInt32(distIdx), bitLength: 5)
        let dExtra = Inflate.distanceExtraBits[distIdx]
        if dExtra > 0 {
            writer.writeBits(UInt32(distance - Inflate.distanceBase[distIdx]), count: dExtra)
        }
    }

    // MARK: - Bitstream Writer (RFC 1951 §3.1.1)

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
