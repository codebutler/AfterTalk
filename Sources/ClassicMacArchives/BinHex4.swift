// BinHex4.swift
// ClassicMacArchives
//
// Full BinHex 4.0 (.hqx, RFC 1741) decoder & encoder with preamble stripping,
// 6-bit alphabet decoding, 0x90 RLE decompression, and CRC-16-CCITT verification
// (WASI/Linux/macOS safe).

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
import ClassicMacFormats
import Utilities

/// Pure-Swift BinHex 4.0 (`.hqx`) decoder and encoder implementing RFC 1741.
///
/// Authoritative references:
/// - P. Faltstrom, D. Crocker, E. Fair, *RFC 1741: MIME Content Type for BinHex Encoded Files* (Dec 1994)
/// - Yves Lempereur, *BinHex 4.0 Format Specification* (1985)
///
/// ### Three-Layer Encoding Pipeline (RFC 1741 Section 3)
/// 1. **Layer 1 (Binary Frame):**
///    ```
///    [nameLen: 1B (1..63)] [name: nameLen B MacRoman] [version: 1B (0x00)]
///    [fileType: 4B] [creator: 4B] [finderFlags: 2B BE]
///    [dataLen: 4B BE] [rsrcLen: 4B BE] [headerCRC: 2B BE]
///    [dataFork: dataLen B] [dataCRC: 2B BE]
///    [resourceFork: rsrcLen B] [rsrcCRC: 2B BE]
///    ```
///    All three CRCs use CRC-16-CCITT/XMODEM (`0x1021`, init `0x0000`, unreflected).
/// 2. **Layer 2 (Run-Length Encoding — `RLE90`):**
///    Escape byte `0x90`: `0x90 0x00` encodes a literal `0x90`; `0x90 N` (`N >= 1`) repeats the
///    preceding emitted byte `N - 1` additional times (total run length `N`).
/// 3. **Layer 3 (6-to-8-Bit ASCII Armor):**
///    Wrapped between opening and closing `:` delimiters following the preamble line
///    `(This file must be converted with BinHex 4.0)`, encoding 6-bit groups using the
///    64-character BinHex alphabet, wrapped at 64 characters per line.
public enum BinHex4 {
    /// Default upper bound (256 MB) on RLE90-expanded BinHex 4.0 output to defend against RLE bombs.
    public static let defaultMaxDecodedBytes = 256 * 1024 * 1024

    /// Standard RFC 1741 Section 3 preamble line required before the opening `:`.
    public static let preamble = "(This file must be converted with BinHex 4.0)"

    /// Exact 64-character RFC 1741 6-bit encoding alphabet (indices `0...63`).
    ///
    /// Omits visually ambiguous or transport-unsafe characters (`7`, `O`, `g`, `n`, `o`, `:`, etc.).
    private static let alphabetBytes: [UInt8] = Array(
        "!\"#$%&'()*+,-012345689@ABCDEFGHIJKLMNPQRSTUVXYZ[`abcdefhijklmpqr".utf8
    )

    /// 256-entry O(1) reverse lookup table mapping ASCII byte -> 6-bit value (`0...63`), or `0xFF` if invalid.
    private static let decodeTable: [UInt8] = {
        var table = [UInt8](repeating: 0xFF, count: 256)
        for (idx, byte) in alphabetBytes.enumerated() {
            table[Int(byte)] = UInt8(idx)
        }
        return table
    }()

    /// Quick detection check for the BinHex 4.0 preamble line within the first 4 KB.
    ///
    /// RFC 1741 allows other text before the preamble, so its position proves nothing. StuffIt and PKZIP
    /// archives are excluded by their signature at offset 0: they can hold an uncompressed ReadMe that
    /// quotes the preamble.
    public static func isBinHex(_ data: Data) -> Bool {
        guard !data.isEmpty, !StuffItArchive.isStuffIt(data), !MacZipArchive.isZip(data) else { return false }
        let prefixLen = min(data.count, 4096)
        guard let slice = data.safeSubdata(offset: 0, length: prefixLen) else { return false }
        return findSubsequence(Array("(This file must be converted with BinHex".utf8), in: slice) != nil
    }

