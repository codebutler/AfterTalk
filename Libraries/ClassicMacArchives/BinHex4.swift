// BinHex4.swift
// ClassicMacArchives
//
// Full BinHex 4.0 (.hqx, RFC 1741) decoder & encoder with preamble stripping,
// 6-bit alphabet decoding, 0x90 RLE decompression, and CRC-16-CCITT verification
// (WASI/Linux/macOS safe).

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
import Utilities

/// BinHex 4.0 (`.hqx`) decoder and encoder.
public enum BinHex4 {
    /// Standard BinHex 4.0 preamble line.
    public static let preamble = "(This file must be converted with BinHex 4.0)"

    /// Exact 64-character BinHex 4.0 6-bit encoding alphabet.
    private static let alphabetBytes: [UInt8] = Array(
        "!\"#$%&'()*+,-012345689@ABCDEFGHIJKLMNPQRSTUVXYZ[`abcdefhijklmpqr".utf8
    )

    /// Reverse lookup table from ASCII byte -> 6-bit value (0..63), or 0xFF if invalid.
    private static let decodeTable: [UInt8] = {
        var table = [UInt8](repeating: 0xFF, count: 256)
        for (idx, byte) in alphabetBytes.enumerated() {
            table[Int(byte)] = UInt8(idx)
        }
        return table
    }()

    /// Quick detection check for BinHex 4.0 text preamble.
    public static func isBinHex(_ data: Data) -> Bool {
        guard !data.isEmpty else { return false }
        let prefixLen = min(data.count, 4096)
        guard let slice = data.safeSubdata(offset: 0, length: prefixLen) else { return false }
        return findSubsequence(Array("(This file must be converted with BinHex".utf8), in: slice) != nil
    }

    /// Pure-Swift subsequence search (works identically on macOS, Linux, and WASI FoundationEssentials).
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

    /// Decode a BinHex 4.0 `.hqx` payload into a `ClassicMacFile`.
    public static func decode(_ data: Data) throws -> ClassicMacFile {
        // 1. Locate preamble line
        let marker = Array("(This file must be converted with BinHex".utf8)
        guard let markerStart = findSubsequence(marker, in: data) else {
            throw ClassicMacArchiveError.invalidFormat("Missing BinHex 4.0 preamble line")
        }

        // Advance past the end of the preamble line
        var idx = markerStart + marker.count
        while idx < data.endIndex && data[idx] != 0x0A && data[idx] != 0x0D {
            idx = data.index(after: idx)
        }

        // Find opening ':'
        while idx < data.endIndex && data[idx] != 0x3A { // ':'
            idx = data.index(after: idx)
        }
        guard idx < data.endIndex else {
            throw ClassicMacArchiveError.invalidFormat("Missing opening ':' in BinHex 4.0 stream")
        }
        idx = data.index(after: idx)

        // 2. Decode 6-bit characters until closing ':'
        var rawStream = Data()
        rawStream.reserveCapacity((data.endIndex - idx) * 3 / 4)

        var bitBuffer: UInt32 = 0
        var bitCount = 0
        var foundClosingColon = false

        while idx < data.endIndex {
            let byte = data[idx]
            idx = data.index(after: idx)

            if byte == 0x3A { // ':'
                foundClosingColon = true
                break
            }
            // Ignore CR, LF, space, tab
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

        // 3. Decompress 0x90 RLE
        let unpacked = try decodeRLE90(rawStream)

        // 4. Parse header + verify CRC-16-CCITT
        guard unpacked.count >= 2 else {
            throw ClassicMacArchiveError.truncatedData("BinHex decoded stream is empty")
        }
        let nameLen = Int(unpacked[0])
        guard nameLen >= 1 && nameLen <= 63 else {
            throw ClassicMacArchiveError.invalidFormat("BinHex filename length out of range: \(nameLen)")
        }

        // Header layout: nameLen(1) + name(nameLen) + version(1) + type(4) + creator(4) + flags(2) + dataLen(4) + rsrcLen(4)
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

        let metaOffset = 1 + nameLen + 1 // skip version byte
        let fileType = Utilities.FourCharCode(unpacked.readUInt32(at: metaOffset))
        let creator = Utilities.FourCharCode(unpacked.readUInt32(at: metaOffset + 4))
        let finderFlags = FinderFlags(rawValue: unpacked.readUInt16(at: metaOffset + 8))
        let dataLen = Int(unpacked.readUInt32(at: metaOffset + 10))
        let rsrcLen = Int(unpacked.readUInt32(at: metaOffset + 14))

        var cursor = headerBodyLength + 2

        // 5. Extract & verify data fork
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

        // 6. Extract & verify resource fork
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

    /// Encode a `ClassicMacFile` into BinHex 4.0 (`.hqx`) ASCII text.
    public static func encode(_ file: ClassicMacFile) -> Data {
        let sanitized = MacRomanCodec.sanitizeFilename(file.filename, forHFSPlus: false)
        let nameBytes = Array(MacRomanCodec.encodeWithReplacement(sanitized).prefix(63))
        let effectiveName = nameBytes.isEmpty ? Array("Untitled".utf8) : nameBytes

        var header = Data()
        header.append(UInt8(effectiveName.count))
        header.append(contentsOf: effectiveName)
        header.append(0x00) // version
        header.append(contentsOf: file.fileType.bytes)
        header.append(contentsOf: file.creator.bytes)
        header.appendUInt16BE(file.finderFlags.rawValue)
        header.appendUInt32BE(UInt32(clamping: file.dataFork.count))
        header.appendUInt32BE(UInt32(clamping: file.resourceFork.count))

        var payload = Data()
        payload.append(header)
        payload.appendUInt16BE(ClassicMacCRC.ccitt(header))
        payload.append(file.dataFork)
        payload.appendUInt16BE(ClassicMacCRC.ccitt(file.dataFork))
        payload.append(file.resourceFork)
        payload.appendUInt16BE(ClassicMacCRC.ccitt(file.resourceFork))

        let rle = encodeRLE90(payload)

        var encodedChars: [UInt8] = [0x3A] // opening ':'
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
        if bitCount > 0 {
            let idx = Int((bitBuffer << (6 - bitCount)) & 0x3F)
            encodedChars.append(alphabetBytes[idx])
        }
        encodedChars.append(0x3A) // closing ':'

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

    /// Decompress BinHex 4.0 / StuffIt RLE90 stream.
    public static func decodeRLE90(_ input: Data) throws -> Data {
        var output = Data()
        output.reserveCapacity(input.count)

        var lastByte: UInt8 = 0
        var hasLastByte = false
        var idx = input.startIndex

        while idx < input.endIndex {
            let b = input[idx]
            idx = input.index(after: idx)

            if b == 0x90 {
                guard idx < input.endIndex else {
                    throw ClassicMacArchiveError.truncatedData("Truncated 0x90 RLE escape sequence")
                }
                let count = input[idx]
                idx = input.index(after: idx)
                if count == 0 {
                    output.append(0x90)
                    lastByte = 0x90
                    hasLastByte = true
                } else {
                    guard hasLastByte else {
                        throw ClassicMacArchiveError.corruptedStructure("RLE90 repeat without preceding byte")
                    }
                    if count > 1 {
                        output.append(contentsOf: repeatElement(lastByte, count: Int(count) - 1))
                    }
                }
            } else {
                output.append(b)
                lastByte = b
                hasLastByte = true
            }
        }
        return output
    }

    /// Compress bytes using BinHex 4.0 / StuffIt RLE90 encoding.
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
