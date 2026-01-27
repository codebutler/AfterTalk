// AFPBinaryEncoderTests.swift
// AfterTalk Tests
//
// Tests for AFP binary encoding functionality

import Testing
import Foundation
@testable import AFPProtocol

@Suite("AFP Binary Encoder Tests")
struct AFPBinaryEncoderTests {

    // MARK: - Pascal String Tests

    @Test("Encode empty string")
    func encodeEmptyString() {
        let encoded = AFPBinaryEncoder.encodePascalString("")

        #expect(encoded.count == 1)
        #expect(encoded[0] == 0)
    }

    @Test("Encode short string")
    func encodeShortString() {
        let encoded = AFPBinaryEncoder.encodePascalString("Hello")

        #expect(encoded.count == 6)  // 1 length byte + 5 chars
        #expect(encoded[0] == 5)
    }

    @Test("Encode string truncated to max length")
    func encodeMaxLengthString() {
        let longString = String(repeating: "A", count: 300)
        let encoded = AFPBinaryEncoder.encodePascalString(longString, maxLength: 255)

        #expect(encoded.count == 256)  // 1 length byte + 255 chars
        #expect(encoded[0] == 255)
    }

    @Test("Encode string with custom max length")
    func encodeCustomMaxLength() {
        let string = "Hello World"
        let encoded = AFPBinaryEncoder.encodePascalString(string, maxLength: 5)

        #expect(encoded.count == 6)  // 1 length byte + 5 chars
        #expect(encoded[0] == 5)
    }

    // MARK: - Short Name Tests

    @Test("Encode empty short name")
    func encodeEmptyShortName() {
        let encoded = AFPBinaryEncoder.encodeShortName("")

        #expect(encoded.count == 1)
        #expect(encoded[0] == 0)
    }

    @Test("Encode short name truncated to 31 chars")
    func encodeShortNameTruncated() {
        let longName = String(repeating: "X", count: 50)
        let encoded = AFPBinaryEncoder.encodeShortName(longName)

        #expect(encoded.count == 32)  // 1 length byte + 31 chars
        #expect(encoded[0] == 31)
    }

    // MARK: - Pathname Tests

    @Test("Encode short name pathname")
    func encodeShortNamePathname() {
        let encoded = AFPBinaryEncoder.encodePathname("Test", type: .shortName)

        #expect(encoded[0] == PathnameType.shortName.rawValue)
        #expect(encoded[1] == 4)  // Length of "Test"
    }

    @Test("Encode long name pathname")
    func encodeLongNamePathname() {
        let encoded = AFPBinaryEncoder.encodePathname("Test", type: .longName)

        #expect(encoded[0] == PathnameType.longName.rawValue)
        #expect(encoded[1] == 4)  // Length of "Test"
    }

    // MARK: - Password Tests

    @Test("Encode password pads to 8 bytes")
    func encodePasswordPads() {
        let encoded = AFPBinaryEncoder.encodePassword("abc")

        #expect(encoded.count == 8)
        #expect(encoded[0] == 0x61)  // 'a'
        #expect(encoded[1] == 0x62)  // 'b'
        #expect(encoded[2] == 0x63)  // 'c'
        #expect(encoded[3] == 0)     // padding
        #expect(encoded[7] == 0)     // padding
    }

    @Test("Encode password truncates to 8 bytes")
    func encodePasswordTruncates() {
        let encoded = AFPBinaryEncoder.encodePassword("verylongpassword")

        #expect(encoded.count == 8)
    }

    // MARK: - Padding Tests

    @Test("Padding needed calculation")
    func paddingNeededCalculation() {
        #expect(AFPBinaryEncoder.paddingNeeded(for: 0, to: 4) == 0)
        #expect(AFPBinaryEncoder.paddingNeeded(for: 1, to: 4) == 3)
        #expect(AFPBinaryEncoder.paddingNeeded(for: 2, to: 4) == 2)
        #expect(AFPBinaryEncoder.paddingNeeded(for: 3, to: 4) == 1)
        #expect(AFPBinaryEncoder.paddingNeeded(for: 4, to: 4) == 0)
        #expect(AFPBinaryEncoder.paddingNeeded(for: 5, to: 4) == 3)
    }

    @Test("Even padding needed check")
    func evenPaddingNeededCheck() {
        #expect(!AFPBinaryEncoder.needsEvenPadding(0))
        #expect(AFPBinaryEncoder.needsEvenPadding(1))
        #expect(!AFPBinaryEncoder.needsEvenPadding(2))
        #expect(AFPBinaryEncoder.needsEvenPadding(3))
    }

    @Test("Pad to even adds byte when odd")
    func padToEvenOdd() {
        let data = Data([1, 2, 3])
        let padding = AFPBinaryEncoder.padToEven(data)
        #expect(padding.count == 1)
    }

    @Test("Pad to even adds nothing when even")
    func padToEvenEven() {
        let data = Data([1, 2])
        let padding = AFPBinaryEncoder.padToEven(data)
        #expect(padding.isEmpty)
    }

    // MARK: - Integer Encoding Tests

    @Test("Encode UInt16 big-endian")
    func encodeUInt16() {
        let encoded = AFPBinaryEncoder.encodeUInt16(0x1234)

        #expect(encoded.count == 2)
        #expect(encoded[0] == 0x12)
        #expect(encoded[1] == 0x34)
    }

    @Test("Encode UInt32 big-endian")
    func encodeUInt32() {
        let encoded = AFPBinaryEncoder.encodeUInt32(0x12345678)

        #expect(encoded.count == 4)
        #expect(encoded[0] == 0x12)
        #expect(encoded[1] == 0x34)
        #expect(encoded[2] == 0x56)
        #expect(encoded[3] == 0x78)
    }

    @Test("Encode negative Int32")
    func encodeNegativeInt32() {
        let encoded = AFPBinaryEncoder.encodeInt32(-1)

        #expect(encoded.count == 4)
        #expect(encoded == Data([0xFF, 0xFF, 0xFF, 0xFF]))
    }

    @Test("Encode Int64 big-endian")
    func encodeInt64() {
        let encoded = AFPBinaryEncoder.encodeInt64(0x123456789ABCDEF0)

        #expect(encoded.count == 8)
        #expect(encoded[0] == 0x12)
        #expect(encoded[7] == 0xF0)
    }

    // MARK: - AFP Timestamp Tests

    @Test("Encode AFP timestamp")
    func encodeAFPTimestamp() {
        // AFP epoch: 2000-01-01
        let afpEpoch = Date(timeIntervalSince1970: 946_684_800)
        let encoded = AFPBinaryEncoder.encodeAFPTimestamp(afpEpoch)

        #expect(encoded.count == 4)
        // At epoch, timestamp should be 0
        #expect(encoded == Data([0, 0, 0, 0]))
    }
}
