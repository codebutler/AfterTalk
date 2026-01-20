// AFPClientParsingTests.swift
// Tests
//
// Unit tests for AFP response parsing logic
// These tests verify the binary format parsing that AFPClient uses

import XCTest
@testable import AFPProtocol
@testable import Utilities

// Silence deprecation warnings - uses DataReader which is deprecated but still in production
@available(*, deprecated, message: "Uses deprecated DataReader")
final class AFPClientParsingTests: XCTestCase {

    // MARK: - FileInfo Parsing Tests

    /// Test parsing file info with attributes bitmap
    func testParseFileInfoAttributes() throws {
        // Construct data for file with attributes only
        var data = Data()

        // Bitmap: attributes (bit 0)
        let bitmap = FileBitmap.attributes

        // FileDirFlag byte (0x00 = file, 0x80 = directory)
        data.append(0x00)

        // Pad byte (for FPGetFileDirParams style)
        data.append(0x00)

        // Attributes (2 bytes) - invisible + write inhibit
        let attrs: UInt16 = 0x0021
        data.append(contentsOf: [UInt8(attrs >> 8), UInt8(attrs & 0xFF)])

        var reader = DataReader(data: data)

        // Parse FileDirFlag
        let flagByte = try reader.readUInt8()
        let isDirectory = (flagByte & 0x80) != 0
        XCTAssertFalse(isDirectory)

        // Skip pad byte
        _ = try reader.readUInt8()

        // Parse attributes
        if bitmap.contains(.attributes) {
            let parsedAttrs = AFPFileInfo.FileAttributes(rawValue: try reader.readUInt16())
            XCTAssertTrue(parsedAttrs.contains(.invisible))
            XCTAssertTrue(parsedAttrs.contains(.writeInhibit))
        }
    }

    /// Test parsing file info with dates
    func testParseFileInfoDates() throws {
        var data = Data()

        let bitmap: FileBitmap = [.creationDate, .modificationDate]

        // FileDirFlag + pad
        data.append(0x00)
        data.append(0x00)

        // Creation date (AFP timestamp for Jan 2, 2000 = 86400)
        let createTimestamp: UInt32 = 86400
        data.append(contentsOf: createTimestamp.bigEndianBytes)

        // Modification date (AFP timestamp for Jan 10, 2000 = 777600)
        let modTimestamp: UInt32 = 777600
        data.append(contentsOf: modTimestamp.bigEndianBytes)

        var reader = DataReader(data: data)

        // Skip flags
        try reader.skip(2)

        // Parse dates
        if bitmap.contains(.creationDate) {
            let creationDate = Date(afpTimestamp: try reader.readUInt32())
            let calendar = Calendar(identifier: .gregorian)
            let components = calendar.dateComponents(in: TimeZone(identifier: "UTC")!, from: creationDate)
            XCTAssertEqual(components.day, 2)
            XCTAssertEqual(components.month, 1)
            XCTAssertEqual(components.year, 2000)
        }

        if bitmap.contains(.modificationDate) {
            let modDate = Date(afpTimestamp: try reader.readUInt32())
            let calendar = Calendar(identifier: .gregorian)
            let components = calendar.dateComponents(in: TimeZone(identifier: "UTC")!, from: modDate)
            XCTAssertEqual(components.day, 10)
        }
    }

    /// Test parsing file info with fork lengths
    func testParseFileInfoForkLengths() throws {
        var data = Data()

        let bitmap: FileBitmap = [.dataForkLength, .resourceForkLength]

        // FileDirFlag + pad
        data.append(0x00)  // File
        data.append(0x00)

        // Data fork length (4 bytes)
        let dataForkLen: UInt32 = 12345
        data.append(contentsOf: dataForkLen.bigEndianBytes)

        // Resource fork length (4 bytes)
        let rsrcForkLen: UInt32 = 6789
        data.append(contentsOf: rsrcForkLen.bigEndianBytes)

        var reader = DataReader(data: data)

        // Skip flags
        try reader.skip(2)

        let parsedDataLen = Int64(try reader.readUInt32())
        let parsedRsrcLen = Int64(try reader.readUInt32())

        XCTAssertEqual(parsedDataLen, 12345)
        XCTAssertEqual(parsedRsrcLen, 6789)
    }

