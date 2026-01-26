// SMB2EncoderTests.swift
// Tests
//
// Unit tests for SMB2Encoder - serializing SMB2 messages to wire format

import Foundation
import Testing
@testable import SMBServer

@Suite(.serialized) struct SMB2EncoderTests {

    // MARK: - Basic Primitive Tests

    @Test func writeUInt8() {
        let encoder = SMB2Encoder()
        encoder.writeUInt8(0x42)
        let data = encoder.finish()
        #expect(data == Data([0x42]))
        #expect(encoder.count == 1)
    }

    @Test func writeUInt16() {
        let encoder = SMB2Encoder()
        encoder.writeUInt16(0x1234)
        let data = encoder.finish()
        #expect(data == Data([0x34, 0x12]))  // Little-endian
    }

    @Test func writeUInt32() {
        let encoder = SMB2Encoder()
        encoder.writeUInt32(0x12345678)
        let data = encoder.finish()
        #expect(data == Data([0x78, 0x56, 0x34, 0x12]))  // Little-endian
    }

    @Test func writeUInt64() {
        let encoder = SMB2Encoder()
        encoder.writeUInt64(0x0807060504030201)
        let data = encoder.finish()
        #expect(data == Data([0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08]))
    }

    @Test func writeData() {
        let encoder = SMB2Encoder()
        encoder.writeData(Data([0xAA, 0xBB, 0xCC]))
        let data = encoder.finish()
        #expect(data == Data([0xAA, 0xBB, 0xCC]))
    }

    @Test func writeBytes() {
        let encoder = SMB2Encoder()
        encoder.writeBytes([0x11, 0x22, 0x33])
        let data = encoder.finish()
        #expect(data == Data([0x11, 0x22, 0x33]))
    }

    @Test func writeZeros() {
        let encoder = SMB2Encoder()
        encoder.writeZeros(5)
        let data = encoder.finish()
        #expect(data == Data([0, 0, 0, 0, 0]))
    }

    @Test func writeUUID() {
        let encoder = SMB2Encoder()
        let uuid = UUID(uuid: (0x78, 0x56, 0x34, 0x12, 0x34, 0x12, 0x78, 0x56,
                               0x9A, 0xBC, 0xDE, 0xF0, 0x12, 0x34, 0x56, 0x78))
        encoder.writeUUID(uuid)
        let data = encoder.finish()

        // UUID in Microsoft GUID format (mixed-endian)
        #expect(data.count == 16)
        // First 4 bytes (Data1) should be little-endian
        #expect(data[0...3] == Data([0x78, 0x56, 0x34, 0x12]))
    }

    @Test func writeFileId() {
        let encoder = SMB2Encoder()
        let fileId = SMB2FileId(persistent: 0x1122334455667788, volatile: 0xAABBCCDDEEFF0011)
        encoder.writeFileId(fileId)
        let data = encoder.finish()
        #expect(data.count == 16)
    }

    @Test func writeUTF16LE() {
        let encoder = SMB2Encoder()
        encoder.writeUTF16LE("Hi")
        let data = encoder.finish()
        #expect(data == Data([0x48, 0x00, 0x69, 0x00]))  // "Hi" in UTF-16LE
    }

    @Test func writeUTF16LEEmpty() {
        let encoder = SMB2Encoder()
        encoder.writeUTF16LE("")
        let data = encoder.finish()
        #expect(data.isEmpty)
    }

    // MARK: - Pad and Patch Tests

    @Test func padToAlignment() {
        let encoder = SMB2Encoder()
        encoder.writeUInt8(0x01)  // 1 byte
        encoder.pad(to: 4)
        let data = encoder.finish()
        #expect(data.count == 4)
        #expect(data == Data([0x01, 0x00, 0x00, 0x00]))
    }

    @Test func padAlreadyAligned() {
        let encoder = SMB2Encoder()
        encoder.writeUInt32(0x12345678)  // 4 bytes, already aligned to 4
        encoder.pad(to: 4)
        let data = encoder.finish()
        #expect(data.count == 4)  // No padding added
    }

    @Test func patchUInt32() {
        let encoder = SMB2Encoder()
        encoder.writeUInt32(0)  // Placeholder
        encoder.writeUInt32(0xAABBCCDD)
        encoder.patchUInt32(at: 0, value: 0x12345678)
        let data = encoder.finish()
        #expect(data[0...3] == Data([0x78, 0x56, 0x34, 0x12]))
        #expect(data[4...7] == Data([0xDD, 0xCC, 0xBB, 0xAA]))
    }