    /// Pure-Swift byte-subsequence search (avoids Foundation `Data.range(of:)` for WASI `FoundationEssentials` safety).
    private static func findSubsequence(_ needle: [UInt8], in haystack: Data) -> Data.Index? {
        guard !needle.isEmpty, haystack.count >= needle.count else { return nil }
        let limit = haystack.endIndex - needle.count
        var i = haystack.startIndex
        while i <= limit {
            var matched = true
            for j in 0..<needle.count {
                if haystack[i + j] != needle[j] {
                    matched = false
                    break
                }
            }
            if matched { return i }
            i += 1
        }
        return nil
    }

    /// Decode a BinHex 4.0 (`.hqx`) stream into a `ClassicMacFile` using a deterministic byte state machine.
    ///
    /// Strips any leading email/Usenet headers up through the `(This file must be converted with BinHex`
    /// line, scans for the opening `:`, decodes 6-bit symbols ignoring ASCII whitespace (`CR`, `LF`,
    /// space, tab) until the closing `:`, expands `0x90` RLE runs, and verifies all three
    /// CRC-16-CCITT checksums (header, data fork, resource fork).
    ///
    /// - Throws: ``ClassicMacArchiveError/invalidFormat(_:)``, ``ClassicMacArchiveError/truncatedData(_:)``,
    ///   or ``ClassicMacArchiveError/checksumMismatch(context:expected:actual:)``.
    public static func decode(_ data: Data, maxDecodedBytes: Int = defaultMaxDecodedBytes) throws -> ClassicMacFile {
        var expandedBytes = 0
        return try decode(data, maxDecodedBytes: maxDecodedBytes, expandedBytes: &expandedBytes)
    }