    /// Test parsing directory with offspring count
    func testParseDirectoryOffspringCount() throws {
        var data = Data()

        let bitmap: FileBitmap = [.offspringCount]

        // FileDirFlag (0x80 = directory)
        data.append(0x80)
        data.append(0x00)  // pad

        // Offspring count (2 bytes)
        let offspringCount: UInt16 = 42
        data.append(contentsOf: [UInt8(offspringCount >> 8), UInt8(offspringCount & 0xFF)])

        var reader = DataReader(data: data)

        let flagByte = try reader.readUInt8()
        let isDirectory = (flagByte & 0x80) != 0
        XCTAssertTrue(isDirectory)

        _ = try reader.readUInt8()  // skip pad

        if isDirectory && bitmap.contains(.offspringCount) {
            let count = try reader.readUInt16()
            XCTAssertEqual(count, 42)
        }
    }

    /// Test parsing file info with FinderInfo
    func testParseFileInfoFinderInfo() throws {
        var data = Data()

        let bitmap: FileBitmap = [.finderInfo]

        // FileDirFlag + pad
        data.append(0x00)
        data.append(0x00)

        // FinderInfo (32 bytes)
        // First 4 bytes are file type, next 4 are creator
        let finderInfo = Data([
            0x54, 0x45, 0x58, 0x54,  // 'TEXT' - file type
            0x74, 0x74, 0x78, 0x74,  // 'ttxt' - creator
            0x00, 0x00, 0x00, 0x00,  // finder flags + location
            0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00,
        ])
        data.append(finderInfo)

        var reader = DataReader(data: data)
        try reader.skip(2)  // Skip flags

        let parsedFinderData = try reader.readData(count: 32)
        XCTAssertEqual(parsedFinderData.count, 32)

        // Verify file type is 'TEXT'
        let typeCode = String(data: parsedFinderData[0..<4], encoding: .macOSRoman)
        XCTAssertEqual(typeCode, "TEXT")

        // Verify creator is 'ttxt'
        let creatorCode = String(data: parsedFinderData[4..<8], encoding: .macOSRoman)
        XCTAssertEqual(creatorCode, "ttxt")
    }

    /// Test parsing file info with name offset
    func testParseFileInfoWithNameOffset() throws {
        var data = Data()

        // FileDirFlag + pad
        data.append(0x00)  // offset 0
        data.append(0x00)  // offset 1

        // Fixed params start at offset 2

        // Attributes (2 bytes)
        data.append(contentsOf: UInt16(0).bigEndianBytes)  // offset 2-3

        // Long name offset (2 bytes) - points to variable length area
        // Offset is from fixed params start (offset 2)
        // Name starts at offset 6, so relative offset is 6 - 2 = 4
        let nameOffset: UInt16 = 4
        data.append(contentsOf: [UInt8(nameOffset >> 8), UInt8(nameOffset & 0xFF)])  // offset 4-5

        // Variable length data: name (Pascal string) at offset 6
        let name = "TestFile.txt"
        data.append(UInt8(name.count))
        data.append(contentsOf: name.data(using: .macOSRoman)!)

        var reader = DataReader(data: data)

        // Skip FileDirFlag and pad
        _ = try reader.readUInt8()
        _ = try reader.readUInt8()

        let fixedParamsStart = reader.offset  // This is 2

        // Read attributes
        _ = try reader.readUInt16()

        // Read name offset
        let parsedNameOffset = try reader.readUInt16()
        XCTAssertEqual(parsedNameOffset, 4)

        // Seek to name and read
        if parsedNameOffset > 0 {
            try reader.seek(to: fixedParamsStart + Int(parsedNameOffset))
            let parsedName = try reader.readMacRomanPascalString()
            XCTAssertEqual(parsedName, "TestFile.txt")
        }
    }