    @Test func patchUInt32OutOfBounds() {
        let encoder = SMB2Encoder()
        encoder.writeUInt8(0x01)
        encoder.patchUInt32(at: 0, value: 0x12345678)  // Not enough space
        // Should silently fail (guard returns early)
        let data = encoder.finish()
        #expect(data == Data([0x01]))  // Unchanged
    }

    // MARK: - Reset Tests

    @Test func reset() {
        let encoder = SMB2Encoder()
        encoder.writeUInt32(0x12345678)
        #expect(encoder.count == 4)
        encoder.reset()
        #expect(encoder.count == 0)
        let data = encoder.finish()
        #expect(data.isEmpty)
    }

    @Test func initWithCapacity() {
        let encoder = SMB2Encoder(capacity: 1024)
        encoder.writeUInt8(0x01)
        #expect(encoder.count == 1)
    }

    // MARK: - Header Encoding Tests

    @Test func encodeHeader() {
        let encoder = SMB2Encoder()
        let header = SMB2Header(
            protocolId: SMB2_PROTOCOL_ID,
            structureSize: 64,
            creditCharge: 1,
            status: 0,
            command: .negotiate,
            credits: 10,
            flags: [.serverToRedir],
            nextCommand: 0,
            messageId: 123,
            reserved: 0,
            treeId: 42,
            sessionId: 999,
            signature: (0xAABB, 0xCCDD)
        )
        encoder.encodeHeader(header)
        let data = encoder.finish()

        #expect(data.count == 64)
        // Check protocol ID
        #expect(data[0...3] == Data([0xFE, 0x53, 0x4D, 0x42]))
        // Check structure size
        #expect(data[4...5] == Data([0x40, 0x00]))  // 64
    }

    // MARK: - Response Encoding Tests

    @Test func encodeNegotiateResponse() {
        let encoder = SMB2Encoder()
        let response = SMB2NegotiateResponse(
            securityMode: .signingEnabled,
            dialectRevision: .smb210,
            serverGuid: UUID(),
            capabilities: [.dfs, .leasing],
            maxTransactSize: 65536,
            maxReadSize: 65536,
            maxWriteSize: 65536,
            securityBuffer: Data([0x01, 0x02, 0x03])
        )
        encoder.encodeNegotiateResponse(response)
        let data = encoder.finish()

        #expect(data.count > 0)
        // Check structure size
        #expect(data[0...1] == Data([0x41, 0x00]))  // 65
    }

    @Test func encodeSessionSetupResponse() {
        let encoder = SMB2Encoder()
        let response = SMB2SessionSetupResponse(
            sessionFlags: .isGuest,
            securityBuffer: Data([0xAA, 0xBB])
        )
        encoder.encodeSessionSetupResponse(response)
        let data = encoder.finish()

        #expect(data.count > 0)
        // Check structure size (9)
        #expect(data[0...1] == Data([0x09, 0x00]))
    }

    @Test func encodeLogoffResponse() {
        let encoder = SMB2Encoder()
        let response = SMB2LogoffResponse()
        encoder.encodeLogoffResponse(response)
        let data = encoder.finish()

        #expect(data.count == 4)
        #expect(data[0...1] == Data([0x04, 0x00]))  // Structure size
    }

    @Test func encodeTreeConnectResponse() {
        let encoder = SMB2Encoder()
        let response = SMB2TreeConnectResponse(
            shareType: .disk,
            shareFlags: [.autoCaching],
            capabilities: [.dfs],
            maximalAccess: 0x001F01FF
        )
        encoder.encodeTreeConnectResponse(response)
        let data = encoder.finish()

        #expect(data.count == 16)
        #expect(data[0...1] == Data([0x10, 0x00]))  // Structure size
        #expect(data[2] == 0x01)  // Share type (disk)
    }

    @Test func encodeTreeDisconnectResponse() {
        let encoder = SMB2Encoder()
        let response = SMB2TreeDisconnectResponse()
        encoder.encodeTreeDisconnectResponse(response)
        let data = encoder.finish()

        #expect(data.count == 4)
        #expect(data[0...1] == Data([0x04, 0x00]))
    }

    @Test func encodeCreateResponse() {
        let encoder = SMB2Encoder()
        let response = SMB2CreateResponse(
            createAction: 1,
            creationTime: 0x01D12345,
            lastAccessTime: 0x01D12346,
            lastWriteTime: 0x01D12347,
            changeTime: 0x01D12348,
            allocationSize: 4096,
            endOfFile: 1024,
            fileAttributes: 0x80,
            fileId: SMB2FileId(persistent: 0x1234, volatile: 0x5678)
        )
        encoder.encodeCreateResponse(response)
        let data = encoder.finish()

        #expect(data.count == 88)  // 89 structure size, but encoding may differ
        #expect(data[0...1] == Data([0x59, 0x00]))  // Structure size 89
    }

