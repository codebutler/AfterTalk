// AFPBinaryDecoderTests.swift
// AfterTalk Tests
//
// Comprehensive tests for AFP binary decoding functionality

import Foundation
import Testing

@testable import AFPProtocol
@testable import ClassicMacFormats
@testable import Utilities

@Suite("AFP Binary Decoder Tests")
struct AFPBinaryDecoderTests {

    // MARK: - Pascal String Decoding Tests

    @Suite("Pascal String Decoding")
    struct PascalStringTests {

        @Test("Decode empty data returns nil")
        func decodeEmptyData() {
            let result = AFPBinaryDecoder.decodePascalString(Data())
            #expect(result == nil)
        }

        @Test("Decode zero-length string")
        func decodeZeroLengthString() {
            let data = Data([0x00])
            let result = AFPBinaryDecoder.decodePascalString(data)
            #expect(result == "")
        }

        @Test("Decode simple ASCII string")
        func decodeSimpleString() {
            // Length byte (5) + "Hello" in ASCII/MacRoman
            let data = Data([0x05, 0x48, 0x65, 0x6C, 0x6C, 0x6F])
            let result = AFPBinaryDecoder.decodePascalString(data)
            #expect(result == "Hello")
        }

        @Test("Decode max length string (255 chars)")
        func decodeMaxLengthString() {
            var data = Data([0xFF])  // Length = 255
            data.append(contentsOf: [UInt8](repeating: 0x41, count: 255))  // 255 'A's
            let result = AFPBinaryDecoder.decodePascalString(data)
            #expect(result == String(repeating: "A", count: 255))
        }

        @Test("Decode truncated string returns nil")
        func decodeTruncatedString() {
            // Says length is 10 but only has 3 bytes of data
            let data = Data([0x0A, 0x48, 0x65, 0x6C])
            let result = AFPBinaryDecoder.decodePascalString(data)
            #expect(result == nil)
        }

        @Test("Decode string with extra data ignores trailing bytes")
        func decodeStringWithExtraData() {
            // Length 3 for "ABC" + extra bytes that should be ignored
            let data = Data([0x03, 0x41, 0x42, 0x43, 0xFF, 0xFF])
            let result = AFPBinaryDecoder.decodePascalString(data)
            #expect(result == "ABC")
        }

        @Test("Decode MacRoman special characters")
        func decodeMacRomanSpecialChars() {
            // MacRoman: 0x8A = bullet point (MacRoman) -> some character
            // 0xA5 = bullet, let's use valid MacRoman
            let data = Data([0x03, 0x41, 0xA5, 0x42])  // "A" + bullet + "B"
            let result = AFPBinaryDecoder.decodePascalString(data)
            #expect(result != nil)
            #expect(result?.count == 3)
        }

        @Test("Decode single character string")
        func decodeSingleChar() {
            let data = Data([0x01, 0x58])  // "X"
            let result = AFPBinaryDecoder.decodePascalString(data)
            #expect(result == "X")
        }

        @Test("Decode with Data slice (non-zero startIndex)")
        func decodeDataSlice() {
            let fullData = Data([0xFF, 0xFF, 0x03, 0x41, 0x42, 0x43, 0xFF])
            let slice = fullData[2..<6]  // Slice containing length + "ABC"
            let result = AFPBinaryDecoder.decodePascalString(slice)
            #expect(result == "ABC")
        }
    }

    // MARK: - UInt16 Decoding Tests

    @Suite("UInt16 Decoding")
    struct UInt16DecodingTests {

        @Test("Decode zero")
        func decodeZero() {
            let data = Data([0x00, 0x00])
            let result = AFPBinaryDecoder.decodeUInt16(data)
            #expect(result == 0)
        }

        @Test("Decode max value")
        func decodeMaxValue() {
            let data = Data([0xFF, 0xFF])
            let result = AFPBinaryDecoder.decodeUInt16(data)
            #expect(result == 65535)
        }

        @Test("Decode big-endian byte order")
        func decodeBigEndian() {
            let data = Data([0x12, 0x34])
            let result = AFPBinaryDecoder.decodeUInt16(data)
            #expect(result == 0x1234)
        }

