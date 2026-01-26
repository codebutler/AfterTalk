// AFPInfoStreamTests.swift
// Tests
//
// Unit tests for AFPInfoStream (60-byte AFP metadata structure)

import Foundation
import Testing
@testable import Utilities

@Suite(.serialized) struct AFPInfoStreamTests {

    // MARK: - Constants Tests

    @Test func staticConstants() {
        #expect(AFPInfoStream.size == 60)
        #expect(AFPInfoStream.magic == [0x41, 0x46, 0x50, 0x00])  // "AFP\0"
        #expect(AFPInfoStream.version == [0x00, 0x01, 0x00, 0x00])
    }

    // MARK: - Initialization Tests

    @Test func initWithAllDefaults() {
        let stream = AFPInfoStream(fileID: 0, finderInfo: nil)

        #expect(stream.fileID == 0)
        #expect(stream.backupTime == 0)
        #expect(stream.finderInfo.count == 32)
        #expect(stream.finderInfo == Data(count: 32))
        #expect(stream.proDOSInfo == 0)
    }

    @Test func initWithFileID() {
        let stream = AFPInfoStream(fileID: 12345, finderInfo: nil)

        #expect(stream.fileID == 12345)
    }

    @Test func initWithBackupTime() {
        let stream = AFPInfoStream(fileID: 0, backupTime: 987654321, finderInfo: nil)

        #expect(stream.backupTime == 987654321)
    }

    @Test func initWithProDOSInfo() {
        let stream = AFPInfoStream(fileID: 0, finderInfo: nil, proDOSInfo: 0xABCD)

        #expect(stream.proDOSInfo == 0xABCD)
    }

    @Test func initWithFinderInfoExactSize() {
        // FinderInfo exactly 32 bytes
        let finderInfo = Data(repeating: 0xAA, count: 32)
        let stream = AFPInfoStream(fileID: 0, finderInfo: finderInfo)

        #expect(stream.finderInfo.count == 32)
        #expect(stream.finderInfo == finderInfo)
    }

    @Test func initWithFinderInfoShorter() {
        // FinderInfo shorter than 32 bytes - should be padded
        let finderInfo = Data([0x01, 0x02, 0x03, 0x04])
        let stream = AFPInfoStream(fileID: 0, finderInfo: finderInfo)

        #expect(stream.finderInfo.count == 32)
        #expect(stream.finderInfo[0] == 0x01)
        #expect(stream.finderInfo[1] == 0x02)
        #expect(stream.finderInfo[2] == 0x03)
        #expect(stream.finderInfo[3] == 0x04)
        // Padding should be zeros
        #expect(stream.finderInfo[4] == 0x00)
        #expect(stream.finderInfo[31] == 0x00)
    }

    @Test func initWithFinderInfoLonger() {
        // FinderInfo longer than 32 bytes - should be truncated
        let finderInfo = Data(repeating: 0xBB, count: 64)
        let stream = AFPInfoStream(fileID: 0, finderInfo: finderInfo)

        #expect(stream.finderInfo.count == 32)
        #expect(stream.finderInfo == Data(repeating: 0xBB, count: 32))
    }

    @Test func initWithEmptyFinderInfo() {
        // Empty FinderInfo - should be padded to 32 zeros
        let finderInfo = Data()
        let stream = AFPInfoStream(fileID: 0, finderInfo: finderInfo)

        #expect(stream.finderInfo.count == 32)
        #expect(stream.finderInfo == Data(count: 32))
    }

    @Test func initWithAllParameters() {
        let finderInfo = Data([0xDE, 0xAD, 0xBE, 0xEF])
        let stream = AFPInfoStream(
            fileID: 0x12345678,
            backupTime: 0x87654321,
            finderInfo: finderInfo,
            proDOSInfo: 0x1234
        )

        #expect(stream.fileID == 0x12345678)
        #expect(stream.backupTime == 0x87654321)
        #expect(stream.finderInfo.count == 32)
        #expect(stream.finderInfo[0] == 0xDE)
        #expect(stream.finderInfo[1] == 0xAD)
        #expect(stream.finderInfo[2] == 0xBE)
        #expect(stream.finderInfo[3] == 0xEF)
        #expect(stream.proDOSInfo == 0x1234)
    }

    // MARK: - Parsing Tests

    @Test func parseValidData() {
        var data = Data()
        // Magic "AFP\0"
        data.append(contentsOf: [0x41, 0x46, 0x50, 0x00])
        // Version
        data.append(contentsOf: [0x00, 0x01, 0x00, 0x00])
        // File ID (0x12345678)
        data.append(contentsOf: [0x12, 0x34, 0x56, 0x78])
        // Backup time (0x87654321)
        data.append(contentsOf: [0x87, 0x65, 0x43, 0x21])
        // FinderInfo (32 bytes)
        data.append(Data(repeating: 0xAA, count: 32))
        // ProDOS info (0x1234)
        data.append(contentsOf: [0x12, 0x34])
        // Reserved (10 bytes)
        data.append(Data(count: 10))

        let stream = AFPInfoStream(parsing: data)

        #expect(stream != nil)
        #expect(stream?.fileID == 0x12345678)
        #expect(stream?.backupTime == 0x87654321)
        #expect(stream?.finderInfo == Data(repeating: 0xAA, count: 32))
        #expect(stream?.proDOSInfo == 0x1234)
    }

