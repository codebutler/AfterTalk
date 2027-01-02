// DataExtensionsTests.swift
// Tests
//
// Unit tests for Data binary reading extensions

import Foundation
import Testing
@testable import Utilities

@Suite struct DataExtensionsTests {

    // MARK: - Big-Endian Read Tests

    @Test func readUInt16() {
        let data = Data([0x12, 0x34, 0x56])
        #expect(data.readUInt16(at: 0) == 0x1234)
        #expect(data.readUInt16(at: 1) == 0x3456)
    }

    @Test func readUInt16OutOfBounds() {
        let data = Data([0x12])
        #expect(data.readUInt16(at: 0) == 0)
    }

    @Test func readUInt32() {
        let data = Data([0x12, 0x34, 0x56, 0x78])
        #expect(data.readUInt32(at: 0) == 0x12345678)
    }

    @Test func readUInt32OutOfBounds() {
        let data = Data([0x12, 0x34])
        #expect(data.readUInt32(at: 0) == 0)
    }

    @Test func readInt64() {
        let data = Data([0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00])
        #expect(data.readInt64(at: 0) == 256)
    }

    @Test func readInt64Negative() {
        let data = Data([0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFE])
        #expect(data.readInt64(at: 0) == -2)
    }

    @Test func readInt64OutOfBounds() {
        let data = Data([0x12, 0x34])
        #expect(data.readInt64(at: 0) == 0)
    }

    // MARK: - Little-Endian Read Tests (SMB Protocol)

    @Test func readUInt64LE() {
        let data = Data([0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00])
        #expect(data.readUInt64LE(at: 0) == 256)
    }

    @Test func readUInt64LEOutOfBounds() {
        let data = Data([0x01, 0x02, 0x03])
        #expect(data.readUInt64LE(at: 0) == 0)
    }

    @Test func readUInt32LE() {
        let data = Data([0x78, 0x56, 0x34, 0x12])
        #expect(data.readUInt32LE(at: 0) == 0x12345678)
    }

    // MARK: - Alias Tests

    @Test func readBigEndianUInt16Alias() {
        let data = Data([0x12, 0x34])
        #expect(data.readBigEndianUInt16(at: 0) == 0x1234)
        #expect(data.readBigEndianUInt16(at: 0) == data.readUInt16(at: 0))
    }

    @Test func readBigEndianUInt32Alias() {
        let data = Data([0x12, 0x34, 0x56, 0x78])
        #expect(data.readBigEndianUInt32(at: 0) == 0x12345678)
        #expect(data.readBigEndianUInt32(at: 0) == data.readUInt32(at: 0))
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

    @Test func hexDescription() {
        let data = Data([0x01, 0x0A, 0xFF])
        #expect(data.hexDescription == "01 0a ff")
    }

    @Test func hexDescriptionEmpty() {
        let data = Data()
        #expect(data.hexDescription == "")
    }

    @Test func hexStringWithLimitEqualToCount() {
        let data = Data([0x01, 0x02, 0x03])
        #expect(data.hexString(maxBytes: 3) == "01 02 03")
    }

    @Test func hexStringWithLimitGreaterThanCount() {
        let data = Data([0x01, 0x02])
        #expect(data.hexString(maxBytes: 10) == "01 02")
    }

    // MARK: - Append Tests

    @Test func appendUInt16BE() {
        var data = Data()
        data.appendUInt16BE(0x1234)
        #expect(data == Data([0x12, 0x34]))
    }

    @Test func appendUInt32BE() {
        var data = Data()
        data.appendUInt32BE(0x12345678)
        #expect(data == Data([0x12, 0x34, 0x56, 0x78]))
    }

    @Test func appendSequence() {
        var data = Data()
        data.appendUInt16BE(0xABCD)
        data.appendUInt32BE(0x11223344)
        #expect(data == Data([0xAB, 0xCD, 0x11, 0x22, 0x33, 0x44]))
    }

    @Test("A receive buffer does not keep what was taken from it")
    func discardFirst() {
        var buffer = Data()
        var next: UInt8 = 0, expected: UInt8 = 0
        for round in 0..<1_000 {
            for _ in 0..<100 {
                buffer.append(next)
                next &+= 1
            }
            let count = round % 3 == 2 ? buffer.count - 10 : 60
            for byte in buffer.prefix(count) {
                #expect(byte == expected)
                expected &+= 1
            }
            buffer.discardFirst(count)
            // `startIndex` is the number of bytes that are still held although they were removed.
            #expect(buffer.startIndex <= buffer.count)
        }
        buffer.discardFirst(buffer.count)
        #expect(buffer.isEmpty && buffer.startIndex == 0)
    }

    @Test("Text has no zero byte and few control characters")
    func looksLikeText() {
        #expect(Data().looksLikeText)
        #expect(Data("Line\r\tNext\u{0C}".utf8).looksLikeText)
        #expect(!Data([0x41, 0]).looksLikeText)
        #expect(!Data([0x41, 0x42, 1]).looksLikeText)
        // Only the start is looked at, also in a slice.
        #expect((Data([0]) + Data(repeating: 0x41, count: 600) + Data([0]))[1...].looksLikeText)
    }
}