    @Test func encodeCloseResponse() {
        let encoder = SMB2Encoder()
        var response = SMB2CloseResponse()
        response.flags = 0x01
        response.creationTime = 0x12345678
        response.fileAttributes = 0x10
        encoder.encodeCloseResponse(response)
        let data = encoder.finish()

        #expect(data.count == 60)
        #expect(data[0...1] == Data([0x3C, 0x00]))  // Structure size 60
    }

    @Test func encodeReadResponse() {
        let encoder = SMB2Encoder()
        let testData = Data([0x01, 0x02, 0x03, 0x04, 0x05])
        let response = SMB2ReadResponse(data: testData)
        encoder.encodeReadResponse(response)
        let data = encoder.finish()

        #expect(data[0...1] == Data([0x11, 0x00]))  // Structure size 17
        // Data length should be 5
        let dataLength = UInt32(data[4]) | (UInt32(data[5]) << 8) | (UInt32(data[6]) << 16) | (UInt32(data[7]) << 24)
        #expect(dataLength == 5)
    }

    @Test func encodeWriteResponse() {
        let encoder = SMB2Encoder()
        let response = SMB2WriteResponse(count: 1024)
        encoder.encodeWriteResponse(response)
        let data = encoder.finish()

        #expect(data[0...1] == Data([0x11, 0x00]))  // Structure size 17
        // Count should be 1024
        let count = UInt32(data[4]) | (UInt32(data[5]) << 8) | (UInt32(data[6]) << 16) | (UInt32(data[7]) << 24)
        #expect(count == 1024)
    }

    @Test func encodeFlushResponse() {
        let encoder = SMB2Encoder()
        let response = SMB2FlushResponse()
        encoder.encodeFlushResponse(response)
        let data = encoder.finish()

        #expect(data.count == 4)
        #expect(data[0...1] == Data([0x04, 0x00]))
    }

    @Test func encodeLockResponse() {
        let encoder = SMB2Encoder()
        let response = SMB2LockResponse()
        encoder.encodeLockResponse(response)
        let data = encoder.finish()

        #expect(data.count == 4)
        #expect(data[0...1] == Data([0x04, 0x00]))
    }

    @Test func encodeEchoResponse() {
        let encoder = SMB2Encoder()
        let response = SMB2EchoResponse()
        encoder.encodeEchoResponse(response)
        let data = encoder.finish()

        #expect(data.count == 4)
        #expect(data[0...1] == Data([0x04, 0x00]))
    }

    @Test func encodeQueryDirectoryResponse() {
        let encoder = SMB2Encoder()
        let outputBuffer = Data([0x01, 0x02, 0x03, 0x04])
        let response = SMB2QueryDirectoryResponse(outputBuffer: outputBuffer)
        encoder.encodeQueryDirectoryResponse(response)
        let data = encoder.finish()

        #expect(data[0...1] == Data([0x09, 0x00]))  // Structure size 9
    }

    @Test func encodeQueryInfoResponse() {
        let encoder = SMB2Encoder()
        let outputBuffer = Data([0xAA, 0xBB, 0xCC])
        let response = SMB2QueryInfoResponse(outputBuffer: outputBuffer)
        encoder.encodeQueryInfoResponse(response)
        let data = encoder.finish()

        #expect(data[0...1] == Data([0x09, 0x00]))  // Structure size 9
    }

    @Test func encodeSetInfoResponse() {
        let encoder = SMB2Encoder()
        let response = SMB2SetInfoResponse()
        encoder.encodeSetInfoResponse(response)
        let data = encoder.finish()

        #expect(data.count == 2)
        #expect(data[0...1] == Data([0x02, 0x00]))
    }

    @Test func encodeIoctlResponse() {
        let encoder = SMB2Encoder()
        let response = SMB2IoctlResponse(
            ctlCode: 0x0011C017,
            fileId: SMB2FileId(persistent: 0x1234, volatile: 0x5678),
            outputBuffer: Data([0x01, 0x02])
        )
        encoder.encodeIoctlResponse(response)
        let data = encoder.finish()

        #expect(data[0...1] == Data([0x31, 0x00]))  // Structure size 49
    }

    @Test func encodeErrorResponse() {
        let encoder = SMB2Encoder()
        var response = SMB2ErrorResponse()
        response.errorContextCount = 1
        response.byteCount = 4
        response.errorData = Data([0x01, 0x02, 0x03, 0x04])
        encoder.encodeErrorResponse(response)
        let data = encoder.finish()

        #expect(data[0...1] == Data([0x09, 0x00]))  // Structure size 9
        #expect(data[2] == 1)  // Error context count
    }

