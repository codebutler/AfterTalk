// MacBinary.swift
// ClassicMacArchives
//
// Full MacBinary I, II, and III encoder & decoder with CRC-16-CCITT validation
// and MacBinary I heuristic detection (WASI/Linux/macOS safe).

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
import ClassicMacFormats
import Utilities

/// MacBinary container specification version.
///
/// - `v1`: Original 1985 MacBinary specification (no CRC, high byte of Finder flags only, no Get Info comment).
/// - `v2`: Dennis Brothers *MacBinary II Standard* (1987): adds low Finder flags byte (offset 101),
///   Get Info comment length (99..100), secondary header length (120..121), version bytes (122=129, 123=129),
///   and CRC-16-CCITT at 124..125.
/// - `v3`: Leonard Rosenthol *MacBinary III Standard* (1996): adds `'mBIN'` signature at 102..105,
///   filename script code at 106, extended Finder flags at 107, and upload version 130 at offset 122.
public enum MacBinaryVersion: Int, Equatable, Sendable {
    /// MacBinary I (1985).
    case v1 = 1
    /// MacBinary II (1987, version byte 129 + CRC-16-CCITT).
    case v2 = 2
    /// MacBinary III (1996, `'mBIN'` signature + version byte 130 + CRC-16-CCITT).
    case v3 = 3
}

/// Pure-Swift MacBinary I, II, and III decoder and encoder.
///
/// Implements the 128-byte binary header and 128-byte block-padded stream layout defined by:
/// - Dennis Brothers, *MacBinary II Standard* (May 1987)
/// - Leonard Rosenthol, *MacBinary III Standard* (December 1996)
///
/// ### 128-Byte Header Binary Layout (All Multi-Byte Fields Big-Endian)
/// ```
/// Offset  Size  Field
/// ──────  ────  ───────────────────────────────────────────────────────────────
///   0       1   Old version number (must be 0)
///   1       1   Filename length (1..63)
///   2..64  63   MacRoman filename (zero-padded)
///  65..68   4   HFS File Type (FourCharCode)
///  69..72   4   HFS File Creator (FourCharCode)
///  73       1   Original Finder flags high byte (bits 8..15)
///  74       1   Zero fill (must be 0)
///  75..76   2   Vertical icon position (Int16)
///  77..78   2   Horizontal icon position (Int16)
///  79..80   2   Window / folder ID (UInt16)
///  81       1   Protected flag (bit 0)
///  82       1   Zero fill (must be 0 in MacBinary I/II)
///  83..86   4   Data fork length (UInt32)
///  87..90   4   Resource fork length (UInt32)
///  91..94   4   Creation date (seconds since 1904-01-01 UTC)
///  95..98   4   Modification date (seconds since 1904-01-01 UTC)
///  99..100  2   Get Info comment length (UInt16, MacBinary II+)
/// 101       1   Finder flags low byte (bits 0..7, MacBinary II+)
/// 102..105  4   MacBinary III signature 'mBIN' (0x6D42494E)
/// 106       1   Filename script code (MacBinary III, FXInfo.fdScript)
/// 107       1   Extended Finder flags (MacBinary III, FXInfo.fdXFlags)
/// 108..119 12   Unused / total unpacked length
/// 120..121  2   Secondary header length (UInt16, padded to 128B boundary)
/// 122       1   MacBinary upload version (129 = II, 130 = III)
/// 123       1   Minimum MacBinary version needed to read (129)
/// 124..125  2   CRC-16-CCITT/XMODEM of header bytes 0..<124
/// 126..127  2   Reserved (0)
/// ```
///
/// ### Stream Payload Layout
/// `[128B Header]` → `[Optional Secondary Header, padded to 128B]` → `[Data Fork, padded to 128B]`
/// → `[Resource Fork, padded to 128B]` → `[Optional Get Info Comment (MacRoman)]`.
public enum MacBinary {
    /// Fixed size of the main MacBinary header (128 bytes).
    private static let headerSize = 128
    /// Block alignment quantum for secondary header and forks (128 bytes, XMODEM sector heritage).
    private static let blockSize = 128
    /// Four-byte MacBinary III signature `'mBIN'` (`0x6D42494E`) at header offsets `102..105`.
    private static let macBinaryIIISignature: UInt32 = 0x6D42_494E

