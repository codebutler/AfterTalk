// DataWriter.swift
// AfterTalkFS
//
// Binary data writing helpers for building AFP/DSI protocol packets

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif

/// A helper struct for building binary data with big-endian byte order
struct DataWriter: Sendable {
    private(set) var data: Data

    init(capacity: Int = 256) {
        data = Data(capacity: max(0, capacity))
    }

    var count: Int {
        return data.count
    }

    // MARK: - Writing Primitives

    mutating func writeUInt8(_ value: UInt8) {
        data.append(value)
    }

    mutating func writeInt8(_ value: Int8) {
        writeUInt8(UInt8(bitPattern: value))
    }

    mutating func writeUInt16(_ value: UInt16) {
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8(value & 0xFF))
    }

    mutating func writeInt16(_ value: Int16) {
        writeUInt16(UInt16(bitPattern: value))
    }

    mutating func writeUInt32(_ value: UInt32) {
        data.append(UInt8((value >> 24) & 0xFF))
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8(value & 0xFF))
    }

    mutating func writeInt32(_ value: Int32) {
        writeUInt32(UInt32(bitPattern: value))
    }

    mutating func writeUInt64(_ value: UInt64) {
        data.append(UInt8((value >> 56) & 0xFF))
        data.append(UInt8((value >> 48) & 0xFF))
        data.append(UInt8((value >> 40) & 0xFF))
        data.append(UInt8((value >> 32) & 0xFF))
        data.append(UInt8((value >> 24) & 0xFF))
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8(value & 0xFF))
    }

    mutating func writeInt64(_ value: Int64) {
        writeUInt64(UInt64(bitPattern: value))
    }

    // MARK: - Writing Data

    mutating func writeData(_ bytes: Data) {
        data.append(bytes)
    }

    mutating func writeBytes(_ bytes: [UInt8]) {
        data.append(contentsOf: bytes)
    }

    mutating func writeRepeating(_ byte: UInt8, count: Int) {
        guard count > 0 else { return }
        data.append(contentsOf: [UInt8](repeating: byte, count: count))
    }

    // MARK: - Writing Strings

    /// Write a Pascal-style string (length byte followed by string data)
    mutating func writePascalString(_ string: String, encoding: String.Encoding = .utf8) {
        let stringData: Data
        if encoding == .macOSRoman {
            stringData = MacRomanCodec.encode(string) ?? Data()
        } else if encoding == .utf8 {
            stringData = Self.truncateUTF8(string, maxBytes: 255)
        } else {
            stringData = string.data(using: encoding) ?? Data()
        }
        let length = min(stringData.count, 255)
        writeUInt8(UInt8(length))
        data.append(stringData.prefix(length))
    }

    /// Write a Pascal-style string with MacRoman encoding
    mutating func writeMacRomanPascalString(_ string: String) {
        let encoded = MacRomanCodec.encode(string) ?? MacRomanCodec.encodeWithReplacement(string)
        let length = min(encoded.count, 255)
        writeUInt8(UInt8(length))
        data.append(encoded.prefix(length))
    }

    /// Write a null-terminated string
    mutating func writeNullTerminatedString(_ string: String, encoding: String.Encoding = .utf8) {
        let stringData: Data?
        if encoding == .macOSRoman {
            stringData = MacRomanCodec.encode(string)
        } else {
            stringData = string.data(using: encoding)
        }
        if let stringData = stringData {
            data.append(stringData)
        }
        data.append(0)
    }

    /// Write a fixed-length string, null-padded
    mutating func writeFixedString(_ string: String, length: Int, encoding: String.Encoding = .utf8) {
        guard length > 0 else { return }
        var stringData: Data
        if encoding == .macOSRoman {
            stringData = MacRomanCodec.encode(string) ?? Data()
        } else if encoding == .utf8 {
            stringData = Self.truncateUTF8(string, maxBytes: length)
        } else {
            stringData = string.data(using: encoding) ?? Data()
        }
        if stringData.count > length {
            stringData = Data(stringData.prefix(length))
        }
        data.append(stringData)
        // Pad with nulls
        let padding = length - stringData.count
        if padding > 0 {
            writeRepeating(0, count: padding)
        }
    }

    /// Write a UTF-8 string with encoding hint and 2-byte length prefix (AFP 3.0+ style)
    mutating func writeUTF8String(_ string: String, hint: UInt32 = 0x08000103) {
        let stringData = Self.truncateUTF8(string, maxBytes: Int(UInt16.max))
        writeUInt32(hint)
        writeUInt16(UInt16(stringData.count))
        data.append(stringData)
    }

    private static func truncateUTF8(_ string: String, maxBytes: Int) -> Data {
        guard maxBytes > 0 else { return Data() }
        let full = Data(string.utf8)
        if full.count <= maxBytes { return full }
        var result = Data(capacity: maxBytes)
        for char in string {
            let charBytes = char.utf8
            if result.count + charBytes.count > maxBytes { break }
            result.append(contentsOf: charBytes)
        }
        return result
    }

    // MARK: - Padding & Alignment

    mutating func pad(to boundary: Int) {
        guard boundary > 0 else { return }
        let remainder = data.count % boundary
        if remainder != 0 {
            let padding = boundary - remainder
            writeRepeating(0, count: padding)
        }
    }

    mutating func padToEven() {
        if data.count % 2 != 0 {
            writeUInt8(0)
        }
    }

    // MARK: - Result

    func build() -> Data {
        return data
    }
}

// MARK: - Numeric Extensions for Big-Endian Bytes

public extension UInt16 {
    var bigEndianBytes: [UInt8] {
        return [
            UInt8((self >> 8) & 0xFF),
            UInt8(self & 0xFF)
        ]
    }
}

public extension UInt32 {
    var bigEndianBytes: [UInt8] {
        return [
            UInt8((self >> 24) & 0xFF),
            UInt8((self >> 16) & 0xFF),
            UInt8((self >> 8) & 0xFF),
            UInt8(self & 0xFF)
        ]
    }
}

public extension Int32 {
    var bigEndianBytes: [UInt8] {
        return UInt32(bitPattern: self).bigEndianBytes
    }
}

public extension Int64 {
    var bigEndianBytes: [UInt8] {
        let value = UInt64(bitPattern: self)
        return [
            UInt8((value >> 56) & 0xFF),
            UInt8((value >> 48) & 0xFF),
            UInt8((value >> 40) & 0xFF),
            UInt8((value >> 32) & 0xFF),
            UInt8((value >> 24) & 0xFF),
            UInt8((value >> 16) & 0xFF),
            UInt8((value >> 8) & 0xFF),
            UInt8(value & 0xFF)
        ]
    }
}

public extension UInt64 {
    var bigEndianBytes: [UInt8] {
        return [
            UInt8((self >> 56) & 0xFF),
            UInt8((self >> 48) & 0xFF),
            UInt8((self >> 40) & 0xFF),
            UInt8((self >> 32) & 0xFF),
            UInt8((self >> 24) & 0xFF),
            UInt8((self >> 16) & 0xFF),
            UInt8((self >> 8) & 0xFF),
            UInt8(self & 0xFF)
        ]
    }
}
