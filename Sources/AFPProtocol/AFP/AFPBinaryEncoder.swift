// AFPBinaryEncoder.swift
// AfterTalk
//
// Pure encoding functions for AFP protocol
// These functions are network-independent and fully testable

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
public import Utilities

/// Pure encoding functions for AFP binary data
public enum AFPBinaryEncoder {

    // MARK: - String Encoding

    /// Encode a string as a Pascal-style string (length byte + MacRoman bytes)
    /// - Parameter string: The string to encode
    /// - Parameter maxLength: Maximum length (default 255)
    /// - Returns: Encoded data with length prefix
    public static func encodePascalString(_ string: String, maxLength: Int = 255) -> Data {
        let encoded = MacRomanCodec.encodeWithReplacement(string)
        let length = min(encoded.count, maxLength)
        var result = Data()
        result.append(UInt8(length))
        result.append(encoded.prefix(length))
        return result
    }

    /// Encode a short name (HFS filename, max 31 chars)
    /// - Parameter name: The filename to encode
    /// - Returns: Encoded data with length prefix
    public static func encodeShortName(_ name: String) -> Data {
        if name.isEmpty {
            // Empty string: just length byte 0
            return Data([0])
        }
        let sanitized = name.asMacFilename(forHFSPlus: false)
        let encoded = MacRomanCodec.encodeWithReplacement(sanitized)
        let length = min(encoded.count, 31)
        var result = Data()
        result.append(UInt8(length))
        result.append(encoded.prefix(length))
        return result
    }

    /// Encode an AFP pathname (type byte + name)
    /// - Parameters:
    ///   - path: The path string
    ///   - type: The pathname type (shortName, longName, utf8Name)
    /// - Returns: Encoded pathname data
    public static func encodePathname(_ path: String, type: PathnameType = .shortName) -> Data {
        var result = Data()
        result.append(type.rawValue)

        switch type {
        case .shortName:
            result.append(encodeShortName(path))
        case .longName:
            result.append(encodePascalString(path, maxLength: 255))
        case .utf8Name:
            result.append(encodePascalString(path, maxLength: 255))
        }

        return result
    }

    /// Encode a fixed-length password (8 bytes MacRoman, null-padded)
    /// - Parameter password: The password string
    /// - Returns: 8-byte password data
    public static func encodePassword(_ password: String) -> Data {
        let encoded = MacRomanCodec.encodeWithReplacement(password)
        var passBytes = Array(encoded.prefix(8))
        while passBytes.count < 8 {
            passBytes.append(0)
        }
        return Data(passBytes)
    }

    // MARK: - Padding

    /// Calculate padding needed to reach a boundary
    /// - Parameters:
    ///   - currentLength: Current data length
    ///   - boundary: Boundary to align to
    /// - Returns: Number of padding bytes needed
    public static func paddingNeeded(for currentLength: Int, to boundary: Int) -> Int {
        let remainder = currentLength % boundary
        return remainder == 0 ? 0 : boundary - remainder
    }

    /// Pad data to even byte boundary
    /// - Parameter data: Data to pad
    /// - Returns: Padding byte if needed, otherwise empty data
    public static func padToEven(_ data: Data) -> Data {
        if data.count % 2 != 0 {
            return Data([0])
        }
        return Data()
    }

    /// Check if length requires padding to even boundary
    public static func needsEvenPadding(_ length: Int) -> Bool {
        return length % 2 != 0
    }

    // MARK: - Integer Encoding

    /// Encode UInt16 as big-endian bytes
    public static func encodeUInt16(_ value: UInt16) -> Data {
        return Data(value.bigEndianBytes)
    }

    /// Encode UInt32 as big-endian bytes
    public static func encodeUInt32(_ value: UInt32) -> Data {
        return Data(value.bigEndianBytes)
    }

    /// Encode Int32 as big-endian bytes
    public static func encodeInt32(_ value: Int32) -> Data {
        return Data(UInt32(bitPattern: value).bigEndianBytes)
    }

    /// Encode Int64 as big-endian bytes
    public static func encodeInt64(_ value: Int64) -> Data {
        return Data(UInt64(bitPattern: value).bigEndianBytes)
    }

    // MARK: - FourCharCode

    /// Encode a FourCharCode (4-byte type/creator code)
    public static func encodeFourCharCode(_ code: Utilities.FourCharCode) -> Data {
        return code.data
    }

    // MARK: - AFP Timestamp

    /// Encode a Date as AFP timestamp (seconds since 2000-01-01)
    public static func encodeAFPTimestamp(_ date: Date) -> Data {
        return encodeUInt32(date.afpTimestamp)
    }
}