    /// Detect whether `data` conforms to MacBinary III, MacBinary II, or MacBinary I.
    ///
    /// Follows the official MacBinary III detection decision tree:
    /// 1. Verify fixed invariants: `count >= 128`, byte `0 == 0`, byte `74 == 0`, `nameLen` in `1...63`.
    /// 2. **MacBinary III:** signature at `102..105 == 'mBIN'`, CRC-16-CCITT(`0..<124`) matches `124..125`, and fork lengths fit within `data.count`.
    /// 3. **MacBinary II:** byte `82 == 0`, upload version `>= 129`, min version `<= 129`, CRC-16-CCITT matches, and fork lengths fit.
    ///    Both version bytes may also be zero, as Retro68 writes them, if the CRC is not.
    /// 4. **MacBinary I heuristic:** byte `82 == 0`, bytes `101..<126` are all zero, filename contains no NUL bytes, and `data.count` matches the 128-byte padded fork total within one trailing block.
    public static func detectVersion(_ data: Data) -> MacBinaryVersion? {
        guard data.count >= headerSize else { return nil }
        guard let oldVersion = data.byte(at: 0), oldVersion == 0 else { return nil }
        guard let nameLen = data.byte(at: 1), nameLen >= 1, nameLen <= 63 else { return nil }
        guard let zero74 = data.byte(at: 74), zero74 == 0 else { return nil }

        let sig = data.readUInt32(at: 102)
        let storedCRC = data.readUInt16(at: 124)
        let computedCRC = ClassicMacCRC.ccitt(data.safeSubdata(offset: 0, length: 124) ?? Data())

        let dataLen = data.readLength(at: 83)
        let rsrcLen = data.readLength(at: 87)
        let commentLen = Int(data.readUInt16(at: 99))
        let secHeaderLen = Int(data.readUInt16(at: 120))

        // MacBinary III: 'mBIN' signature at offset 102 + valid CRC-16-CCITT over bytes 0..<124
        if sig == macBinaryIIISignature && storedCRC == computedCRC {
            guard boundsPlausible(
                totalSize: data.count,
                secHeaderLen: secHeaderLen,
                dataLen: dataLen,
                rsrcLen: rsrcLen,
                commentLen: commentLen
            ) else { return nil }
            return .v3
        }

        // MacBinary II: zero byte at 82, version >= 129, minimum reader version <= 129, valid CRC
        let zero82 = data.byte(at: 82) ?? 1
        let uploadVer = data.byte(at: 122) ?? 0
        let minVer = data.byte(at: 123) ?? 0
        // Retro68, the compiler for classic Macs, writes the CRC but leaves both version bytes zero. A CRC of zero
        // proves nothing then, because MacBinary I has zeros there too.
        let hasVersion = (uploadVer >= 129 && minVer <= 129) || (uploadVer == 0 && minVer == 0 && storedCRC != 0)
        if zero82 == 0 && hasVersion && storedCRC == computedCRC {
            guard boundsPlausible(
                totalSize: data.count,
                secHeaderLen: secHeaderLen,
                dataLen: dataLen,
                rsrcLen: rsrcLen,
                commentLen: commentLen
            ) else { return nil }
            return .v2
        }

        // MacBinary I heuristic: no CRC exists, so require zeroed II/III tail bytes 101..125,
        // NUL-free filename, and total file size within one 128-byte block of header + padded forks.
        if zero82 == 0 {
            var allZeroTail = true
            for idx in 101..<126 {
                if (data.byte(at: idx) ?? 1) != 0 {
                    allZeroTail = false
                    break
                }
            }
            if allZeroTail {
                if let nameBytes = data.safeSubdata(offset: 2, length: Int(nameLen)),
                   !nameBytes.contains(0) {
                    // Check each length alone first, so that rounding and adding them cannot overflow.
                    if dataLen <= data.count && rsrcLen <= data.count {
                        let slack = data.count - headerSize - aligned128(dataLen) - aligned128(rsrcLen)
                        if slack >= 0 && slack <= blockSize { return .v1 }
                    }
                }
            }
        }

        return nil
    }

