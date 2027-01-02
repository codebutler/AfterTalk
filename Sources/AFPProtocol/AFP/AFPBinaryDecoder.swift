// AFPBinaryDecoder.swift
// AfterTalk
//
// Pure decoding functions for AFP protocol responses
// These functions are network-independent and fully testable

import BinaryParsing
#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
public import ClassicMacFormats
import Utilities

/// Reads the replies of a file server (*Inside AppleTalk, 2nd Ed.*, Ch. 13).
public enum AFPBinaryDecoder {

    // MARK: - String Decoding

    /// Decode a Pascal-style string (length byte + MacRoman bytes)
    /// - Parameter data: Data to decode
    /// - Returns: Decoded string, or nil if invalid
    public static func decodePascalString(_ data: Data) -> String? {
        guard !data.isEmpty else { return nil }
        let length = Int(data[data.startIndex])
        guard data.count >= length + 1 else { return nil }
        let stringData = data.subdata(in: (data.startIndex + 1)..<(data.startIndex + 1 + length))
        return MacRomanCodec.decode(stringData)
    }

    // MARK: - Integer Decoding

    /// Decode UInt16 from big-endian bytes
    public static func decodeUInt16(_ data: Data, at offset: Int = 0) -> UInt16? {
        guard offset >= 0, data.count - offset >= 2 else { return nil }
        let index = data.startIndex + offset
        return UInt16(data[index]) << 8 | UInt16(data[index + 1])
    }

    /// Decode UInt32 from big-endian bytes
    public static func decodeUInt32(_ data: Data, at offset: Int = 0) -> UInt32? {
        guard offset >= 0, data.count - offset >= 4 else { return nil }
        let index = data.startIndex + offset
        return UInt32(data[index]) << 24 | UInt32(data[index + 1]) << 16 |
               UInt32(data[index + 2]) << 8 | UInt32(data[index + 3])
    }

    /// Decode Int32 from big-endian bytes
    public static func decodeInt32(_ data: Data, at offset: Int = 0) -> Int32? {
        guard let unsigned = decodeUInt32(data, at: offset) else { return nil }
        return Int32(bitPattern: unsigned)
    }

    // MARK: - Server Params Response

    /// Parsed result from FPGetSrvrParms response
    public struct ServerParamsResult: Sendable {
        public let serverTime: Date
        public let volumes: [(name: String, hasPassword: Bool)]

        public init(serverTime: Date, volumes: [(name: String, hasPassword: Bool)]) {
            self.serverTime = serverTime
            self.volumes = volumes
        }
    }

    /// Parse FPGetSrvrParms response
    /// Per Inside AppleTalk Ch. 13: volume flags bit 7 (0x80) = HasPassword, bit 0 (0x01) = HasConfigInfo
    public static func parseServerParams(_ data: Data, useUTF8: Bool = false) throws -> ServerParamsResult {
        try data.withParserSpan { input in
            let serverTime = try Date(parsingAFPTimestamp: &input)
            let volumeCount = try UInt8(parsing: &input)

            var volumes: [(name: String, hasPassword: Bool)] = []
            for _ in 0..<volumeCount {
                let flags = try UInt8(parsing: &input)
                // Inside AppleTalk 2nd Ed., Ch. 13 (FPGetSrvrParms, p. 13-99):
                // bit 7 (0x80) is HasPassword; bit 0 (0x01) is HasConfigInfo.
                let hasPassword = (flags & 0x80) != 0
                let name: String
                if useUTF8 {
                    let len = Int(try UInt8(parsing: &input))
                    let raw = try Data(parsing: &input, byteCount: len)
                    name = UnicodeCanonicalNormalizer.toNFC(String(decoding: raw, as: UTF8.self))
                } else {
                    name = try String(parsingMacRomanPascal: &input)
                }
                volumes.append((name: name, hasPassword: hasPassword))
            }

            return ServerParamsResult(serverTime: serverTime, volumes: volumes)
        }
    }

    // MARK: - Open Volume Response

