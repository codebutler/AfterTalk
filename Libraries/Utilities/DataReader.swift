// DataReader.swift
// AfterTalkFS
//
// Binary data reading helpers for parsing AFP/DSI protocol data
//
// DEPRECATED: Use BinaryParsing (swift-binary-parsing) instead.
// This struct is kept for backward compatibility but should not be used in new code.
// BinaryParsing provides safer, more efficient parsing with better error handling.
//
// Migration guide:
//   DataReader                         ->  ParserSpan equivalent
//   reader.readUInt8()                 ->  try UInt8(parsing: &input)
//   reader.readUInt16()                ->  try UInt16(parsingBigEndian: &input)
//   reader.readUInt32()                ->  try UInt32(parsingBigEndian: &input)
//   reader.readMacRomanPascalString()  ->  try String(parsingMacRomanPascal: &input)
//   reader.skip(n)                     ->  _ = try Data(parsing: &input, byteCount: n)
//   reader.seek(to:)                   ->  input = try input.seeking(toAbsoluteOffset:)

import Foundation

/// A helper struct for reading binary data with automatic offset tracking
///
/// - Note: This struct is deprecated. Use `BinaryParsing` (swift-binary-parsing) instead.
public struct DataReader: Sendable {
    private let data: Data
    public private(set) var offset: Int = 0

    @available(*, deprecated, message: "Use BinaryParsing (swift-binary-parsing) instead for safer, more efficient parsing")
    public init(data: Data) {
        self.data = data
    }

    /// Internal initializer for unit tests covering the deprecated DataReader implementation without triggering deprecation warnings.
    internal init(forTesting data: Data) {
        self.data = data
    }

    public var remaining: Int {
        return max(0, data.count - offset)
    }

    public var isAtEnd: Bool {
        return offset >= data.count
    }

    public var remainingData: Data {
        guard offset >= 0 && offset < data.count else { return Data() }
        let start = data.startIndex + offset
        return Data(data[start..<data.endIndex])
    }

    // MARK: - Reading Primitives

    public mutating func readUInt8() throws -> UInt8 {
        guard offset >= 0, data.count - offset >= 1 else {
            throw DataReaderError.insufficientData(needed: 1, available: remaining)
        }
        defer { offset += 1 }
        return data[data.startIndex + offset]
    }

    public mutating func readInt8() throws -> Int8 {
        return Int8(bitPattern: try readUInt8())
    }

    public mutating func readUInt16() throws -> UInt16 {
        guard offset >= 0, data.count - offset >= 2 else {
            throw DataReaderError.insufficientData(needed: 2, available: remaining)
        }
        defer { offset += 2 }
        let base = data.startIndex + offset
        return UInt16(data[base]) << 8 | UInt16(data[base + 1])
    }

    public mutating func readInt16() throws -> Int16 {
        return Int16(bitPattern: try readUInt16())
    }

    public mutating func readUInt32() throws -> UInt32 {
        guard offset >= 0, data.count - offset >= 4 else {
            throw DataReaderError.insufficientData(needed: 4, available: remaining)
        }
        defer { offset += 4 }
        let base = data.startIndex + offset
        return UInt32(data[base]) << 24 |
               UInt32(data[base + 1]) << 16 |
               UInt32(data[base + 2]) << 8 |
               UInt32(data[base + 3])
    }

    public mutating func readInt32() throws -> Int32 {
        return Int32(bitPattern: try readUInt32())
    }

    public mutating func readUInt64() throws -> UInt64 {
        guard offset >= 0, data.count - offset >= 8 else {
            throw DataReaderError.insufficientData(needed: 8, available: remaining)
        }
        defer { offset += 8 }
        let base = data.startIndex + offset
        return UInt64(data[base]) << 56 |
               UInt64(data[base + 1]) << 48 |
               UInt64(data[base + 2]) << 40 |
               UInt64(data[base + 3]) << 32 |
               UInt64(data[base + 4]) << 24 |
               UInt64(data[base + 5]) << 16 |
               UInt64(data[base + 6]) << 8 |
               UInt64(data[base + 7])
    }

    public mutating func readInt64() throws -> Int64 {
        return Int64(bitPattern: try readUInt64())
    }

    // MARK: - Reading Data

    public mutating func readData(count: Int) throws -> Data {
        guard count >= 0 else {
            throw DataReaderError.invalidLength(count)
        }
        guard offset >= 0, count <= data.count - offset else {
            throw DataReaderError.insufficientData(needed: count, available: remaining)
        }
        defer { offset += count }
        let start = data.startIndex + offset
        return Data(data[start..<(start + count)])
    }

    public mutating func readBytes(count: Int) throws -> [UInt8] {
        return Array(try readData(count: count))
    }

    // MARK: - Reading Strings

    /// Read a Pascal-style string (length byte followed by string data)
    public mutating func readPascalString(encoding: String.Encoding = .utf8) throws -> String {
        let length = Int(try readUInt8())
        guard length > 0 else { return "" }

        let stringData = try readData(count: length)
        if encoding == .macOSRoman {
            guard let string = MacRomanCodec.decode(stringData) else {
                throw DataReaderError.invalidString(encoding: encoding)
            }
            return string
        }
        guard let string = String(data: stringData, encoding: encoding) else {
            throw DataReaderError.invalidString(encoding: encoding)
        }
        // If we had non-empty input but got empty output, the encoding failed silently
        // (e.g., UTF-16 with odd number of bytes returns empty string instead of nil)
        if string.isEmpty {
            throw DataReaderError.invalidString(encoding: encoding)
        }
        return string
    }

