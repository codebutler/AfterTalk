// MacBinary.swift
// ClassicMacArchives
//
// Full MacBinary I, II, and III encoder & decoder with CRC-16-CCITT validation
// and MacBinary I heuristic detection (WASI/Linux/macOS safe).

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
import Utilities

/// MacBinary format version.
public enum MacBinaryVersion: Int, Equatable, Sendable {
    case v1 = 1
    case v2 = 2
    case v3 = 3
}

/// MacBinary I/II/III decoder and encoder.
public enum MacBinary {
    private static let headerSize = 128
    private static let blockSize = 128
    private static let macBinaryIIISignature: UInt32 = 0x6D42_494E // 'mBIN'

    /// Detect whether `data` appears to be a valid MacBinary I, II, or III stream.
    public static func detectVersion(_ data: Data) -> MacBinaryVersion? {
        guard data.count >= headerSize else { return nil }
        guard let oldVersion = data.byte(at: 0), oldVersion == 0 else { return nil }
        guard let nameLen = data.byte(at: 1), nameLen >= 1, nameLen <= 63 else { return nil }
        guard let zero74 = data.byte(at: 74), zero74 == 0 else { return nil }

        let sig = data.readUInt32(at: 102)
        let storedCRC = data.readUInt16(at: 124)
        let computedCRC = ClassicMacCRC.ccitt(data.safeSubdata(offset: 0, length: 124) ?? Data())

        let dataLen = Int(data.readUInt32(at: 83))
        let rsrcLen = Int(data.readUInt32(at: 87))
        let commentLen = Int(data.readUInt16(at: 99))
        let secHeaderLen = Int(data.readUInt16(at: 120))

        // MacBinary III: signature 'mBIN' + valid CRC-16-CCITT over bytes 0..<124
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

        // MacBinary II: zero byte at 82, version >= 129, minVersion <= 129, valid CRC
        let zero82 = data.byte(at: 82) ?? 1
        let uploadVer = data.byte(at: 122) ?? 0
        let minVer = data.byte(at: 123) ?? 0
        if zero82 == 0 && uploadVer >= 129 && minVer <= 129 && storedCRC == computedCRC {
            guard boundsPlausible(
                totalSize: data.count,
                secHeaderLen: secHeaderLen,
                dataLen: dataLen,
                rsrcLen: rsrcLen,
                commentLen: commentLen
            ) else { return nil }
            return .v2
        }

        // MacBinary I heuristic: byte 82 == 0, bytes 101..125 are all zero, fork sizes plausible
        if zero82 == 0 {
            var allZeroTail = true
            for idx in 101..<126 {
                if (data.byte(at: idx) ?? 1) != 0 {
                    allZeroTail = false
                    break
                }
            }
            if allZeroTail {
                // Ensure filename contains no NUL bytes
                if let nameBytes = data.safeSubdata(offset: 2, length: Int(nameLen)),
                   !nameBytes.contains(0) {
                    let expectedMin = headerSize + aligned128(dataLen) + aligned128(rsrcLen)
                    if dataLen >= 0 && rsrcLen >= 0
                        && data.count >= expectedMin
                        && data.count <= expectedMin + blockSize {
                        return .v1
                    }
                }
            }
        }

        return nil
    }

    /// Decode a MacBinary I, II, or III payload into a `ClassicMacFile`.
    public static func decode(_ data: Data) throws -> ClassicMacFile {
        guard data.count >= headerSize else {
            throw ClassicMacArchiveError.truncatedData("MacBinary header requires at least 128 bytes (got \(data.count))")
        }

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
            // Distinguish CRC mismatch on claimed MacBinary II/III from non-MacBinary data
            if storedCRC != 0 && storedCRC != computedCRC && (data.byte(at: 82) ?? 1) == 0 {
                throw ClassicMacArchiveError.checksumMismatch(
                    context: "MacBinary header",
                    expected: UInt32(storedCRC),
                    actual: UInt32(computedCRC)
                )
            }
            throw ClassicMacArchiveError.invalidFormat("Data is not a valid MacBinary I/II/III file")
        }

        guard let nameData = data.safeSubdata(offset: 2, length: Int(nameLen)),
              let filename = MacRomanCodec.decode(nameData),
              !filename.isEmpty else {
            throw ClassicMacArchiveError.invalidFormat("Failed to decode MacRoman filename")
        }

        let fileType = Utilities.FourCharCode(data.readUInt32(at: 65))
        let creator = Utilities.FourCharCode(data.readUInt32(at: 69))

        let flagsHigh = UInt16(data.byte(at: 73) ?? 0)
        let flagsLow: UInt16 = (version == .v1) ? 0 : UInt16(data.byte(at: 101) ?? 0)
        // Clear volatile desktop-only bits per MacBinary II/III spec if desired? Preserve exact flags!
        let finderFlags = FinderFlags(rawValue: (flagsHigh << 8) | flagsLow)

