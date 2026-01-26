// DataReaderTests.swift
// Tests
//
// Unit tests for DataReader (deprecated but still in use)

import XCTest
@testable import Utilities

// Silence deprecation warnings - these tests intentionally test the deprecated DataReader
// which is still used in production code pending migration to BinaryParsing
@available(*, deprecated, message: "Testing deprecated DataReader")
final class DataReaderTests: XCTestCase {

    func testReadUInt8() throws {
        let data = Data([0x42])
        var reader = DataReader(data: data)
        XCTAssertEqual(try reader.readUInt8(), 0x42)
    }

    func testReadUInt16BigEndian() throws {
        let data = Data([0x12, 0x34])
        var reader = DataReader(data: data)
        XCTAssertEqual(try reader.readUInt16(), 0x1234)
    }

    func testReadUInt32BigEndian() throws {
        let data = Data([0x12, 0x34, 0x56, 0x78])
        var reader = DataReader(data: data)
        XCTAssertEqual(try reader.readUInt32(), 0x12345678)
    }

    func testReadInt32Negative() throws {
        let data = Data([0xFF, 0xFF, 0xFF, 0xFE])  // -2 in big endian
        var reader = DataReader(data: data)
        XCTAssertEqual(try reader.readInt32(), -2)
    }

    func testReadPascalString() throws {
        let data = Data([0x05, 0x48, 0x65, 0x6C, 0x6C, 0x6F])  // "Hello"
        var reader = DataReader(data: data)
        XCTAssertEqual(try reader.readPascalString(), "Hello")
    }

    func testReadPascalStringEmpty() throws {
        let data = Data([0x00])
        var reader = DataReader(data: data)
        XCTAssertEqual(try reader.readPascalString(), "")
    }

    func testReadData() throws {
        let data = Data([0x01, 0x02, 0x03, 0x04, 0x05])
        var reader = DataReader(data: data)
        _ = try reader.readUInt8()
        let subdata = try reader.readData(count: 3)
        XCTAssertEqual(subdata, Data([0x02, 0x03, 0x04]))
    }

    func testInsufficientData() throws {
        let data = Data([0x01])
        var reader = DataReader(data: data)
        XCTAssertThrowsError(try reader.readUInt32()) { error in
            guard case DataReaderError.insufficientData = error else {
                XCTFail("Expected insufficientData error")
                return
            }
        }
    }

    func testSkip() throws {
        let data = Data([0x01, 0x02, 0x03, 0x04])
        var reader = DataReader(data: data)
        try reader.skip(2)
        XCTAssertEqual(try reader.readUInt8(), 0x03)
    }

    func testAlign() throws {
        let data = Data([0x01, 0x02, 0x03, 0x04])
        var reader = DataReader(data: data)
        _ = try reader.readUInt8()  // offset is now 1
        reader.align(to: 2)          // should move to 2
        XCTAssertEqual(try reader.readUInt8(), 0x03)
    }

    func testRemaining() throws {
        let data = Data([0x01, 0x02, 0x03, 0x04])
        var reader = DataReader(data: data)
        XCTAssertEqual(reader.remaining, 4)
        _ = try reader.readUInt16()
        XCTAssertEqual(reader.remaining, 2)
    }

    // MARK: - Additional Primitive Tests

    func testReadInt8() throws {
        let data = Data([0x80])  // -128 in signed
        var reader = DataReader(data: data)
        XCTAssertEqual(try reader.readInt8(), -128)
    }

    func testReadInt8Positive() throws {
        let data = Data([0x7F])  // 127 in signed
        var reader = DataReader(data: data)
        XCTAssertEqual(try reader.readInt8(), 127)
    }

    func testReadInt16Positive() throws {
        let data = Data([0x00, 0x64])  // 100 in big endian
        var reader = DataReader(data: data)
        XCTAssertEqual(try reader.readInt16(), 100)
    }

    func testReadInt16Negative() throws {
        let data = Data([0xFF, 0x9C])  // -100 in big endian
        var reader = DataReader(data: data)
        XCTAssertEqual(try reader.readInt16(), -100)
    }

    func testReadUInt64BigEndian() throws {
        let data = Data([0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00])  // 256
        var reader = DataReader(data: data)
        XCTAssertEqual(try reader.readUInt64(), 256)
    }

    func testReadUInt64MaxValue() throws {
        let data = Data([0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF])
        var reader = DataReader(data: data)
        XCTAssertEqual(try reader.readUInt64(), UInt64.max)
    }

    func testReadInt64Positive() throws {
        let data = Data([0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00])  // 256
        var reader = DataReader(data: data)
        XCTAssertEqual(try reader.readInt64(), 256)
    }

    func testReadInt64Negative() throws {
        let data = Data([0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFE])  // -2
        var reader = DataReader(data: data)
        XCTAssertEqual(try reader.readInt64(), -2)
    }

