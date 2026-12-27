// MacRomanParsing.swift
// AfterTalkFS
//
// BinaryParsing extensions for MacRoman strings, AFP timestamps, and protocol parsing

public import BinaryParsing
#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif

// MARK: - Custom Error for MacRoman Decoding

/// Error thrown when MacRoman string decoding fails
public struct MacRomanDecodingError: Error, Sendable {
    public init() {}
}

// MARK: - MacRoman String Parsing

extension String {
    /// Parse a Pascal-style string with MacRoman encoding
    /// Format: 1-byte length followed by string data
    @inlinable
    public init(parsingMacRomanPascal input: inout ParserSpan) throws {
        let length = try UInt8(parsing: &input)
        guard length > 0 else {
            self = ""
            return
        }
        let data = try Data(parsing: &input, byteCount: Int(length))
        guard let str = MacRomanCodec.decode(data) else {
            throw MacRomanDecodingError()
        }
        self = str
    }

    /// Parse a null-terminated string with MacRoman encoding
    @inlinable
    public init(parsingMacRomanNulTerminated input: inout ParserSpan, maxLength: Int = Int.max) throws {
        var bytes: [UInt8] = []
        var count = 0

        while !input.isEmpty && count < maxLength {
            let byte = try UInt8(parsing: &input)
            if byte == 0 { break }
            bytes.append(byte)
            count += 1
        }

        guard let str = MacRomanCodec.decode(bytes) else {
            throw MacRomanDecodingError()
        }
        self = str
    }
}

// MARK: - AFP Timestamp Parsing

extension Date {
    /// Parse AFP timestamp (seconds since Jan 1, 2000 00:00:00 UTC)
    /// AFP uses a signed 32-bit value stored as unsigned
    @inlinable
    public init(parsingAFPTimestamp input: inout ParserSpan) throws(ParsingError) {
        let timestamp = try UInt32(parsingBigEndian: &input)
        // AFP epoch is 2000-01-01 00:00:00 UTC (946684800 seconds after Unix epoch)
        let afpEpoch = Date(timeIntervalSince1970: 946_684_800)
        // Interpret as signed for dates before 2000
        self = afpEpoch.addingTimeInterval(TimeInterval(Int32(bitPattern: timestamp)))
    }
}

// MARK: - 24-bit Integer Parsing (for NetBIOS framing)

extension UInt32 {
    /// Parse a 24-bit big-endian unsigned integer (3 bytes)
    /// Used by NetBIOS session framing
    @inlinable
    public init(parsing24BitBigEndian input: inout ParserSpan) throws(ParsingError) {
        let byte1 = try UInt8(parsing: &input)
        let byte2 = try UInt8(parsing: &input)
        let byte3 = try UInt8(parsing: &input)
        self = (UInt32(byte1) << 16) | (UInt32(byte2) << 8) | UInt32(byte3)
    }
}

// MARK: - Little-Endian Parsing (for SMB protocol)

extension UInt16 {
    /// Parse a little-endian 16-bit unsigned integer
    @inlinable
    public init(parsingLittleEndian input: inout ParserSpan) throws(ParsingError) {
        let byte1 = try UInt8(parsing: &input)
        let byte2 = try UInt8(parsing: &input)
        self = UInt16(byte1) | (UInt16(byte2) << 8)
    }
}

extension UInt32 {
    /// Parse a little-endian 32-bit unsigned integer
    @inlinable
    public init(parsingLittleEndian input: inout ParserSpan) throws(ParsingError) {
        let byte1 = try UInt8(parsing: &input)
        let byte2 = try UInt8(parsing: &input)
        let byte3 = try UInt8(parsing: &input)
        let byte4 = try UInt8(parsing: &input)
        self = UInt32(byte1) | (UInt32(byte2) << 8) | (UInt32(byte3) << 16) | (UInt32(byte4) << 24)
    }
}

extension UInt64 {
    /// Parse a little-endian 64-bit unsigned integer
    @inlinable
    public init(parsingLittleEndian input: inout ParserSpan) throws(ParsingError) {
        let low = try UInt32(parsingLittleEndian: &input)
        let high = try UInt32(parsingLittleEndian: &input)
        self = UInt64(low) | (UInt64(high) << 32)
    }
}

extension Int64 {
    /// Parse a little-endian signed 64-bit integer
    @inlinable
    public init(parsingLittleEndian input: inout ParserSpan) throws(ParsingError) {
        let unsigned = try UInt64(parsingLittleEndian: &input)
        self = Int64(bitPattern: unsigned)
    }
}

// Note: Data already conforms to ParserSpanProvider in swift-binary-parsing,
// providing withParserSpan out of the box.
