// BinaryParsingExtensionsTests.swift
// Tests
//
// Unit tests for BinaryParsing extensions in MacRomanParsing.swift

import BinaryParsing
import Foundation
import Testing
@testable import Utilities

@Suite struct BinaryParsingExtensionsTests {

    // MARK: - 24-bit Big-Endian Parsing

    @Test func parse24BitBigEndian() throws {
        let data = Data([0x12, 0x34, 0x56])
        let result = try data.withParserSpan { input in
            try UInt32(parsing24BitBigEndian: &input)
        }
        #expect(result == 0x123456)
    }

    @Test func parse24BitBigEndianMaxValue() throws {
        let data = Data([0xFF, 0xFF, 0xFF])
        let result = try data.withParserSpan { input in
            try UInt32(parsing24BitBigEndian: &input)
        }
        #expect(result == 0xFFFFFF)
    }

    @Test func parse24BitBigEndianZero() throws {
        let data = Data([0x00, 0x00, 0x00])
        let result = try data.withParserSpan { input in
            try UInt32(parsing24BitBigEndian: &input)
        }
        #expect(result == 0)
    }

    @Test func parse24BitBigEndianInsufficientData() throws {
        let data = Data([0x12, 0x34])  // Only 2 bytes
        #expect(throws: (any Error).self) {
            try data.withParserSpan { input in
                try UInt32(parsing24BitBigEndian: &input)
            }
        }
    }

    // MARK: - Little-Endian UInt16 Parsing

    @Test func parseUInt16LittleEndian() throws {
        let data = Data([0x34, 0x12])  // 0x1234 in little-endian
        let result = try data.withParserSpan { input in
            try UInt16(parsingLittleEndian: &input)
        }
        #expect(result == 0x1234)
    }

    @Test func parseUInt16LittleEndianMaxValue() throws {
        let data = Data([0xFF, 0xFF])
        let result = try data.withParserSpan { input in
            try UInt16(parsingLittleEndian: &input)
        }
        #expect(result == UInt16.max)
    }

    @Test func parseUInt16LittleEndianZero() throws {
        let data = Data([0x00, 0x00])
        let result = try data.withParserSpan { input in
            try UInt16(parsingLittleEndian: &input)
        }
        #expect(result == 0)
    }

    @Test func parseUInt16LittleEndianInsufficientData() throws {
        let data = Data([0x12])  // Only 1 byte
        #expect(throws: (any Error).self) {
            try data.withParserSpan { input in
                try UInt16(parsingLittleEndian: &input)
            }
        }
    }

    // MARK: - Little-Endian UInt32 Parsing

    @Test func parseUInt32LittleEndian() throws {
        let data = Data([0x78, 0x56, 0x34, 0x12])  // 0x12345678 in little-endian
        let result = try data.withParserSpan { input in
            try UInt32(parsingLittleEndian: &input)
        }
        #expect(result == 0x12345678)
    }

    @Test func parseUInt32LittleEndianMaxValue() throws {
        let data = Data([0xFF, 0xFF, 0xFF, 0xFF])
        let result = try data.withParserSpan { input in
            try UInt32(parsingLittleEndian: &input)
        }
        #expect(result == UInt32.max)
    }

    @Test func parseUInt32LittleEndianZero() throws {
        let data = Data([0x00, 0x00, 0x00, 0x00])
        let result = try data.withParserSpan { input in
            try UInt32(parsingLittleEndian: &input)
        }
        #expect(result == 0)
    }

    @Test func parseUInt32LittleEndianInsufficientData() throws {
        let data = Data([0x12, 0x34, 0x56])  // Only 3 bytes
        #expect(throws: (any Error).self) {
            try data.withParserSpan { input in
                try UInt32(parsingLittleEndian: &input)
            }
        }
    }

    // MARK: - Little-Endian UInt64 Parsing

    @Test func parseUInt64LittleEndian() throws {
        // 0x123456789ABCDEF0 in little-endian
        let data = Data([0xF0, 0xDE, 0xBC, 0x9A, 0x78, 0x56, 0x34, 0x12])
        let result = try data.withParserSpan { input in
            try UInt64(parsingLittleEndian: &input)
        }
        #expect(result == 0x123456789ABCDEF0)
    }

    @Test func parseUInt64LittleEndianMaxValue() throws {
        let data = Data([0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF])
        let result = try data.withParserSpan { input in
            try UInt64(parsingLittleEndian: &input)
        }
        #expect(result == UInt64.max)
    }

    @Test func parseUInt64LittleEndianZero() throws {
        let data = Data([0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00])
        let result = try data.withParserSpan { input in
            try UInt64(parsingLittleEndian: &input)
        }
        #expect(result == 0)
    }

    @Test func parseUInt64LittleEndian256() throws {
        // 256 in little-endian
        let data = Data([0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00])
        let result = try data.withParserSpan { input in
            try UInt64(parsingLittleEndian: &input)
        }
        #expect(result == 256)
    }

    @Test func parseUInt64LittleEndianInsufficientData() throws {
        let data = Data([0x12, 0x34, 0x56, 0x78])  // Only 4 bytes
        #expect(throws: (any Error).self) {
            try data.withParserSpan { input in
                try UInt64(parsingLittleEndian: &input)
            }
        }
    }

    // MARK: - Little-Endian Int64 Parsing

    @Test func parseInt64LittleEndianPositive() throws {
        // 256 in little-endian
        let data = Data([0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00])
        let result = try data.withParserSpan { input in
            try Int64(parsingLittleEndian: &input)
        }
        #expect(result == 256)
    }

    @Test func parseInt64LittleEndianNegative() throws {
        // -2 in little-endian (0xFFFFFFFFFFFFFFFE)
        let data = Data([0xFE, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF])
        let result = try data.withParserSpan { input in
            try Int64(parsingLittleEndian: &input)
        }
        #expect(result == -2)
    }

    @Test func parseInt64LittleEndianMinValue() throws {
        // Int64.min in little-endian (0x8000000000000000)
        let data = Data([0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x80])
        let result = try data.withParserSpan { input in
            try Int64(parsingLittleEndian: &input)
        }
        #expect(result == Int64.min)
    }

    @Test func parseInt64LittleEndianMaxValue() throws {
        // Int64.max in little-endian (0x7FFFFFFFFFFFFFFF)
        let data = Data([0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x7F])
        let result = try data.withParserSpan { input in
            try Int64(parsingLittleEndian: &input)
        }
        #expect(result == Int64.max)
    }

    @Test func parseInt64LittleEndianInsufficientData() throws {
        let data = Data([0x12, 0x34, 0x56, 0x78])  // Only 4 bytes
        #expect(throws: (any Error).self) {
            try data.withParserSpan { input in
                try Int64(parsingLittleEndian: &input)
            }
        }
    }

    // MARK: - Sequential Parsing

    @Test func parseMultipleLittleEndianValues() throws {
        // UInt16(0x1234) + UInt32(0x56789ABC) in little-endian
        let data = Data([0x34, 0x12, 0xBC, 0x9A, 0x78, 0x56])
        let (u16, u32) = try data.withParserSpan { input in
            let u16 = try UInt16(parsingLittleEndian: &input)
            let u32 = try UInt32(parsingLittleEndian: &input)
            return (u16, u32)
        }
        #expect(u16 == 0x1234)
        #expect(u32 == 0x56789ABC)
    }

    // MARK: - FourCharCode BinaryParsing

    @Test func fourCharCodeParsing() throws {
        let data = Data([0x54, 0x45, 0x58, 0x54])  // "TEXT"
        let result = try data.withParserSpan { input in
            try FourCharCode(parsing: &input)
        }
        #expect(result == FourCharCode.text)
        #expect(result.stringValue == "TEXT")
    }

    @Test func fourCharCodeParsingSequential() throws {
        // "TEXT" followed by "APPL"
        let data = Data([0x54, 0x45, 0x58, 0x54, 0x41, 0x50, 0x50, 0x4C])
        let (type, creator) = try data.withParserSpan { input in
            let type = try FourCharCode(parsing: &input)
            let creator = try FourCharCode(parsing: &input)
            return (type, creator)
        }
        #expect(type == FourCharCode.text)
        #expect(creator == FourCharCode.application)
    }

    @Test func fourCharCodeParsingInsufficientData() throws {
        let data = Data([0x54, 0x45, 0x58])  // Only 3 bytes
        #expect(throws: (any Error).self) {
            try data.withParserSpan { input in
                try FourCharCode(parsing: &input)
            }
        }
    }

    @Test func fourCharCodeParsingZero() throws {
        let data = Data([0x00, 0x00, 0x00, 0x00])
        let result = try data.withParserSpan { input in
            try FourCharCode(parsing: &input)
        }
        #expect(result.value == 0)
    }
}
