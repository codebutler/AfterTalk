// AppleDoubleTests.swift
// Tests
//
// Unit tests for AppleDouble format (._filename) handling

import Foundation
import Testing
@testable import ClassicMacFormats

@Suite(.serialized) struct AppleDoubleTests {

    // MARK: - Build Tests

    @Test func buildEmptyFinderInfo() {
        let data = AppleDouble.build(finderInfo: nil, resourceFork: nil)

        // Should contain header + FinderInfo entry (empty 32 bytes)
        #expect(data.count >= 26 + 12 + 32)  // header + 1 entry descriptor + FinderInfo

        // Verify magic number
        let magic = readUInt32BE(data, at: 0)
        #expect(magic == 0x00051607)

        // Verify version
        let version = readUInt32BE(data, at: 4)
        #expect(version == 0x00020000)

        // Verify at least 1 entry
        let numEntries = readUInt16BE(data, at: 24)
        #expect(numEntries >= 1)
    }

    @Test("Many descriptors for the same bytes are read once, and the first counts", .timeLimit(.minutes(1)))
    func repeatedEntries() throws {
        func number(_ value: UInt32) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: value >> (24 - 8 * $0)) } }
        let count = 65_535
        let bodyOffset = UInt32(26 + 12 * count)
        var file = Data(number(0x0005_1607) + number(0x0002_0000) + [UInt8](repeating: 0, count: 16) + [0xFF, 0xFF])
        file.append(contentsOf: number(2) + number(bodyOffset) + number(4))
        for _ in 1..<count { file.append(contentsOf: number(2) + number(0) + number(bodyOffset)) }
        file.append(contentsOf: Array("rsrc".utf8))
        #expect(AppleDouble.parse(file)?.resourceFork == Data("rsrc".utf8))
    }

    #if os(Linux)
    @Test("Changing one part of a sidecar keeps the others, and a file that is something else is left alone")
    func sidecarUpdates() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("sidecar-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appendingPathComponent("App").path
        let sidecar = folder.appendingPathComponent("._App")
        let dates = AppleDouble.FileDates(creationDate: Date(timeIntervalSince1970: 800_000_000), modificationDate: Date(timeIntervalSince1970: 900_000_000))
        try AppleDouble.build(finderInfo: nil, resourceFork: Data([1]), dates: dates).write(to: sidecar)
        let info = FinderInfo(data: Data("APPLttxt".utf8) + Data(count: 24))
        #expect(MetadataPreserver.setFinderInfo(info, at: path))
        try MetadataPreserver.writeResourceFork(Data([2]), at: path, finderInfo: nil)
        let parsed = try #require(AppleDouble.parse(try Data(contentsOf: sidecar)))
        #expect(parsed.finderInfo?.prefix(8) == Data("APPLttxt".utf8))
        #expect(parsed.resourceFork == Data([2]))
        #expect(parsed.dates?.creationDate == dates.creationDate)

        try Data("something else".utf8).write(to: sidecar)
        #expect(!MetadataPreserver.setFinderInfo(info, at: path))
        #expect(try Data(contentsOf: sidecar) == Data("something else".utf8))
    }

    /// macOS keeps the extended attributes of a file after the 32 bytes of Finder information, in the same entry.
    @Test("A new type keeps the extended attributes that macOS wrote in the same entry")
    func sidecarWithAttributes() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("sidecar-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let sidecar = folder.appendingPathComponent("._Notes")
        let attributes = Data([0, 0]) + Data("ATTR com.apple.metadata:tags".utf8)
        var file = Data([0, 5, 0x16, 7, 0, 2, 0, 0]) + Data(count: 16) + Data([0, 1])
        file += Data([0, 0, 0, 9, 0, 0, 0, 38, 0, 0, 0, UInt8(32 + attributes.count)]) + Data(count: 32) + attributes
        try file.write(to: sidecar)

        let info = FinderInfo(data: Data("TEXTttxt".utf8) + Data(count: 24))
        #expect(MetadataPreserver.setFinderInfo(info, at: folder.appendingPathComponent("Notes").path))
        let changed = try Data(contentsOf: sidecar)
        #expect(changed.suffix(attributes.count) == attributes)
        #expect(AppleDouble.parse(changed)?.finderInfo?.prefix(8) == Data("TEXTttxt".utf8))
    }
    #endif

    @Test func buildWithFinderInfoOnly() {
        var finderInfo = Data(count: 32)
        finderInfo[0] = 0x54  // T
        finderInfo[1] = 0x45  // E
        finderInfo[2] = 0x58  // X
        finderInfo[3] = 0x54  // T

        let data = AppleDouble.build(finderInfo: finderInfo, resourceFork: nil)

        // Parse it back
        let parsed = AppleDouble.parse(data)
        #expect(parsed != nil)
        #expect(parsed?.finderInfo != nil)
        #expect(parsed?.resourceFork == nil)

        // Verify FinderInfo content
        #expect(parsed?.finderInfo?.prefix(4) == Data([0x54, 0x45, 0x58, 0x54]))
    }

    @Test func buildWithResourceForkOnly() {
        let resourceFork = Data([0x01, 0x02, 0x03, 0x04, 0x05])

        let data = AppleDouble.build(finderInfo: nil, resourceFork: resourceFork)

        let parsed = AppleDouble.parse(data)
        #expect(parsed != nil)
        #expect(parsed?.finderInfo != nil)  // Always included (empty)
        #expect(parsed?.resourceFork != nil)
        #expect(parsed?.resourceFork == resourceFork)
    }

    @Test func buildWithBoth() {
        let finderInfo = Data(repeating: 0xAA, count: 32)
        let resourceFork = Data([0x01, 0x02, 0x03, 0x04])

        let data = AppleDouble.build(finderInfo: finderInfo, resourceFork: resourceFork)

        let parsed = AppleDouble.parse(data)
        #expect(parsed != nil)
        #expect(parsed?.finderInfo != nil)
        #expect(parsed?.resourceFork != nil)
        #expect(parsed?.finderInfo?.prefix(32) == finderInfo)
        #expect(parsed?.resourceFork == resourceFork)
    }

    @Test func buildEmptyResourceFork() {
        let finderInfo = Data(count: 32)
        let resourceFork = Data()  // Empty

        let data = AppleDouble.build(finderInfo: finderInfo, resourceFork: resourceFork)

        let parsed = AppleDouble.parse(data)
        #expect(parsed != nil)
        #expect(parsed?.finderInfo != nil)
        #expect(parsed?.resourceFork == nil)  // Empty resource fork not included
    }

    @Test func buildPadsShortFinderInfo() {
        // Short FinderInfo should be padded to 32 bytes
        let shortFinderInfo = Data([0x01, 0x02, 0x03, 0x04])

        let data = AppleDouble.build(finderInfo: shortFinderInfo, resourceFork: nil)

        let parsed = AppleDouble.parse(data)
        #expect(parsed?.finderInfo != nil)
        #expect((parsed?.finderInfo?.count ?? 0) >= 32)

        // First 4 bytes should match
        #expect(parsed?.finderInfo?.prefix(4) == shortFinderInfo)
    }

    // MARK: - Parse Tests

    @Test func parseInvalidMagic() {
        var data = Data(count: 50)
        // Wrong magic number
        data[0] = 0x00
        data[1] = 0x00
        data[2] = 0x00
        data[3] = 0x00

        let parsed = AppleDouble.parse(data)
        #expect(parsed == nil)
    }

    @Test func parseInvalidVersion() {
        var data = Data(count: 50)
        // Correct magic
        writeUInt32BE(&data, at: 0, value: 0x00051607)
        // Invalid version (neither version 1 nor version 2)
        writeUInt32BE(&data, at: 4, value: 0x00030000)

        let parsed = AppleDouble.parse(data)
        #expect(parsed == nil)
    }

    @Test func parseTooShort() {
        // Less than minimum header size
        let data = Data(count: 20)
        let parsed = AppleDouble.parse(data)
        #expect(parsed == nil)
    }

    @Test func parseEmptyData() {
        let data = Data()
        let parsed = AppleDouble.parse(data)
        #expect(parsed == nil)
    }

    @Test func parseValidHeader() {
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
        #expect(parsed != nil)
        #expect(parsed?.finderInfo != nil)
        #expect(parsed?.finderInfo?.count == 32)
    }

    @Test func parseTruncatedEntry() {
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
        #expect(parsed != nil)
        #expect(parsed?.finderInfo == nil)  // Entry was invalid
    }

    // MARK: - Round Trip Tests

    @Test func roundTripFinderInfo() {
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

        #expect(parsed?.finderInfo != nil)
        #expect(parsed?.finderInfo?.prefix(8) == finderInfo.prefix(8))
    }

    @Test func roundTripResourceFork() {
        let resourceFork = Data(repeating: 0x42, count: 1000)

        let built = AppleDouble.build(finderInfo: nil, resourceFork: resourceFork)
        let parsed = AppleDouble.parse(built)

        #expect(parsed?.resourceFork != nil)
        #expect(parsed?.resourceFork == resourceFork)
    }

    @Test func roundTripLargeResourceFork() {
        // Test with a larger resource fork
        let resourceFork = Data(repeating: 0xAB, count: 100_000)

        let built = AppleDouble.build(finderInfo: nil, resourceFork: resourceFork)
        let parsed = AppleDouble.parse(built)

        #expect(parsed?.resourceFork != nil)
        #expect(parsed?.resourceFork?.count == resourceFork.count)
        #expect(parsed?.resourceFork == resourceFork)
    }

    @Test func roundTripBothEntries() {
        var finderInfo = Data(count: 32)
        finderInfo[0..<4] = Data([0x41, 0x50, 0x50, 0x4C])[0..<4]  // APPL

        let resourceFork = Data([0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x00])

        let built = AppleDouble.build(finderInfo: finderInfo, resourceFork: resourceFork)
        let parsed = AppleDouble.parse(built)

        #expect(parsed?.finderInfo != nil)
        #expect(parsed?.resourceFork != nil)
        #expect(parsed?.finderInfo?.prefix(4) == Data([0x41, 0x50, 0x50, 0x4C]))
        #expect(parsed?.resourceFork == resourceFork)
    }

    // MARK: - Calculated Size Tests

    @Test func calculatedSizeFinderInfoOnly() {
        let finderInfo = Data(count: 32)
        let built = AppleDouble.build(finderInfo: finderInfo, resourceFork: nil)

        let calculated = AppleDouble.calculatedSize(finderInfoLength: 32, resourceForkLength: 0)
        #expect(built.count == calculated)
    }

    @Test func calculatedSizeWithResourceFork() {
        let finderInfo = Data(count: 32)
        let resourceFork = Data(count: 500)
        let built = AppleDouble.build(finderInfo: finderInfo, resourceFork: resourceFork)

        let calculated = AppleDouble.calculatedSize(finderInfoLength: 32, resourceForkLength: 500)
        #expect(built.count == calculated)
    }

    @Test func calculatedSizeShortFinderInfo() {
        let finderInfo = Data(count: 16)  // Short, will be padded
        let built = AppleDouble.build(finderInfo: finderInfo, resourceFork: nil)

        // Calculator should still use 32 as minimum
        let calculated = AppleDouble.calculatedSize(finderInfoLength: 16, resourceForkLength: 0)
        #expect(built.count == calculated)
    }

    // MARK: - Edge Cases

    @Test func buildWithAllZeroFinderInfo() {
        let finderInfo = Data(count: 32)  // All zeros
        let built = AppleDouble.build(finderInfo: finderInfo, resourceFork: nil)
        let parsed = AppleDouble.parse(built)

        #expect(parsed?.finderInfo != nil)
        #expect(parsed?.finderInfo == finderInfo)
    }

    @Test func buildWithAllOnesResourceFork() {
        let resourceFork = Data(repeating: 0xFF, count: 256)
        let built = AppleDouble.build(finderInfo: nil, resourceFork: resourceFork)
        let parsed = AppleDouble.parse(built)

        #expect(parsed?.resourceFork != nil)
        #expect(parsed?.resourceFork == resourceFork)
    }

    // MARK: - Additional Edge Cases for Full Coverage

    @Test func calculatedSizeWithZeroFinderInfo() {
        // Test calculatedSize with finderInfoLength of 0 (should still be padded to 32)
        let calculated = AppleDouble.calculatedSize(finderInfoLength: 0, resourceForkLength: 0)
        // Header (26) + 1 entry descriptor (12) + FinderInfo (32) = 70
        #expect(calculated == 70)
    }

    @Test func calculatedSizeWithSmallFinderInfo() {
        // Test calculatedSize with finderInfoLength less than 32
        let calculated = AppleDouble.calculatedSize(finderInfoLength: 16, resourceForkLength: 0)
        // Should still be padded to 32
        // Header (26) + 1 entry descriptor (12) + FinderInfo (32) = 70
        #expect(calculated == 70)
    }

    @Test func calculatedSizeWithExactFinderInfo() {
        // Test calculatedSize with finderInfoLength exactly 32
        let calculated = AppleDouble.calculatedSize(finderInfoLength: 32, resourceForkLength: 0)
        #expect(calculated == 70)
    }

    @Test func calculatedSizeWithLargeFinderInfo() {
        // Test calculatedSize with finderInfoLength larger than 32
        let calculated = AppleDouble.calculatedSize(finderInfoLength: 64, resourceForkLength: 0)
        // Header (26) + 1 entry descriptor (12) + FinderInfo (64) = 102
        #expect(calculated == 102)
    }

    @Test func calculatedSizeWithLargeResourceFork() {
        // Test with a large resource fork
        let calculated = AppleDouble.calculatedSize(finderInfoLength: 32, resourceForkLength: 100_000)
        // Header (26) + 2 entry descriptors (24) + FinderInfo (32) + ResourceFork (100000)
        #expect(calculated == 100_082)
    }

    @Test func parseVersion1() {
        // Build a valid AppleDouble with version 1
        var data = Data()

        // Magic (4 bytes)
        appendUInt32BE(&data, value: 0x00051607)
        // Version 1 (4 bytes)
        appendUInt32BE(&data, value: 0x00010000)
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
        #expect(parsed != nil)
        #expect(parsed?.finderInfo != nil)
    }

    @Test func parseTruncatedEntryDescriptor() {
        // Build header with entry count but truncated descriptor
        var data = Data()

        // Magic + Version + Filler
        appendUInt32BE(&data, value: 0x00051607)
        appendUInt32BE(&data, value: 0x00020000)
        data.append(Data(count: 16))
        appendUInt16BE(&data, value: 2)  // Claims 2 entries

        // Only provide 1 partial descriptor (should be 12 bytes each)
        appendUInt32BE(&data, value: 9)  // Entry ID only - truncated

        let parsed = AppleDouble.parse(data)
        // Should still parse but with no entries found
        #expect(parsed != nil)
    }

    @Test func buildWithNilFinderInfoAndNilResourceFork() {
        let built = AppleDouble.build(finderInfo: nil, resourceFork: nil)
        let parsed = AppleDouble.parse(built)

        #expect(parsed != nil)
        // FinderInfo should still be present (empty 32 bytes)
        #expect(parsed?.finderInfo != nil)
        #expect(parsed?.finderInfo?.count == 32)
        #expect(parsed?.resourceFork == nil)
    }

    @Test func buildWithExactly32ByteFinderInfo() {
        let finderInfo = Data(repeating: 0x42, count: 32)
        let built = AppleDouble.build(finderInfo: finderInfo, resourceFork: nil)
        let parsed = AppleDouble.parse(built)

        #expect(parsed?.finderInfo != nil)
        #expect(parsed?.finderInfo?.count == 32)
        #expect(parsed?.finderInfo == finderInfo)
    }

    @Test func buildWithLargeFinderInfo() {
        // FinderInfo larger than 32 bytes should be kept as-is
        let finderInfo = Data(repeating: 0x55, count: 64)
        let built = AppleDouble.build(finderInfo: finderInfo, resourceFork: nil)
        let parsed = AppleDouble.parse(built)

        #expect(parsed?.finderInfo != nil)
        #expect(parsed?.finderInfo?.count == 64)
    }

    @Test func parseWithUnknownEntryType() {
        // Build AppleDouble with an unknown entry type (not 2 or 9)
        var data = Data()

        // Magic + Version + Filler
        appendUInt32BE(&data, value: 0x00051607)
        appendUInt32BE(&data, value: 0x00020000)
        data.append(Data(count: 16))
        appendUInt16BE(&data, value: 1)

        // Entry descriptor with unknown type
        appendUInt32BE(&data, value: 99)   // Unknown entry type
        appendUInt32BE(&data, value: 38)   // Offset
        appendUInt32BE(&data, value: 16)   // Length

        // Unknown entry data
        data.append(Data(count: 16))

        let parsed = AppleDouble.parse(data)
        #expect(parsed != nil)
        // Neither finderInfo nor resourceFork should be set
        #expect(parsed?.finderInfo == nil)
        #expect(parsed?.resourceFork == nil)
    }

    @Test func parsedDataStruct() {
        // Test the ParsedData struct directly
        let finderInfo = Data([0x01, 0x02, 0x03])
        let resourceFork = Data([0x04, 0x05, 0x06])

        let built = AppleDouble.build(finderInfo: finderInfo, resourceFork: resourceFork)
        let parsed = AppleDouble.parse(built)

        #expect(parsed != nil)
        #expect(parsed?.finderInfo != nil)
        #expect(parsed?.resourceFork != nil)
    }

    // MARK: - Additional Coverage Tests

    @Test func parseResourceForkEntry() {
        // Build AppleDouble with only resource fork entry (ID 2)
        var data = Data()

        // Magic + Version + Filler
        appendUInt32BE(&data, value: 0x00051607)
        appendUInt32BE(&data, value: 0x00020000)
        data.append(Data(count: 16))
        appendUInt16BE(&data, value: 1)  // 1 entry

        // Entry descriptor: Resource Fork
        appendUInt32BE(&data, value: 2)   // Entry ID: Resource Fork
        appendUInt32BE(&data, value: 38)  // Offset
        appendUInt32BE(&data, value: 10)  // Length

        // Resource fork data
        data.append(Data(repeating: 0xAB, count: 10))

        let parsed = AppleDouble.parse(data)
        #expect(parsed != nil)
        #expect(parsed?.resourceFork != nil)
        #expect(parsed?.resourceFork?.count == 10)
        #expect(parsed?.finderInfo == nil)  // No FinderInfo entry was provided
    }

    @Test func parseMultipleEntriesIncludingUnknown() {
        // Build AppleDouble with multiple entries including unknown types
        var data = Data()

        // Magic + Version + Filler
        appendUInt32BE(&data, value: 0x00051607)
        appendUInt32BE(&data, value: 0x00020000)
        data.append(Data(count: 16))
        appendUInt16BE(&data, value: 3)  // 3 entries

        // Entry 1: Unknown type (ID 1 - Data Fork, which we don't handle)
        appendUInt32BE(&data, value: 1)   // Entry ID: Data Fork (unknown/unhandled)
        appendUInt32BE(&data, value: 62)  // Offset
        appendUInt32BE(&data, value: 5)   // Length

        // Entry 2: Resource Fork (ID 2)
        appendUInt32BE(&data, value: 2)   // Entry ID: Resource Fork
        appendUInt32BE(&data, value: 67)  // Offset
        appendUInt32BE(&data, value: 8)   // Length

        // Entry 3: FinderInfo (ID 9)
        appendUInt32BE(&data, value: 9)   // Entry ID: FinderInfo
        appendUInt32BE(&data, value: 75)  // Offset
        appendUInt32BE(&data, value: 32)  // Length

        // Entry data
        data.append(Data(repeating: 0x11, count: 5))   // Unknown entry data
        data.append(Data(repeating: 0x22, count: 8))   // Resource fork data
        data.append(Data(repeating: 0x33, count: 32))  // FinderInfo data

        let parsed = AppleDouble.parse(data)
        #expect(parsed != nil)
        #expect(parsed?.finderInfo != nil)
        #expect(parsed?.resourceFork != nil)
        #expect(parsed?.finderInfo?.first == 0x33)
        #expect(parsed?.resourceFork?.first == 0x22)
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

@Suite("Finder information in sidecar files")
struct SidecarFinderInfoTests {
    /// macOS writes extended attributes after the 32 bytes of the Finder information entry.
    @Test("An entry longer than 32 bytes is read")
    func longEntry() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("sidecar-\(UUID().uuidString)")
        let sidecar = file.deletingLastPathComponent().appendingPathComponent("._" + file.lastPathComponent)
        defer { try? FileManager.default.removeItem(at: file); try? FileManager.default.removeItem(at: sidecar) }
        try Data("x".utf8).write(to: file)
        // RFC 1740: header, one entry descriptor (ID 9, offset 38, length 48), then the entry.
        var data = Data([0x00, 0x05, 0x16, 0x07, 0x00, 0x02, 0x00, 0x00]) + Data(count: 16) + Data([0, 1])
        data += Data([0, 0, 0, 9, 0, 0, 0, 38, 0, 0, 0, 48])
        data += Data("TEXTttxt".utf8) + Data(count: 24) + Data("ATTR............".utf8)
        try data.write(to: sidecar)
        #if !os(macOS)
        #expect(MetadataPreserver.getFinderInfo(at: file.path)?.fileType == FourCharCode("TEXT"))
        #endif
    }
}
