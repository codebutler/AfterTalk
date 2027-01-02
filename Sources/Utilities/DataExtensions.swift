// DataExtensions.swift
// Utilities
//
// Data extensions for binary reading at specific offsets
// These are useful for random-access binary reading patterns

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif

// MARK: - Data Extensions for Binary Reading

public extension Data {
    /// Whether the first 512 bytes look like text: no zero byte, and fewer than a tenth control characters.
    var looksLikeText: Bool {
        let sample = prefix(512)
        guard !sample.contains(0) else { return false }
        let controlCharacters = sample.count { $0 < 0x09 || ($0 > 0x0D && $0 < 0x20) }
        return sample.isEmpty || controlCharacters * 10 < sample.count
    }

    /// Read a byte at a 0-based relative offset (safe on Data slices with startIndex != 0)
    func byte(at offset: Int) -> UInt8? {
        guard offset >= 0, offset < count else { return nil }
        return self[startIndex + offset]
    }

    /// Return a rebased subdata slice at a 0-based relative range (safe on Data slices)
    func safeSubdata(offset: Int, length: Int) -> Data? {
        guard offset >= 0, length >= 0, offset <= count, length <= count - offset else {
            return nil
        }
        let start = startIndex + offset
        return Data(self[start..<(start + length)])
    }

    /// Read a big-endian UInt16 at the specified offset (slice-safe)
    func readUInt16(at offset: Int) -> UInt16 {
        guard offset >= 0, count - offset >= 2 else { return 0 }
        let base = startIndex + offset
        return UInt16(self[base]) << 8 | UInt16(self[base + 1])
    }

    /// Alias for readUInt16(at:) with explicit endianness in name
    func readBigEndianUInt16(at offset: Int) -> UInt16 {
        return readUInt16(at: offset)
    }

    /// Read a big-endian UInt32 at the specified offset (slice-safe)
    func readUInt32(at offset: Int) -> UInt32 {
        guard offset >= 0, count - offset >= 4 else { return 0 }
        let base = startIndex + offset
        return UInt32(self[base]) << 24 |
               UInt32(self[base + 1]) << 16 |
               UInt32(self[base + 2]) << 8 |
               UInt32(self[base + 3])
    }

    /// Read a big-endian 32-bit length, offset, or count field as `Int` (slice-safe).
    ///
    /// `Int` has 32 bits in the browser build (wasm32), where `Int(_: UInt32)` traps on values of
    /// 2 GiB or more, so a damaged file could stop the whole page. Such a value comes back as
    /// `Int.max` there, which no buffer can hold; on 64-bit platforms the result is always exact.
    ///
    /// Compare the result by subtraction (`length <= count - offset`) or pass it to
    /// ``safeSubdata(offset:length:)``. `offset + length` can still overflow; use
    /// ``Swift/Int/saturatingAdd(_:)`` where a sum is needed.
    func readLength(at offset: Int) -> Int {
        Int(clamping: readUInt32(at: offset))
    }

    /// Alias for readUInt32(at:) with explicit endianness in name
    func readBigEndianUInt32(at offset: Int) -> UInt32 {
        return readUInt32(at: offset)
    }

    /// Read a big-endian Int32 at the specified offset (slice-safe, alignment-independent)
    func readInt32(at offset: Int) -> Int32 {
        return Int32(bitPattern: readUInt32(at: offset))
    }

    /// Read a big-endian Int64 at the specified offset (slice-safe)
    func readInt64(at offset: Int) -> Int64 {
        guard offset >= 0, count - offset >= 8 else { return 0 }
        let base = startIndex + offset
        return Int64(self[base]) << 56 |
               Int64(self[base + 1]) << 48 |
               Int64(self[base + 2]) << 40 |
               Int64(self[base + 3]) << 32 |
               Int64(self[base + 4]) << 24 |
               Int64(self[base + 5]) << 16 |
               Int64(self[base + 6]) << 8 |
               Int64(self[base + 7])
    }

    /// Read a little-endian UInt64 at the specified offset (for SMB protocol, slice-safe)
    func readUInt64LE(at offset: Int) -> UInt64 {
        guard offset >= 0, count - offset >= 8 else { return 0 }
        let base = startIndex + offset
        return UInt64(self[base]) |
               UInt64(self[base + 1]) << 8 |
               UInt64(self[base + 2]) << 16 |
               UInt64(self[base + 3]) << 24 |
               UInt64(self[base + 4]) << 32 |
               UInt64(self[base + 5]) << 40 |
               UInt64(self[base + 6]) << 48 |
               UInt64(self[base + 7]) << 56
    }

    /// Read a little-endian UInt32 at the specified offset (for SMB protocol, slice-safe)
    func readUInt32LE(at offset: Int) -> UInt32 {
        guard offset >= 0, count - offset >= 4 else { return 0 }
        let base = startIndex + offset
        return UInt32(self[base]) |
               UInt32(self[base + 1]) << 8 |
               UInt32(self[base + 2]) << 16 |
               UInt32(self[base + 3]) << 24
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

public extension Int {
    /// Returns `self + other`, or `Int.max` when the sum does not fit. For adding offsets and lengths
    /// read from files, where a value too large for memory must fail a bounds check and not trap.
    func saturatingAdd(_ other: Int) -> Int {
        let (result, overflow) = addingReportingOverflow(other)
        return overflow ? Int.max : result
    }
}

public extension Int64 {
    /// Returns `self + other`, held at `Int64.max` or `Int64.min` when the sum does not fit. For adding file
    /// sizes that a server reports: AFP 3.x sends them as 64-bit values, and nothing says that they are true.
    func saturatingAdd(_ other: Int64) -> Int64 {
        let (result, overflow) = addingReportingOverflow(other)
        guard overflow else { return result }
        return other > 0 ? .max : .min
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

extension Data {
    /// Removes the first bytes of a receive buffer, and gives their memory back.
    ///
    /// `removeFirst` only moves the start of the data. When more is appended, everything that was removed stays in
    /// memory, so a buffer that is used for a whole connection grows by all that is received over it. This copies what
    /// is left once more has been removed than that, so the copying never costs more than the receiving did.
    public mutating func discardFirst(_ count: Int) {
        removeFirst(count)
        if startIndex >= self.count { self = Data(self[...]) }
    }
}
