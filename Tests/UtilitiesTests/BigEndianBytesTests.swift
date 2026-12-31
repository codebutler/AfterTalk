// BigEndianBytesTests.swift
// Tests
//
// Unit tests for `bigEndianBytes` on fixed-width integers

import Testing
import Utilities

@Suite struct BigEndianBytesTests {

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
}