    /// Parse FPOpenVol / FPGetVolParms response in strict AFP bitmap bit order (bits 0..11)
    public static func parseOpenVolume(_ data: Data, bitmap: VolumeBitmap, useUTF8: Bool = false) throws -> AFPVolumeInfo {
        try data.withParserSpan { input in
            var info = AFPVolumeInfo()

            // Position after bitmap for offset calculations
            let paramsStart = 2

            let returnedBitmap = VolumeBitmap(rawValue: try UInt16(parsingBigEndian: &input))

            // Read fields in strict AFP bit order (Inside AppleTalk Ch. 13 / AFP 2.2+ spec)
            // Bit 0 (0x0001): Attributes (2B)
            if returnedBitmap.contains(.attributes) {
                info.attributes = AFPVolumeInfo.VolumeAttributes(rawValue: try UInt16(parsingBigEndian: &input))
            }
            // Bit 1 (0x0002): Signature (2B)
            if returnedBitmap.contains(.signature) {
                info.signature = try UInt16(parsingBigEndian: &input)
            }
            // Bit 2 (0x0004): Creation Date (4B)
            if returnedBitmap.contains(.creationDate) {
                info.creationDate = try Date(parsingAFPTimestamp: &input)
            }
            // Bit 3 (0x0008): Modification Date (4B)
            if returnedBitmap.contains(.modificationDate) {
                info.modificationDate = try Date(parsingAFPTimestamp: &input)
            }
            // Bit 4 (0x0010): Backup Date (4B)
            if returnedBitmap.contains(.backupDate) {
                info.backupDate = try Date(parsingAFPTimestamp: &input)
            }
            // Bit 5 (0x0020): Volume ID (2B)
            if returnedBitmap.contains(.volumeID) {
                info.volumeID = try UInt16(parsingBigEndian: &input)
            }
            // Bit 6 (0x0040): Bytes Free (4B)
            if returnedBitmap.contains(.bytesFree) {
                info.freeBytes = UInt64(try UInt32(parsingBigEndian: &input))
            }
            // Bit 7 (0x0080): Bytes Total (4B)
            if returnedBitmap.contains(.bytesTotal) {
                info.totalBytes = UInt64(try UInt32(parsingBigEndian: &input))
            }
            // Bit 8 (0x0100): Volume Name offset (2B) - MUST precede bits 9, 10, 11!
            var nameOffset: UInt16 = 0
            if returnedBitmap.contains(.name) {
                nameOffset = try UInt16(parsingBigEndian: &input)
            }
            // Bit 9 (0x0200): Extended Bytes Free (8B, AFP 2.2+)
            if returnedBitmap.contains(.extBytesFree) {
                info.freeBytes = try UInt64(parsingBigEndian: &input)
            }
            // Bit 10 (0x0400): Extended Bytes Total (8B, AFP 2.2+)
            if returnedBitmap.contains(.extBytesTotal) {
                info.totalBytes = try UInt64(parsingBigEndian: &input)
            }
            // Bit 11 (0x0800): Block Size (4B, AFP 2.2+)
            if returnedBitmap.contains(.blockSize) {
                info.blockSize = try UInt32(parsingBigEndian: &input)
            }

            // Now read the variable-length volume name using its offset
            if returnedBitmap.contains(.name) {
                if nameOffset > 0 && nameOffset != 0xFFFF {
                    input = try input.seeking(toAbsoluteOffset: paramsStart + Int(nameOffset))
                }
                if useUTF8 {
                    let len = Int(try UInt8(parsing: &input))
                    let raw = try Data(parsing: &input, byteCount: len)
                    info.name = UnicodeCanonicalNormalizer.toNFC(String(decoding: raw, as: UTF8.self))
                } else {
                    info.name = try String(parsingMacRomanPascal: &input)
                }
            }

            return info
        }
    }

    // MARK: - Open Fork Response

    /// Parsed result from FPOpenFork response
    public struct OpenForkResult: Sendable {
        public let forkRefNum: UInt16
        public let forkLength: Int64

        public init(forkRefNum: UInt16, forkLength: Int64) {
            self.forkRefNum = forkRefNum
            self.forkLength = forkLength
        }
    }

    /// Parse FPOpenFork response (advancing through any returned file bitmap fields in bit order)
    public static func parseOpenFork(_ data: Data) throws -> OpenForkResult {
        try data.withParserSpan { input in
            let rawBitmap = try UInt16(parsingBigEndian: &input)
            let forkRefNum = try UInt16(parsingBigEndian: &input)
            let bitmap = FileBitmap(rawValue: rawBitmap)

            // Skip any fixed fields preceding DataForkLen (0x0200) / RsrcForkLen (0x0400)
            if bitmap.contains(.attributes) { _ = try UInt16(parsingBigEndian: &input) }
            if bitmap.contains(.parentDirID) { _ = try UInt32(parsingBigEndian: &input) }
            if bitmap.contains(.creationDate) { _ = try UInt32(parsingBigEndian: &input) }
            if bitmap.contains(.modificationDate) { _ = try UInt32(parsingBigEndian: &input) }
            if bitmap.contains(.backupDate) { _ = try UInt32(parsingBigEndian: &input) }
            if bitmap.contains(.finderInfo) { _ = try Data(parsing: &input, byteCount: 32) }
            if bitmap.contains(.longName) { _ = try UInt16(parsingBigEndian: &input) }
            if bitmap.contains(.shortName) { _ = try UInt16(parsingBigEndian: &input) }
            if bitmap.contains(.nodeID) { _ = try UInt32(parsingBigEndian: &input) }

            var forkLength: Int64 = 0
            if bitmap.contains(.dataForkLength) && input.count >= 4 {
                forkLength = Int64(try UInt32(parsingBigEndian: &input))
            }
            if bitmap.contains(.resourceForkLength) && input.count >= 4 {
                forkLength = Int64(try UInt32(parsingBigEndian: &input))
            }
            if bitmap.contains(.extDataForkLength) && input.count >= 8 {
                forkLength = Int64(bitPattern: try UInt64(parsingBigEndian: &input))
            }
            if bitmap.contains(.launchLimit) && input.count >= 2 {
                _ = try UInt16(parsingBigEndian: &input)
            }
            if bitmap.contains(.utf8Name) && input.count >= 6 {
                _ = try Data(parsing: &input, byteCount: 6)
            }
            if bitmap.contains(.extResourceForkLength) && input.count >= 8 {
                forkLength = Int64(bitPattern: try UInt64(parsingBigEndian: &input))
            }

            return OpenForkResult(forkRefNum: forkRefNum, forkLength: forkLength)
        }
    }