    /// Read a Pascal-style string with MacRoman encoding
    public mutating func readMacRomanPascalString() throws -> String {
        return try readPascalString(encoding: .macOSRoman)
    }

    /// Read a null-terminated string
    public mutating func readNullTerminatedString(encoding: String.Encoding = .utf8, maxLength: Int = Int.max) throws -> String {
        var bytes: [UInt8] = []
        var count = 0

        while offset < data.count && count < maxLength {
            let byte = data[data.startIndex + offset]
            offset += 1
            count += 1

            if byte == 0 {
                break
            }
            bytes.append(byte)
        }

        if encoding == .macOSRoman {
            guard let string = MacRomanCodec.decode(bytes) else {
                throw DataReaderError.invalidString(encoding: encoding)
            }
            return string
        }
        guard let string = String(bytes: bytes, encoding: encoding) else {
            throw DataReaderError.invalidString(encoding: encoding)
        }
        // If we had non-empty input but got empty output, the encoding failed silently
        // (e.g., UTF-16 with odd number of bytes returns empty string instead of nil)
        if !bytes.isEmpty && string.isEmpty {
            throw DataReaderError.invalidString(encoding: encoding)
        }
        return string
    }

    /// Read a UTF-8 string with 2-byte length prefix (AFP 3.0+ style)
    public mutating func readUTF8String() throws -> String {
        _ = try readUInt32()  // Text encoding hint
        let length = Int(try readUInt16())

        guard length > 0 else { return "" }

        let stringData = try readData(count: length)
        guard let string = String(data: stringData, encoding: .utf8) else {
            throw DataReaderError.invalidString(encoding: .utf8)
        }
        return string
    }

    // MARK: - Navigation

    public mutating func skip(_ count: Int) throws {
        guard count >= 0 else {
            throw DataReaderError.invalidLength(count)
        }
        guard count <= data.count - offset else {
            throw DataReaderError.insufficientData(needed: count, available: remaining)
        }
        offset += count
    }

    public mutating func align(to boundary: Int) {
        guard boundary > 0 else { return }
        let remainder = offset % boundary
        if remainder != 0 {
            offset += boundary - remainder
        }
    }

    public mutating func seek(to newOffset: Int) throws {
        guard newOffset >= 0 && newOffset <= data.count else {
            throw DataReaderError.invalidOffset(newOffset)
        }
        offset = newOffset
    }

    public func peek(at peekOffset: Int = 0) -> UInt8? {
        let (targetOffset, overflow) = offset.addingReportingOverflow(peekOffset)
        guard !overflow && targetOffset >= 0 && targetOffset < data.count else { return nil }
        return data[data.startIndex + targetOffset]
    }
}

// MARK: - Errors

public enum DataReaderError: Error, LocalizedError, Sendable {
    case insufficientData(needed: Int, available: Int)
    case invalidLength(Int)
    case invalidString(encoding: String.Encoding)
    case invalidOffset(Int)

    public var errorDescription: String? {
        switch self {
        case .insufficientData(let needed, let available):
            return "Insufficient data: needed \(needed) bytes, only \(available) available"
        case .invalidLength(let length):
            return "Invalid length: \(length)"
        case .invalidString(let encoding):
            return "Invalid string data for encoding: \(encoding)"
        case .invalidOffset(let offset):
            return "Invalid offset: \(offset)"
        }
    }
}

// MARK: - Data Extensions

public extension Data {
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

    /// Read a big-endian UInt32 at the specified offset (slice-safe)
    func readUInt32(at offset: Int) -> UInt32 {
        guard offset >= 0, count - offset >= 4 else { return 0 }
        let base = startIndex + offset
        return UInt32(self[base]) << 24 |
               UInt32(self[base + 1]) << 16 |
               UInt32(self[base + 2]) << 8 |
               UInt32(self[base + 3])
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
        return map { String(format: "%02x", $0) }.joined(separator: " ")
    }

    /// Returns a hex string representation for logging, optionally limited to first N bytes.
    /// Uses uppercase hex digits separated by spaces (e.g., "48 65 6C 6C 6F").
    /// - Parameter maxBytes: If provided, only the first `maxBytes` bytes are included,
    ///   with "..." appended if data was truncated.
    /// - Returns: A hex string suitable for debug logging.
    func hexString(maxBytes: Int? = nil) -> String {
        let bytes: Data
        let truncated: Bool
        if let max = maxBytes {
            let clamped = Swift.max(0, max)
            if count > clamped {
                bytes = prefix(clamped)
                truncated = true
            } else {
                bytes = self
                truncated = false
            }
        } else {
            bytes = self
            truncated = false
        }
        let hex = bytes.map { String(format: "%02X", $0) }.joined(separator: " ")
        return truncated ? "\(hex)..." : hex
    }
}