    /// ``decode(_:maxDecodedBytes:)`` that also reports how much data the run-length encoding expanded to.
    ///
    /// - Parameter expandedBytes: Set even when decoding fails afterwards, for example on a wrong checksum,
    ///   so that a caller can count the work a damaged file caused. An upper bound if the expansion itself fails.
    static func decode(_ data: Data, maxDecodedBytes: Int, expandedBytes: inout Int) throws -> ClassicMacFile {
        // 1. Locate preamble marker and advance to end of preamble line (RFC 1741 Section 3).
        let marker = Array("(This file must be converted with BinHex".utf8)
        guard let markerStart = findSubsequence(marker, in: data) else {
            throw ClassicMacArchiveError.invalidFormat("Missing BinHex 4.0 preamble line")
        }

        var idx = markerStart + marker.count
        while idx < data.endIndex && data[idx] != 0x0A && data[idx] != 0x0D {
            idx = data.index(after: idx)
        }

        // Advance past newlines/blank lines to the opening ':' delimiter (0x3A).
        while idx < data.endIndex && data[idx] != 0x3A {
            idx = data.index(after: idx)
        }
        guard idx < data.endIndex else {
            throw ClassicMacArchiveError.invalidFormat("Missing opening ':' in BinHex 4.0 stream")
        }
        idx = data.index(after: idx)

        // 2. Decode 6-bit ASCII symbols MSB-first into an 8-bit RLE stream until closing ':'.
        var rawStream = Data()
        rawStream.reserveCapacity((data.endIndex - idx) * 3 / 4)

        var bitBuffer: UInt32 = 0
        var bitCount = 0
        var foundClosingColon = false

        while idx < data.endIndex {
            let byte = data[idx]
            idx = data.index(after: idx)

            if byte == 0x3A { // Closing ':'
                foundClosingColon = true
                break
            }
            // RFC 1741 allows arbitrary CR, LF, space, and horizontal tab breaks between 6-bit symbols.
            if byte == 0x0D || byte == 0x0A || byte == 0x20 || byte == 0x09 {
                continue
            }

            let val = decodeTable[Int(byte)]
            guard val != 0xFF else {
                throw ClassicMacArchiveError.invalidFormat("Invalid BinHex 4.0 character 0x\(String(byte, radix: 16))")
            }

            bitBuffer = (bitBuffer << 6) | UInt32(val)
            bitCount += 6
            if bitCount >= 8 {
                bitCount -= 8
                rawStream.append(UInt8((bitBuffer >> bitCount) & 0xFF))
            }
        }

        guard foundClosingColon else {
            throw ClassicMacArchiveError.truncatedData("Missing closing ':' in BinHex 4.0 stream")
        }

        // 3. Expand Layer-2 0x90 run-length encoding within the configured memory budget.
        // Each 3-byte `B 0x90 N` sequence yields at most 255 bytes, so 128 per input byte is never too low.
        expandedBytes = min(maxDecodedBytes, rawStream.count.multipliedReportingOverflow(by: 128).overflow ? Int.max : rawStream.count * 128)
        let unpacked = try decodeRLE90(rawStream, maxDecodedBytes: maxDecodedBytes)
        expandedBytes = unpacked.count

        // 4. Parse Layer-1 header and verify header CRC-16-CCITT.
        guard unpacked.count >= 2 else {
            throw ClassicMacArchiveError.truncatedData("BinHex decoded stream is empty")
        }
        let nameLen = Int(unpacked[0])
        guard nameLen >= 1 && nameLen <= 63 else {
            throw ClassicMacArchiveError.invalidFormat("BinHex filename length out of range: \(nameLen)")
        }

        // Fixed header structure: nameLen(1) + name(nameLen) + version(1) + type(4) + creator(4)
        //                       + flags(2) + dataLen(4) + rsrcLen(4), followed by 2-byte CRC.
        let headerBodyLength = 1 + nameLen + 1 + 4 + 4 + 2 + 4 + 4
        guard unpacked.count >= headerBodyLength + 2 else {
            throw ClassicMacArchiveError.truncatedData("BinHex header truncated")
        }

        let headerBytes = unpacked.subdata(in: 0..<headerBodyLength)
        let expectedHeaderCRC = unpacked.readUInt16(at: headerBodyLength)
        let actualHeaderCRC = ClassicMacCRC.ccitt(headerBytes)
        guard expectedHeaderCRC == actualHeaderCRC else {
            throw ClassicMacArchiveError.checksumMismatch(
                context: "BinHex 4.0 header",
                expected: UInt32(expectedHeaderCRC),
                actual: UInt32(actualHeaderCRC)
            )
        }

        let nameData = unpacked.subdata(in: 1..<(1 + nameLen))
        let filename = MacRomanCodec.decode(nameData) ?? "Untitled"

        // Skip 1-byte version field immediately after the MacRoman filename.
        let metaOffset = 1 + nameLen + 1
        let fileType = ClassicMacFormats.FourCharCode(unpacked.readUInt32(at: metaOffset))
        let creator = ClassicMacFormats.FourCharCode(unpacked.readUInt32(at: metaOffset + 4))
        let finderFlags = FinderFlags(rawValue: unpacked.readUInt16(at: metaOffset + 8))
        let dataLen = unpacked.readLength(at: metaOffset + 10)
        let rsrcLen = unpacked.readLength(at: metaOffset + 14)

        var cursor = headerBodyLength + 2

        // 5. Extract data fork and verify trailing CRC-16-CCITT (present even when dataLen == 0).
        guard let dataFork = unpacked.safeSubdata(offset: cursor, length: dataLen),
              cursor + dataLen + 2 <= unpacked.count else {
            throw ClassicMacArchiveError.truncatedData("BinHex data fork truncated (expected \(dataLen) bytes)")
        }
        cursor += dataLen
        let expectedDataCRC = unpacked.readUInt16(at: cursor)
        let actualDataCRC = ClassicMacCRC.ccitt(dataFork)
        guard expectedDataCRC == actualDataCRC else {
            throw ClassicMacArchiveError.checksumMismatch(
                context: "BinHex 4.0 data fork",
                expected: UInt32(expectedDataCRC),
                actual: UInt32(actualDataCRC)
            )
        }
        cursor += 2

        // 6. Extract resource fork and verify trailing CRC-16-CCITT (present even when rsrcLen == 0).
        guard let resourceFork = unpacked.safeSubdata(offset: cursor, length: rsrcLen),
              cursor + rsrcLen + 2 <= unpacked.count else {
            throw ClassicMacArchiveError.truncatedData("BinHex resource fork truncated (expected \(rsrcLen) bytes)")
        }
        cursor += rsrcLen
        let expectedRsrcCRC = unpacked.readUInt16(at: cursor)
        let actualRsrcCRC = ClassicMacCRC.ccitt(resourceFork)
        guard expectedRsrcCRC == actualRsrcCRC else {
            throw ClassicMacArchiveError.checksumMismatch(
                context: "BinHex 4.0 resource fork",
                expected: UInt32(expectedRsrcCRC),
                actual: UInt32(actualRsrcCRC)
            )
        }

        return ClassicMacFile(
            filename: filename,
            fileType: fileType,
            creator: creator,
            finderFlags: finderFlags,
            dataFork: dataFork,
            resourceFork: resourceFork
        )
    }

