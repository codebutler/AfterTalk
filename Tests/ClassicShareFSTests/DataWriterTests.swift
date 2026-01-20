// DataWriterTests.swift
// Tests
//
// Unit tests for DataWriter

import XCTest
@testable import Utilities

final class DataWriterTests: XCTestCase {

    // MARK: - Writing Primitives

    func testWriteUInt8() {
        var writer = DataWriter()
        writer.writeUInt8(0x42)
        XCTAssertEqual(writer.build(), Data([0x42]))
    }

    func testWriteInt8Positive() {
        var writer = DataWriter()
        writer.writeInt8(127)
        XCTAssertEqual(writer.build(), Data([0x7F]))
    }

    func testWriteInt8Negative() {
        var writer = DataWriter()
        writer.writeInt8(-128)
        XCTAssertEqual(writer.build(), Data([0x80]))
    }

    func testWriteInt8MinusOne() {
        var writer = DataWriter()
        writer.writeInt8(-1)
        XCTAssertEqual(writer.build(), Data([0xFF]))
    }

    func testWriteUInt16BigEndian() {
        var writer = DataWriter()
        writer.writeUInt16(0x1234)
        XCTAssertEqual(writer.build(), Data([0x12, 0x34]))
    }

    func testWriteUInt16Zero() {
        var writer = DataWriter()
        writer.writeUInt16(0)
        XCTAssertEqual(writer.build(), Data([0x00, 0x00]))
    }

    func testWriteUInt16Max() {
        var writer = DataWriter()
        writer.writeUInt16(UInt16.max)
        XCTAssertEqual(writer.build(), Data([0xFF, 0xFF]))
    }

    func testWriteInt16Positive() {
        var writer = DataWriter()
        writer.writeInt16(100)
        XCTAssertEqual(writer.build(), Data([0x00, 0x64]))
    }

    func testWriteInt16Negative() {
        var writer = DataWriter()
        writer.writeInt16(-100)
        XCTAssertEqual(writer.build(), Data([0xFF, 0x9C]))
    }

    func testWriteUInt32BigEndian() {
        var writer = DataWriter()
        writer.writeUInt32(0x12345678)
        XCTAssertEqual(writer.build(), Data([0x12, 0x34, 0x56, 0x78]))
    }

    func testWriteUInt32Zero() {
        var writer = DataWriter()
        writer.writeUInt32(0)
        XCTAssertEqual(writer.build(), Data([0x00, 0x00, 0x00, 0x00]))
    }

    func testWriteUInt32Max() {
        var writer = DataWriter()
        writer.writeUInt32(UInt32.max)
        XCTAssertEqual(writer.build(), Data([0xFF, 0xFF, 0xFF, 0xFF]))
    }

    func testWriteInt32Positive() {
        var writer = DataWriter()
        writer.writeInt32(123456789)
        XCTAssertEqual(writer.build(), Data([0x07, 0x5B, 0xCD, 0x15]))
    }

    func testWriteInt32Negative() {
        var writer = DataWriter()
        writer.writeInt32(-2)
        XCTAssertEqual(writer.build(), Data([0xFF, 0xFF, 0xFF, 0xFE]))
    }

    func testWriteUInt64BigEndian() {
        var writer = DataWriter()
        writer.writeUInt64(0x0102030405060708)
        XCTAssertEqual(writer.build(), Data([0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08]))
    }

    func testWriteUInt64Max() {
        var writer = DataWriter()
        writer.writeUInt64(UInt64.max)
        XCTAssertEqual(writer.build(), Data([0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]))
    }

    func testWriteInt64Positive() {
        var writer = DataWriter()
        writer.writeInt64(256)
        XCTAssertEqual(writer.build(), Data([0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00]))
    }

    func testWriteInt64Negative() {
        var writer = DataWriter()
        writer.writeInt64(-2)
        XCTAssertEqual(writer.build(), Data([0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFE]))
    }

    // MARK: - Writing Data and Bytes

    func testWriteData() {
        var writer = DataWriter()
        writer.writeData(Data([0x01, 0x02, 0x03]))
        XCTAssertEqual(writer.build(), Data([0x01, 0x02, 0x03]))
    }

    func testWriteDataEmpty() {
        var writer = DataWriter()
        writer.writeData(Data())
        XCTAssertEqual(writer.build(), Data())
    }

    func testWriteBytes() {
        var writer = DataWriter()
        writer.writeBytes([0xAA, 0xBB, 0xCC])
        XCTAssertEqual(writer.build(), Data([0xAA, 0xBB, 0xCC]))
    }

    func testWriteBytesEmpty() {
        var writer = DataWriter()
        writer.writeBytes([])
        XCTAssertEqual(writer.build(), Data())
    }

