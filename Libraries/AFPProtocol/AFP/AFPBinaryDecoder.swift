// AFPBinaryDecoder.swift
// AfterTalk
//
// Pure decoding functions for AFP protocol responses
// These functions are network-independent and fully testable

import BinaryParsing
#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
import Utilities

/// Pure decoding functions for AFP binary data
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
        let index = data.startIndex + offset
        guard data.count >= offset + 2 else { return nil }
        return UInt16(data[index]) << 8 | UInt16(data[index + 1])
    }

    /// Decode UInt32 from big-endian bytes
    public static func decodeUInt32(_ data: Data, at offset: Int = 0) -> UInt32? {
        let index = data.startIndex + offset
        guard data.count >= offset + 4 else { return nil }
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
    public static func parseServerParams(_ data: Data) throws -> ServerParamsResult {
        try data.withParserSpan { input in
            let serverTime = try Date(parsingAFPTimestamp: &input)
            let volumeCount = try UInt8(parsing: &input)

            var volumes: [(name: String, hasPassword: Bool)] = []
            for _ in 0..<volumeCount {
                let flags = try UInt8(parsing: &input)
                // Inside AppleTalk 2nd Ed., Ch. 13 (FPGetSrvrParms, p. 13-99):
                // bit 7 (0x80) is HasPassword; bit 0 (0x01) is HasConfigInfo.
                let hasPassword = (flags & 0x80) != 0
                let name = try String(parsingMacRomanPascal: &input)
                volumes.append((name: name, hasPassword: hasPassword))
            }

            return ServerParamsResult(serverTime: serverTime, volumes: volumes)
        }
    }

    // MARK: - Open Volume Response

    /// Parse FPOpenVol response
    public static func parseOpenVolume(_ data: Data, bitmap: VolumeBitmap) throws -> AFPVolumeInfo {
        try data.withParserSpan { input in
            var info = AFPVolumeInfo()

            // Position after bitmap for offset calculations
            let paramsStart = 2

            let returnedBitmap = VolumeBitmap(rawValue: try UInt16(parsingBigEndian: &input))

            // Read fixed fields in bit order
            if returnedBitmap.contains(.attributes) {
                info.attributes = AFPVolumeInfo.VolumeAttributes(rawValue: try UInt16(parsingBigEndian: &input))
            }
            if returnedBitmap.contains(.signature) {
                info.signature = try UInt16(parsingBigEndian: &input)
            }
            if returnedBitmap.contains(.creationDate) {
                info.creationDate = try Date(parsingAFPTimestamp: &input)
            }
            if returnedBitmap.contains(.modificationDate) {
                info.modificationDate = try Date(parsingAFPTimestamp: &input)
            }
            if returnedBitmap.contains(.backupDate) {
                info.backupDate = try Date(parsingAFPTimestamp: &input)
            }
            if returnedBitmap.contains(.volumeID) {
                info.volumeID = try UInt16(parsingBigEndian: &input)
            }
            if returnedBitmap.contains(.bytesFree) {
                info.freeBytes = UInt64(try UInt32(parsingBigEndian: &input))
            }
            if returnedBitmap.contains(.bytesTotal) {
                info.totalBytes = UInt64(try UInt32(parsingBigEndian: &input))
            }
            if returnedBitmap.contains(.blockSize) {
                info.blockSize = try UInt32(parsingBigEndian: &input)
            }

            // Variable-length field: name offset followed by actual data
            var nameOffset: UInt16 = 0
            if returnedBitmap.contains(.name) {
                nameOffset = try UInt16(parsingBigEndian: &input)
            }

            // Now read the name at offset position or current position
            if returnedBitmap.contains(.name) {
                if nameOffset > 0 && nameOffset != 0xFFFF {
                    // Use offset relative to params start
                    input = try input.seeking(toAbsoluteOffset: paramsStart + Int(nameOffset))
                }
                info.name = try String(parsingMacRomanPascal: &input)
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

    /// Parse FPOpenFork response
    public static func parseOpenFork(_ data: Data) throws -> OpenForkResult {
        try data.withParserSpan { input in
            let bitmap = try UInt16(parsingBigEndian: &input)
            let forkRefNum = try UInt16(parsingBigEndian: &input)

            // Data fork length if requested and available
            var forkLength: Int64 = 0
            if bitmap & 0x0001 != 0 && input.count >= 4 {
                forkLength = Int64(try UInt32(parsingBigEndian: &input))
            }

            return OpenForkResult(forkRefNum: forkRefNum, forkLength: forkLength)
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
        public let fileType: Utilities.FourCharCode
        public let iconType: UInt8
        public let iconSize: UInt16

        public init(iconTag: UInt32, fileType: Utilities.FourCharCode, iconType: UInt8, iconSize: UInt16) {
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