    /// Encode a `ClassicMacFile` into standard RFC 1741 BinHex 4.0 (`.hqx`) ASCII text.
    ///
    /// Produces the standard preamble, 64-character wrapped lines bounded by `:` delimiters,
    /// `0x90` RLE compression, and valid CRC-16-CCITT checksums over the header, data fork, and
    /// resource fork.
    public static func encode(_ file: ClassicMacFile) -> Data {
        let effectiveName = ClassicMacFile.sanitizeMacRomanBytes(file.filename, maxBytes: 63)

        var header = Data()
        header.append(UInt8(effectiveName.count))
        header.append(contentsOf: effectiveName)
        header.append(0x00) // Version byte (always 0 in BinHex 4.0)
        header.append(contentsOf: file.fileType.bytes)
        header.append(contentsOf: file.creator.bytes)
        header.appendUInt16BE(file.finderFlags.rawValue)
        header.appendUInt32BE(UInt32(clamping: file.dataFork.count))
        header.appendUInt32BE(UInt32(clamping: file.resourceFork.count))

        // Assemble Layer-1 payload: header + CRC, data fork + CRC, resource fork + CRC.
        var payload = Data()
        payload.append(header)
        payload.appendUInt16BE(ClassicMacCRC.ccitt(header))
        payload.append(file.dataFork)
        payload.appendUInt16BE(ClassicMacCRC.ccitt(file.dataFork))
        payload.append(file.resourceFork)
        payload.appendUInt16BE(ClassicMacCRC.ccitt(file.resourceFork))

        // Apply Layer-2 RLE90 compression.
        let rle = encodeRLE90(payload)

        // Apply Layer-3 6-bit ASCII armor delimited by ':' (0x3A).
        var encodedChars: [UInt8] = [0x3A]
        var bitBuffer: UInt32 = 0
        var bitCount = 0
        for byte in rle {
            bitBuffer = (bitBuffer << 8) | UInt32(byte)
            bitCount += 8
            while bitCount >= 6 {
                bitCount -= 6
                let idx = Int((bitBuffer >> bitCount) & 0x3F)
                encodedChars.append(alphabetBytes[idx])
            }
        }
        // Pad any final partial 6-bit group on the right with zero bits per RFC 1741.
        if bitCount > 0 {
            let idx = Int((bitBuffer << (6 - bitCount)) & 0x3F)
            encodedChars.append(alphabetBytes[idx])
        }
        encodedChars.append(0x3A)

        // Emit RFC 1741 preamble and wrap encoded text to 64 characters per line.
        var out = Data()
        out.append(contentsOf: preamble.utf8)
        out.append(0x0A)
        out.append(0x0A)
        var pos = 0
        let lineWidth = 64
        while pos < encodedChars.count {
            let end = min(pos + lineWidth, encodedChars.count)
            out.append(contentsOf: encodedChars[pos..<end])
            out.append(0x0A)
            pos = end
        }
        return out
    }

    // MARK: - RLE90 (Shared Algorithm with StuffIt Method 1)