        @Test("Decode with offset")
        func decodeWithOffset() {
            let data = Data([0xFF, 0xFF, 0x12, 0x34, 0xFF, 0xFF])
            let result = AFPBinaryDecoder.decodeUInt16(data, at: 2)
            #expect(result == 0x1234)
        }

        @Test("Decode empty data returns nil")
        func decodeEmptyData() {
            let data = Data()
            let result = AFPBinaryDecoder.decodeUInt16(data)
            #expect(result == nil)
        }

        @Test("Decode single byte returns nil")
        func decodeSingleByte() {
            let data = Data([0x12])
            let result = AFPBinaryDecoder.decodeUInt16(data)
            #expect(result == nil)
        }

        @Test("Decode with offset beyond data returns nil")
        func decodeOffsetBeyondData() {
            let data = Data([0x12, 0x34])
            let result = AFPBinaryDecoder.decodeUInt16(data, at: 1)
            #expect(result == nil)
        }

        @Test("Decode with offset at exact boundary")
        func decodeOffsetAtBoundary() {
            let data = Data([0xFF, 0x12, 0x34])
            let result = AFPBinaryDecoder.decodeUInt16(data, at: 1)
            #expect(result == 0x1234)
        }

        @Test("Decode value 256 (0x0100)")
        func decodeValue256() {
            let data = Data([0x01, 0x00])
            let result = AFPBinaryDecoder.decodeUInt16(data)
            #expect(result == 256)
        }
    }

    // MARK: - UInt32 Decoding Tests

    @Suite("UInt32 Decoding")
    struct UInt32DecodingTests {

        @Test("Decode zero")
        func decodeZero() {
            let data = Data([0x00, 0x00, 0x00, 0x00])
            let result = AFPBinaryDecoder.decodeUInt32(data)
            #expect(result == 0)
        }

        @Test("Decode max value")
        func decodeMaxValue() {
            let data = Data([0xFF, 0xFF, 0xFF, 0xFF])
            let result = AFPBinaryDecoder.decodeUInt32(data)
            #expect(result == 4294967295)
        }

        @Test("Decode big-endian byte order")
        func decodeBigEndian() {
            let data = Data([0x12, 0x34, 0x56, 0x78])
            let result = AFPBinaryDecoder.decodeUInt32(data)
            #expect(result == 0x12345678)
        }

        @Test("Decode with offset")
        func decodeWithOffset() {
            let data = Data([0xFF, 0xFF, 0x12, 0x34, 0x56, 0x78, 0xFF])
            let result = AFPBinaryDecoder.decodeUInt32(data, at: 2)
            #expect(result == 0x12345678)
        }

        @Test("Decode empty data returns nil")
        func decodeEmptyData() {
            let data = Data()
            let result = AFPBinaryDecoder.decodeUInt32(data)
            #expect(result == nil)
        }

        @Test("Decode insufficient data returns nil")
        func decodeInsufficientData() {
            let data = Data([0x12, 0x34, 0x56])  // Only 3 bytes
            let result = AFPBinaryDecoder.decodeUInt32(data)
            #expect(result == nil)
        }

        @Test("Decode with offset beyond data returns nil")
        func decodeOffsetBeyondData() {
            let data = Data([0x12, 0x34, 0x56, 0x78])
            let result = AFPBinaryDecoder.decodeUInt32(data, at: 1)
            #expect(result == nil)
        }

        @Test("Decode high byte only")
        func decodeHighByteOnly() {
            let data = Data([0x80, 0x00, 0x00, 0x00])
            let result = AFPBinaryDecoder.decodeUInt32(data)
            #expect(result == 0x80000000)
        }
    }

    // MARK: - Int32 Decoding Tests

    @Suite("Int32 Decoding")
    struct Int32DecodingTests {

        @Test("Decode zero")
        func decodeZero() {
            let data = Data([0x00, 0x00, 0x00, 0x00])
            let result = AFPBinaryDecoder.decodeInt32(data)
            #expect(result == 0)
        }

        @Test("Decode positive value")
        func decodePositive() {
            let data = Data([0x00, 0x00, 0x00, 0x01])
            let result = AFPBinaryDecoder.decodeInt32(data)
            #expect(result == 1)
        }