    // MARK: - Enumerate Response Tests

    /// Test parsing enumerate response with single file
    func testParseEnumerateResponseSingleFile() throws {
        var data = Data()

        // Returned file bitmap (2 bytes)
        let fileBitmap: UInt16 = 0x0041  // attributes + longName
        data.append(contentsOf: [UInt8(fileBitmap >> 8), UInt8(fileBitmap & 0xFF)])

        // Returned directory bitmap (2 bytes)
        let dirBitmap: UInt16 = 0x0041
        data.append(contentsOf: [UInt8(dirBitmap >> 8), UInt8(dirBitmap & 0xFF)])

        // Actual count (2 bytes)
        let count: UInt16 = 1
        data.append(contentsOf: [UInt8(count >> 8), UInt8(count & 0xFF)])

        // Entry 1: file
        let entryStart = data.count
        data.append(0x00)  // Entry length placeholder

        // FileDirFlag + padding in first byte (0x00 = file)
        data.append(0x00)

        // Attributes (2 bytes)
        data.append(contentsOf: UInt16(0).bigEndianBytes)

        // Long name offset (relative to after FileDirFlag)
        let nameOffsetPos = data.count
        data.append(contentsOf: UInt16(4).bigEndianBytes)  // 4 bytes from fixed params start

        // Name (Pascal string)
        let name = "File1"
        data.append(UInt8(name.count))
        data.append(contentsOf: name.data(using: .macOSRoman)!)

        // Update entry length
        let entryLength = data.count - entryStart
        data[entryStart] = UInt8(entryLength)

        var reader = DataReader(data: data)

        // Parse header
        let returnedFileBitmap = FileBitmap(rawValue: try reader.readUInt16())
        let returnedDirBitmap = FileBitmap(rawValue: try reader.readUInt16())
        let actualCount = try reader.readUInt16()

        XCTAssertEqual(actualCount, 1)
        XCTAssertTrue(returnedFileBitmap.contains(.attributes))
        XCTAssertTrue(returnedFileBitmap.contains(.longName))

        // Parse entry
        let entryLengthPos = reader.offset
        let entryLen = try reader.readUInt8()
        XCTAssertEqual(entryLen, UInt8(entryLength))

        let flagByte = try reader.readUInt8()
        let isDirectory = (flagByte & 0x80) != 0
        XCTAssertFalse(isDirectory)
    }

    /// Test parsing enumerate response with mixed files and directories
    func testParseEnumerateResponseMixed() throws {
        var data = Data()

        // Bitmaps
        data.append(contentsOf: UInt16(0x0001).bigEndianBytes)  // file bitmap: attributes
        data.append(contentsOf: UInt16(0x0001).bigEndianBytes)  // dir bitmap: attributes

        // Count: 2 entries
        data.append(contentsOf: UInt16(2).bigEndianBytes)

        // Entry 1: file
        let entry1Start = data.count
        data.append(0x00)  // length placeholder
        data.append(0x00)  // FileDirFlag: file
        data.append(contentsOf: UInt16(0x0020).bigEndianBytes)  // writeInhibit attribute
        let entry1Len = data.count - entry1Start
        data[entry1Start] = UInt8(entry1Len)

        // Entry 2: directory
        let entry2Start = data.count
        data.append(0x00)  // length placeholder
        data.append(0x80)  // FileDirFlag: directory
        data.append(contentsOf: UInt16(0x0001).bigEndianBytes)  // invisible attribute
        let entry2Len = data.count - entry2Start
        data[entry2Start] = UInt8(entry2Len)

        var reader = DataReader(data: data)

        // Skip header
        try reader.skip(6)

        // Parse entry 1
        let e1LenPos = reader.offset
        let e1Len = try reader.readUInt8()
        let e1Flag = try reader.readUInt8()
        XCTAssertFalse((e1Flag & 0x80) != 0)  // Not a directory

        let e1Attrs = AFPFileInfo.FileAttributes(rawValue: try reader.readUInt16())
        XCTAssertTrue(e1Attrs.contains(.writeInhibit))

        // Move to next entry
        try reader.seek(to: e1LenPos + Int(e1Len))

        // Parse entry 2
        let e2Len = try reader.readUInt8()
        let e2Flag = try reader.readUInt8()
        XCTAssertTrue((e2Flag & 0x80) != 0)  // Is a directory

        let e2Attrs = AFPFileInfo.FileAttributes(rawValue: try reader.readUInt16())
        XCTAssertTrue(e2Attrs.contains(.invisible))
    }

