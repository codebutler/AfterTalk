// DataWriterTests.swift
// Tests
//
// Unit tests for DataWriter

import Foundation
import Testing
@testable import Utilities

@Suite(.serialized) struct DataWriterTests {

    // MARK: - Writing Primitives

    @Test func writeUInt8() {
        var writer = DataWriter()
        writer.writeUInt8(0x42)
        #expect(writer.build() == Data([0x42]))
    }

    @Test func writeInt8Positive() {
        var writer = DataWriter()
        writer.writeInt8(127)
        #expect(writer.build() == Data([0x7F]))
    }

    @Test func writeInt8Negative() {
        var writer = DataWriter()
        writer.writeInt8(-128)
        #expect(writer.build() == Data([0x80]))
    }

    @Test func writeInt8MinusOne() {
        var writer = DataWriter()
        writer.writeInt8(-1)
        #expect(writer.build() == Data([0xFF]))
    }

    @Test func writeUInt16BigEndian() {
        var writer = DataWriter()
        writer.writeUInt16(0x1234)
        #expect(writer.build() == Data([0x12, 0x34]))
    }

    @Test func writeUInt16Zero() {
        var writer = DataWriter()
        writer.writeUInt16(0)
        #expect(writer.build() == Data([0x00, 0x00]))
    }

    @Test func writeUInt16Max() {
        var writer = DataWriter()
        writer.writeUInt16(UInt16.max)
        #expect(writer.build() == Data([0xFF, 0xFF]))
    }

    @Test func writeInt16Positive() {
        var writer = DataWriter()
        writer.writeInt16(100)
        #expect(writer.build() == Data([0x00, 0x64]))
    }

    @Test func writeInt16Negative() {
        var writer = DataWriter()
        writer.writeInt16(-100)
        #expect(writer.build() == Data([0xFF, 0x9C]))
    }

    @Test func writeUInt32BigEndian() {
        var writer = DataWriter()
        writer.writeUInt32(0x12345678)
        #expect(writer.build() == Data([0x12, 0x34, 0x56, 0x78]))
    }

    @Test func writeUInt32Zero() {
        var writer = DataWriter()
        writer.writeUInt32(0)
        #expect(writer.build() == Data([0x00, 0x00, 0x00, 0x00]))
    }

    @Test func writeUInt32Max() {
        var writer = DataWriter()
        writer.writeUInt32(UInt32.max)
        #expect(writer.build() == Data([0xFF, 0xFF, 0xFF, 0xFF]))
    }

    @Test func writeInt32Positive() {
        var writer = DataWriter()
        writer.writeInt32(123456789)
        #expect(writer.build() == Data([0x07, 0x5B, 0xCD, 0x15]))
    }

    @Test func writeInt32Negative() {
        var writer = DataWriter()
        writer.writeInt32(-2)
        #expect(writer.build() == Data([0xFF, 0xFF, 0xFF, 0xFE]))
    }

    @Test func writeUInt64BigEndian() {
        var writer = DataWriter()
        writer.writeUInt64(0x0102030405060708)
        #expect(writer.build() == Data([0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08]))
    }

    @Test func writeUInt64Max() {
        var writer = DataWriter()
        writer.writeUInt64(UInt64.max)
        #expect(writer.build() == Data([0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]))
    }

    @Test func writeInt64Positive() {
        var writer = DataWriter()
        writer.writeInt64(256)
        #expect(writer.build() == Data([0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00]))
    }

    @Test func writeInt64Negative() {
        var writer = DataWriter()
        writer.writeInt64(-2)
        #expect(writer.build() == Data([0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFE]))
    }

    // MARK: - Writing Data and Bytes

    @Test func writeData() {
        var writer = DataWriter()
        writer.writeData(Data([0x01, 0x02, 0x03]))
        #expect(writer.build() == Data([0x01, 0x02, 0x03]))
    }

    @Test func writeDataEmpty() {
        var writer = DataWriter()
        writer.writeData(Data())
        #expect(writer.build() == Data())
    }

    @Test func writeBytes() {
        var writer = DataWriter()
        writer.writeBytes([0xAA, 0xBB, 0xCC])
        #expect(writer.build() == Data([0xAA, 0xBB, 0xCC]))
    }

    @Test func writeBytesEmpty() {
        var writer = DataWriter()
        writer.writeBytes([])
        #expect(writer.build() == Data())
    }

