// ResourceDecompression.swift
// Utilities
//
// Decompressors for Classic Mac compressed resources (dcmp 0, 1, 2, 3)
// Ported from resource_dasm by Martin Michelsen
// https://github.com/fuzziqersoftware/resource_dasm
// Copyright (c) 2023 Martin Michelsen

import Foundation

/// Decompressor for Classic Mac compressed resources
public enum ResourceDecompression {

    // MARK: - Compressed Resource Header

    /// Magic bytes at start of compressed resource: 0xA89F6572
    public static let compressedMagic: UInt32 = 0xA89F6572

    /// Parsed compressed resource header
    public struct CompressedHeader {
        public let headerType: UInt8        // 8 for dcmp 0/1, 9 for dcmp 2/3
        public let decompressorID: Int16    // dcmp resource ID (0, 1, 2, or 3)
        public let decompressedSize: Int
        public let workingBufferSize: Int   // Only for header type 9
        public let param1: UInt8            // Only for header type 9
        public let param2: UInt8            // Only for header type 9
        public let dataOffset: Int          // Where compressed data starts
    }

    /// Check if data is a compressed resource
    public static func isCompressed(_ data: Data) -> Bool {
        guard data.count >= 4 else { return false }
        return data.readBigEndianUInt32(at: 0) == compressedMagic
    }

    /// Parse compressed resource header
    public static func parseHeader(_ data: Data) -> CompressedHeader? {
        guard data.count >= 12,
              data.readBigEndianUInt32(at: 0) == compressedMagic else {
            return nil
        }

        // Common header format:
        // Offset 0-3: Magic (A8 9F 65 72)
        // Offset 4-5: Header length (big-endian uint16)
        // Offset 6: Header type (8 or 9)
        let headerLength = Int(data.readBigEndianUInt16(at: 4))
        let headerType = data[6]

        if headerType == 8 {
            // Type 8 header (12 bytes): used by dcmp 0 and 1
            // Offset 7: Attributes
            // Offset 8-10: Decompressed size (24-bit big-endian)
            // Offset 11: Decompressor ID (signed byte)
            guard headerLength >= 12 else { return nil }
            let decompressedSize = (Int(data[7]) << 16) | (Int(data[8]) << 8) | Int(data[9])
            let decompressorID = Int16(Int8(bitPattern: data[11]))

            return CompressedHeader(
                headerType: 8,
                decompressorID: decompressorID,
                decompressedSize: decompressedSize,
                workingBufferSize: 0,
                param1: 0,
                param2: 0,
                dataOffset: headerLength
            )
        } else if headerType == 9 {
            // Type 9 header (18 bytes): used by dcmp 2 and 3
            // Offset 7: Decompressor-specific param1
            // Offset 8-11: Decompressed size (32-bit big-endian)
            // Offset 12-13: Decompressor ID (signed 16-bit big-endian)
            // Offset 14: Decompressor-specific param2
            // Offset 15: Reserved
            // Offset 16: Working buffer fractional size
            // Offset 17: Expansion buffer size
            guard data.count >= 18, headerLength >= 18 else { return nil }

            let param1 = data[7]
            let decompressedSize = Int(data.readBigEndianUInt32(at: 8))
            let decompressorID = Int16(bitPattern: data.readBigEndianUInt16(at: 12))
            let param2 = data[14]

            // Working buffer size calculation (not typically needed)
            let workingBufferFrac = data[16]
            let expansionSize = data[17]
            let workingBufferSize = decompressedSize + (decompressedSize * Int(workingBufferFrac) + 255) / 256 + Int(expansionSize) + 2

            return CompressedHeader(
                headerType: 9,
                decompressorID: decompressorID,
                decompressedSize: decompressedSize,
                workingBufferSize: workingBufferSize,
                param1: param1,
                param2: param2,
                dataOffset: headerLength  // Use actual header length from field
            )
        }

        return nil
    }

    /// Decompress a compressed resource
    /// - Parameter data: The compressed resource data (including header)
    /// - Returns: Decompressed data, or nil if decompression failed
    public static func decompress(_ data: Data) -> Data? {
        guard let header = parseHeader(data) else { return nil }

        let compressedData = data.subdata(in: header.dataOffset..<data.count)

        switch header.decompressorID {
        case 0:
            return decompressSystem0(header: header, data: compressedData)
        case 1:
            return decompressSystem1(header: header, data: compressedData)
        case 2:
            return decompressSystem2(header: header, data: compressedData)
        case 3:
            return decompressSystem3(header: header, data: compressedData)
        default:
            // Unknown decompressor
            return nil
        }
    }
}

// MARK: - Helper Types

/// Simple data reader for sequential byte reading (dcmp-specific)
/// Used by dcmp 0, 1, 2 implementations
struct DcmpDataReader {
    private let data: Data
    private var position: Int = 0

    init(_ data: Data) {
        self.data = data
    }

    var remaining: Int { data.count - position }

    mutating func readUInt8() -> UInt8? {
        guard position < data.count else { return nil }
        let value = data[position]
        position += 1
        return value
    }

    mutating func readUInt16BE() -> UInt16? {
        guard position + 2 <= data.count else { return nil }
        let value = UInt16(data[position]) << 8 | UInt16(data[position + 1])
        position += 2
        return value
    }

    mutating func readUInt32BE() -> UInt32? {
        guard position + 4 <= data.count else { return nil }
        let value = UInt32(data[position]) << 24 |
                    UInt32(data[position + 1]) << 16 |
                    UInt32(data[position + 2]) << 8 |
                    UInt32(data[position + 3])
        position += 4
        return value
    }

    mutating func readBytes(_ count: Int) -> [UInt8]? {
        guard position + count <= data.count else { return nil }
        let bytes = Array(data[position..<(position + count)])
        position += count
        return bytes
    }
}

// MARK: - Data Extensions

extension Data {
    mutating func appendUInt16BE(_ value: UInt16) {
        append(UInt8(value >> 8))
        append(UInt8(value & 0xFF))
    }

    mutating func appendUInt32BE(_ value: UInt32) {
        append(UInt8(value >> 24))
        append(UInt8((value >> 16) & 0xFF))
        append(UInt8((value >> 8) & 0xFF))
        append(UInt8(value & 0xFF))
    }
}