        @Test("Decode negative one")
        func decodeNegativeOne() {
            let data = Data([0xFF, 0xFF, 0xFF, 0xFF])
            let result = AFPBinaryDecoder.decodeInt32(data)
            #expect(result == -1)
        }

        @Test("Decode max positive value")
        func decodeMaxPositive() {
            let data = Data([0x7F, 0xFF, 0xFF, 0xFF])
            let result = AFPBinaryDecoder.decodeInt32(data)
            #expect(result == Int32.max)
        }

        @Test("Decode min negative value")
        func decodeMinNegative() {
            let data = Data([0x80, 0x00, 0x00, 0x00])
            let result = AFPBinaryDecoder.decodeInt32(data)
            #expect(result == Int32.min)
        }

        @Test("Decode arbitrary negative value")
        func decodeArbitraryNegative() {
            // -1000 = 0xFFFFFC18
            let data = Data([0xFF, 0xFF, 0xFC, 0x18])
            let result = AFPBinaryDecoder.decodeInt32(data)
            #expect(result == -1000)
        }

        @Test("Decode with offset")
        func decodeWithOffset() {
            let data = Data([0x00, 0x00, 0xFF, 0xFF, 0xFF, 0xFF])
            let result = AFPBinaryDecoder.decodeInt32(data, at: 2)
            #expect(result == -1)
        }

        @Test("Decode empty data returns nil")
        func decodeEmptyData() {
            let data = Data()
            let result = AFPBinaryDecoder.decodeInt32(data)
            #expect(result == nil)
        }
    }

    // MARK: - Server Params Parsing Tests

    @Suite("Server Params Parsing")
    struct ServerParamsTests {

        @Test("Parse server params with no volumes")
        func parseNoVolumes() throws {
            // AFP timestamp (4 bytes) + volume count (1 byte)
            // Timestamp = 0 (AFP epoch = 2000-01-01)
            let data = Data([0x00, 0x00, 0x00, 0x00, 0x00])
            let result = try AFPBinaryDecoder.parseServerParams(data)

            #expect(result.volumes.isEmpty)
            // Check that serverTime is around AFP epoch
            let afpEpoch = Date(timeIntervalSince1970: 946_684_800)
            #expect(abs(result.serverTime.timeIntervalSince(afpEpoch)) < 1)
        }

        @Test("Parse server params with single volume")
        func parseSingleVolume() throws {
            var data = Data()
            // AFP timestamp = 0
            data.append(contentsOf: [0x00, 0x00, 0x00, 0x00])
            // Volume count = 1
            data.append(0x01)
            // Volume 1: flags (no password), name "Test"
            data.append(0x00)  // Flags
            data.append(0x04)  // Name length
            data.append(contentsOf: [0x54, 0x65, 0x73, 0x74])  // "Test"

            let result = try AFPBinaryDecoder.parseServerParams(data)

            #expect(result.volumes.count == 1)
            #expect(result.volumes[0].name == "Test")
            #expect(result.volumes[0].hasPassword == false)
        }

        @Test("Parse server params with password-protected volume")
        func parsePasswordProtectedVolume() throws {
            var data = Data()
            data.append(contentsOf: [0x00, 0x00, 0x00, 0x00])  // Timestamp
            data.append(0x01)  // Volume count
            data.append(0x80)  // Flags: bit 7 (0x80) = HasPassword per Inside AppleTalk Ch. 13
            data.append(0x06)  // Name length
            data.append(contentsOf: [0x53, 0x65, 0x63, 0x72, 0x65, 0x74])  // "Secret"

            let result = try AFPBinaryDecoder.parseServerParams(data)

            #expect(result.volumes.count == 1)
            #expect(result.volumes[0].name == "Secret")
            #expect(result.volumes[0].hasPassword == true)
        }

