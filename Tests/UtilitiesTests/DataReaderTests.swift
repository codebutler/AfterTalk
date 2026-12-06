// DataReaderTests.swift
// Tests
//
// Unit tests for DataReader (deprecated but still in use)

import Foundation
import Testing
@testable import Utilities

@Suite struct DataReaderTests {

    @Test func readUInt8() throws {
        let data = Data([0x42])
        var reader = DataReader(forTesting: data)
        #expect(try reader.readUInt8() == 0x42)
    }

    @Test func readUInt16BigEndian() throws {
        let data = Data([0x12, 0x34])
        var reader = DataReader(forTesting: data)
        #expect(try reader.readUInt16() == 0x1234)
    }

    @Test func readUInt32BigEndian() throws {
        let data = Data([0x12, 0x34, 0x56, 0x78])
        var reader = DataReader(forTesting: data)
        #expect(try reader.readUInt32() == 0x12345678)
    }

    @Test func readInt32Negative() throws {
        let data = Data([0xFF, 0xFF, 0xFF, 0xFE])  // -2 in big endian
        var reader = DataReader(forTesting: data)
        #expect(try reader.readInt32() == -2)
    }

    @Test func readPascalString() throws {
        let data = Data([0x05, 0x48, 0x65, 0x6C, 0x6C, 0x6F])  // "Hello"
        var reader = DataReader(forTesting: data)
        #expect(try reader.readPascalString() == "Hello")
    }

    @Test func readPascalStringEmpty() throws {
        let data = Data([0x00])
        var reader = DataReader(forTesting: data)
        #expect(try reader.readPascalString() == "")
    }

    @Test func readData() throws {
        let data = Data([0x01, 0x02, 0x03, 0x04, 0x05])
        var reader = DataReader(forTesting: data)
        _ = try reader.readUInt8()
        let subdata = try reader.readData(count: 3)
        #expect(subdata == Data([0x02, 0x03, 0x04]))
    }