    @Test func parseDataTooShort() {
        let data = Data(count: 50)  // Less than 60 bytes
        let stream = AFPInfoStream(parsing: data)
        #expect(stream == nil)
    }

    @Test func parseInvalidMagic() {
        var data = Data(count: 60)
        // Wrong magic
        data[0] = 0x00
        data[1] = 0x00
        data[2] = 0x00
        data[3] = 0x00

        let stream = AFPInfoStream(parsing: data)
        #expect(stream == nil)
    }

    @Test func parseInvalidMagicFirstByte() {
        var data = Data(count: 60)
        data[0] = 0x42  // Not 'A' (0x41)
        data[1] = 0x46  // 'F'
        data[2] = 0x50  // 'P'
        data[3] = 0x00  // '\0'

        let stream = AFPInfoStream(parsing: data)
        #expect(stream == nil)
    }

    @Test func parseInvalidMagicSecondByte() {
        var data = Data(count: 60)
        data[0] = 0x41  // 'A'
        data[1] = 0x47  // Not 'F' (0x46)
        data[2] = 0x50  // 'P'
        data[3] = 0x00  // '\0'

        let stream = AFPInfoStream(parsing: data)
        #expect(stream == nil)
    }

    @Test func parseInvalidMagicThirdByte() {
        var data = Data(count: 60)
        data[0] = 0x41  // 'A'
        data[1] = 0x46  // 'F'
        data[2] = 0x51  // Not 'P' (0x50)
        data[3] = 0x00  // '\0'

        let stream = AFPInfoStream(parsing: data)
        #expect(stream == nil)
    }

    @Test func parseInvalidMagicFourthByte() {
        var data = Data(count: 60)
        data[0] = 0x41  // 'A'
        data[1] = 0x46  // 'F'
        data[2] = 0x50  // 'P'
        data[3] = 0x01  // Not '\0' (0x00)

        let stream = AFPInfoStream(parsing: data)
        #expect(stream == nil)
    }

    @Test func parseExtraData() {
        // More than 60 bytes - should still parse
        var data = Data()
        data.append(contentsOf: [0x41, 0x46, 0x50, 0x00])  // Magic
        data.append(contentsOf: [0x00, 0x01, 0x00, 0x00])  // Version
        data.append(contentsOf: [0x00, 0x00, 0x00, 0x01])  // File ID
        data.append(contentsOf: [0x00, 0x00, 0x00, 0x00])  // Backup time
        data.append(Data(count: 32))  // FinderInfo
        data.append(contentsOf: [0x00, 0x00])  // ProDOS
        data.append(Data(count: 10))  // Reserved
        data.append(Data(count: 100))  // Extra data

        let stream = AFPInfoStream(parsing: data)
        #expect(stream != nil)
        #expect(stream?.fileID == 1)
    }

    // MARK: - Serialization Tests

    @Test func serializeBasic() {
        let stream = AFPInfoStream(fileID: 0, finderInfo: nil)
        let data = stream.serialize()

        #expect(data.count == 60)

        // Check magic
        #expect(data[0] == 0x41)  // 'A'
        #expect(data[1] == 0x46)  // 'F'
        #expect(data[2] == 0x50)  // 'P'
        #expect(data[3] == 0x00)  // '\0'

        // Check version
        #expect(data[4] == 0x00)
        #expect(data[5] == 0x01)
        #expect(data[6] == 0x00)
        #expect(data[7] == 0x00)
    }

    @Test func serializeWithFileID() {
        let stream = AFPInfoStream(fileID: 0x12345678, finderInfo: nil)
        let data = stream.serialize()

        // File ID at offset 8-11
        #expect(data[8] == 0x12)
        #expect(data[9] == 0x34)
        #expect(data[10] == 0x56)
        #expect(data[11] == 0x78)
    }

    @Test func serializeWithBackupTime() {
        let stream = AFPInfoStream(fileID: 0, backupTime: 0xABCDEF01, finderInfo: nil)
        let data = stream.serialize()

        // Backup time at offset 12-15
        #expect(data[12] == 0xAB)
        #expect(data[13] == 0xCD)
        #expect(data[14] == 0xEF)
        #expect(data[15] == 0x01)
    }

    @Test func serializeWithFinderInfo() {
        let finderInfo = Data(repeating: 0x55, count: 32)
        let stream = AFPInfoStream(fileID: 0, finderInfo: finderInfo)
        let data = stream.serialize()

        // FinderInfo at offset 16-47
        for i in 16..<48 {
            #expect(data[i] == 0x55)
        }
    }