    @Test func encodeOplockBreakResponse() {
        let encoder = SMB2Encoder()
        let response = SMB2OplockBreak(
            oplockLevel: SMB2OplockLevel.levelII.rawValue,
            fileId: SMB2FileId(persistent: 0xAAAA, volatile: 0xBBBB)
        )
        encoder.encodeOplockBreakResponse(response)
        let data = encoder.finish()

        #expect(data[0...1] == Data([0x18, 0x00]))  // Structure size 24
        #expect(data[2] == 0x01)  // Level II
    }

    @Test func encodeOplockBreakNotification() {
        let encoder = SMB2Encoder()
        let notification = SMB2OplockBreak(
            oplockLevel: .none,
            fileId: SMB2FileId(persistent: 0x1111, volatile: 0x2222)
        )
        encoder.encodeOplockBreakNotification(notification)
        let data = encoder.finish()

        // Should be same as response
        #expect(data[0...1] == Data([0x18, 0x00]))
    }

    @Test func encodeChangeNotifyResponse() {
        let encoder = SMB2Encoder()
        let outputBuffer = Data([0x01, 0x02, 0x03])
        let response = SMB2ChangeNotifyResponse(outputBuffer: outputBuffer)
        encoder.encodeChangeNotifyResponse(response)
        let data = encoder.finish()

        #expect(data[0...1] == Data([0x09, 0x00]))  // Structure size 9
    }

    @Test func encodeFileNotifyInformationArray() {
        let encoder = SMB2Encoder()
        let notifications = [
            FileNotifyInformation(action: .added, fileName: "file1.txt"),
            FileNotifyInformation(action: .modified, fileName: "file2.txt")
        ]
        let data = encoder.encodeFileNotifyInformationArray(notifications)

        #expect(data.count > 0)
        // First entry should have non-zero NextEntryOffset
        let nextOffset = UInt32(data[0]) | (UInt32(data[1]) << 8) | (UInt32(data[2]) << 16) | (UInt32(data[3]) << 24)
        #expect(nextOffset > 0)
    }

    @Test func encodeFileNotifyInformationArraySingleEntry() {
        let encoder = SMB2Encoder()
        let notifications = [
            FileNotifyInformation(action: .removed, fileName: "deleted.txt")
        ]
        let data = encoder.encodeFileNotifyInformationArray(notifications)

        #expect(data.count > 0)
        // Single entry should have NextEntryOffset = 0
        let nextOffset = UInt32(data[0]) | (UInt32(data[1]) << 8) | (UInt32(data[2]) << 16) | (UInt32(data[3]) << 24)
        #expect(nextOffset == 0)
    }

    // MARK: - File Info Encoding Tests

    @Test func encodeFileBasicInfo() {
        let encoder = SMB2Encoder()
        encoder.encodeFileBasicInfo(
            creationTime: 0x01D12345,
            lastAccessTime: 0x01D12346,
            lastWriteTime: 0x01D12347,
            changeTime: 0x01D12348,
            fileAttributes: 0x80
        )
        let data = encoder.finish()

        #expect(data.count == 40)  // 4 * 8 + 4 + 4 = 40
    }

    @Test func encodeFileStandardInfo() {
        let encoder = SMB2Encoder()
        encoder.encodeFileStandardInfo(
            allocationSize: 4096,
            endOfFile: 1024,
            numberOfLinks: 1,
            deletePending: false,
            isDirectory: true
        )
        let data = encoder.finish()

        #expect(data.count == 24)  // 8 + 8 + 4 + 1 + 1 + 2 = 24
    }

    @Test func encodeFileNetworkOpenInfo() {
        let encoder = SMB2Encoder()
        encoder.encodeFileNetworkOpenInfo(
            creationTime: 0x01D12345,
            lastAccessTime: 0x01D12346,
            lastWriteTime: 0x01D12347,
            changeTime: 0x01D12348,
            allocationSize: 8192,
            endOfFile: 2048,
            fileAttributes: 0x10
        )
        let data = encoder.finish()

        #expect(data.count == 56)  // 6 * 8 + 4 + 4 = 56
    }