    /// Test parsing enumerate response with no entries
    func testParseEnumerateResponseEmpty() throws {
        var data = Data()

        // Bitmaps
        data.append(contentsOf: UInt16(0x0001).bigEndianBytes)
        data.append(contentsOf: UInt16(0x0001).bigEndianBytes)

        // Count: 0
        data.append(contentsOf: UInt16(0).bigEndianBytes)

        var reader = DataReader(data: data)

        _ = try reader.readUInt16()  // file bitmap
        _ = try reader.readUInt16()  // dir bitmap
        let count = try reader.readUInt16()

        XCTAssertEqual(count, 0)
        XCTAssertTrue(reader.isAtEnd)
    }

    // MARK: - FileDirParams Response Tests

    /// Test parsing FPGetFileDirParams response for a file
    func testParseFileDirParamsFile() throws {
        var data = Data()

        // Returned file bitmap
        let fileBitmap: FileBitmap = [.attributes, .nodeID]
        data.append(contentsOf: fileBitmap.rawValue.bigEndianBytes)

        // Returned directory bitmap
        let dirBitmap: FileBitmap = [.attributes, .nodeID]
        data.append(contentsOf: dirBitmap.rawValue.bigEndianBytes)

        // FileDirFlag (0x00 = file) + pad byte
        data.append(0x00)
        data.append(0x00)

        // Attributes (2 bytes)
        data.append(contentsOf: UInt16(0).bigEndianBytes)

        // NodeID (4 bytes)
        let nodeID: UInt32 = 12345
        data.append(contentsOf: nodeID.bigEndianBytes)

        var reader = DataReader(data: data)

        let returnedFileBitmap = FileBitmap(rawValue: try reader.readUInt16())
        let returnedDirBitmap = FileBitmap(rawValue: try reader.readUInt16())

        let flagByte = try reader.readUInt8()
        let isDirectory = (flagByte & 0x80) != 0
        XCTAssertFalse(isDirectory)

        _ = try reader.readUInt8()  // skip pad

        let bitmap = isDirectory ? returnedDirBitmap : returnedFileBitmap

        if bitmap.contains(.attributes) {
            _ = try reader.readUInt16()
        }

        if bitmap.contains(.nodeID) {
            let parsedNodeID = try reader.readUInt32()
            XCTAssertEqual(parsedNodeID, 12345)
        }
    }

    /// Test parsing FPGetFileDirParams response for a directory
    func testParseFileDirParamsDirectory() throws {
        var data = Data()

        // Bitmaps
        let bitmap: FileBitmap = [.attributes, .offspringCount]
        data.append(contentsOf: bitmap.rawValue.bigEndianBytes)
        data.append(contentsOf: bitmap.rawValue.bigEndianBytes)

        // FileDirFlag (0x80 = directory) + pad
        data.append(0x80)
        data.append(0x00)

        // Attributes
        data.append(contentsOf: UInt16(0).bigEndianBytes)

        // Offspring count (2 bytes)
        let offspring: UInt16 = 5
        data.append(contentsOf: [UInt8(offspring >> 8), UInt8(offspring & 0xFF)])

        var reader = DataReader(data: data)

        _ = try reader.readUInt16()  // file bitmap
        _ = try reader.readUInt16()  // dir bitmap

        let flagByte = try reader.readUInt8()
        let isDirectory = (flagByte & 0x80) != 0
        XCTAssertTrue(isDirectory)

        _ = try reader.readUInt8()  // pad
        _ = try reader.readUInt16()  // attributes

        if isDirectory {
            let count = try reader.readUInt16()
            XCTAssertEqual(count, 5)
        }
    }