    func testWriteRepeating() {
        var writer = DataWriter()
        writer.writeRepeating(0x00, count: 5)
        XCTAssertEqual(writer.build(), Data([0x00, 0x00, 0x00, 0x00, 0x00]))
    }

    func testWriteRepeatingZeroCount() {
        var writer = DataWriter()
        writer.writeRepeating(0xFF, count: 0)
        XCTAssertEqual(writer.build(), Data())
    }

    // MARK: - Writing Strings

    func testWritePascalString() {
        var writer = DataWriter()
        writer.writePascalString("Hello")
        XCTAssertEqual(writer.build(), Data([0x05, 0x48, 0x65, 0x6C, 0x6C, 0x6F]))
    }

    func testWritePascalStringEmpty() {
        var writer = DataWriter()
        writer.writePascalString("")
        XCTAssertEqual(writer.build(), Data([0x00]))
    }

    func testWritePascalStringTruncatesAt255() {
        var writer = DataWriter()
        let longString = String(repeating: "A", count: 300)
        writer.writePascalString(longString)
        let result = writer.build()
        XCTAssertEqual(result[0], 255)
        XCTAssertEqual(result.count, 256)  // 1 length byte + 255 characters
    }

    func testWriteMacRomanPascalString() {
        var writer = DataWriter()
        writer.writeMacRomanPascalString("Test")
        XCTAssertEqual(writer.build(), Data([0x04, 0x54, 0x65, 0x73, 0x74]))
    }

    func testWriteNullTerminatedString() {
        var writer = DataWriter()
        writer.writeNullTerminatedString("Hello")
        XCTAssertEqual(writer.build(), Data([0x48, 0x65, 0x6C, 0x6C, 0x6F, 0x00]))
    }

    func testWriteNullTerminatedStringEmpty() {
        var writer = DataWriter()
        writer.writeNullTerminatedString("")
        XCTAssertEqual(writer.build(), Data([0x00]))
    }

    func testWriteFixedString() {
        var writer = DataWriter()
        writer.writeFixedString("Hi", length: 5)
        XCTAssertEqual(writer.build(), Data([0x48, 0x69, 0x00, 0x00, 0x00]))
    }

    func testWriteFixedStringTruncates() {
        var writer = DataWriter()
        writer.writeFixedString("Hello World", length: 5)
        XCTAssertEqual(writer.build(), Data([0x48, 0x65, 0x6C, 0x6C, 0x6F]))
    }

    func testWriteFixedStringExactLength() {
        var writer = DataWriter()
        writer.writeFixedString("Hello", length: 5)
        XCTAssertEqual(writer.build(), Data([0x48, 0x65, 0x6C, 0x6C, 0x6F]))
    }

    func testWriteUTF8String() {
        var writer = DataWriter()
        writer.writeUTF8String("Hi")
        // Encoding hint (4 bytes) + length (2 bytes) + "Hi"
        let expected = Data([
            0x08, 0x00, 0x01, 0x03,  // Default encoding hint
            0x00, 0x02,               // Length: 2
            0x48, 0x69                // "Hi"
        ])
        XCTAssertEqual(writer.build(), expected)
    }

    func testWriteUTF8StringEmpty() {
        var writer = DataWriter()
        writer.writeUTF8String("")
        let expected = Data([
            0x08, 0x00, 0x01, 0x03,  // Default encoding hint
            0x00, 0x00               // Length: 0
        ])
        XCTAssertEqual(writer.build(), expected)
    }

    func testWriteUTF8StringCustomHint() {
        var writer = DataWriter()
        writer.writeUTF8String("A", hint: 0x12345678)
        let expected = Data([
            0x12, 0x34, 0x56, 0x78,  // Custom encoding hint
            0x00, 0x01,               // Length: 1
            0x41                      // "A"
        ])
        XCTAssertEqual(writer.build(), expected)
    }

    // MARK: - Padding and Alignment

    func testPadToEvenFromOdd() {
        var writer = DataWriter()
        writer.writeUInt8(0x01)
        writer.padToEven()
        XCTAssertEqual(writer.build(), Data([0x01, 0x00]))
    }

    func testPadToEvenFromEven() {
        var writer = DataWriter()
        writer.writeUInt16(0x0102)
        writer.padToEven()
        XCTAssertEqual(writer.build(), Data([0x01, 0x02]))
    }

    func testPadToBoundary4() {
        var writer = DataWriter()
        writer.writeUInt8(0x01)
        writer.pad(to: 4)
        XCTAssertEqual(writer.build(), Data([0x01, 0x00, 0x00, 0x00]))
    }