    @Test func encodeFileAllInfo() {
        let encoder = SMB2Encoder()
        encoder.encodeFileAllInfo(
            creationTime: 0x01D12345,
            lastAccessTime: 0x01D12346,
            lastWriteTime: 0x01D12347,
            changeTime: 0x01D12348,
            fileAttributes: 0x80,
            allocationSize: 4096,
            endOfFile: 1024,
            numberOfLinks: 1,
            deletePending: false,
            isDirectory: false,
            fileId: 12345,
            eaSize: 0,
            accessFlags: 0x001F01FF,
            currentByteOffset: 0,
            mode: 0,
            alignmentRequirement: 0,
            fileName: "test.txt"
        )
        let data = encoder.finish()

        #expect(data.count > 0)
    }

    // MARK: - Filesystem Info Encoding Tests

    @Test func encodeFSSizeInfo() {
        let encoder = SMB2Encoder()
        encoder.encodeFSSizeInfo(
            totalAllocationUnits: 1000000,
            availableAllocationUnits: 500000,
            sectorsPerAllocationUnit: 8,
            bytesPerSector: 512
        )
        let data = encoder.finish()

        #expect(data.count == 24)  // 8 + 8 + 4 + 4 = 24
    }

    @Test func encodeFSAttributeInfo() {
        let encoder = SMB2Encoder()
        encoder.encodeFSAttributeInfo(
            fileSystemAttributes: 0x03,
            maximumComponentNameLength: 255,
            fileSystemName: "NTFS"
        )
        let data = encoder.finish()

        #expect(data.count > 0)
    }

    @Test func encodeFSVolumeInfo() {
        let encoder = SMB2Encoder()
        encoder.encodeFSVolumeInfo(
            volumeCreationTime: 0x01D12345,
            volumeSerialNumber: 0x12345678,
            supportsObjects: true,
            volumeLabel: "MyVolume"
        )
        let data = encoder.finish()

        #expect(data.count > 0)
        // Check supportsObjects byte
        #expect(data[16] == 1)
    }

    @Test func encodeFSDeviceInfo() {
        let encoder = SMB2Encoder()
        encoder.encodeFSDeviceInfo(
            deviceType: 7,  // FILE_DEVICE_DISK
            characteristics: 0x20  // FILE_CHARACTERISTIC_REMOVABLE_MEDIA
        )
        let data = encoder.finish()

        #expect(data.count == 8)
    }

    // MARK: - Stream Information Encoding Tests

    @Test func encodeFileStreamInfo() {
        let encoder = SMB2Encoder()
        encoder.encodeFileStreamInfo(streams: [
            (name: "::$DATA", size: 1024, allocationSize: 4096),
            (name: ":AFP_Resource:$DATA", size: 512, allocationSize: 1024)
        ])
        let data = encoder.finish()

        #expect(data.count > 0)
    }

    @Test func encodeFileStreamInfoSingleStream() {
        let encoder = SMB2Encoder()
        encoder.encodeFileStreamInfo(streams: [
            (name: "::$DATA", size: 1024, allocationSize: 4096)
        ])
        let data = encoder.finish()

        #expect(data.count > 0)
        // Single entry should have NextEntryOffset = 0
        let nextOffset = UInt32(data[0]) | (UInt32(data[1]) << 8) | (UInt32(data[2]) << 16) | (UInt32(data[3]) << 24)
        #expect(nextOffset == 0)
    }

    // MARK: - Directory Entry Encoding Tests

    @Test func encodeFileBothDirInfo() {
        let encoder = SMB2Encoder()
        encoder.encodeFileBothDirInfo(
            nextEntryOffset: 0,
            fileIndex: 1,
            creationTime: 0x01D12345,
            lastAccessTime: 0x01D12346,
            lastWriteTime: 0x01D12347,
            changeTime: 0x01D12348,
            endOfFile: 1024,
            allocationSize: 4096,
            fileAttributes: 0x80,
            eaSize: 0,
            fileId: 12345,
            fileName: "test.txt"
        )
        let data = encoder.finish()

        #expect(data.count > 0)
    }

    @Test func encodeFileBothDirInfoAAPLEnabled() {
        let encoder = SMB2Encoder()
        let finderInfo = Data([0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08])
        encoder.encodeFileBothDirInfo(
            nextEntryOffset: 0,
            fileIndex: 1,
            creationTime: 0x01D12345,
            lastAccessTime: 0x01D12346,
            lastWriteTime: 0x01D12347,
            changeTime: 0x01D12348,
            endOfFile: 1024,
            allocationSize: 4096,
            fileAttributes: 0x80,
            eaSize: 0,
            fileId: 12345,
            fileName: "test.txt",
            aaplEnabled: true,
            resourceForkSize: 512,
            finderInfo: finderInfo,
            unixMode: 0o755,
            maxAccess: 0x001F01FF
        )
        let data = encoder.finish()

        #expect(data.count > 0)
    }