    // MARK: - Bitmap Field Order Tests

    /// Test that bitmap fields are read in correct order (bit 0, 1, 2, ...)
    func testBitmapFieldOrder() throws {
        var data = Data()

        // Full bitmap with multiple fields
        let bitmap: FileBitmap = [.attributes, .parentDirID, .creationDate, .nodeID]

        // FileDirFlag + pad
        data.append(0x00)
        data.append(0x00)

        // Fields in bitmap order:
        // Bit 0: Attributes (2 bytes)
        data.append(contentsOf: UInt16(0x0001).bigEndianBytes)

        // Bit 1: ParentDirID (4 bytes)
        let parentID: UInt32 = 100
        data.append(contentsOf: parentID.bigEndianBytes)

        // Bit 2: CreationDate (4 bytes)
        let createDate: UInt32 = 200
        data.append(contentsOf: createDate.bigEndianBytes)

        // Bit 8: NodeID (4 bytes) - note: bits 3-7 not in bitmap, so we skip to bit 8
        let nodeID: UInt32 = 12345
        data.append(contentsOf: nodeID.bigEndianBytes)

        var reader = DataReader(data: data)

        try reader.skip(2)  // flags

        var info = AFPFileInfo()

        if bitmap.contains(.attributes) {
            info.attributes = AFPFileInfo.FileAttributes(rawValue: try reader.readUInt16())
            XCTAssertTrue(info.attributes.contains(.invisible))
        }

        if bitmap.contains(.parentDirID) {
            info.parentDirectoryID = try reader.readUInt32()
            XCTAssertEqual(info.parentDirectoryID, 100)
        }

        if bitmap.contains(.creationDate) {
            info.creationDate = Date(afpTimestamp: try reader.readUInt32())
        }

        if bitmap.contains(.nodeID) {
            info.nodeID = try reader.readUInt32()
            XCTAssertEqual(info.nodeID, 12345)
        }
    }

    // MARK: - Edge Cases

    /// Test parsing with minimum valid data
    func testMinimalFileInfo() throws {
        var data = Data()

        // Empty bitmap - just flags
        data.append(0x00)  // file
        data.append(0x00)  // pad

        var reader = DataReader(data: data)

        let flagByte = try reader.readUInt8()
        XCTAssertFalse((flagByte & 0x80) != 0)
        XCTAssertTrue(reader.remaining == 1)  // just pad byte left
    }

    /// Test parsing file with maximum size fork lengths
    func testLargeForkLengths() throws {
        var data = Data()

        let bitmap: FileBitmap = [.dataForkLength]

        data.append(0x00)
        data.append(0x00)

        // Max UInt32 for 32-bit fork length
        let maxLen: UInt32 = UInt32.max
        data.append(contentsOf: maxLen.bigEndianBytes)

        var reader = DataReader(data: data)
        try reader.skip(2)

        let parsedLen = Int64(try reader.readUInt32())
        XCTAssertEqual(parsedLen, Int64(UInt32.max))
    }
}

// MARK: - Helper Extensions

private extension UInt16 {
    var bigEndianBytes: [UInt8] {
        return [UInt8(self >> 8), UInt8(self & 0xFF)]
    }
}

private extension UInt32 {
    var bigEndianBytes: [UInt8] {
        return [
            UInt8((self >> 24) & 0xFF),
            UInt8((self >> 16) & 0xFF),
            UInt8((self >> 8) & 0xFF),
            UInt8(self & 0xFF)
        ]
    }
}
