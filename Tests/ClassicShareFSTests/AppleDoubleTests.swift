// AppleDoubleTests.swift
// Tests
//
// Unit tests for AppleDouble format (._filename) handling

import XCTest
@testable import Utilities
@testable import WebDAVServer

final class AppleDoubleTests: XCTestCase {

    // MARK: - Build Tests

    func testBuildEmptyFinderInfo() {
        let data = AppleDouble.build(finderInfo: nil, resourceFork: nil)

        // Should contain header + FinderInfo entry (empty 32 bytes)
        XCTAssertGreaterThanOrEqual(data.count, 26 + 12 + 32)  // header + 1 entry descriptor + FinderInfo

        // Verify magic number
        let magic = readUInt32BE(data, at: 0)
        XCTAssertEqual(magic, 0x00051607)

        // Verify version
        let version = readUInt32BE(data, at: 4)
        XCTAssertEqual(version, 0x00020000)

        // Verify at least 1 entry
        let numEntries = readUInt16BE(data, at: 24)
        XCTAssertGreaterThanOrEqual(numEntries, 1)
    }

    func testBuildWithFinderInfoOnly() {
        var finderInfo = Data(count: 32)
        finderInfo[0] = 0x54  // T
        finderInfo[1] = 0x45  // E
        finderInfo[2] = 0x58  // X
        finderInfo[3] = 0x54  // T

        let data = AppleDouble.build(finderInfo: finderInfo, resourceFork: nil)

        // Parse it back
        let parsed = AppleDouble.parse(data)
        XCTAssertNotNil(parsed)
        XCTAssertNotNil(parsed?.finderInfo)
        XCTAssertNil(parsed?.resourceFork)

        // Verify FinderInfo content
        XCTAssertEqual(parsed?.finderInfo?.prefix(4), Data([0x54, 0x45, 0x58, 0x54]))
    }

    func testBuildWithResourceForkOnly() {
        let resourceFork = Data([0x01, 0x02, 0x03, 0x04, 0x05])

        let data = AppleDouble.build(finderInfo: nil, resourceFork: resourceFork)

        let parsed = AppleDouble.parse(data)
        XCTAssertNotNil(parsed)
        XCTAssertNotNil(parsed?.finderInfo)  // Always included (empty)
        XCTAssertNotNil(parsed?.resourceFork)
        XCTAssertEqual(parsed?.resourceFork, resourceFork)
    }

    func testBuildWithBoth() {
        let finderInfo = Data(repeating: 0xAA, count: 32)
        let resourceFork = Data([0x01, 0x02, 0x03, 0x04])

        let data = AppleDouble.build(finderInfo: finderInfo, resourceFork: resourceFork)

        let parsed = AppleDouble.parse(data)
        XCTAssertNotNil(parsed)
        XCTAssertNotNil(parsed?.finderInfo)
        XCTAssertNotNil(parsed?.resourceFork)
        XCTAssertEqual(parsed?.finderInfo?.prefix(32), finderInfo)
        XCTAssertEqual(parsed?.resourceFork, resourceFork)
    }

    func testBuildEmptyResourceFork() {
        let finderInfo = Data(count: 32)
        let resourceFork = Data()  // Empty

        let data = AppleDouble.build(finderInfo: finderInfo, resourceFork: resourceFork)

        let parsed = AppleDouble.parse(data)
        XCTAssertNotNil(parsed)
        XCTAssertNotNil(parsed?.finderInfo)
        XCTAssertNil(parsed?.resourceFork)  // Empty resource fork not included
    }

    func testBuildPadsShortFinderInfo() {
        // Short FinderInfo should be padded to 32 bytes
        let shortFinderInfo = Data([0x01, 0x02, 0x03, 0x04])

        let data = AppleDouble.build(finderInfo: shortFinderInfo, resourceFork: nil)

        let parsed = AppleDouble.parse(data)
        XCTAssertNotNil(parsed?.finderInfo)
        XCTAssertGreaterThanOrEqual(parsed?.finderInfo?.count ?? 0, 32)

        // First 4 bytes should match
        XCTAssertEqual(parsed?.finderInfo?.prefix(4), shortFinderInfo)
    }

    // MARK: - Parse Tests