    // MARK: - Reading Data and Bytes

    func testReadBytes() throws {
        let data = Data([0x01, 0x02, 0x03, 0x04, 0x05])
        var reader = DataReader(data: data)
        let bytes = try reader.readBytes(count: 3)
        XCTAssertEqual(bytes, [0x01, 0x02, 0x03])
        XCTAssertEqual(reader.remaining, 2)
    }

    func testReadBytesZero() throws {
        let data = Data([0x01, 0x02])
        var reader = DataReader(data: data)
        let bytes = try reader.readBytes(count: 0)
        XCTAssertEqual(bytes, [])
        XCTAssertEqual(reader.remaining, 2)
    }

    func testReadDataInsufficientData() throws {
        let data = Data([0x01, 0x02])
        var reader = DataReader(data: data)
        XCTAssertThrowsError(try reader.readData(count: 10)) { error in
            guard case DataReaderError.insufficientData = error else {
                XCTFail("Expected insufficientData error")
                return
            }
        }
    }

    func testReadDataNegativeCount() throws {
        let data = Data([0x01, 0x02])
        var reader = DataReader(data: data)
        XCTAssertThrowsError(try reader.readData(count: -1)) { error in
            guard case DataReaderError.invalidLength = error else {
                XCTFail("Expected invalidLength error")
                return
            }
        }
    }

    // MARK: - String Reading Tests

    func testReadMacRomanPascalString() throws {
        // "Test" in MacRoman
        let data = Data([0x04, 0x54, 0x65, 0x73, 0x74])
        var reader = DataReader(data: data)
        XCTAssertEqual(try reader.readMacRomanPascalString(), "Test")
    }

    func testReadNullTerminatedString() throws {
        let data = Data([0x48, 0x65, 0x6C, 0x6C, 0x6F, 0x00, 0xFF])  // "Hello\0" + extra byte
        var reader = DataReader(data: data)
        XCTAssertEqual(try reader.readNullTerminatedString(), "Hello")
        XCTAssertEqual(reader.remaining, 1)  // Extra byte remains
    }

    func testReadNullTerminatedStringEmpty() throws {
        let data = Data([0x00])  // Just null terminator
        var reader = DataReader(data: data)
        XCTAssertEqual(try reader.readNullTerminatedString(), "")
    }

    func testReadNullTerminatedStringMaxLength() throws {
        let data = Data([0x41, 0x42, 0x43, 0x44, 0x45, 0x00])  // "ABCDE\0"
        var reader = DataReader(data: data)
        XCTAssertEqual(try reader.readNullTerminatedString(maxLength: 3), "ABC")
    }

    func testReadUTF8String() throws {
        // Encoding hint (4 bytes) + length (2 bytes) + "Hi"
        let data = Data([
            0x00, 0x00, 0x00, 0x00,  // Encoding hint
            0x00, 0x02,               // Length: 2
            0x48, 0x69                // "Hi"
        ])
        var reader = DataReader(data: data)
        XCTAssertEqual(try reader.readUTF8String(), "Hi")
    }

    func testReadUTF8StringEmpty() throws {
        let data = Data([
            0x00, 0x00, 0x00, 0x00,  // Encoding hint
            0x00, 0x00               // Length: 0
        ])
        var reader = DataReader(data: data)
        XCTAssertEqual(try reader.readUTF8String(), "")
    }

    // MARK: - Navigation Tests

    func testSeek() throws {
        let data = Data([0x01, 0x02, 0x03, 0x04])
        var reader = DataReader(data: data)
        try reader.seek(to: 2)
        XCTAssertEqual(try reader.readUInt8(), 0x03)
    }

    func testSeekToStart() throws {
        let data = Data([0x01, 0x02, 0x03, 0x04])
        var reader = DataReader(data: data)
        _ = try reader.readUInt16()
        try reader.seek(to: 0)
        XCTAssertEqual(try reader.readUInt8(), 0x01)
    }

    func testSeekToEnd() throws {
        let data = Data([0x01, 0x02, 0x03, 0x04])
        var reader = DataReader(data: data)
        try reader.seek(to: 4)
        XCTAssertTrue(reader.isAtEnd)
    }

    func testSeekInvalidNegative() throws {
        let data = Data([0x01, 0x02])
        var reader = DataReader(data: data)
        XCTAssertThrowsError(try reader.seek(to: -1)) { error in
            guard case DataReaderError.invalidOffset = error else {
                XCTFail("Expected invalidOffset error")
                return
            }
        }
    }

    func testSeekInvalidBeyondEnd() throws {
        let data = Data([0x01, 0x02])
        var reader = DataReader(data: data)
        XCTAssertThrowsError(try reader.seek(to: 10)) { error in
            guard case DataReaderError.invalidOffset = error else {
                XCTFail("Expected invalidOffset error")
                return
            }
        }
    }