    /// Decompress a BinHex 4.0 / StuffIt Method 1 `0x90`-escaped run-length stream.
    ///
    /// Escape rules (RFC 1741 Section 3):
    /// - `0x90 0x00` emits a literal `0x90` (and sets `lastByte = 0x90` so a following `0x90 N` can repeat `0x90`).
    /// - `0x90 N` (`N >= 1`) emits `N - 1` additional copies of `lastByte` (total run length `N`).
    /// - Any other byte `B` is emitted verbatim and becomes `lastByte`.
    ///
    /// Enforces `maxDecodedBytes` before appending every byte or run so crafted RLE bombs cannot exhaust memory.
    ///
    /// - Parameter stopsAtLimit: Return the first `maxDecodedBytes` bytes of longer output instead of throwing. For
    ///   callers that know how long the output must be, such as StuffIt.
    public static func decodeRLE90(
        _ input: Data,
        maxDecodedBytes: Int = defaultMaxDecodedBytes,
        stopsAtLimit: Bool = false
    ) throws -> Data {
        guard maxDecodedBytes >= 0 else {
            throw ClassicMacArchiveError.corruptedStructure("Negative RLE90 output budget")
        }
        var output = Data()
        output.reserveCapacity(min(input.count, maxDecodedBytes))

        var lastByte: UInt8 = 0
        var hasLastByte = false
        var idx = input.startIndex

        while idx < input.endIndex {
            if stopsAtLimit, output.count == maxDecodedBytes { break }
            let b = input[idx]
            idx = input.index(after: idx)

            if b == 0x90 {
                guard idx < input.endIndex else {
                    throw ClassicMacArchiveError.truncatedData("Truncated 0x90 RLE escape sequence")
                }
                let count = input[idx]
                idx = input.index(after: idx)
                if count == 0 {
                    // Escaped literal 0x90; updates lastByte so 0x90 0x00 0x90 N repeats 0x90.
                    guard output.count < maxDecodedBytes else {
                        throw ClassicMacArchiveError.corruptedStructure(
                            "RLE90 output exceeds maximum allowed limit (\(maxDecodedBytes) bytes)"
                        )
                    }
                    output.append(0x90)
                    lastByte = 0x90
                    hasLastByte = true
                } else {
                    guard hasLastByte else {
                        throw ClassicMacArchiveError.corruptedStructure("RLE90 repeat without preceding byte")
                    }
                    // `count` is total run length including the already-emitted `lastByte`.
                    let run = Int(count) - 1
                    let extra = stopsAtLimit ? min(run, maxDecodedBytes - output.count) : run
                    if extra > 0 {
                        guard extra <= maxDecodedBytes - output.count else {
                            throw ClassicMacArchiveError.corruptedStructure(
                                "RLE90 output exceeds maximum allowed limit (\(maxDecodedBytes) bytes)"
                            )
                        }
                        output.append(contentsOf: repeatElement(lastByte, count: extra))
                    }
                }
            } else {
                guard output.count < maxDecodedBytes else {
                    throw ClassicMacArchiveError.corruptedStructure(
                        "RLE90 output exceeds maximum allowed limit (\(maxDecodedBytes) bytes)"
                    )
                }
                output.append(b)
                lastByte = b
                hasLastByte = true
            }
        }
        return output
    }

    /// Compress bytes using BinHex 4.0 / StuffIt Method 1 `0x90`-escaped run-length encoding.
    ///
    /// Encodes runs of 4..255 identical bytes as `[byte, 0x90, count]` (or `[0x90, 0x00, 0x90, count]`
    /// for runs of `0x90`), escaping isolated `0x90` literals as `[0x90, 0x00]`.
    public static func encodeRLE90(_ input: Data) -> Data {
        var output = Data()
        output.reserveCapacity(input.count)
        let bytes = Array(input)
        var i = 0
        while i < bytes.count {
            let b = bytes[i]
            var run = 1
            while i + run < bytes.count && bytes[i + run] == b && run < 255 {
                run += 1
            }
            if b == 0x90 {
                if run >= 4 {
                    output.append(0x90)
                    output.append(0x00)
                    output.append(0x90)
                    output.append(UInt8(run))
                } else {
                    for _ in 0..<run {
                        output.append(0x90)
                        output.append(0x00)
                    }
                }
            } else if run >= 4 {
                output.append(b)
                output.append(0x90)
                output.append(UInt8(run))
            } else {
                for _ in 0..<run {
                    output.append(b)
                }
            }
            i += run
        }
        return output
    }
}