    /// Decode a MacBinary I, II, or III byte stream into a `ClassicMacFile`.
    ///
    /// Validates the 128-byte header invariants and CRC-16-CCITT checksum (for MacBinary II/III),
    /// skips any 128-byte-padded secondary header, extracts both forks at exact logical lengths
    /// while advancing across 128-byte padding boundaries, and decodes any trailing MacRoman
    /// Get Info comment.
    ///
    /// - Throws: ``ClassicMacArchiveError/truncatedData(_:)`` if the header or either fork is short,
    ///   ``ClassicMacArchiveError/checksumMismatch(context:expected:actual:)`` if a MacBinary II/III
    ///   header CRC fails, or ``ClassicMacArchiveError/invalidFormat(_:)`` for non-MacBinary data.
    public static func decode(_ data: Data) throws -> ClassicMacFile {
        guard data.count >= headerSize else {
            throw ClassicMacArchiveError.truncatedData("MacBinary header requires at least 128 bytes (got \(data.count))")
        }

        // Core header sanity checks shared across MacBinary I, II, and III
        guard data.byte(at: 0) == 0 else {
            throw ClassicMacArchiveError.invalidFormat("MacBinary byte 0 must be 0")
        }
        guard let nameLen = data.byte(at: 1), nameLen >= 1, nameLen <= 63 else {
            throw ClassicMacArchiveError.invalidFormat("MacBinary filename length out of range (1..63)")
        }
        guard data.byte(at: 74) == 0 else {
            throw ClassicMacArchiveError.invalidFormat("MacBinary zero-fill byte at offset 74 is non-zero")
        }

        let sig = data.readUInt32(at: 102)
        let uploadVer = data.byte(at: 122) ?? 0
        let minVer = data.byte(at: 123) ?? 0
        let storedCRC = data.readUInt16(at: 124)
        let computedCRC = ClassicMacCRC.ccitt(data.safeSubdata(offset: 0, length: 124) ?? Data())

        let version: MacBinaryVersion
        if sig == macBinaryIIISignature {
            guard storedCRC == computedCRC else {
                throw ClassicMacArchiveError.checksumMismatch(
                    context: "MacBinary III header",
                    expected: UInt32(storedCRC),
                    actual: UInt32(computedCRC)
                )
            }
            version = .v3
        } else if uploadVer >= 129 && minVer <= 129 && (data.byte(at: 82) ?? 1) == 0 {
            guard storedCRC == computedCRC else {
                throw ClassicMacArchiveError.checksumMismatch(
                    context: "MacBinary II header",
                    expected: UInt32(storedCRC),
                    actual: UInt32(computedCRC)
                )
            }
            version = .v2
        } else if let detected = detectVersion(data) {
            version = detected
        } else {
            // Surface explicit CRC failure if the header carries a non-zero MacBinary II/III CRC.
            if storedCRC != 0 && storedCRC != computedCRC && (data.byte(at: 82) ?? 1) == 0 {
                throw ClassicMacArchiveError.checksumMismatch(
                    context: "MacBinary header",
                    expected: UInt32(storedCRC),
                    actual: UInt32(computedCRC)
                )
            }
            throw ClassicMacArchiveError.invalidFormat("Data is not a valid MacBinary I/II/III file")
        }

        // Offset 2..<(2+nameLen): MacRoman filename
        guard let nameData = data.safeSubdata(offset: 2, length: Int(nameLen)),
              let filename = MacRomanCodec.decode(nameData),
              !filename.isEmpty else {
            throw ClassicMacArchiveError.invalidFormat("Failed to decode MacRoman filename")
        }

        // Offsets 65..72: HFS Type and Creator OSTypes
        let fileType = ClassicMacFormats.FourCharCode(data.readUInt32(at: 65))
        let creator = ClassicMacFormats.FourCharCode(data.readUInt32(at: 69))

        // MacBinary splits the 16-bit Finder flags across offset 73 (high byte, bits 8..15)
        // and offset 101 (low byte, bits 0..7, introduced in MacBinary II).
        let flagsHigh = UInt16(data.byte(at: 73) ?? 0)
        let flagsLow: UInt16 = (version == .v1) ? 0 : UInt16(data.byte(at: 101) ?? 0)
        let finderFlags = FinderFlags(rawValue: (flagsHigh << 8) | flagsLow)

        // Offsets 75..81: Finder icon coordinates (v, h), folder ID, and protected bit
        let locV = Int16(bitPattern: data.readUInt16(at: 75))
        let locH = Int16(bitPattern: data.readUInt16(at: 77))
        let folderID = data.readUInt16(at: 79)
        let isProtected = ((data.byte(at: 81) ?? 0) & 0x01) != 0

        // Offsets 83..100: Fork lengths, 1904-epoch timestamps, and Get Info comment length
        let dataLen = data.readLength(at: 83)
        let rsrcLen = data.readLength(at: 87)
        let creationDate = ClassicMacDate.date(fromMacTimestamp: data.readUInt32(at: 91))
        let modificationDate = ClassicMacDate.date(fromMacTimestamp: data.readUInt32(at: 95))
        let commentLen = (version == .v1) ? 0 : Int(data.readUInt16(at: 99))

        // Offsets 106..107 (MacBinary III) and 120..121 (MacBinary II+ secondary header)
        let scriptCode: Int8 = (version == .v3) ? Int8(bitPattern: data.byte(at: 106) ?? 0) : 0
        let extendedFlags: Int8 = (version == .v3) ? Int8(bitPattern: data.byte(at: 107) ?? 0) : 0
        let secHeaderLen = (version == .v1) ? 0 : Int(data.readUInt16(at: 120))

        var cursor = headerSize
        if secHeaderLen > 0 {
            let secPadded = aligned128(secHeaderLen)
            guard cursor + secPadded <= data.count else {
                throw ClassicMacArchiveError.truncatedData("MacBinary secondary header truncated")
            }
            cursor += secPadded
        }

        // Data fork: exact logical bytes followed by zero-padding to next 128-byte boundary
        let dataFork: Data
        if dataLen > 0 {
            guard let slice = data.safeSubdata(offset: cursor, length: dataLen) else {
                throw ClassicMacArchiveError.truncatedData("MacBinary data fork truncated (expected \(dataLen) bytes)")
            }
            dataFork = slice
            cursor += aligned128(dataLen)
        } else {
            dataFork = Data()
        }

        // Resource fork: exact logical bytes followed by zero-padding to next 128-byte boundary
        let resourceFork: Data
        if rsrcLen > 0 {
            guard let slice = data.safeSubdata(offset: cursor, length: rsrcLen) else {
                throw ClassicMacArchiveError.truncatedData("MacBinary resource fork truncated (expected \(rsrcLen) bytes)")
            }
            resourceFork = slice
            cursor += aligned128(rsrcLen)
        } else {
            resourceFork = Data()
        }

        // Optional trailing Get Info comment (MacRoman, not required to be 128-byte padded)
        var comment: String?
        if commentLen > 0, let commentData = data.safeSubdata(offset: cursor, length: commentLen) {
            comment = MacRomanCodec.decode(commentData)
        }

        return ClassicMacFile(
            filename: filename,
            fileType: fileType,
            creator: creator,
            finderFlags: finderFlags,
            location: (v: locV, h: locH),
            folderID: folderID,
            isProtected: isProtected,
            scriptCode: scriptCode,
            extendedFlags: extendedFlags,
            creationDate: creationDate,
            modificationDate: modificationDate,
            dataFork: dataFork,
            resourceFork: resourceFork,
            comment: comment
        )
    }