    func testParseInvalidMagic() {
        var data = Data(count: 50)
        // Wrong magic number
        data[0] = 0x00
        data[1] = 0x00
        data[2] = 0x00
        data[3] = 0x00

        let parsed = AppleDouble.parse(data)
        XCTAssertNil(parsed)
    }

    func testParseInvalidVersion() {
        var data = Data(count: 50)
        // Correct magic
        writeUInt32BE(&data, at: 0, value: 0x00051607)
        // Wrong version
        writeUInt32BE(&data, at: 4, value: 0x00010000)

        let parsed = AppleDouble.parse(data)
        XCTAssertNil(parsed)
    }

    func testParseTooShort() {
        // Less than minimum header size
        let data = Data(count: 20)
        let parsed = AppleDouble.parse(data)
        XCTAssertNil(parsed)
    }

    func testParseEmptyData() {
        let data = Data()
        let parsed = AppleDouble.parse(data)
        XCTAssertNil(parsed)
    }

    func testParseValidHeader() {
        // Build a valid AppleDouble manually
        var data = Data()

        // Magic (4 bytes)
        appendUInt32BE(&data, value: 0x00051607)
        // Version (4 bytes)
        appendUInt32BE(&data, value: 0x00020000)
        // Filler (16 bytes)
        data.append(Data(count: 16))
        // Number of entries (2 bytes)
        appendUInt16BE(&data, value: 1)

        // Entry descriptor: FinderInfo
        appendUInt32BE(&data, value: 9)   // Entry ID: FinderInfo
        appendUInt32BE(&data, value: 38)  // Offset (header size = 26 + 12)
        appendUInt32BE(&data, value: 32)  // Length

        // FinderInfo data
        data.append(Data(count: 32))

        let parsed = AppleDouble.parse(data)
        XCTAssertNotNil(parsed)
        XCTAssertNotNil(parsed?.finderInfo)
        XCTAssertEqual(parsed?.finderInfo?.count, 32)
    }

    func testParseTruncatedEntry() {
        // Build header that claims entry data beyond actual data
        var data = Data()

        // Magic + Version + Filler
        appendUInt32BE(&data, value: 0x00051607)
        appendUInt32BE(&data, value: 0x00020000)
        data.append(Data(count: 16))
        appendUInt16BE(&data, value: 1)

        // Entry descriptor pointing beyond data
        appendUInt32BE(&data, value: 9)    // FinderInfo
        appendUInt32BE(&data, value: 38)   // Offset
        appendUInt32BE(&data, value: 1000) // Length (too long!)

        // Only a little data
        data.append(Data(count: 10))

        let parsed = AppleDouble.parse(data)
        // Should parse but not include the truncated entry
        XCTAssertNotNil(parsed)
        XCTAssertNil(parsed?.finderInfo)  // Entry was invalid
    }

    // MARK: - Round Trip Tests

    func testRoundTripFinderInfo() {
        var finderInfo = Data(count: 32)
        finderInfo[0] = 0x54  // T
        finderInfo[1] = 0x45  // E
        finderInfo[2] = 0x58  // X
        finderInfo[3] = 0x54  // T
        finderInfo[4] = 0x74  // t
        finderInfo[5] = 0x74  // t
        finderInfo[6] = 0x78  // x
        finderInfo[7] = 0x74  // t

        let built = AppleDouble.build(finderInfo: finderInfo, resourceFork: nil)
        let parsed = AppleDouble.parse(built)

        XCTAssertNotNil(parsed?.finderInfo)
        XCTAssertEqual(parsed?.finderInfo?.prefix(8), finderInfo.prefix(8))
    }

    func testRoundTripResourceFork() {
        let resourceFork = Data(repeating: 0x42, count: 1000)

        let built = AppleDouble.build(finderInfo: nil, resourceFork: resourceFork)
        let parsed = AppleDouble.parse(built)

        XCTAssertNotNil(parsed?.resourceFork)
        XCTAssertEqual(parsed?.resourceFork, resourceFork)
    }

    func testRoundTripLargeResourceFork() {
        // Test with a larger resource fork
        let resourceFork = Data(repeating: 0xAB, count: 100_000)

        let built = AppleDouble.build(finderInfo: nil, resourceFork: resourceFork)
        let parsed = AppleDouble.parse(built)

        XCTAssertNotNil(parsed?.resourceFork)
        XCTAssertEqual(parsed?.resourceFork?.count, resourceFork.count)
        XCTAssertEqual(parsed?.resourceFork, resourceFork)
    }

