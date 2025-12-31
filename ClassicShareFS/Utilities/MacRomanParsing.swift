// MacRomanParsing.swift
// ClassicShareFS
//
// BinaryParsing extensions for MacRoman strings and AFP timestamps

import BinaryParsing
import Foundation

// MARK: - Custom Error for MacRoman Decoding

/// Error thrown when MacRoman string decoding fails
public struct MacRomanDecodingError: Error {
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
        guard let str = String(data: data, encoding: .macOSRoman) else {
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

        guard let str = String(data: Data(bytes), encoding: .macOSRoman) else {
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

// Note: Data already conforms to ParserSpanProvider in swift-binary-parsing,
// providing withParserSpan out of the box.