    /// Encode a `ClassicMacFile` into a MacBinary III (default), MacBinary II, or MacBinary I byte stream.
    ///
    /// Sanitizes the filename to valid MacRoman up to the full 63-byte MacBinary header capacity
    /// (preserving names longer than HFS's 31-byte limit), writes the 128-byte big-endian header
    /// with CRC-16-CCITT over bytes `0..<124` (for v2/v3), appends each non-empty fork padded
    /// with NUL bytes to a 128-byte boundary, and appends any Get Info comment (for v2/v3).
    public static func encode(_ file: ClassicMacFile, version: MacBinaryVersion = .v3) -> Data {
        let effectiveNameBytes = ClassicMacFile.sanitizeMacRomanBytes(file.filename, maxBytes: 63)

        let commentData: Data
        if let comment = file.comment, !comment.isEmpty, version != .v1 {
            commentData = Data(MacRomanCodec.encodeWithReplacement(comment).prefix(Int(UInt16.max)))
        } else {
            commentData = Data()
        }

        var header = Data(count: headerSize)
        header[0] = 0 // Old version byte (always 0)
        header[1] = UInt8(effectiveNameBytes.count)
        for (i, byte) in effectiveNameBytes.enumerated() {
            header[2 + i] = byte
        }

        // Offsets 65..72: HFS Type & Creator codes
        let typeBytes = file.fileType.bytes
        let creatorBytes = file.creator.bytes
        for i in 0..<4 {
            header[65 + i] = typeBytes[i]
            header[69 + i] = creatorBytes[i]
        }

        // Offset 73: Finder flags high byte; offset 74: zero fill
        header[73] = UInt8((file.finderFlags.rawValue >> 8) & 0xFF)
        header[74] = 0

        // Offsets 75..82: Icon position (v, h), folder ID, protected flag, zero fill
        let vBytes = UInt16(bitPattern: file.location.v).bigEndianBytes
        let hBytes = UInt16(bitPattern: file.location.h).bigEndianBytes
        let folderBytes = file.folderID.bigEndianBytes
        header[75] = vBytes[0]; header[76] = vBytes[1]
        header[77] = hBytes[0]; header[78] = hBytes[1]
        header[79] = folderBytes[0]; header[80] = folderBytes[1]
        header[81] = file.isProtected ? 1 : 0
        header[82] = 0

        // Offsets 83..98: Fork logical lengths and Mac 1904-epoch timestamps
        let dataLenBytes = UInt32(clamping: file.dataFork.count).bigEndianBytes
        let rsrcLenBytes = UInt32(clamping: file.resourceFork.count).bigEndianBytes
        let crBytes = ClassicMacDate.macTimestamp(from: file.creationDate).bigEndianBytes
        let mdBytes = ClassicMacDate.macTimestamp(from: file.modificationDate).bigEndianBytes
        for i in 0..<4 {
            header[83 + i] = dataLenBytes[i]
            header[87 + i] = rsrcLenBytes[i]
            header[91 + i] = crBytes[i]
            header[95 + i] = mdBytes[i]
        }

        if version != .v1 {
            // MacBinary II+ fields: comment length (99..100), low Finder flags (101)
            let commentLenBytes = UInt16(commentData.count).bigEndianBytes
            header[99] = commentLenBytes[0]
            header[100] = commentLenBytes[1]
            header[101] = UInt8(file.finderFlags.rawValue & 0xFF)

            if version == .v3 {
                // MacBinary III extensions: 'mBIN' signature (102..105), script (106), xFlags (107)
                let sigBytes = macBinaryIIISignature.bigEndianBytes
                for i in 0..<4 { header[102 + i] = sigBytes[i] }
                header[106] = UInt8(bitPattern: file.scriptCode)
                header[107] = UInt8(bitPattern: file.extendedFlags)
                header[122] = 130 // Upload version: MacBinary III
                header[123] = 129 // Minimum version required to read: MacBinary II
            } else {
                header[122] = 129 // Upload version: MacBinary II
                header[123] = 129
            }

            // Offset 124..125: CRC-16-CCITT/XMODEM over header bytes 0..<124
            let crc = ClassicMacCRC.ccitt(header.subdata(in: 0..<124))
            header[124] = UInt8((crc >> 8) & 0xFF)
            header[125] = UInt8(crc & 0xFF)
        }

        var output = Data(
            capacity: headerSize + aligned128(file.dataFork.count) + aligned128(file.resourceFork.count) + commentData.count
        )
        output.append(header)

        if !file.dataFork.isEmpty {
            output.append(file.dataFork)
            let pad = aligned128(file.dataFork.count) - file.dataFork.count
            if pad > 0 { output.append(Data(count: pad)) }
        }
        if !file.resourceFork.isEmpty {
            output.append(file.resourceFork)
            let pad = aligned128(file.resourceFork.count) - file.resourceFork.count
            if pad > 0 { output.append(Data(count: pad)) }
        }
        if !commentData.isEmpty {
            output.append(commentData)
        }
        return output
    }

