// DataExtensions.swift
// Utilities
//
// Data extensions for binary reading at specific offsets
// These are useful for random-access binary reading patterns

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif

// MARK: - Data Extensions for Binary Reading

public extension Data {
    /// Read a big-endian UInt16 at the specified offset
    func readUInt16(at offset: Int) -> UInt16 {
        guard offset + 2 <= count else { return 0 }
        return UInt16(self[offset]) << 8 | UInt16(self[offset + 1])
    }

    /// Alias for readUInt16(at:) with explicit endianness in name
    func readBigEndianUInt16(at offset: Int) -> UInt16 {
        return readUInt16(at: offset)
    }

    /// Read a big-endian UInt32 at the specified offset
    func readUInt32(at offset: Int) -> UInt32 {
        guard offset + 4 <= count else { return 0 }
        return UInt32(self[offset]) << 24 |
               UInt32(self[offset + 1]) << 16 |
               UInt32(self[offset + 2]) << 8 |
               UInt32(self[offset + 3])
    }

    /// Alias for readUInt32(at:) with explicit endianness in name
    func readBigEndianUInt32(at offset: Int) -> UInt32 {
        return readUInt32(at: offset)
    }

    /// Read a big-endian Int64 at the specified offset
    func readInt64(at offset: Int) -> Int64 {
        guard offset + 8 <= count else { return 0 }
        return Int64(self[offset]) << 56 |
               Int64(self[offset + 1]) << 48 |
               Int64(self[offset + 2]) << 40 |
               Int64(self[offset + 3]) << 32 |
               Int64(self[offset + 4]) << 24 |
               Int64(self[offset + 5]) << 16 |
               Int64(self[offset + 6]) << 8 |
               Int64(self[offset + 7])
    }

    /// Read a little-endian UInt64 at the specified offset (for SMB protocol)
    func readUInt64LE(at offset: Int) -> UInt64 {
        guard offset + 8 <= count else { return 0 }
        return UInt64(self[offset]) |
               UInt64(self[offset + 1]) << 8 |
               UInt64(self[offset + 2]) << 16 |
               UInt64(self[offset + 3]) << 24 |
               UInt64(self[offset + 4]) << 32 |
               UInt64(self[offset + 5]) << 40 |
               UInt64(self[offset + 6]) << 48 |
               UInt64(self[offset + 7]) << 56
    }

    /// Read a little-endian UInt32 at the specified offset (for SMB protocol)
    func readUInt32LE(at offset: Int) -> UInt32 {
        guard offset + 4 <= count else { return 0 }
        return UInt32(self[offset]) |
               UInt32(self[offset + 1]) << 8 |
               UInt32(self[offset + 2]) << 16 |
               UInt32(self[offset + 3]) << 24
    }

    /// Hex string representation for debugging
    var hexDescription: String {
        return map { $0.hex(2, uppercase: false) }.joined(separator: " ")
    }

    /// Returns a hex string representation for logging, optionally limited to first N bytes.
    /// Uses uppercase hex digits separated by spaces (e.g., "48 65 6C 6C 6F").
    /// - Parameter maxBytes: If provided, only the first `maxBytes` bytes are included,
    ///   with "..." appended if data was truncated.
    /// - Returns: A hex string suitable for debug logging.
    func hexString(maxBytes: Int? = nil) -> String {
        let bytes: Data
        let truncated: Bool
        if let max = maxBytes, count > max {
            bytes = prefix(max)
            truncated = true
        } else {
            bytes = self
            truncated = false
        }
        let hex = bytes.hex(separator: " ")
        return truncated ? "\(hex)..." : hex
    }
}

// MARK: - Data Extensions for Binary Writing

public extension Data {
    /// Append a big-endian UInt16
    mutating func appendUInt16BE(_ value: UInt16) {
        append(UInt8(value >> 8))
        append(UInt8(value & 0xFF))
    }

    /// Append a big-endian UInt32
    mutating func appendUInt32BE(_ value: UInt32) {
        append(UInt8(value >> 24))
        append(UInt8((value >> 16) & 0xFF))
        append(UInt8((value >> 8) & 0xFF))
        append(UInt8(value & 0xFF))
    }
}