    func testPadToBoundary4AlreadyAligned() {
        var writer = DataWriter()
        writer.writeUInt32(0x01020304)
        writer.pad(to: 4)
        XCTAssertEqual(writer.build(), Data([0x01, 0x02, 0x03, 0x04]))
    }

    func testPadToBoundary8() {
        var writer = DataWriter()
        writer.writeBytes([0x01, 0x02, 0x03])
        writer.pad(to: 8)
        XCTAssertEqual(writer.build(), Data([0x01, 0x02, 0x03, 0x00, 0x00, 0x00, 0x00, 0x00]))
    }

    // MARK: - Sequential Writes

    func testSequentialWrites() {
        var writer = DataWriter()
        writer.writeUInt8(0x01)
        writer.writeUInt16(0x0203)
        writer.writeUInt32(0x04050607)
        writer.writeUInt8(0x08)
        XCTAssertEqual(writer.build(), Data([0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08]))
    }

    func testMixedWrites() {
        var writer = DataWriter()
        writer.writeUInt8(0x01)
        writer.writePascalString("Hi")
        writer.writeUInt16(0x0203)
        XCTAssertEqual(writer.build(), Data([0x01, 0x02, 0x48, 0x69, 0x02, 0x03]))
    }

    // MARK: - Count Property

    func testCountEmpty() {
        let writer = DataWriter()
        XCTAssertEqual(writer.count, 0)
    }

    func testCountAfterWrites() {
        var writer = DataWriter()
        XCTAssertEqual(writer.count, 0)
        writer.writeUInt8(0x01)
        XCTAssertEqual(writer.count, 1)
        writer.writeUInt32(0x02030405)
        XCTAssertEqual(writer.count, 5)
    }

    // MARK: - Capacity Initialization

    func testInitWithCapacity() {
        // Just ensure it doesn't crash - capacity is a hint
        var writer = DataWriter(capacity: 1024)
        writer.writeUInt8(0x01)
        XCTAssertEqual(writer.build(), Data([0x01]))
    }

    // MARK: - Big Endian Byte Extensions

    func testUInt16BigEndianBytes() {
        let value: UInt16 = 0x1234
        XCTAssertEqual(value.bigEndianBytes, [0x12, 0x34])
    }

    func testUInt32BigEndianBytes() {
        let value: UInt32 = 0x12345678
        XCTAssertEqual(value.bigEndianBytes, [0x12, 0x34, 0x56, 0x78])
    }

    func testInt32BigEndianBytes() {
        let positive: Int32 = 0x12345678
        XCTAssertEqual(positive.bigEndianBytes, [0x12, 0x34, 0x56, 0x78])

        let negative: Int32 = -2
        XCTAssertEqual(negative.bigEndianBytes, [0xFF, 0xFF, 0xFF, 0xFE])
    }

    func testInt64BigEndianBytes() {
        let positive: Int64 = 256
        XCTAssertEqual(positive.bigEndianBytes, [0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00])

        let negative: Int64 = -2
        XCTAssertEqual(negative.bigEndianBytes, [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFE])
    }

    func testUInt64BigEndianBytes() {
        let value: UInt64 = 0x0102030405060708
        XCTAssertEqual(value.bigEndianBytes, [0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08])
    }

    // MARK: - Round Trip Tests with DataReader

    func testRoundTripUInt16() throws {
        var writer = DataWriter()
        writer.writeUInt16(0xABCD)
        var reader = DataReader(data: writer.build())
        XCTAssertEqual(try reader.readUInt16(), 0xABCD)
    }

    func testRoundTripUInt32() throws {
        var writer = DataWriter()
        writer.writeUInt32(0x12345678)
        var reader = DataReader(data: writer.build())
        XCTAssertEqual(try reader.readUInt32(), 0x12345678)
    }

    func testRoundTripInt32Negative() throws {
        var writer = DataWriter()
        writer.writeInt32(-12345)
        var reader = DataReader(data: writer.build())
        XCTAssertEqual(try reader.readInt32(), -12345)
    }

    func testRoundTripPascalString() throws {
        var writer = DataWriter()
        writer.writePascalString("Hello World")
        var reader = DataReader(data: writer.build())
        XCTAssertEqual(try reader.readPascalString(), "Hello World")
    }

    func testRoundTripMixedData() throws {
        var writer = DataWriter()
        writer.writeUInt8(42)
        writer.writeUInt16(1000)
        writer.writePascalString("Test")
        writer.writeUInt32(0xDEADBEEF)

        var reader = DataReader(data: writer.build())
        XCTAssertEqual(try reader.readUInt8(), 42)
        XCTAssertEqual(try reader.readUInt16(), 1000)
        XCTAssertEqual(try reader.readPascalString(), "Test")
        XCTAssertEqual(try reader.readUInt32(), 0xDEADBEEF)
    }
}