    @Test func encodeFileBothDirInfoAAPLNoFinderInfo() {
        let encoder = SMB2Encoder()
        encoder.encodeFileBothDirInfo(
            nextEntryOffset: 0,
            fileIndex: 1,
            creationTime: 0,
            lastAccessTime: 0,
            lastWriteTime: 0,
            changeTime: 0,
            endOfFile: 0,
            allocationSize: 0,
            fileAttributes: 0x10,
            eaSize: 0,
            fileId: 0,
            fileName: "folder",
            aaplEnabled: true,
            resourceForkSize: 0,
            finderInfo: nil,  // No FinderInfo
            unixMode: 0o755,
            maxAccess: 0x001F01FF
        )
        let data = encoder.finish()

        #expect(data.count > 0)
    }

    // MARK: - CREATE Context Encoding Tests

    @Test func encodeCreateContext() {
        let encoder = SMB2Encoder()
        var context = SMB2CreateContext()
        context.name = "TEST"
        context.data = Data([0x01, 0x02, 0x03, 0x04])
        context.next = 0
        encoder.encodeCreateContext(context)
        let data = encoder.finish()

        #expect(data.count > 0)
    }

    @Test func encodeCreateContextEmptyData() {
        let encoder = SMB2Encoder()
        var context = SMB2CreateContext()
        context.name = "AAPL"
        context.data = Data()  // Empty
        encoder.encodeCreateContext(context)
        let data = encoder.finish()

        #expect(data.count > 0)
    }

    @Test func encodeAAPLServerQueryResponse() {
        let encoder = SMB2Encoder()
        let response = AAPLServerQueryResponse(
            replyBitmap: [.serverCaps, .volumeCaps, .modelInfo],
            serverCapabilities: [.supportsReadDirAttr, .unixBased],
            volumeCapabilities: [.caseSensitive],
            modelString: "MacPro"
        )
        let data = encoder.encodeAAPLServerQueryResponse(response)

        #expect(data.count > 0)
        // Check command (1)
        let command = UInt32(data[0]) | (UInt32(data[1]) << 8) | (UInt32(data[2]) << 16) | (UInt32(data[3]) << 24)
        #expect(command == 1)
    }

    @Test func encodeAAPLServerQueryResponseServerCapsOnly() {
        let encoder = SMB2Encoder()
        let response = AAPLServerQueryResponse(
            replyBitmap: [.serverCaps],
            serverCapabilities: [.supportsReadDirAttr],
            volumeCapabilities: nil,
            modelString: nil
        )
        let data = encoder.encodeAAPLServerQueryResponse(response)

        #expect(data.count > 0)
    }

    @Test func encodeAAPLServerQueryResponseVolumeCapsOnly() {
        let encoder = SMB2Encoder()
        let response = AAPLServerQueryResponse(
            replyBitmap: [.volumeCaps],
            serverCapabilities: nil,
            volumeCapabilities: [.fullSync],
            modelString: nil
        )
        let data = encoder.encodeAAPLServerQueryResponse(response)

        #expect(data.count > 0)
    }

    @Test func encodeAAPLServerQueryResponseEmpty() {
        let encoder = SMB2Encoder()
        let response = AAPLServerQueryResponse(
            replyBitmap: [],
            serverCapabilities: nil,
            volumeCapabilities: nil,
            modelString: nil
        )
        let data = encoder.encodeAAPLServerQueryResponse(response)

        // Should have at least command + reserved + bitmap
        #expect(data.count >= 16)
    }

    // MARK: - Additional Encoder Tests for Coverage

    @Test func encodeFileBothDirInfoAAPLWithShortFinderInfo() {
        // Test AAPL mode when FinderInfo is less than 8 bytes
        let encoder = SMB2Encoder()
        let shortFinderInfo = Data([0x01, 0x02, 0x03, 0x04])  // Only 4 bytes
        encoder.encodeFileBothDirInfo(
            nextEntryOffset: 0,
            fileIndex: 1,
            creationTime: 0,
            lastAccessTime: 0,
            lastWriteTime: 0,
            changeTime: 0,
            endOfFile: 0,
            allocationSize: 0,
            fileAttributes: 0x80,
            eaSize: 0,
            fileId: 0,
            fileName: "test.txt",
            aaplEnabled: true,
            resourceForkSize: 0,
            finderInfo: shortFinderInfo,  // Less than 8 bytes
            unixMode: 0o644,
            maxAccess: 0x001F01FF
        )
        let data = encoder.finish()

        #expect(data.count > 0)
    }

