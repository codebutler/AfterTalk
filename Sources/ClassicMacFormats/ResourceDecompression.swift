// ResourceDecompression.swift
// ClassicMacFormats
//
// Decompressors for Classic Mac compressed resources (dcmp 0, 1, 2, 3)
// Ported from resource_dasm by Martin Michelsen
// https://github.com/fuzziqersoftware/resource_dasm
// Copyright (c) 2023 Martin Michelsen

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
import Utilities

/// Decompressor for Classic Mac compressed resources
public enum ResourceDecompression {

    // MARK: - Compressed Resource Header

    /// Magic bytes at start of compressed resource: 0xA89F6572
    public static let compressedMagic: UInt32 = 0xA89F6572

    /// Maximum allowed decompressed resource size (16 MiB — Classic Mac OS Resource Manager limit)
    public static let maxDecompressedSize: Int = 16 * 1024 * 1024

    /// Parsed compressed resource header (`0xA89F6572`, Type 8 or Type 9).
    ///
    /// Verified against authentic System 7.6.1 `System` `PTCH 0` (`0x00DA`–`0x030A`, Resource
    /// Manager compressed-resource loader) and `dcmp 2` (`dcmp_2.bin`, SHA-256 `0f3a74b1...`,
    /// `0x0034`/`0x003E`/`0x005E`).
    public struct CompressedHeader: Sendable {
        /// Header format type (`8` for `dcmp 0`/`1`, `9` for `dcmp 2`/`3`).
        public let headerType: UInt8
        /// Extended resource attributes byte at header offset `+7` (bit 0 = `0x01` compressed).
        public let extendedAttributes: UInt8
        /// Decompressor `'dcmp'` resource ID (`0`, `1`, `2`, or `3`).
        public let decompressorID: Int16
        /// Declared uncompressed resource size in bytes (offset `+8..+11`, `UInt32 BE`).
        public let decompressedSize: Int
        /// Expansion buffer size hint (`UInt8` at `+13` in Type 8; `UInt16 BE` at `+14..+15` in Type 9).
        public let expansionSize: UInt16
        /// Computed total working buffer size hint (`PTCH 0` `0x01E2`).
        public let workingBufferSize: Int
        /// Type 9 decompressor-specific `param1` at offset `+16` (`dcmp 2` `0x003E`: `customTableWords - 1`).
        public let param1: UInt8
        /// Type 9 decompressor-specific `param2` at offset `+17` (`dcmp 2` `0x0034`/`0x005E`: bit 0 = custom table, bit 1 = tagged mode).
        public let param2: UInt8
        /// Byte offset where the compressed payload begins (`headerLength`, typically `18`).
        public let dataOffset: Int
    }

    /// Check if data begins with the Classic Mac compressed resource magic `0xA89F6572` (slice-safe).
    public static func isCompressed(_ data: Data) -> Bool {
        guard data.count >= 4 else { return false }
        return data.readUInt32(at: 0) == compressedMagic
    }