    @Test func writeRepeating() {
        var writer = DataWriter()
        writer.writeRepeating(0x00, count: 5)
        #expect(writer.build() == Data([0x00, 0x00, 0x00, 0x00, 0x00]))
    }

    @Test func writeRepeatingZeroCount() {
        var writer = DataWriter()
        writer.writeRepeating(0xFF, count: 0)
        #expect(writer.build() == Data())
    }

    // MARK: - Writing Strings

    @Test func writePascalString() {
        var writer = DataWriter()
        writer.writePascalString("Hello")
        #expect(writer.build() == Data([0x05, 0x48, 0x65, 0x6C, 0x6C, 0x6F]))
    }

    @Test func writePascalStringEmpty() {
        var writer = DataWriter()
        writer.writePascalString("")
        #expect(writer.build() == Data([0x00]))
    }

    @Test func writePascalStringTruncatesAt255() {
        var writer = DataWriter()
        let longString = String(repeating: "A", count: 300)
        writer.writePascalString(longString)
        let result = writer.build()
        #expect(result[0] == 255)
        #expect(result.count == 256)  // 1 length byte + 255 characters
    }

    @Test func writeMacRomanPascalString() {
        var writer = DataWriter()
        writer.writeMacRomanPascalString("Test")
        #expect(writer.build() == Data([0x04, 0x54, 0x65, 0x73, 0x74]))
    }

    @Test func writeNullTerminatedString() {
        var writer = DataWriter()
        writer.writeNullTerminatedString("Hello")
        #expect(writer.build() == Data([0x48, 0x65, 0x6C, 0x6C, 0x6F, 0x00]))
    }

    @Test func writeNullTerminatedStringEmpty() {
        var writer = DataWriter()
        writer.writeNullTerminatedString("")
        #expect(writer.build() == Data([0x00]))
    }

    @Test func writeFixedString() {
        var writer = DataWriter()
        writer.writeFixedString("Hi", length: 5)
        #expect(writer.build() == Data([0x48, 0x69, 0x00, 0x00, 0x00]))
    }

    @Test func writeFixedStringTruncates() {
        var writer = DataWriter()
        writer.writeFixedString("Hello World", length: 5)
        #expect(writer.build() == Data([0x48, 0x65, 0x6C, 0x6C, 0x6F]))
    }

    @Test func writeFixedStringExactLength() {
        var writer = DataWriter()
        writer.writeFixedString("Hello", length: 5)
        #expect(writer.build() == Data([0x48, 0x65, 0x6C, 0x6C, 0x6F]))
    }

    @Test func writeUTF8String() {
        var writer = DataWriter()
        writer.writeUTF8String("Hi")
        // Encoding hint (4 bytes) + length (2 bytes) + "Hi"
        let expected = Data([
            0x08, 0x00, 0x01, 0x03,  // Default encoding hint
            0x00, 0x02,               // Length: 2
            0x48, 0x69                // "Hi"
        ])
        #expect(writer.build() == expected)
    }

    @Test func writeUTF8StringEmpty() {
        var writer = DataWriter()
        writer.writeUTF8String("")
        let expected = Data([
            0x08, 0x00, 0x01, 0x03,  // Default encoding hint
            0x00, 0x00               // Length: 0
        ])
        #expect(writer.build() == expected)
    }

    @Test func writeUTF8StringCustomHint() {
        var writer = DataWriter()
        writer.writeUTF8String("A", hint: 0x12345678)
        let expected = Data([
            0x12, 0x34, 0x56, 0x78,  // Custom encoding hint
            0x00, 0x01,               // Length: 1
            0x41                      // "A"
        ])
        #expect(writer.build() == expected)
    }

    // MARK: - Padding and Alignment

    @Test func padToEvenFromOdd() {
        var writer = DataWriter()
        writer.writeUInt8(0x01)
        writer.padToEven()
        #expect(writer.build() == Data([0x01, 0x00]))
    }

    @Test func padToEvenFromEven() {
        var writer = DataWriter()
        writer.writeUInt16(0x0102)
        writer.padToEven()
        #expect(writer.build() == Data([0x01, 0x02]))
    }

    @Test func padToBoundary4() {
        var writer = DataWriter()
        writer.writeUInt8(0x01)
        writer.pad(to: 4)
        #expect(writer.build() == Data([0x01, 0x00, 0x00, 0x00]))
    }

    @Test func padToBoundary4AlreadyAligned() {
        var writer = DataWriter()
        writer.writeUInt32(0x01020304)
        writer.pad(to: 4)
        #expect(writer.build() == Data([0x01, 0x02, 0x03, 0x04]))
    }

