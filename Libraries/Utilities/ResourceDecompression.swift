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

    /// Maximum allowed decompressed resource size (16 MiB — Classic Mac OS Resource Manager limit)
    public static let maxDecompressedSize: Int = 16 * 1024 * 1024

    /// Parsed compressed resource header
    public struct CompressedHeader: Sendable {
        public let headerType: UInt8        // 8 for dcmp 0/1, 9 for dcmp 2/3
        public let decompressorID: Int16    // dcmp resource ID (0, 1, 2, or 3)
        public let decompressedSize: Int
        public let workingBufferSize: Int   // Working buffer hint
        public let param1: UInt8            // Header type 9 param1
        public let param2: UInt8            // Header type 9 param2
        public let dataOffset: Int          // Where compressed data starts
    }

    /// Check if data is a compressed resource (slice-safe)
    public static func isCompressed(_ data: Data) -> Bool {
        guard data.count >= 4 else { return false }
        return data.readUInt32(at: 0) == compressedMagic
    }

    /// Parse compressed resource header (slice-safe, bounds-checked)
    public static func parseHeader(_ data: Data) -> CompressedHeader? {
        guard data.count >= 18,
              data.readUInt32(at: 0) == compressedMagic else {
            return nil
        }

        // Common header format:
        // Offset 0-3: Magic (A8 9F 65 72)
        // Offset 4-5: Header length (big-endian uint16)
        // Offset 6: Header type (8 or 9)
        let headerLength = Int(data.readUInt16(at: 4))
        guard headerLength >= 18, headerLength <= data.count else { return nil }
        guard let headerType = data.byte(at: 6) else { return nil }

        if headerType == 8 {
            // Classic Mac OS Type 8 header (18 bytes): used by dcmp 0 and 1
            // Offset 7: Extended attributes (typically 0x01)
            // Offset 8-11: Decompressed size (32-bit big-endian)
            // Offset 12: Working buffer fractional size
            // Offset 13: Expansion buffer size
            // Offset 14-15: Decompressor ID (signed 16-bit big-endian)
            // Offset 16-17: Reserved
            let decompressedSizeU32 = data.readUInt32(at: 8)
            guard decompressedSizeU32 <= UInt32(maxDecompressedSize) else { return nil }
            let decompressedSize = Int(decompressedSizeU32)
            let workingBufferFrac = Int(data.byte(at: 12) ?? 0)
            let expansionSize = Int(data.byte(at: 13) ?? 0)
            let decompressorID = Int16(bitPattern: data.readUInt16(at: 14))
            let workingBufferSize = decompressedSize + (decompressedSize * workingBufferFrac + 255) / 256 + expansionSize + 2

            return CompressedHeader(
                headerType: 8,
                decompressorID: decompressorID,
                decompressedSize: decompressedSize,
                workingBufferSize: workingBufferSize,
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
            let param1 = data.byte(at: 7) ?? 0
            let decompressedSizeU32 = data.readUInt32(at: 8)
            guard decompressedSizeU32 <= UInt32(maxDecompressedSize) else { return nil }
            let decompressedSize = Int(decompressedSizeU32)
            let decompressorID = Int16(bitPattern: data.readUInt16(at: 12))
            let param2 = data.byte(at: 14) ?? 0

            let workingBufferFrac = Int(data.byte(at: 16) ?? 0)
            let expansionSize = Int(data.byte(at: 17) ?? 0)
            let workingBufferSize = decompressedSize + (decompressedSize * workingBufferFrac + 255) / 256 + expansionSize + 2

            return CompressedHeader(
                headerType: 9,
                decompressorID: decompressorID,
                decompressedSize: decompressedSize,
                workingBufferSize: workingBufferSize,
                param1: param1,
                param2: param2,
                dataOffset: headerLength
            )
        }

        return nil
    }

    /// Safe initial capacity estimate (never over-allocates from untrusted header size)
    static func initialOutputCapacity(headerSize: Int, inputCount: Int) -> Int {
        let clampedHeader = min(max(0, headerSize), maxDecompressedSize)
        let heuristicMax = max(inputCount.saturatingMultiply(4), 65_536)
        return min(clampedHeader, heuristicMax)
    }

    /// Decompress a compressed resource
    /// - Parameter data: The compressed resource data (including header)
    /// - Returns: Decompressed data, or nil if decompression failed
    public static func decompress(_ data: Data) -> Data? {
        guard let header = parseHeader(data) else { return nil }
        guard header.decompressedSize >= 0,
              header.decompressedSize <= maxDecompressedSize,
              let compressedData = data.safeSubdata(offset: header.dataOffset, length: data.count - header.dataOffset) else {
            return nil
        }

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

private extension Int {
    func saturatingMultiply(_ other: Int) -> Int {
        let (result, overflow) = multipliedReportingOverflow(by: other)
        return overflow ? Int.max : result
    }
}

// MARK: - Helper Types

/// Simple data reader for sequential byte reading (dcmp-specific, slice-safe)
/// Used by dcmp 0, 1, 2 implementations
struct DcmpDataReader {
    private let data: Data
    private var position: Int = 0

    init(_ data: Data) {
        self.data = data
    }

    var remaining: Int { data.count - position }

    mutating func readUInt8() -> UInt8? {
        guard position >= 0, position < data.count else { return nil }
        let value = data[data.startIndex + position]
        position += 1
        return value
    }

    mutating func readUInt16BE() -> UInt16? {
        guard position >= 0, data.count - position >= 2 else { return nil }
        let base = data.startIndex + position
        let value = UInt16(data[base]) << 8 | UInt16(data[base + 1])
        position += 2
        return value
    }

    mutating func readUInt32BE() -> UInt32? {
        guard position >= 0, data.count - position >= 4 else { return nil }
        let base = data.startIndex + position
        let value = UInt32(data[base]) << 24 |
                    UInt32(data[base + 1]) << 16 |
                    UInt32(data[base + 2]) << 8 |
                    UInt32(data[base + 3])
        position += 4
        return value
    }

    mutating func readBytes(_ count: Int) -> [UInt8]? {
        guard count >= 0, position >= 0, count <= data.count - position else { return nil }
        let start = data.startIndex + position
        let bytes = Array(data[start..<(start + count)])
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