    @Test func serializeWithProDOSInfo() {
        let stream = AFPInfoStream(fileID: 0, finderInfo: nil, proDOSInfo: 0xFEDC)
        let data = stream.serialize()

        // ProDOS info at offset 48-49
        #expect(data[48] == 0xFE)
        #expect(data[49] == 0xDC)
    }

    @Test func serializeReservedIsZeros() {
        let stream = AFPInfoStream(fileID: 0, finderInfo: nil)
        let data = stream.serialize()

        // Reserved at offset 50-59 should be zeros
        for i in 50..<60 {
            #expect(data[i] == 0x00)
        }
    }

    // MARK: - Round-Trip Tests

    @Test func roundTripBasic() {
        let original = AFPInfoStream(
            fileID: 0x12345678,
            backupTime: 0x87654321,
            finderInfo: Data(repeating: 0xAA, count: 32),
            proDOSInfo: 0x1234
        )

        let serialized = original.serialize()
        let parsed = AFPInfoStream(parsing: serialized)

        #expect(parsed != nil)
        #expect(parsed?.fileID == original.fileID)
        #expect(parsed?.backupTime == original.backupTime)
        #expect(parsed?.finderInfo == original.finderInfo)
        #expect(parsed?.proDOSInfo == original.proDOSInfo)
    }

    @Test func roundTripZeros() {
        let original = AFPInfoStream(fileID: 0, finderInfo: nil)

        let serialized = original.serialize()
        let parsed = AFPInfoStream(parsing: serialized)

        #expect(parsed != nil)
        #expect(parsed?.fileID == 0)
        #expect(parsed?.backupTime == 0)
        #expect(parsed?.finderInfo == Data(count: 32))
        #expect(parsed?.proDOSInfo == 0)
    }

    @Test func roundTripMaxValues() {
        let original = AFPInfoStream(
            fileID: UInt32.max,
            backupTime: UInt32.max,
            finderInfo: Data(repeating: 0xFF, count: 32),
            proDOSInfo: UInt16.max
        )

        let serialized = original.serialize()
        let parsed = AFPInfoStream(parsing: serialized)

        #expect(parsed != nil)
        #expect(parsed?.fileID == UInt32.max)
        #expect(parsed?.backupTime == UInt32.max)
        #expect(parsed?.finderInfo == Data(repeating: 0xFF, count: 32))
        #expect(parsed?.proDOSInfo == UInt16.max)
    }

    @Test func roundTripWithShortFinderInfo() {
        // Start with short FinderInfo, should be padded then round-trip correctly
        let original = AFPInfoStream(
            fileID: 100,
            finderInfo: Data([0x01, 0x02, 0x03])
        )

        let serialized = original.serialize()
        let parsed = AFPInfoStream(parsing: serialized)

        #expect(parsed != nil)
        #expect(parsed?.finderInfo.count == 32)
        #expect(parsed?.finderInfo[0] == 0x01)
        #expect(parsed?.finderInfo[1] == 0x02)
        #expect(parsed?.finderInfo[2] == 0x03)
        #expect(parsed?.finderInfo[3] == 0x00)  // Padded
    }

    // MARK: - Edge Cases

    @Test func parseExactlyMinimumSize() {
        // Exactly 60 bytes
        var data = Data()
        data.append(contentsOf: [0x41, 0x46, 0x50, 0x00])  // Magic
        data.append(contentsOf: [0x00, 0x01, 0x00, 0x00])  // Version
        data.append(Data(count: 52))  // Rest of structure

        let stream = AFPInfoStream(parsing: data)
        #expect(stream != nil)
    }

    @Test func parseOneByteTooShort() {
        // 59 bytes - should fail
        var data = Data()
        data.append(contentsOf: [0x41, 0x46, 0x50, 0x00])  // Magic
        data.append(contentsOf: [0x00, 0x01, 0x00, 0x00])  // Version
        data.append(Data(count: 51))  // One byte short

        let stream = AFPInfoStream(parsing: data)
        #expect(stream == nil)
    }

    @Test func finderInfoPaddingWithSingleByte() {
        let finderInfo = Data([0xFF])
        let stream = AFPInfoStream(fileID: 0, finderInfo: finderInfo)

        #expect(stream.finderInfo.count == 32)
        #expect(stream.finderInfo[0] == 0xFF)
        for i in 1..<32 {
            #expect(stream.finderInfo[i] == 0x00, "Byte at index \(i) should be 0")
        }
    }

    @Test func finderInfoTruncationExact33Bytes() {
        // 33 bytes - should truncate to 32
        let finderInfo = Data(repeating: 0xCC, count: 33)
        let stream = AFPInfoStream(fileID: 0, finderInfo: finderInfo)

        #expect(stream.finderInfo.count == 32)
        #expect(stream.finderInfo == Data(repeating: 0xCC, count: 32))
    }
}