    @Test func padToBoundary8() {
        var writer = DataWriter()
        writer.writeBytes([0x01, 0x02, 0x03])
        writer.pad(to: 8)
        #expect(writer.build() == Data([0x01, 0x02, 0x03, 0x00, 0x00, 0x00, 0x00, 0x00]))
    }

    // MARK: - Sequential Writes

    @Test func sequentialWrites() {
        var writer = DataWriter()
        writer.writeUInt8(0x01)
        writer.writeUInt16(0x0203)
        writer.writeUInt32(0x04050607)
        writer.writeUInt8(0x08)
        #expect(writer.build() == Data([0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08]))
    }

    @Test func mixedWrites() {
        var writer = DataWriter()
        writer.writeUInt8(0x01)
        writer.writePascalString("Hi")
        writer.writeUInt16(0x0203)
        #expect(writer.build() == Data([0x01, 0x02, 0x48, 0x69, 0x02, 0x03]))
    }

    // MARK: - Count Property

    @Test func countEmpty() {
        let writer = DataWriter()
        #expect(writer.count == 0)
    }

    @Test func countAfterWrites() {
        var writer = DataWriter()
        #expect(writer.count == 0)
        writer.writeUInt8(0x01)
        #expect(writer.count == 1)
        writer.writeUInt32(0x02030405)
        #expect(writer.count == 5)
    }

    // MARK: - Capacity Initialization

    @Test func initWithCapacity() {
        // Just ensure it doesn't crash - capacity is a hint
        var writer = DataWriter(capacity: 1024)
        writer.writeUInt8(0x01)
        #expect(writer.build() == Data([0x01]))
    }

    // MARK: - Big Endian Byte Extensions

    @Test func uInt16BigEndianBytes() {
        let value: UInt16 = 0x1234
        #expect(value.bigEndianBytes == [0x12, 0x34])
    }

    @Test func uInt32BigEndianBytes() {
        let value: UInt32 = 0x12345678
        #expect(value.bigEndianBytes == [0x12, 0x34, 0x56, 0x78])
    }

    @Test func int32BigEndianBytes() {
        let positive: Int32 = 0x12345678
        #expect(positive.bigEndianBytes == [0x12, 0x34, 0x56, 0x78])

        let negative: Int32 = -2
        #expect(negative.bigEndianBytes == [0xFF, 0xFF, 0xFF, 0xFE])
    }

    @Test func int64BigEndianBytes() {
        let positive: Int64 = 256
        #expect(positive.bigEndianBytes == [0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00])

        let negative: Int64 = -2
        #expect(negative.bigEndianBytes == [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFE])
    }

    @Test func uInt64BigEndianBytes() {
        let value: UInt64 = 0x0102030405060708
        #expect(value.bigEndianBytes == [0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08])
    }

    // MARK: - Additional Coverage Tests

    @Test func writeFixedStringEmpty() {
        var writer = DataWriter()
        writer.writeFixedString("", length: 4)
        #expect(writer.build() == Data([0x00, 0x00, 0x00, 0x00]))
    }

    @Test func writeFixedStringZeroLength() {
        var writer = DataWriter()
        writer.writeFixedString("Hello", length: 0)
        #expect(writer.build() == Data())
    }

    @Test func writePascalStringWithEncoding() {
        var writer = DataWriter()
        writer.writePascalString("Test", encoding: .utf8)
        #expect(writer.build() == Data([0x04, 0x54, 0x65, 0x73, 0x74]))
    }

    @Test func writeNullTerminatedStringWithEncoding() {
        var writer = DataWriter()
        writer.writeNullTerminatedString("Hi", encoding: .utf8)
        #expect(writer.build() == Data([0x48, 0x69, 0x00]))
    }

    @Test func writeFixedStringWithEncoding() {
        var writer = DataWriter()
        writer.writeFixedString("AB", length: 4, encoding: .utf8)
        #expect(writer.build() == Data([0x41, 0x42, 0x00, 0x00]))
    }

    @Test func writeUInt64Zero() {
        var writer = DataWriter()
        writer.writeUInt64(0)
        #expect(writer.build() == Data([0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]))
    }

    @Test func writeInt64Zero() {
        var writer = DataWriter()
        writer.writeInt64(0)
        #expect(writer.build() == Data([0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]))
    }