        let locV = Int16(bitPattern: data.readUInt16(at: 75))
        let locH = Int16(bitPattern: data.readUInt16(at: 77))
        let folderID = data.readUInt16(at: 79)
        let isProtected = ((data.byte(at: 81) ?? 0) & 0x01) != 0

        let dataLen = Int(data.readUInt32(at: 83))
        let rsrcLen = Int(data.readUInt32(at: 87))
        let creationDate = ClassicMacDate.date(fromMacTimestamp: data.readUInt32(at: 91))
        let modificationDate = ClassicMacDate.date(fromMacTimestamp: data.readUInt32(at: 95))
        let commentLen = (version == .v1) ? 0 : Int(data.readUInt16(at: 99))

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

    /// Encode a `ClassicMacFile` into MacBinary III (default) or MacBinary II format.
    public static func encode(_ file: ClassicMacFile, version: MacBinaryVersion = .v3) -> Data {
        let sanitizedName = MacRomanCodec.sanitizeFilename(file.filename, forHFSPlus: false)
        let encodedName = MacRomanCodec.encodeWithReplacement(sanitizedName)
        let nameBytes = Array(encodedName.prefix(63))
        let effectiveNameBytes = nameBytes.isEmpty ? Array("Untitled".utf8) : nameBytes

        let commentData: Data
        if let comment = file.comment, !comment.isEmpty, version != .v1 {
            commentData = Data(MacRomanCodec.encodeWithReplacement(comment).prefix(Int(UInt16.max)))
        } else {
            commentData = Data()
        }

        var header = Data(count: headerSize)
        header[0] = 0 // old version
        header[1] = UInt8(effectiveNameBytes.count)
        for (i, byte) in effectiveNameBytes.enumerated() {
            header[2 + i] = byte
        }

        let typeBytes = file.fileType.bytes
        let creatorBytes = file.creator.bytes
        for i in 0..<4 {
            header[65 + i] = typeBytes[i]
            header[69 + i] = creatorBytes[i]
        }

        header[73] = UInt8((file.finderFlags.rawValue >> 8) & 0xFF)
        header[74] = 0

        let vBytes = UInt16(bitPattern: file.location.v).bigEndianBytes
        let hBytes = UInt16(bitPattern: file.location.h).bigEndianBytes
        let folderBytes = file.folderID.bigEndianBytes
        header[75] = vBytes[0]; header[76] = vBytes[1]
        header[77] = hBytes[0]; header[78] = hBytes[1]
        header[79] = folderBytes[0]; header[80] = folderBytes[1]
        header[81] = file.isProtected ? 1 : 0
        header[82] = 0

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
            let commentLenBytes = UInt16(commentData.count).bigEndianBytes
            header[99] = commentLenBytes[0]
            header[100] = commentLenBytes[1]
            header[101] = UInt8(file.finderFlags.rawValue & 0xFF)

            if version == .v3 {
                let sigBytes = macBinaryIIISignature.bigEndianBytes
                for i in 0..<4 { header[102 + i] = sigBytes[i] }
                header[106] = UInt8(bitPattern: file.scriptCode)
                header[107] = UInt8(bitPattern: file.extendedFlags)
                header[122] = 130 // MacBinary III
                header[123] = 129 // minimum version to read
            } else {
                header[122] = 129 // MacBinary II
                header[123] = 129
            }

            let crc = ClassicMacCRC.ccitt(header.subdata(in: 0..<124))
            header[124] = UInt8((crc >> 8) & 0xFF)
            header[125] = UInt8(crc & 0xFF)
        }

        var output = Data(capacity: headerSize + aligned128(file.dataFork.count) + aligned128(file.resourceFork.count) + commentData.count)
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

    private static func aligned128(_ length: Int) -> Int {
        guard length > 0 else { return 0 }
        let rem = length % blockSize
        return rem == 0 ? length : (length + (blockSize - rem))
    }

    private static func boundsPlausible(
        totalSize: Int,
        secHeaderLen: Int,
        dataLen: Int,
        rsrcLen: Int,
        commentLen: Int
    ) -> Bool {
        guard secHeaderLen >= 0, dataLen >= 0, rsrcLen >= 0, commentLen >= 0 else { return false }
        let minRequired = headerSize
            + aligned128(secHeaderLen)
            + (dataLen > 0 ? (rsrcLen > 0 || commentLen > 0 ? aligned128(dataLen) : dataLen) : 0)
            + (rsrcLen > 0 ? (commentLen > 0 ? aligned128(rsrcLen) : rsrcLen) : 0)
            + commentLen
        return totalSize >= minRequired
    }
}