        @Test("Parse server params distinguishes HasConfigInfo (bit 0) from HasPassword (bit 7)")
        func parseHasConfigInfoNotPassword() throws {
            // Classic Mac OS Personal File Sharing (e.g. System 7.5) sets bit 0
            // (0x01, HasConfigInfo) on volumes with no password.
            var data = Data()
            data.append(contentsOf: [0x00, 0x00, 0x00, 0x00])  // Timestamp
            data.append(0x02)  // Volume count = 2

            // Volume 1: HasConfigInfo only (0x01) -> no password
            data.append(0x01)
            data.append(0x0C)
            data.append(contentsOf: "Macintosh HD".utf8)

            // Volume 2: HasPassword | HasConfigInfo (0x81) -> has password
            data.append(0x81)
            data.append(0x06)
            data.append(contentsOf: "Locked".utf8)

            let result = try AFPBinaryDecoder.parseServerParams(data)

            #expect(result.volumes.count == 2)
            #expect(result.volumes[0].name == "Macintosh HD")
            #expect(result.volumes[0].hasPassword == false)
            #expect(result.volumes[1].name == "Locked")
            #expect(result.volumes[1].hasPassword == true)
        }

        @Test("Parse server params with multiple volumes")
        func parseMultipleVolumes() throws {
            var data = Data()
            data.append(contentsOf: [0x00, 0x00, 0x00, 0x3C])  // Timestamp = 60 seconds after epoch
            data.append(0x03)  // Volume count = 3

            // Volume 1: "Vol1" no password
            data.append(0x00)
            data.append(0x04)
            data.append(contentsOf: [0x56, 0x6F, 0x6C, 0x31])

            // Volume 2: "Vol2" with password (bit 7 = 0x80)
            data.append(0x80)
            data.append(0x04)
            data.append(contentsOf: [0x56, 0x6F, 0x6C, 0x32])

            // Volume 3: "Data" no password
            data.append(0x00)
            data.append(0x04)
            data.append(contentsOf: [0x44, 0x61, 0x74, 0x61])

            let result = try AFPBinaryDecoder.parseServerParams(data)

            #expect(result.volumes.count == 3)
            #expect(result.volumes[0].name == "Vol1")
            #expect(result.volumes[0].hasPassword == false)
            #expect(result.volumes[1].name == "Vol2")
            #expect(result.volumes[1].hasPassword == true)
            #expect(result.volumes[2].name == "Data")
            #expect(result.volumes[2].hasPassword == false)
        }

        @Test("Parse server params with timestamp in future")
        func parseFutureTimestamp() throws {
            var data = Data()
            // Timestamp = 1 year after epoch (31536000 seconds)
            data.append(contentsOf: [0x01, 0xE1, 0x33, 0x80])  // 31536000 in big-endian
            data.append(0x00)  // No volumes

            let result = try AFPBinaryDecoder.parseServerParams(data)

            let expectedDate = Date(timeIntervalSince1970: 946_684_800 + 31536000)
            #expect(abs(result.serverTime.timeIntervalSince(expectedDate)) < 1)
        }

        @Test("Parse server params throws on truncated data")
        func parseTruncatedData() {
            let data = Data([0x00, 0x00])  // Only 2 bytes, need at least 5
            #expect(throws: (any Error).self) {
                try AFPBinaryDecoder.parseServerParams(data)
            }
        }