    @Test func padFromEmpty() {
        var writer = DataWriter()
        writer.pad(to: 4)
        #expect(writer.build() == Data())  // Already aligned at 0
    }

    @Test func padToEvenFromEmpty() {
        var writer = DataWriter()
        writer.padToEven()
        #expect(writer.build() == Data())  // Already aligned at 0
    }

    @Test func uInt16BigEndianBytesZero() {
        let value: UInt16 = 0
        #expect(value.bigEndianBytes == [0x00, 0x00])
    }

    @Test func uInt32BigEndianBytesZero() {
        let value: UInt32 = 0
        #expect(value.bigEndianBytes == [0x00, 0x00, 0x00, 0x00])
    }

    @Test func int32BigEndianBytesZero() {
        let value: Int32 = 0
        #expect(value.bigEndianBytes == [0x00, 0x00, 0x00, 0x00])
    }

    @Test func int64BigEndianBytesZero() {
        let value: Int64 = 0
        #expect(value.bigEndianBytes == [0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00])
    }

    @Test func uInt64BigEndianBytesZero() {
        let value: UInt64 = 0
        #expect(value.bigEndianBytes == [0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00])
    }

    @Test func uInt64BigEndianBytesMax() {
        let value: UInt64 = UInt64.max
        #expect(value.bigEndianBytes == [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF])
    }

    // MARK: - Encoding Fallback Tests (Coverage for nil encoding paths)

    @Test func writePascalStringWithInvalidEncoding() {
        var writer = DataWriter()
        // Create a string with emoji that can't be encoded in ASCII
        let emojiString = "\u{1F600}"  // Grinning face emoji
        writer.writePascalString(emojiString, encoding: .ascii)
        // When encoding fails, it should write empty string (length 0)
        #expect(writer.build() == Data([0x00]))
    }

    @Test func writeNullTerminatedStringWithFailedEncoding() {
        var writer = DataWriter()
        // String with character that can't be encoded in ASCII
        let emojiString = "\u{1F600}"
        writer.writeNullTerminatedString(emojiString, encoding: .ascii)
        // When encoding fails, just writes the null terminator
        #expect(writer.build() == Data([0x00]))
    }

    @Test func writeFixedStringWithFailedEncoding() {
        var writer = DataWriter()
        // String with character that can't be encoded in ASCII
        let emojiString = "\u{1F600}"
        writer.writeFixedString(emojiString, length: 4, encoding: .ascii)
        // When encoding fails, writes all null padding
        #expect(writer.build() == Data([0x00, 0x00, 0x00, 0x00]))
    }

    @Test func writeUTF8StringWithFailedEncoding() {
        var writer = DataWriter()
        // UTF-8 encoding should never fail for valid Swift strings, but
        // we can still test the normal path with unusual characters
        let testString = "\u{FEFF}"  // BOM character
        writer.writeUTF8String(testString)
        // BOM is 3 bytes in UTF-8: EF BB BF
        let expected = Data([
            0x08, 0x00, 0x01, 0x03,  // Default encoding hint
            0x00, 0x03,               // Length: 3
            0xEF, 0xBB, 0xBF          // UTF-8 BOM
        ])
        #expect(writer.build() == expected)
    }

    // MARK: - Additional Coverage Tests for 100%

    @Test func padToBoundary2FromOffset1() {
        var writer = DataWriter()
        writer.writeUInt8(0x01)  // offset is 1
        writer.pad(to: 2)        // should pad 1 byte to reach 2
        #expect(writer.build() == Data([0x01, 0x00]))
    }

    @Test func padToBoundary3() {
        var writer = DataWriter()
        writer.writeUInt8(0x01)  // offset is 1
        writer.pad(to: 3)        // should pad 2 bytes to reach 3
        #expect(writer.build() == Data([0x01, 0x00, 0x00]))
    }

    @Test func writeFixedStringLongerThanLength() {
        var writer = DataWriter()
        // String "Hello World!" is 12 chars, but we only want 4
        writer.writeFixedString("Hello World!", length: 4)
        #expect(writer.build() == Data([0x48, 0x65, 0x6C, 0x6C]))  // "Hell"
    }

    @Test func writeFixedStringWithPaddingNeeded() {
        var writer = DataWriter()
        // String "AB" is 2 chars, length is 6, so needs 4 padding bytes
        writer.writeFixedString("AB", length: 6)
        #expect(writer.build() == Data([0x41, 0x42, 0x00, 0x00, 0x00, 0x00]))
    }
}