    // MARK: - Helpers

    /// Round a positive length up to the next 128-byte MacBinary block boundary (`0` stays `0`).
    private static func aligned128(_ length: Int) -> Int {
        guard length > 0 else { return 0 }
        let rem = length % blockSize
        return rem == 0 ? length : (length + (blockSize - rem))
    }

    /// Check that declared secondary header, fork, and comment lengths fit within `totalSize`.
    private static func boundsPlausible(
        totalSize: Int,
        secHeaderLen: Int,
        dataLen: Int,
        rsrcLen: Int,
        commentLen: Int
    ) -> Bool {
        guard secHeaderLen >= 0, commentLen >= 0,
              (0...totalSize).contains(dataLen), (0...totalSize).contains(rsrcLen) else { return false }
        // The final non-empty fork may omit trailing 128-byte padding in some real-world encoders.
        // Subtracted from `totalSize` one by one, because the sum may not fit in a 32-bit `Int`.
        let unused = totalSize - headerSize
            - aligned128(secHeaderLen)
            - (dataLen > 0 ? (rsrcLen > 0 || commentLen > 0 ? aligned128(dataLen) : dataLen) : 0)
            - (rsrcLen > 0 ? (commentLen > 0 ? aligned128(rsrcLen) : rsrcLen) : 0)
            - commentLen
        return unused >= 0
    }
}