        @Test("Parse server params throws on empty data")
        func parseEmptyData() {
            let data = Data()
            #expect(throws: (any Error).self) {
                try AFPBinaryDecoder.parseServerParams(data)
            }
        }
    }

    // MARK: - Open Volume Parsing Tests

    @Suite("Open Volume Parsing")
    struct OpenVolumeTests {

        @Test("Parse volume with ID only")
        func parseVolumeIDOnly() throws {
            var data = Data()
            // Returned bitmap: volumeID (0x0020)
            data.append(contentsOf: [0x00, 0x20])
            // Volume ID
            data.append(contentsOf: [0x00, 0x05])

            let result = try AFPBinaryDecoder.parseOpenVolume(data, bitmap: .volumeID)

            #expect(result.volumeID == 5)
        }

        @Test("Parse volume with attributes")
        func parseVolumeAttributes() throws {
            var data = Data()
            // Returned bitmap: attributes (0x0001)
            data.append(contentsOf: [0x00, 0x01])
            // Attributes: readOnly (0x0001)
            data.append(contentsOf: [0x00, 0x01])

            let result = try AFPBinaryDecoder.parseOpenVolume(data, bitmap: .attributes)

            #expect(result.attributes.contains(.readOnly))
        }

        @Test("Parse volume with bytes free and total")
        func parseBytesInfo() throws {
            var data = Data()
            // Returned bitmap: bytesFree (0x0040) + bytesTotal (0x0080) = 0x00C0
            data.append(contentsOf: [0x00, 0xC0])
            // Bytes free: 1GB (0x40000000)
            data.append(contentsOf: [0x40, 0x00, 0x00, 0x00])
            // Bytes total: 2GB (0x80000000)
            data.append(contentsOf: [0x80, 0x00, 0x00, 0x00])

            let result = try AFPBinaryDecoder.parseOpenVolume(data, bitmap: [.bytesFree, .bytesTotal])

            #expect(result.freeBytes == 0x40000000)
            #expect(result.totalBytes == 0x80000000)
        }

        @Test("Parse volume with name")
        func parseVolumeName() throws {
            var data = Data()
            // Returned bitmap: name (0x0100)
            data.append(contentsOf: [0x01, 0x00])
            // Name offset (relative to params start, which is after bitmap)
            // Offset 0 means immediately after offset field
            data.append(contentsOf: [0x00, 0x00])
            // Name as Pascal string
            data.append(0x08)  // Length
            data.append(contentsOf: [0x4D, 0x79, 0x56, 0x6F, 0x6C, 0x75, 0x6D, 0x65])  // "MyVolume"

            let result = try AFPBinaryDecoder.parseOpenVolume(data, bitmap: .name)

            #expect(result.name == "MyVolume")
        }

        @Test("Parse volume with multiple fields")
        func parseMultipleFields() throws {
            var data = Data()
            // Returned bitmap: attributes + volumeID + bytesFree + name = 0x0161
            data.append(contentsOf: [0x01, 0x61])
            // Attributes (2 bytes)
            data.append(contentsOf: [0x00, 0x04])  // supportsFileIDs
            // Volume ID (2 bytes)
            data.append(contentsOf: [0x00, 0x0A])  // ID = 10
            // Bytes free (4 bytes)
            data.append(contentsOf: [0x00, 0x10, 0x00, 0x00])  // 1MB
            // Name offset (2 bytes)
            data.append(contentsOf: [0x00, 0x00])
            // Name
            data.append(0x04)
            data.append(contentsOf: [0x54, 0x65, 0x73, 0x74])  // "Test"

            let bitmap: VolumeBitmap = [.attributes, .volumeID, .bytesFree, .name]
            let result = try AFPBinaryDecoder.parseOpenVolume(data, bitmap: bitmap)

            #expect(result.attributes.contains(.supportsFileIDs))
            #expect(result.volumeID == 10)
            #expect(result.freeBytes == 0x100000)
            #expect(result.name == "Test")
        }

        @Test("Parse volume with signature")
        func parseVolumeSignature() throws {
            var data = Data()
            // Returned bitmap: signature (0x0002)
            data.append(contentsOf: [0x00, 0x02])
            // Signature
            data.append(contentsOf: [0x12, 0x34])

            let result = try AFPBinaryDecoder.parseOpenVolume(data, bitmap: .signature)

            #expect(result.signature == 0x1234)
        }

        @Test("Parse volume with block size")
        func parseVolumeBlockSize() throws {
            var data = Data()
            // Returned bitmap: blockSize (0x0800)
            data.append(contentsOf: [0x08, 0x00])
            // Block size: 4096
            data.append(contentsOf: [0x00, 0x00, 0x10, 0x00])

            let result = try AFPBinaryDecoder.parseOpenVolume(data, bitmap: .blockSize)

            #expect(result.blockSize == 4096)
        }

        @Test("Parse volume throws on empty data")
        func parseEmptyData() {
            let data = Data()
            #expect(throws: (any Error).self) {
                try AFPBinaryDecoder.parseOpenVolume(data, bitmap: .volumeID)
            }
        }
    }

    // MARK: - Open Fork Parsing Tests

    @Suite("Open Fork Parsing")
    struct OpenForkTests {

        @Test("Parse minimal open fork response")
        func parseMinimalResponse() throws {
            var data = Data()
            // Bitmap (no data fork length requested)
            data.append(contentsOf: [0x00, 0x00])
            // Fork ref num
            data.append(contentsOf: [0x00, 0x01])

            let result = try AFPBinaryDecoder.parseOpenFork(data)

            #expect(result.forkRefNum == 1)
            #expect(result.forkLength == 0)
        }

        @Test("Parse open fork with data length")
        func parseWithDataLength() throws {
            var data = Data()
            // Bitmap: data fork length requested (bit 9 = 0x0200 per AFP file bitmap)
            data.append(contentsOf: [0x02, 0x00])
            // Fork ref num
            data.append(contentsOf: [0x00, 0x05])
            // Data fork length
            data.append(contentsOf: [0x00, 0x01, 0x00, 0x00])  // 65536 bytes

            let result = try AFPBinaryDecoder.parseOpenFork(data)

            #expect(result.forkRefNum == 5)
            #expect(result.forkLength == 65536)
        }

        @Test("Parse open fork with resource fork length and preceding attributes")
        func parseWithResourceLengthAndAttributes() throws {
            var data = Data()
            // Bitmap: attributes (0x0001) + resource fork length (0x0400)
            data.append(contentsOf: [0x04, 0x01])
            // Fork ref num
            data.append(contentsOf: [0x00, 0x07])
            // Attributes (2 bytes)
            data.append(contentsOf: [0x00, 0x00])
            // Resource fork length (4 bytes)
            data.append(contentsOf: [0x00, 0x00, 0x10, 0x00])  // 4096 bytes

            let result = try AFPBinaryDecoder.parseOpenFork(data)

            #expect(result.forkRefNum == 7)
            #expect(result.forkLength == 4096)
        }

        @Test("Parse open fork with max fork ref num")
        func parseMaxForkRefNum() throws {
            var data = Data()
            data.append(contentsOf: [0x00, 0x00])  // Bitmap
            data.append(contentsOf: [0xFF, 0xFF])  // Max fork ref num

            let result = try AFPBinaryDecoder.parseOpenFork(data)

            #expect(result.forkRefNum == 65535)
        }

        @Test("Parse open fork with large file length")
        func parseLargeFileLength() throws {
            var data = Data()
            data.append(contentsOf: [0x02, 0x00])  // Bitmap: data fork length (0x0200)
            data.append(contentsOf: [0x00, 0x0A])  // Fork ref num
            data.append(contentsOf: [0x7F, 0xFF, 0xFF, 0xFF])  // ~2GB

            let result = try AFPBinaryDecoder.parseOpenFork(data)

            #expect(result.forkRefNum == 10)
            #expect(result.forkLength == 2147483647)
        }

        @Test("Parse open fork throws on empty data")
        func parseEmptyData() {
            let data = Data()
            #expect(throws: (any Error).self) {
                try AFPBinaryDecoder.parseOpenFork(data)
            }
        }

        @Test("Parse open fork throws on truncated data")
        func parseTruncatedData() {
            // Only 2 bytes, missing fork ref num
            let data = Data([0x00, 0x00])
            #expect(throws: (any Error).self) {
                try AFPBinaryDecoder.parseOpenFork(data)
            }
        }
    }

    // MARK: - Desktop Database Parsing Tests

    @Suite("Desktop Database Parsing")
    struct DesktopDatabaseTests {

        @Test("Parse open DT response")
        func parseOpenDT() throws {
            let data = Data([0x00, 0x01])  // DT ref num = 1
            let result = try AFPBinaryDecoder.parseOpenDT(data)
            #expect(result == 1)
        }

        @Test("Parse open DT with max value")
        func parseOpenDTMaxValue() throws {
            let data = Data([0xFF, 0xFF])  // DT ref num = 65535
            let result = try AFPBinaryDecoder.parseOpenDT(data)
            #expect(result == 65535)
        }

        @Test("Parse open DT throws on empty data")
        func parseOpenDTEmptyData() {
            let data = Data()
            #expect(throws: (any Error).self) {
                try AFPBinaryDecoder.parseOpenDT(data)
            }
        }

        @Test("Parse open DT throws on single byte")
        func parseOpenDTSingleByte() {
            let data = Data([0x01])
            #expect(throws: (any Error).self) {
                try AFPBinaryDecoder.parseOpenDT(data)
            }
        }

        @Test("Parse get icon returns data unchanged")
        func parseGetIcon() {
            let iconData = Data([UInt8](repeating: 0xAB, count: 128))
            let result = AFPBinaryDecoder.parseGetIcon(iconData)
            #expect(result == iconData)
        }

        @Test("Parse get icon with empty data")
        func parseGetIconEmpty() {
            let data = Data()
            let result = AFPBinaryDecoder.parseGetIcon(data)
            #expect(result.isEmpty)
        }
    }

    // MARK: - Icon Info Parsing Tests

    @Suite("Icon Info Parsing")
    struct IconInfoTests {

        @Test("Parse icon info")
        func parseIconInfo() throws {
            var data = Data()
            // Icon tag (4 bytes)
            data.append(contentsOf: [0x00, 0x00, 0x00, 0x01])
            // File type (4 bytes) - "TEXT"
            data.append(contentsOf: [0x54, 0x45, 0x58, 0x54])
            // Icon type (1 byte)
            data.append(0x01)
            // Pad (1 byte)
            data.append(0x00)
            // Icon size (2 bytes)
            data.append(contentsOf: [0x00, 0x80])  // 128 bytes

            let result = try AFPBinaryDecoder.parseGetIconInfo(data)

            #expect(result.iconTag == 1)
            #expect(result.fileType.stringValue == "TEXT")
            #expect(result.iconType == 1)
            #expect(result.iconSize == 128)
        }

        @Test("Parse icon info with zero values")
        func parseIconInfoZeroValues() throws {
            var data = Data()
            data.append(contentsOf: [0x00, 0x00, 0x00, 0x00])  // Icon tag
            data.append(contentsOf: [0x00, 0x00, 0x00, 0x00])  // File type (null)
            data.append(0x00)  // Icon type
            data.append(0x00)  // Pad
            data.append(contentsOf: [0x00, 0x00])  // Icon size

            let result = try AFPBinaryDecoder.parseGetIconInfo(data)

            #expect(result.iconTag == 0)
            #expect(result.iconType == 0)
            #expect(result.iconSize == 0)
        }

        @Test("Parse icon info with max icon tag")
        func parseIconInfoMaxTag() throws {
            var data = Data()
            data.append(contentsOf: [0xFF, 0xFF, 0xFF, 0xFF])  // Max icon tag
            data.append(contentsOf: [0x41, 0x50, 0x50, 0x4C])  // "APPL"
            data.append(0x02)  // Icon type
            data.append(0x00)  // Pad
            data.append(contentsOf: [0x02, 0x00])  // 512 bytes

            let result = try AFPBinaryDecoder.parseGetIconInfo(data)

            #expect(result.iconTag == 0xFFFFFFFF)
            #expect(result.fileType.stringValue == "APPL")
            #expect(result.iconSize == 512)
        }

        @Test("Parse icon info throws on empty data")
        func parseIconInfoEmptyData() {
            let data = Data()
            #expect(throws: (any Error).self) {
                try AFPBinaryDecoder.parseGetIconInfo(data)
            }
        }

        @Test("Parse icon info throws on truncated data")
        func parseIconInfoTruncatedData() {
            // Only 6 bytes, need at least 10
            let data = Data([0x00, 0x00, 0x00, 0x00, 0x54, 0x45])
            #expect(throws: (any Error).self) {
                try AFPBinaryDecoder.parseGetIconInfo(data)
            }
        }
    }

    // MARK: - ServerParamsResult Tests

    @Suite("ServerParamsResult")
    struct ServerParamsResultTests {

        @Test("ServerParamsResult initializer")
        func testInit() {
            let date = Date()
            let volumes: [(name: String, hasPassword: Bool)] = [
                ("Vol1", false),
                ("Vol2", true),
            ]
            let result = AFPBinaryDecoder.ServerParamsResult(
                serverTime: date,
                volumes: volumes
            )

            #expect(result.serverTime == date)
            #expect(result.volumes.count == 2)
            #expect(result.volumes[0].name == "Vol1")
            #expect(result.volumes[1].hasPassword == true)
        }
    }

    // MARK: - OpenForkResult Tests

    @Suite("OpenForkResult")
    struct OpenForkResultTests {

        @Test("OpenForkResult initializer")
        func testInit() {
            let result = AFPBinaryDecoder.OpenForkResult(
                forkRefNum: 42,
                forkLength: 1024
            )

            #expect(result.forkRefNum == 42)
            #expect(result.forkLength == 1024)
        }

        @Test("OpenForkResult with zero values")
        func testZeroValues() {
            let result = AFPBinaryDecoder.OpenForkResult(
                forkRefNum: 0,
                forkLength: 0
            )

            #expect(result.forkRefNum == 0)
            #expect(result.forkLength == 0)
        }

        @Test("OpenForkResult with max values")
        func testMaxValues() {
            let result = AFPBinaryDecoder.OpenForkResult(
                forkRefNum: UInt16.max,
                forkLength: Int64.max
            )

            #expect(result.forkRefNum == 65535)
            #expect(result.forkLength == Int64.max)
        }
    }

    // MARK: - IconInfo Tests

    @Suite("IconInfo")
    struct IconInfoStructTests {

        @Test("IconInfo initializer")
        func testInit() {
            let fileType = FourCharCode("TEXT")
            let result = AFPBinaryDecoder.IconInfo(
                iconTag: 1,
                fileType: fileType,
                iconType: 2,
                iconSize: 256
            )

            #expect(result.iconTag == 1)
            #expect(result.fileType == fileType)
            #expect(result.iconType == 2)
            #expect(result.iconSize == 256)
        }
    }

    // MARK: - Edge Case Tests

    @Suite("Edge Cases")
    struct EdgeCaseTests {

        @Test("Decode UInt16 at offset 0 is same as no offset")
        func uint16OffsetZero() {
            let data = Data([0x12, 0x34])
            let resultNoOffset = AFPBinaryDecoder.decodeUInt16(data)
            let resultOffset0 = AFPBinaryDecoder.decodeUInt16(data, at: 0)
            #expect(resultNoOffset == resultOffset0)
        }

        @Test("Decode UInt32 at offset 0 is same as no offset")
        func uint32OffsetZero() {
            let data = Data([0x12, 0x34, 0x56, 0x78])
            let resultNoOffset = AFPBinaryDecoder.decodeUInt32(data)
            let resultOffset0 = AFPBinaryDecoder.decodeUInt32(data, at: 0)
            #expect(resultNoOffset == resultOffset0)
        }

        @Test("Decode Int32 at offset 0 is same as no offset")
        func int32OffsetZero() {
            let data = Data([0xFF, 0xFF, 0xFF, 0xFE])  // -2
            let resultNoOffset = AFPBinaryDecoder.decodeInt32(data)
            let resultOffset0 = AFPBinaryDecoder.decodeInt32(data, at: 0)
            #expect(resultNoOffset == resultOffset0)
        }

        @Test("Pascal string with length matching exactly available bytes")
        func pascalStringExactLength() {
            // Length = 4, and we have exactly 4 bytes of string data
            let data = Data([0x04, 0x41, 0x42, 0x43, 0x44])
            let result = AFPBinaryDecoder.decodePascalString(data)
            #expect(result == "ABCD")
        }

        @Test("Decode integers from large data buffer")
        func decodeFromLargeBuffer() {
            var data = Data(count: 1000)
            // Put value at offset 500
            data[500] = 0xDE
            data[501] = 0xAD
            data[502] = 0xBE
            data[503] = 0xEF

            let result16 = AFPBinaryDecoder.decodeUInt16(data, at: 500)
            let result32 = AFPBinaryDecoder.decodeUInt32(data, at: 500)

            #expect(result16 == 0xDEAD)
            #expect(result32 == 0xDEADBEEF)
        }

        @Test("Server params with max volume count")
        func parseMaxVolumeCount() throws {
            var data = Data()
            data.append(contentsOf: [0x00, 0x00, 0x00, 0x00])  // Timestamp
            data.append(0xFF)  // 255 volumes

            // Add 255 minimal volumes
            for i in 0..<255 {
                data.append(0x00)  // Flags
                data.append(0x01)  // Name length = 1
                data.append(UInt8(65 + (i % 26)))  // Letters A-Z cycling
            }

            let result = try AFPBinaryDecoder.parseServerParams(data)

            #expect(result.volumes.count == 255)
        }
    }
}