    /// Parse a Classic Mac OS Type 8 or Type 9 compressed resource header (slice-safe, bounds-checked).
    ///
    /// Verified against System 7.6.1 `PTCH 0` (`0x00DA`–`0x01E2`) and `dcmp 2` (`0x0034`/`0x003E`/`0x005E`):
    /// - Common prefix: `+0..+3` magic `0xA89F6572`, `+4..+5` `headerLength` (`>= 18`), `+6` `headerType` (`8` or `9`),
    ///   `+7` `extendedAttributes` (bit 0 = compressed), `+8..+11` `decompressedSize` (`UInt32 BE`).
    /// - **Type 8 (`dcmp 0`/`1`):** `+12` `workingBufferFrac` (`UInt8`), `+13` `expansionSize` (`UInt8`),
    ///   `+14..+15` `decompressorID` (`Int16 BE`), `+16..+17` reserved (`0x0000`).
    /// - **Type 9 (`dcmp 2`/`3`):** `+12..+13` `decompressorID` (`Int16 BE`), `+14..+15` `expansionSize`
    ///   (`UInt16 BE`, added to `decompressedSize` at `PTCH 0` `0x01E2`), `+16` `param1` (`UInt8`),
    ///   `+17` `param2` (`UInt8`).
    public static func parseHeader(_ data: Data) -> CompressedHeader? {
        guard data.count >= 18,
              data.readUInt32(at: 0) == compressedMagic else {
            return nil
        }

        // Common header prefix (PTCH 0 0x00DA..0x012A):
        // Offset 0-3: Magic (A8 9F 65 72)
        // Offset 4-5: Header length (big-endian uint16; 18 for compressed, 12 for uncompressed extended)
        // Offset 6: Header type (8 or 9)
        // Offset 7: Extended attributes (bit 0 = compressed)
        let headerLength = Int(data.readUInt16(at: 4))
        guard headerLength >= 18, headerLength <= data.count else { return nil }
        guard let headerType = data.byte(at: 6) else { return nil }
        let extendedAttributes = data.byte(at: 7) ?? 0

        if headerType == 8 {
            // Classic Mac OS Type 8 header (18 bytes): used by dcmp 0 and 1 (PTCH 0 0x01A0..0x01D0)
            // Offset 7: Extended attributes (typically 0x01)
            // Offset 8-11: Decompressed size (32-bit big-endian)
            // Offset 12: Working buffer fractional size (UInt8)
            // Offset 13: Expansion buffer size (UInt8)
            // Offset 14-15: Decompressor ID (signed 16-bit big-endian)
            // Offset 16-17: Reserved (UInt16)
            let decompressedSizeU32 = data.readUInt32(at: 8)
            guard decompressedSizeU32 <= UInt32(maxDecompressedSize) else { return nil }
            let decompressedSize = Int(decompressedSizeU32)
            let workingBufferFrac = Int(data.byte(at: 12) ?? 0)
            let expansionSizeByte = data.byte(at: 13) ?? 0
            let decompressorID = Int16(bitPattern: data.readUInt16(at: 14))
            // `(decompressedSize * workingBufferFrac + 255) / 256`, split so that the product (up to
            // 16 MiB * 255) also fits in a 32-bit `Int`.
            let scaledSize = (decompressedSize / 256) * workingBufferFrac
                + ((decompressedSize % 256) * workingBufferFrac + 255) / 256
            let workingBufferSize = decompressedSize + scaledSize + Int(expansionSizeByte) + 2

            return CompressedHeader(
                headerType: 8,
                extendedAttributes: extendedAttributes,
                decompressorID: decompressorID,
                decompressedSize: decompressedSize,
                expansionSize: UInt16(expansionSizeByte),
                workingBufferSize: workingBufferSize,
                param1: 0,
                param2: 0,
                dataOffset: headerLength
            )
        } else if headerType == 9 {
            // Classic Mac OS Type 9 header (18 bytes): used by dcmp 2 and 3
            // Verified in System 7.6.1 PTCH 0 (0x0124, 0x0140, 0x01E2) and dcmp 2 (0x0034, 0x003E, 0x005E):
            // Offset 7: Extended attributes (bit 0 = compressed)
            // Offset 8-11: Decompressed size (32-bit big-endian)
            // Offset 12-13: Decompressor ID (signed 16-bit big-endian)
            // Offset 14-15: Expansion buffer size (16-bit big-endian, added to decompressedSize at PTCH 0 0x01E2)
            // Offset 16: param1 (dcmp 2 0x003E: move.b 0x10(a3), d0 -> customTableWords - 1)
            // Offset 17: param2 (dcmp 2 0x0034/0x005E: btst #0/#1, 0x11(a3) -> bit 0 = custom table, bit 1 = tagged)
            let decompressedSizeU32 = data.readUInt32(at: 8)
            guard decompressedSizeU32 <= UInt32(maxDecompressedSize) else { return nil }
            let decompressedSize = Int(decompressedSizeU32)
            let decompressorID = Int16(bitPattern: data.readUInt16(at: 12))
            let expansionSize = data.readUInt16(at: 14)
            let param1 = data.byte(at: 16) ?? 0
            let param2 = data.byte(at: 17) ?? 0
            let workingBufferSize = decompressedSize + Int(expansionSize)

            return CompressedHeader(
                headerType: 9,
                extendedAttributes: extendedAttributes,
                decompressorID: decompressorID,
                decompressedSize: decompressedSize,
                expansionSize: expansionSize,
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

extension Int {
    /// Returns `self * other`, or `Int.max` when the product does not fit.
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

// Note: appendUInt16BE and appendUInt32BE are now in DataExtensions.swift