    @Test func insufficientData() throws {
        let data = Data([0x01])
        var reader = DataReader(forTesting: data)
        #expect(throws: DataReaderError.self) {
            try reader.readUInt32()
        }
    }

    @Test func skip() throws {
        let data = Data([0x01, 0x02, 0x03, 0x04])
        var reader = DataReader(forTesting: data)
        try reader.skip(2)
        #expect(try reader.readUInt8() == 0x03)
    }

    @Test func align() throws {
        let data = Data([0x01, 0x02, 0x03, 0x04])
        var reader = DataReader(forTesting: data)
        _ = try reader.readUInt8()  // offset is now 1
        reader.align(to: 2)          // should move to 2
        #expect(try reader.readUInt8() == 0x03)
    }

    @Test func remaining() throws {
        let data = Data([0x01, 0x02, 0x03, 0x04])
        var reader = DataReader(forTesting: data)
        #expect(reader.remaining == 4)
        _ = try reader.readUInt16()
        #expect(reader.remaining == 2)
    }

    // MARK: - Additional Primitive Tests

    @Test func readInt8() throws {
        let data = Data([0x80])  // -128 in signed
        var reader = DataReader(forTesting: data)
        #expect(try reader.readInt8() == -128)
    }

    @Test func readInt8Positive() throws {
        let data = Data([0x7F])  // 127 in signed
        var reader = DataReader(forTesting: data)
        #expect(try reader.readInt8() == 127)
    }

    @Test func readInt16Positive() throws {
        let data = Data([0x00, 0x64])  // 100 in big endian
        var reader = DataReader(forTesting: data)
        #expect(try reader.readInt16() == 100)
    }

    @Test func readInt16Negative() throws {
        let data = Data([0xFF, 0x9C])  // -100 in big endian
        var reader = DataReader(forTesting: data)
        #expect(try reader.readInt16() == -100)
    }

    @Test func readUInt64BigEndian() throws {
        let data = Data([0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00])  // 256
        var reader = DataReader(forTesting: data)
        #expect(try reader.readUInt64() == 256)
    }

    @Test func readUInt64MaxValue() throws {
        let data = Data([0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF])
        var reader = DataReader(forTesting: data)
        #expect(try reader.readUInt64() == UInt64.max)
    }

    @Test func readInt64Positive() throws {
        let data = Data([0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00])  // 256
        var reader = DataReader(forTesting: data)
        #expect(try reader.readInt64() == 256)
    }

    @Test func readInt64Negative() throws {
        let data = Data([0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFE])  // -2
        var reader = DataReader(forTesting: data)
        #expect(try reader.readInt64() == -2)
    }

    // MARK: - Reading Data and Bytes

    @Test func readBytes() throws {
        let data = Data([0x01, 0x02, 0x03, 0x04, 0x05])
        var reader = DataReader(forTesting: data)
        let bytes = try reader.readBytes(count: 3)
        #expect(bytes == [0x01, 0x02, 0x03])
        #expect(reader.remaining == 2)
    }

    @Test func readBytesZero() throws {
        let data = Data([0x01, 0x02])
        var reader = DataReader(forTesting: data)
        let bytes = try reader.readBytes(count: 0)
        #expect(bytes == [])
        #expect(reader.remaining == 2)
    }

    @Test func readDataInsufficientData() throws {
        let data = Data([0x01, 0x02])
        var reader = DataReader(forTesting: data)
        #expect(throws: DataReaderError.self) {
            try reader.readData(count: 10)
        }
    }

    @Test func readDataNegativeCount() throws {
        let data = Data([0x01, 0x02])
        var reader = DataReader(forTesting: data)
        #expect(throws: DataReaderError.self) {
            try reader.readData(count: -1)
        }
    }

    // MARK: - String Reading Tests

    @Test func readMacRomanPascalString() throws {
        // "Test" in MacRoman
        let data = Data([0x04, 0x54, 0x65, 0x73, 0x74])
        var reader = DataReader(forTesting: data)
        #expect(try reader.readMacRomanPascalString() == "Test")
    }

    @Test func readNullTerminatedString() throws {
        let data = Data([0x48, 0x65, 0x6C, 0x6C, 0x6F, 0x00, 0xFF])  // "Hello\0" + extra byte
        var reader = DataReader(forTesting: data)
        #expect(try reader.readNullTerminatedString() == "Hello")
        #expect(reader.remaining == 1)  // Extra byte remains
    }

    @Test func readNullTerminatedStringEmpty() throws {
        let data = Data([0x00])  // Just null terminator
        var reader = DataReader(forTesting: data)
        #expect(try reader.readNullTerminatedString() == "")
    }

    @Test func readNullTerminatedStringMaxLength() throws {
        let data = Data([0x41, 0x42, 0x43, 0x44, 0x45, 0x00])  // "ABCDE\0"
        var reader = DataReader(forTesting: data)
        #expect(try reader.readNullTerminatedString(maxLength: 3) == "ABC")
    }

    @Test func readUTF8String() throws {
        // Encoding hint (4 bytes) + length (2 bytes) + "Hi"
        let data = Data([
            0x00, 0x00, 0x00, 0x00,  // Encoding hint
            0x00, 0x02,               // Length: 2
            0x48, 0x69                // "Hi"
        ])
        var reader = DataReader(forTesting: data)
        #expect(try reader.readUTF8String() == "Hi")
    }

    @Test func readUTF8StringEmpty() throws {
        let data = Data([
            0x00, 0x00, 0x00, 0x00,  // Encoding hint
            0x00, 0x00               // Length: 0
        ])
        var reader = DataReader(forTesting: data)
        #expect(try reader.readUTF8String() == "")
    }

    // MARK: - Navigation Tests

    @Test func seek() throws {
        let data = Data([0x01, 0x02, 0x03, 0x04])
        var reader = DataReader(forTesting: data)
        try reader.seek(to: 2)
        #expect(try reader.readUInt8() == 0x03)
    }

    @Test func seekToStart() throws {
        let data = Data([0x01, 0x02, 0x03, 0x04])
        var reader = DataReader(forTesting: data)
        _ = try reader.readUInt16()
        try reader.seek(to: 0)
        #expect(try reader.readUInt8() == 0x01)
    }

    @Test func seekToEnd() throws {
        let data = Data([0x01, 0x02, 0x03, 0x04])
        var reader = DataReader(forTesting: data)
        try reader.seek(to: 4)
        #expect(reader.isAtEnd)
    }

    @Test func seekInvalidNegative() throws {
        let data = Data([0x01, 0x02])
        var reader = DataReader(forTesting: data)
        #expect(throws: DataReaderError.self) {
            try reader.seek(to: -1)
        }
    }

    @Test func seekInvalidBeyondEnd() throws {
        let data = Data([0x01, 0x02])
        var reader = DataReader(forTesting: data)
        #expect(throws: DataReaderError.self) {
            try reader.seek(to: 10)
        }
    }

    @Test func peek() throws {
        let data = Data([0x01, 0x02, 0x03])
        let reader = DataReader(forTesting: data)
        #expect(reader.peek() == 0x01)
        #expect(reader.peek(at: 1) == 0x02)
        #expect(reader.peek(at: 2) == 0x03)
    }

    @Test func peekBeyondEnd() throws {
        let data = Data([0x01])
        let reader = DataReader(forTesting: data)
        #expect(reader.peek(at: 5) == nil)
    }

    @Test func peekNegative() throws {
        let data = Data([0x01, 0x02])
        var reader = DataReader(forTesting: data)
        _ = try reader.readUInt8()
        #expect(reader.peek(at: -5) == nil)
    }

    @Test func isAtEnd() throws {
        let data = Data([0x01])
        var reader = DataReader(forTesting: data)
        #expect(!reader.isAtEnd)
        _ = try reader.readUInt8()
        #expect(reader.isAtEnd)
    }

    @Test func remainingData() throws {
        let data = Data([0x01, 0x02, 0x03, 0x04])
        var reader = DataReader(forTesting: data)
        _ = try reader.readUInt16()
        #expect(reader.remainingData == Data([0x03, 0x04]))
    }

    @Test func remainingDataEmpty() throws {
        let data = Data([0x01, 0x02])
        var reader = DataReader(forTesting: data)
        _ = try reader.readUInt16()
        #expect(reader.remainingData == Data())
    }

    @Test func skipInsufficientData() throws {
        let data = Data([0x01, 0x02])
        var reader = DataReader(forTesting: data)
        #expect(throws: DataReaderError.self) {
            try reader.skip(10)
        }
    }

    @Test func alignAlreadyAligned() throws {
        let data = Data([0x01, 0x02, 0x03, 0x04])
        var reader = DataReader(forTesting: data)
        _ = try reader.readUInt16()  // offset is now 2, already aligned to 2
        reader.align(to: 2)
        #expect(try reader.readUInt8() == 0x03)
    }

    @Test func alignTo4() throws {
        let data = Data([0x01, 0x02, 0x03, 0x04, 0x05, 0x06])
        var reader = DataReader(forTesting: data)
        _ = try reader.readUInt8()  // offset is now 1
        reader.align(to: 4)         // should move to 4
        #expect(try reader.readUInt8() == 0x05)
    }

    // MARK: - Data Extension Tests

    @Test func dataReadUInt16() {
        let data = Data([0x12, 0x34, 0x56])
        #expect(data.readUInt16(at: 0) == 0x1234)
        #expect(data.readUInt16(at: 1) == 0x3456)
    }

    @Test func dataReadUInt16OutOfBounds() {
        let data = Data([0x12])
        #expect(data.readUInt16(at: 0) == 0)  // Returns 0 when out of bounds
    }

    @Test func dataReadUInt32() {
        let data = Data([0x12, 0x34, 0x56, 0x78])
        #expect(data.readUInt32(at: 0) == 0x12345678)
    }

    @Test func dataReadUInt32OutOfBounds() {
        let data = Data([0x12, 0x34])
        #expect(data.readUInt32(at: 0) == 0)
    }

    @Test func dataReadInt64() {
        let data = Data([0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00])
        #expect(data.readInt64(at: 0) == 256)
    }

    @Test func dataReadInt64Negative() {
        let data = Data([0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFE])
        #expect(data.readInt64(at: 0) == -2)
    }

    @Test func dataReadInt64OutOfBounds() {
        let data = Data([0x12, 0x34])
        #expect(data.readInt64(at: 0) == 0)
    }

    @Test func dataHexDescription() {
        let data = Data([0x01, 0x0A, 0xFF])
        #expect(data.hexDescription == "01 0a ff")
    }

    // MARK: - Edge Cases

    @Test func emptyData() {
        let data = Data()
        let reader = DataReader(forTesting: data)
        #expect(reader.isAtEnd)
        #expect(reader.remaining == 0)
        #expect(reader.peek() == nil)
    }

    @Test func sequentialReads() throws {
        let data = Data([0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08])
        var reader = DataReader(forTesting: data)
        #expect(try reader.readUInt8() == 0x01)
        #expect(try reader.readUInt16() == 0x0203)
        #expect(try reader.readUInt8() == 0x04)
        #expect(try reader.readUInt32() == 0x05060708)
        #expect(reader.isAtEnd)
    }

    // MARK: - Little-Endian Data Extension Tests

    @Test func dataReadUInt64LE() {
        let data = Data([0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00])  // 256 in little endian
        #expect(data.readUInt64LE(at: 0) == 256)
    }

    @Test func dataReadUInt32LE() {
        let data = Data([0x78, 0x56, 0x34, 0x12])  // 0x12345678 in little endian
        #expect(data.readUInt32LE(at: 0) == 0x12345678)
    }

    @Test func readUInt32LEWithValidData() {
        let data = Data([0x78, 0x56, 0x34, 0x12])  // 4 bytes - valid
        let result = data.readUInt32LE(at: 0)
        #expect(result == 0x12345678)
    }

    @Test func readUInt32LEReturnsZeroForShortData() {
        let data = Data([0x12, 0x34])  // Only 2 bytes
        #expect(data.readUInt32LE(at: 0) == 0)
    }

    @Test func readDataSliceNonZeroStartIndex() throws {
        let full = Data([0xFF, 0xFF, 0x12, 0x34, 0x56, 0x78])
        let slice = full[2..<6]
        #expect(slice.readUInt16(at: 0) == 0x1234)
        #expect(slice.readUInt32(at: 0) == 0x12345678)
        #expect(slice.readUInt32LE(at: 0) == 0x78563412)
        var reader = DataReader(forTesting: slice)
        #expect(try reader.readUInt32() == 0x12345678)
    }

    // MARK: - Hex String Tests

    @Test func hexStringNoLimit() {
        let data = Data([0x48, 0x65, 0x6C, 0x6C, 0x6F])
        #expect(data.hexString() == "48 65 6C 6C 6F")
    }

    @Test func hexStringWithLimit() {
        let data = Data([0x48, 0x65, 0x6C, 0x6C, 0x6F])
        #expect(data.hexString(maxBytes: 3) == "48 65 6C...")
    }

    @Test func hexStringEmpty() {
        let data = Data()
        #expect(data.hexString() == "")
    }

    @Test func hexDescriptionEmpty() {
        let data = Data()
        #expect(data.hexDescription == "")
    }

    // MARK: - Error Description Tests

    @Test func errorDescriptions() {
        let error1 = DataReaderError.insufficientData(needed: 10, available: 5)
        #expect(error1.errorDescription?.contains("10") ?? false)
        #expect(error1.errorDescription?.contains("5") ?? false)

        let error2 = DataReaderError.invalidLength(-1)
        #expect(error2.errorDescription?.contains("-1") ?? false)

        let error3 = DataReaderError.invalidString(encoding: .utf8)
        #expect(error3.errorDescription != nil)

        let error4 = DataReaderError.invalidOffset(100)
        #expect(error4.errorDescription?.contains("100") ?? false)
    }

    // MARK: - Additional Coverage Tests

    @Test func remainingWhenOffsetExceedsCount() throws {
        let data = Data([0x01, 0x02])
        var reader = DataReader(forTesting: data)
        _ = try reader.readUInt16()  // offset now at 2 (== count)
        #expect(reader.remaining == 0)

        // Force offset past end by seeking to end then trying operations
        try reader.seek(to: 2)
        #expect(reader.remaining == 0)
    }

    @Test func remainingDataWhenAtEnd() throws {
        let data = Data([0x01])
        var reader = DataReader(forTesting: data)
        _ = try reader.readUInt8()
        #expect(reader.remainingData == Data())
    }

    @Test func readUInt8InsufficientData() throws {
        let data = Data()
        var reader = DataReader(forTesting: data)
        #expect(throws: DataReaderError.self) {
            try reader.readUInt8()
        }
    }

    @Test func readUInt16InsufficientData() throws {
        let data = Data([0x01])  // Only 1 byte, need 2
        var reader = DataReader(forTesting: data)
        #expect(throws: DataReaderError.self) {
            try reader.readUInt16()
        }
    }

    @Test func readUInt64InsufficientData() throws {
        let data = Data([0x01, 0x02, 0x03])  // Only 3 bytes, need 8
        var reader = DataReader(forTesting: data)
        #expect(throws: DataReaderError.self) {
            try reader.readUInt64()
        }
    }

    @Test func readPascalStringInsufficientDataForContent() throws {
        // Length byte says 10, but only 3 bytes available
        let data = Data([0x0A, 0x41, 0x42, 0x43])
        var reader = DataReader(forTesting: data)
        #expect(throws: DataReaderError.self) {
            try reader.readPascalString()
        }
    }

    @Test func readNullTerminatedStringNoNullTerminator() throws {
        // String without null terminator - should read to end
        let data = Data([0x41, 0x42, 0x43])  // "ABC" with no null
        var reader = DataReader(forTesting: data)
        let result = try reader.readNullTerminatedString()
        #expect(result == "ABC")
        #expect(reader.isAtEnd)
    }

    @Test func readNullTerminatedStringMaxLengthHitsEnd() throws {
        // Max length less than data, and no null terminator within range
        let data = Data([0x41, 0x42, 0x43, 0x44, 0x45])  // "ABCDE"
        var reader = DataReader(forTesting: data)
        let result = try reader.readNullTerminatedString(maxLength: 2)
        #expect(result == "AB")
    }

    @Test func readUTF8StringInsufficientDataForContent() throws {
        // Encoding hint (4 bytes) + length (2 bytes) says 100 chars, but only 2 available
        let data = Data([
            0x00, 0x00, 0x00, 0x00,  // Encoding hint
            0x00, 0x64,               // Length: 100
            0x48, 0x69                // Only "Hi" (2 bytes)
        ])
        var reader = DataReader(forTesting: data)
        #expect(throws: DataReaderError.self) {
            try reader.readUTF8String()
        }
    }

    @Test func dataReadUInt64LEOutOfBounds() {
        let data = Data([0x01, 0x02, 0x03])  // Only 3 bytes
        #expect(data.readUInt64LE(at: 0) == 0)
    }

    @Test func hexStringWithLimitEqualToCount() {
        let data = Data([0x01, 0x02, 0x03])
        #expect(data.hexString(maxBytes: 3) == "01 02 03")  // No truncation
    }

    @Test func hexStringWithLimitGreaterThanCount() {
        let data = Data([0x01, 0x02])
        #expect(data.hexString(maxBytes: 10) == "01 02")  // No truncation
    }

    @Test func peekAtZeroOffset() {
        let data = Data([0x01, 0x02, 0x03])
        let reader = DataReader(forTesting: data)
        #expect(reader.peek(at: 0) == 0x01)
    }

    @Test func initializeDataReader() {
        let data = Data([0x01, 0x02, 0x03])
        let reader = DataReader(forTesting: data)
        #expect(reader.remaining == 3)
        #expect(!reader.isAtEnd)
    }

    // MARK: - Invalid String Encoding Tests (Coverage for error paths)

    @Test func readPascalStringInvalidEncoding() throws {
        // Create invalid UTF-16 data (odd number of bytes is invalid for UTF-16)
        // Length byte = 3, followed by 3 bytes that aren't valid UTF-16
        let data = Data([0x03, 0xFF, 0xFE, 0xFF])  // 3 bytes of data
        var reader = DataReader(forTesting: data)
        #expect(throws: DataReaderError.self) {
            try reader.readPascalString(encoding: .utf16)
        }
    }

    @Test func readNullTerminatedStringInvalidEncoding() throws {
        // Create bytes that are invalid for UTF-16 encoding
        // UTF-16 requires pairs of bytes, so a single byte followed by null is invalid
        let data = Data([0xFF, 0x00])  // Single byte then null
        var reader = DataReader(forTesting: data)
        #expect(throws: DataReaderError.self) {
            try reader.readNullTerminatedString(encoding: .utf16)
        }
    }

    @Test func readUTF8StringInvalidEncoding() throws {
        // Create invalid UTF-8 sequence
        // Encoding hint (4 bytes) + length (2 bytes) + invalid UTF-8 bytes
        let data = Data([
            0x00, 0x00, 0x00, 0x00,  // Encoding hint
            0x00, 0x03,               // Length: 3
            0xFF, 0xFE, 0xFF          // Invalid UTF-8 sequence (continuation bytes without start)
        ])
        var reader = DataReader(forTesting: data)
        #expect(throws: DataReaderError.self) {
            try reader.readUTF8String()
        }
    }

    // MARK: - Additional Coverage Tests for 100%

    @Test func remainingDataWhenOffsetBeyondCount() throws {
        // Create a reader and seek to the end
        let data = Data([0x01, 0x02])
        var reader = DataReader(forTesting: data)
        try reader.seek(to: 2)  // at the end (offset == count)
        #expect(reader.remainingData == Data())

        // Test the guard when offset >= count
        #expect(reader.remaining == 0)
    }

    @Test func alignWhenAlreadyAtBoundary() throws {
        let data = Data([0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08])
        var reader = DataReader(forTesting: data)
        _ = try reader.readUInt32()  // offset is now 4
        reader.align(to: 4)          // already at boundary 4, no change
        #expect(try reader.readUInt8() == 0x05)
    }

    @Test func alignToLargerBoundary() throws {
        let data = Data([0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09])
        var reader = DataReader(forTesting: data)
        _ = try reader.readUInt8()   // offset is now 1
        reader.align(to: 8)          // should move to 8
        #expect(try reader.readUInt8() == 0x09)
    }

    @Test func peekAtExactLastByte() {
        let data = Data([0x01, 0x02, 0x03])
        let reader = DataReader(forTesting: data)
        // Peek at the last byte (index 2)
        #expect(reader.peek(at: 2) == 0x03)
        // Peek one past the last byte should return nil
        #expect(reader.peek(at: 3) == nil)
    }
}