    /// Parse `FPGetForkParms` (`0x0E`) reply extracting the requested fork length in strict AFP
    /// bitmap order (*Inside AppleTalk, 2nd Ed.* Ch. 13 p. 13-89; *Apple Filing Protocol Reference* AFP 3.0+).
    public static func parseGetForkLength(_ data: Data) throws -> Int64 {
        try data.withParserSpan { input in
            let rawBitmap = try UInt16(parsingBigEndian: &input)
            let bitmap = FileBitmap(rawValue: rawBitmap)

            if bitmap.contains(.attributes) { _ = try UInt16(parsingBigEndian: &input) }
            if bitmap.contains(.parentDirID) { _ = try UInt32(parsingBigEndian: &input) }
            if bitmap.contains(.creationDate) { _ = try UInt32(parsingBigEndian: &input) }
            if bitmap.contains(.modificationDate) { _ = try UInt32(parsingBigEndian: &input) }
            if bitmap.contains(.backupDate) { _ = try UInt32(parsingBigEndian: &input) }
            if bitmap.contains(.finderInfo) { _ = try Data(parsing: &input, byteCount: 32) }
            if bitmap.contains(.longName) { _ = try UInt16(parsingBigEndian: &input) }
            if bitmap.contains(.shortName) { _ = try UInt16(parsingBigEndian: &input) }
            if bitmap.contains(.nodeID) { _ = try UInt32(parsingBigEndian: &input) }

            var forkLength: Int64 = 0
            if bitmap.contains(.dataForkLength) && input.count >= 4 {
                forkLength = Int64(try UInt32(parsingBigEndian: &input))
            }
            if bitmap.contains(.resourceForkLength) && input.count >= 4 {
                forkLength = Int64(try UInt32(parsingBigEndian: &input))
            }
            if bitmap.contains(.extDataForkLength) && input.count >= 8 {
                forkLength = Int64(bitPattern: try UInt64(parsingBigEndian: &input))
            }
            if bitmap.contains(.launchLimit) && input.count >= 2 {
                _ = try UInt16(parsingBigEndian: &input)
            }
            if bitmap.contains(.utf8Name) && input.count >= 6 {
                _ = try Data(parsing: &input, byteCount: 6)
            }
            if bitmap.contains(.extResourceForkLength) && input.count >= 8 {
                forkLength = Int64(bitPattern: try UInt64(parsingBigEndian: &input))
            }
            return forkLength
        }
    }

    // MARK: - Desktop Database Response

    /// Parse FPOpenDT response
    public static func parseOpenDT(_ data: Data) throws -> UInt16 {
        try data.withParserSpan { input in
            return try UInt16(parsingBigEndian: &input)
        }
    }

    /// Parse FPGetIcon response (returns raw icon data)
    public static func parseGetIcon(_ data: Data) -> Data {
        // Response is just the icon bitmap data directly
        return data
    }

    /// Icon info from FPGetIconInfo
    public struct IconInfo: Sendable {
        public let iconTag: UInt32
        public let fileType: ClassicMacFormats.FourCharCode
        public let iconType: UInt8
        public let iconSize: UInt16

        public init(iconTag: UInt32, fileType: ClassicMacFormats.FourCharCode, iconType: UInt8, iconSize: UInt16) {
            self.iconTag = iconTag
            self.fileType = fileType
            self.iconType = iconType
            self.iconSize = iconSize
        }
    }

    /// Parse FPGetIconInfo response
    public static func parseGetIconInfo(_ data: Data) throws -> IconInfo {
        try data.withParserSpan { input in
            let iconTag = try UInt32(parsingBigEndian: &input)
            let fileTypeData = try Data(parsing: &input, byteCount: 4)
            let fileType = FourCharCode(data: fileTypeData)
            let iconType = try UInt8(parsing: &input)
            _ = try UInt8(parsing: &input)  // Pad
            let iconSize = try UInt16(parsingBigEndian: &input)

            return IconInfo(
                iconTag: iconTag,
                fileType: fileType,
                iconType: iconType,
                iconSize: iconSize
            )
        }
    }
}