    @Test func encodeFileBothDirInfoAAPLWithExactFinderInfo() {
        // Test AAPL mode when FinderInfo is exactly 8 bytes
        let encoder = SMB2Encoder()
        let exactFinderInfo = Data([0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08])
        encoder.encodeFileBothDirInfo(
            nextEntryOffset: 100,
            fileIndex: 2,
            creationTime: 0x01D12345,
            lastAccessTime: 0x01D12346,
            lastWriteTime: 0x01D12347,
            changeTime: 0x01D12348,
            endOfFile: 2048,
            allocationSize: 4096,
            fileAttributes: 0x20,
            eaSize: 0,
            fileId: 99999,
            fileName: "document.pdf",
            aaplEnabled: true,
            resourceForkSize: 1024,
            finderInfo: exactFinderInfo,
            unixMode: 0o755,
            maxAccess: 0x001F01FF
        )
        let data = encoder.finish()

        #expect(data.count > 0)
    }

    @Test func encodeFileBothDirInfoAAPLWithLargeFinderInfo() {
        // Test AAPL mode when FinderInfo is more than 8 bytes (only first 8 used)
        let encoder = SMB2Encoder()
        let largeFinderInfo = Data([0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0A, 0x0B, 0x0C])
        encoder.encodeFileBothDirInfo(
            nextEntryOffset: 0,
            fileIndex: 1,
            creationTime: 0,
            lastAccessTime: 0,
            lastWriteTime: 0,
            changeTime: 0,
            endOfFile: 0,
            allocationSize: 0,
            fileAttributes: 0x10,
            eaSize: 0,
            fileId: 0,
            fileName: "folder",
            aaplEnabled: true,
            resourceForkSize: 0,
            finderInfo: largeFinderInfo,  // More than 8 bytes
            unixMode: 0o755,
            maxAccess: 0x001F01FF
        )
        let data = encoder.finish()

        #expect(data.count > 0)
    }

    @Test func encodeFileStreamInfoThreeStreams() {
        // Test with three streams to ensure proper chaining
        let encoder = SMB2Encoder()
        encoder.encodeFileStreamInfo(streams: [
            (name: "::$DATA", size: 1024, allocationSize: 4096),
            (name: ":AFP_Resource:$DATA", size: 512, allocationSize: 1024),
            (name: ":com.apple.FinderInfo:$DATA", size: 32, allocationSize: 32)
        ])
        let data = encoder.finish()

        #expect(data.count > 0)
        // First entry should have non-zero NextEntryOffset
        let firstNextOffset = UInt32(data[0]) | (UInt32(data[1]) << 8) | (UInt32(data[2]) << 16) | (UInt32(data[3]) << 24)
        #expect(firstNextOffset > 0)
    }

    @Test func encodeFileStreamInfoEmptyStreams() {
        let encoder = SMB2Encoder()
        encoder.encodeFileStreamInfo(streams: [])
        let data = encoder.finish()

        #expect(data.isEmpty)
    }

    @Test func encodeFileNotifyInformationArrayEmpty() {
        let encoder = SMB2Encoder()
        let notifications: [FileNotifyInformation] = []
        let data = encoder.encodeFileNotifyInformationArray(notifications)

        #expect(data.isEmpty)
    }

    @Test func encodeFileNotifyInformationArrayThreeEntries() {
        let encoder = SMB2Encoder()
        let notifications = [
            FileNotifyInformation(action: .added, fileName: "new.txt"),
            FileNotifyInformation(action: .modified, fileName: "changed.doc"),
            FileNotifyInformation(action: .removed, fileName: "deleted.pdf")
        ]
        let data = encoder.encodeFileNotifyInformationArray(notifications)

        #expect(data.count > 0)
        // First entry should have non-zero NextEntryOffset
        let firstNextOffset = UInt32(data[0]) | (UInt32(data[1]) << 8) | (UInt32(data[2]) << 16) | (UInt32(data[3]) << 24)
        #expect(firstNextOffset > 0)
    }

    @Test func encodeCreateContextWithEmptyName() {
        let encoder = SMB2Encoder()
        var context = SMB2CreateContext()
        context.name = ""  // Empty name
        context.data = Data([0x01, 0x02])
        context.next = 0
        encoder.encodeCreateContext(context)
        let data = encoder.finish()

        #expect(data.count > 0)
    }

    @Test func encodeCreateContextWithNameAndData() {
        let encoder = SMB2Encoder()
        var context = SMB2CreateContext()
        context.name = "MxAc"  // Query maximal access
        context.data = Data([0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08])
        context.next = 0
        encoder.encodeCreateContext(context)
        let data = encoder.finish()

        #expect(data.count > 0)
    }