    func testPeek() throws {
        let data = Data([0x01, 0x02, 0x03])
        let reader = DataReader(data: data)
        XCTAssertEqual(reader.peek(), 0x01)
        XCTAssertEqual(reader.peek(at: 1), 0x02)
        XCTAssertEqual(reader.peek(at: 2), 0x03)
    }

    func testPeekBeyondEnd() throws {
        let data = Data([0x01])
        let reader = DataReader(data: data)
        XCTAssertNil(reader.peek(at: 5))
    }

    func testPeekNegative() throws {
        let data = Data([0x01, 0x02])
        var reader = DataReader(data: data)
        _ = try reader.readUInt8()
        XCTAssertNil(reader.peek(at: -5))
    }

    func testIsAtEnd() throws {
        let data = Data([0x01])
        var reader = DataReader(data: data)
        XCTAssertFalse(reader.isAtEnd)
        _ = try reader.readUInt8()
        XCTAssertTrue(reader.isAtEnd)
    }

    func testRemainingData() throws {
        let data = Data([0x01, 0x02, 0x03, 0x04])
        var reader = DataReader(data: data)
        _ = try reader.readUInt16()
        XCTAssertEqual(reader.remainingData, Data([0x03, 0x04]))
    }

    func testRemainingDataEmpty() throws {
        let data = Data([0x01, 0x02])
        var reader = DataReader(data: data)
        _ = try reader.readUInt16()
        XCTAssertEqual(reader.remainingData, Data())
    }

    func testSkipInsufficientData() throws {
        let data = Data([0x01, 0x02])
        var reader = DataReader(data: data)
        XCTAssertThrowsError(try reader.skip(10)) { error in
            guard case DataReaderError.insufficientData = error else {
                XCTFail("Expected insufficientData error")
                return
            }
        }
    }

    func testAlignAlreadyAligned() throws {
        let data = Data([0x01, 0x02, 0x03, 0x04])
        var reader = DataReader(data: data)
        _ = try reader.readUInt16()  // offset is now 2, already aligned to 2
        reader.align(to: 2)
        XCTAssertEqual(try reader.readUInt8(), 0x03)
    }

    func testAlignTo4() throws {
        let data = Data([0x01, 0x02, 0x03, 0x04, 0x05, 0x06])
        var reader = DataReader(data: data)
        _ = try reader.readUInt8()  // offset is now 1
        reader.align(to: 4)         // should move to 4
        XCTAssertEqual(try reader.readUInt8(), 0x05)
    }

    // MARK: - Data Extension Tests

    func testDataReadUInt16() {
        let data = Data([0x12, 0x34, 0x56])
        XCTAssertEqual(data.readUInt16(at: 0), 0x1234)
        XCTAssertEqual(data.readUInt16(at: 1), 0x3456)
    }

    func testDataReadUInt16OutOfBounds() {
        let data = Data([0x12])
        XCTAssertEqual(data.readUInt16(at: 0), 0)  // Returns 0 when out of bounds
    }

    func testDataReadUInt32() {
        let data = Data([0x12, 0x34, 0x56, 0x78])
        XCTAssertEqual(data.readUInt32(at: 0), 0x12345678)
    }

    func testDataReadUInt32OutOfBounds() {
        let data = Data([0x12, 0x34])
        XCTAssertEqual(data.readUInt32(at: 0), 0)
    }

    func testDataReadInt64() {
        let data = Data([0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00])
        XCTAssertEqual(data.readInt64(at: 0), 256)
    }

    func testDataReadInt64Negative() {
        let data = Data([0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFE])
        XCTAssertEqual(data.readInt64(at: 0), -2)
    }

    func testDataReadInt64OutOfBounds() {
        let data = Data([0x12, 0x34])
        XCTAssertEqual(data.readInt64(at: 0), 0)
    }

    func testDataHexDescription() {
        let data = Data([0x01, 0x0A, 0xFF])
        XCTAssertEqual(data.hexDescription, "01 0a ff")
    }

    // MARK: - Edge Cases

    func testEmptyData() {
        let data = Data()
        let reader = DataReader(data: data)
        XCTAssertTrue(reader.isAtEnd)
        XCTAssertEqual(reader.remaining, 0)
        XCTAssertNil(reader.peek())
    }

    func testSequentialReads() throws {
        let data = Data([0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08])
        var reader = DataReader(data: data)
        XCTAssertEqual(try reader.readUInt8(), 0x01)
        XCTAssertEqual(try reader.readUInt16(), 0x0203)
        XCTAssertEqual(try reader.readUInt8(), 0x04)
        XCTAssertEqual(try reader.readUInt32(), 0x05060708)
        XCTAssertTrue(reader.isAtEnd)
    }
}