    func testRoundTripBothEntries() {
        var finderInfo = Data(count: 32)
        finderInfo[0..<4] = Data([0x41, 0x50, 0x50, 0x4C])[0..<4]  // APPL

        let resourceFork = Data([0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x00])

        let built = AppleDouble.build(finderInfo: finderInfo, resourceFork: resourceFork)
        let parsed = AppleDouble.parse(built)

        XCTAssertNotNil(parsed?.finderInfo)
        XCTAssertNotNil(parsed?.resourceFork)
        XCTAssertEqual(parsed?.finderInfo?.prefix(4), Data([0x41, 0x50, 0x50, 0x4C]))
        XCTAssertEqual(parsed?.resourceFork, resourceFork)
    }

    // MARK: - Calculated Size Tests

    func testCalculatedSizeFinderInfoOnly() {
        let finderInfo = Data(count: 32)
        let built = AppleDouble.build(finderInfo: finderInfo, resourceFork: nil)

        let calculated = AppleDouble.calculatedSize(finderInfoLength: 32, resourceForkLength: 0)
        XCTAssertEqual(built.count, calculated)
    }

    func testCalculatedSizeWithResourceFork() {
        let finderInfo = Data(count: 32)
        let resourceFork = Data(count: 500)
        let built = AppleDouble.build(finderInfo: finderInfo, resourceFork: resourceFork)

        let calculated = AppleDouble.calculatedSize(finderInfoLength: 32, resourceForkLength: 500)
        XCTAssertEqual(built.count, calculated)
    }

    func testCalculatedSizeShortFinderInfo() {
        let finderInfo = Data(count: 16)  // Short, will be padded
        let built = AppleDouble.build(finderInfo: finderInfo, resourceFork: nil)

        // Calculator should still use 32 as minimum
        let calculated = AppleDouble.calculatedSize(finderInfoLength: 16, resourceForkLength: 0)
        XCTAssertEqual(built.count, calculated)
    }

    // MARK: - Edge Cases

    func testBuildWithAllZeroFinderInfo() {
        let finderInfo = Data(count: 32)  // All zeros
        let built = AppleDouble.build(finderInfo: finderInfo, resourceFork: nil)
        let parsed = AppleDouble.parse(built)

        XCTAssertNotNil(parsed?.finderInfo)
        XCTAssertEqual(parsed?.finderInfo, finderInfo)
    }

    func testBuildWithAllOnesResourceFork() {
        let resourceFork = Data(repeating: 0xFF, count: 256)
        let built = AppleDouble.build(finderInfo: nil, resourceFork: resourceFork)
        let parsed = AppleDouble.parse(built)

        XCTAssertNotNil(parsed?.resourceFork)
        XCTAssertEqual(parsed?.resourceFork, resourceFork)
    }

    // MARK: - Helper Functions

    private func readUInt32BE(_ data: Data, at offset: Int) -> UInt32 {
        guard offset + 4 <= data.count else { return 0 }
        return UInt32(data[offset]) << 24 |
               UInt32(data[offset + 1]) << 16 |
               UInt32(data[offset + 2]) << 8 |
               UInt32(data[offset + 3])
    }

    private func readUInt16BE(_ data: Data, at offset: Int) -> UInt16 {
        guard offset + 2 <= data.count else { return 0 }
        return UInt16(data[offset]) << 8 | UInt16(data[offset + 1])
    }

    private func writeUInt32BE(_ data: inout Data, at offset: Int, value: UInt32) {
        data[offset] = UInt8((value >> 24) & 0xFF)
        data[offset + 1] = UInt8((value >> 16) & 0xFF)
        data[offset + 2] = UInt8((value >> 8) & 0xFF)
        data[offset + 3] = UInt8(value & 0xFF)
    }

    private func appendUInt32BE(_ data: inout Data, value: UInt32) {
        data.append(UInt8((value >> 24) & 0xFF))
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8(value & 0xFF))
    }

    private func appendUInt16BE(_ data: inout Data, value: UInt16) {
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8(value & 0xFF))
    }
}