    @Test func padToVariousAlignments() {
        // Test padding to 8-byte alignment
        let encoder1 = SMB2Encoder()
        encoder1.writeUInt8(0x01)  // 1 byte
        encoder1.pad(to: 8)
        let data1 = encoder1.finish()
        #expect(data1.count == 8)

        // Test padding to 2-byte alignment when already at odd position
        let encoder2 = SMB2Encoder()
        encoder2.writeUInt8(0x01)  // 1 byte
        encoder2.pad(to: 2)
        let data2 = encoder2.finish()
        #expect(data2.count == 2)

        // Test padding when already aligned to 1 (should not add padding)
        let encoder3 = SMB2Encoder()
        encoder3.writeUInt8(0x01)
        encoder3.pad(to: 1)
        let data3 = encoder3.finish()
        #expect(data3.count == 1)
    }

    @Test func patchUInt32AtEndOfBuffer() {
        let encoder = SMB2Encoder()
        encoder.writeUInt32(0)  // Placeholder
        encoder.patchUInt32(at: 0, value: 0xDEADBEEF)
        let data = encoder.finish()
        #expect(data == Data([0xEF, 0xBE, 0xAD, 0xDE]))
    }

    @Test func encodeOplockBreakWithNoneLevel() {
        let encoder = SMB2Encoder()
        let response = SMB2OplockBreak(
            oplockLevel: SMB2OplockLevel.none.rawValue,
            fileId: SMB2FileId(persistent: 0x1234, volatile: 0x5678)
        )
        encoder.encodeOplockBreakResponse(response)
        let data = encoder.finish()

        #expect(data[0...1] == Data([0x18, 0x00]))  // Structure size 24
        #expect(data[2] == 0x00)  // None level
    }

    @Test func encodeAAPLServerQueryResponseModelInfoOnly() {
        let encoder = SMB2Encoder()
        let response = AAPLServerQueryResponse(
            replyBitmap: [.modelInfo],
            serverCapabilities: nil,
            volumeCapabilities: nil,
            modelString: "iMac"
        )
        let data = encoder.encodeAAPLServerQueryResponse(response)

        #expect(data.count > 0)
    }

    @Test func encodeFSVolumeInfoNotSupportsObjects() {
        let encoder = SMB2Encoder()
        encoder.encodeFSVolumeInfo(
            volumeCreationTime: 0x01D12345,
            volumeSerialNumber: 0xABCD1234,
            supportsObjects: false,
            volumeLabel: "TestVol"
        )
        let data = encoder.finish()

        #expect(data.count > 0)
        // Check supportsObjects byte is 0
        #expect(data[16] == 0)
    }

    @Test func encodeFileStandardInfoDeletePendingTrue() {
        let encoder = SMB2Encoder()
        encoder.encodeFileStandardInfo(
            allocationSize: 4096,
            endOfFile: 1024,
            numberOfLinks: 1,
            deletePending: true,  // Test true path
            isDirectory: false
        )
        let data = encoder.finish()

        #expect(data.count == 24)
        // deletePending is at offset 20
        #expect(data[20] == 1)
    }

    @Test func encodeFileAllInfoWithDeletePendingAndDirectory() {
        let encoder = SMB2Encoder()
        encoder.encodeFileAllInfo(
            creationTime: 0x01D12345,
            lastAccessTime: 0x01D12346,
            lastWriteTime: 0x01D12347,
            changeTime: 0x01D12348,
            fileAttributes: 0x10,
            allocationSize: 0,
            endOfFile: 0,
            numberOfLinks: 1,
            deletePending: true,
            isDirectory: true,
            fileId: 12345,
            eaSize: 0,
            accessFlags: 0x001F01FF,
            currentByteOffset: 0,
            mode: 0,
            alignmentRequirement: 0,
            fileName: "MyDirectory"
        )
        let data = encoder.finish()

        #expect(data.count > 0)
    }

    @Test func writeUTF16LEWithUnicodeCharacters() {
        let encoder = SMB2Encoder()
        encoder.writeUTF16LE("Hello\u{00E9}")  // e with acute accent
        let data = encoder.finish()
        // "Hello" is 5 UTF-16 code units, "\u{00E9}" is 1
        #expect(data.count == 12)  // 6 * 2 bytes
    }

    @Test func countPropertyAfterOperations() {
        let encoder = SMB2Encoder()
        #expect(encoder.count == 0)
        encoder.writeUInt32(0x12345678)
        #expect(encoder.count == 4)
        encoder.writeUInt64(0)
        #expect(encoder.count == 12)
        encoder.reset()
        #expect(encoder.count == 0)
    }
}
