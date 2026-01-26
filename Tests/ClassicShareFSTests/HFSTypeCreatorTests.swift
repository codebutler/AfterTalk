// HFSTypeCreatorTests.swift
// Tests
//
// Unit tests for HFS Type/Creator codes and FinderInfo

import XCTest
@testable import Utilities

// Use typealias to disambiguate from macOS system FourCharCode
typealias HFSFourCharCode = Utilities.FourCharCode

final class HFSTypeCreatorTests: XCTestCase {

    // MARK: - HFSFourCharCode Initialization Tests

    func testHFSFourCharCodeFromUInt32() {
        let code = HFSFourCharCode(0x54455854)  // "TEXT"
        XCTAssertEqual(code.value, 0x54455854)
        XCTAssertEqual(code.stringValue, "TEXT")
    }

    func testHFSFourCharCodeFromString() {
        let code = HFSFourCharCode("TEXT")
        XCTAssertEqual(code.value, 0x54455854)
        XCTAssertEqual(code.stringValue, "TEXT")
    }

    func testHFSFourCharCodeFromShortString() {
        // Short strings should be space-padded
        let code = HFSFourCharCode("Hi")
        XCTAssertEqual(code.stringValue, "Hi  ")  // Padded with spaces
    }

    func testHFSFourCharCodeFromEmptyString() {
        let code = HFSFourCharCode("")
        XCTAssertEqual(code.stringValue, "    ")  // All spaces
    }

    func testHFSFourCharCodeFromLongString() {
        // Only first 4 characters used
        let code = HFSFourCharCode("TEXTFILE")
        XCTAssertEqual(code.stringValue, "TEXT")
    }

    func testHFSFourCharCodeFromBytes() {
        let code = HFSFourCharCode(bytes: [0x54, 0x45, 0x58, 0x54])  // "TEXT"
        XCTAssertEqual(code.value, 0x54455854)
        XCTAssertEqual(code.stringValue, "TEXT")
    }

    func testHFSFourCharCodeFromData() {
        let data = Data([0x41, 0x50, 0x50, 0x4C])  // "APPL"
        let code = HFSFourCharCode(data: data)
        XCTAssertEqual(code.stringValue, "APPL")
    }

    // MARK: - HFSFourCharCode Output Tests

    func testHFSFourCharCodeStringValue() {
        let code = HFSFourCharCode("TEST")
        XCTAssertEqual(code.stringValue, "TEST")
    }

    func testHFSFourCharCodeStringValueNonPrintable() {
        // Non-printable characters should be replaced with '.'
        let code = HFSFourCharCode(0x01020304)
        XCTAssertEqual(code.stringValue, "....")
    }

    func testHFSFourCharCodeStringValueMixed() {
        // Mix of printable and non-printable
        let code = HFSFourCharCode(0x41000042)  // 'A', 0, 0, 'B'
        XCTAssertEqual(code.stringValue, "A..B")
    }

    func testHFSFourCharCodeBytes() {
        let code = HFSFourCharCode("TEXT")
        XCTAssertEqual(code.bytes, [0x54, 0x45, 0x58, 0x54])
    }

    func testHFSFourCharCodeData() {
        let code = HFSFourCharCode("APPL")
        XCTAssertEqual(code.data, Data([0x41, 0x50, 0x50, 0x4C]))
    }

    func testHFSFourCharCodeDescription() {
        let code = HFSFourCharCode("TEXT")
        XCTAssertEqual(code.description, "'TEXT'")
    }

    // MARK: - HFSFourCharCode Equality and Hashing

    func testHFSFourCharCodeEquality() {
        let code1 = HFSFourCharCode("TEXT")
        let code2 = HFSFourCharCode("TEXT")
        let code3 = HFSFourCharCode("APPL")

        XCTAssertEqual(code1, code2)
        XCTAssertNotEqual(code1, code3)
    }

    func testHFSFourCharCodeHashing() {
        let code1 = HFSFourCharCode("TEXT")
        let code2 = HFSFourCharCode("TEXT")

        var set = Set<HFSFourCharCode>()
        set.insert(code1)
        set.insert(code2)

        XCTAssertEqual(set.count, 1, "Equal codes should hash to same value")
    }

    // MARK: - Common Type Codes

    func testCommonTypeCodes() {
        XCTAssertEqual(HFSFourCharCode.text.stringValue, "TEXT")
        XCTAssertEqual(HFSFourCharCode.binary.stringValue, "BINA")
        XCTAssertEqual(HFSFourCharCode.application.stringValue, "APPL")
        XCTAssertEqual(HFSFourCharCode.folder.stringValue, "fold")
        XCTAssertEqual(HFSFourCharCode.jpeg.stringValue, "JPEG")
        XCTAssertEqual(HFSFourCharCode.gif.stringValue, "GIFf")
        XCTAssertEqual(HFSFourCharCode.png.stringValue, "PNGf")
        XCTAssertEqual(HFSFourCharCode.pdf.stringValue, "PDF ")
        XCTAssertEqual(HFSFourCharCode.mp3.stringValue, "MPG3")
        XCTAssertEqual(HFSFourCharCode.aiff.stringValue, "AIFF")
        XCTAssertEqual(HFSFourCharCode.wave.stringValue, "WAVE")
        XCTAssertEqual(HFSFourCharCode.movie.stringValue, "MooV")
        XCTAssertEqual(HFSFourCharCode.stuffit.stringValue, "SITD")
        XCTAssertEqual(HFSFourCharCode.zip.stringValue, "ZIP ")
    }

    func testCommonCreatorCodes() {
        XCTAssertEqual(HFSFourCharCode.simpleText.stringValue, "ttxt")
        XCTAssertEqual(HFSFourCharCode.finder.stringValue, "MACS")
        XCTAssertEqual(HFSFourCharCode.unknown.stringValue, "????")
    }

    // MARK: - UTI Mapping Tests

    func testUniformTypeIdentifier() {
        XCTAssertEqual(HFSFourCharCode.text.uniformTypeIdentifier, "public.plain-text")
        XCTAssertEqual(HFSFourCharCode.jpeg.uniformTypeIdentifier, "public.jpeg")
        XCTAssertEqual(HFSFourCharCode.gif.uniformTypeIdentifier, "com.compuserve.gif")
        XCTAssertEqual(HFSFourCharCode.png.uniformTypeIdentifier, "public.png")
        XCTAssertEqual(HFSFourCharCode.pdf.uniformTypeIdentifier, "com.adobe.pdf")
        XCTAssertEqual(HFSFourCharCode.mp3.uniformTypeIdentifier, "public.mp3")
        XCTAssertEqual(HFSFourCharCode.aiff.uniformTypeIdentifier, "public.aiff-audio")
        XCTAssertEqual(HFSFourCharCode.wave.uniformTypeIdentifier, "com.microsoft.waveform-audio")
        XCTAssertEqual(HFSFourCharCode.movie.uniformTypeIdentifier, "com.apple.quicktime-movie")
        XCTAssertEqual(HFSFourCharCode.zip.uniformTypeIdentifier, "com.pkware.zip-archive")
    }

    func testUniformTypeIdentifierUnknown() {
        let unknown = HFSFourCharCode("XXXX")
        XCTAssertNil(unknown.uniformTypeIdentifier)
    }

    func testFromUTI() {
        XCTAssertEqual(HFSFourCharCode.fromUTI("public.plain-text"), .text)
        XCTAssertEqual(HFSFourCharCode.fromUTI("public.jpeg"), .jpeg)
        XCTAssertEqual(HFSFourCharCode.fromUTI("com.compuserve.gif"), .gif)
        XCTAssertEqual(HFSFourCharCode.fromUTI("public.png"), .png)
        XCTAssertEqual(HFSFourCharCode.fromUTI("com.adobe.pdf"), .pdf)
        XCTAssertNil(HFSFourCharCode.fromUTI("unknown.uti"))
    }

    func testFromExtension() {
        XCTAssertEqual(HFSFourCharCode.fromExtension("txt"), .text)
        XCTAssertEqual(HFSFourCharCode.fromExtension("TEXT"), .text)  // Case insensitive
        XCTAssertEqual(HFSFourCharCode.fromExtension("jpg"), .jpeg)
        XCTAssertEqual(HFSFourCharCode.fromExtension("jpeg"), .jpeg)
        XCTAssertEqual(HFSFourCharCode.fromExtension("gif"), .gif)
        XCTAssertEqual(HFSFourCharCode.fromExtension("png"), .png)
        XCTAssertEqual(HFSFourCharCode.fromExtension("pdf"), .pdf)
        XCTAssertEqual(HFSFourCharCode.fromExtension("mp3"), .mp3)
        XCTAssertEqual(HFSFourCharCode.fromExtension("aif"), .aiff)
        XCTAssertEqual(HFSFourCharCode.fromExtension("aiff"), .aiff)
        XCTAssertEqual(HFSFourCharCode.fromExtension("wav"), .wave)
        XCTAssertEqual(HFSFourCharCode.fromExtension("mov"), .movie)
        XCTAssertEqual(HFSFourCharCode.fromExtension("zip"), .zip)
        XCTAssertEqual(HFSFourCharCode.fromExtension("sit"), .stuffit)
        XCTAssertEqual(HFSFourCharCode.fromExtension("unknown"), .binary)  // Default
    }

    // MARK: - FinderFlags Tests

    func testFinderFlagsInit() {
        let flags = FinderFlags()
        XCTAssertEqual(flags.rawValue, 0)
    }

    func testFinderFlagsRawValue() {
        let flags = FinderFlags(rawValue: 0x4000)
        XCTAssertTrue(flags.contains(.isInvisible))
    }

    func testFinderFlagsConstants() {
        XCTAssertEqual(FinderFlags.isOnDesk.rawValue, 0x0001)
        XCTAssertEqual(FinderFlags.color.rawValue, 0x000E)
        XCTAssertEqual(FinderFlags.requiresSwitchLaunch.rawValue, 0x0020)
        XCTAssertEqual(FinderFlags.isShared.rawValue, 0x0040)
        XCTAssertEqual(FinderFlags.hasNoINITs.rawValue, 0x0080)
        XCTAssertEqual(FinderFlags.hasBeenInited.rawValue, 0x0100)
        XCTAssertEqual(FinderFlags.hasCustomIcon.rawValue, 0x0400)
        XCTAssertEqual(FinderFlags.isStationery.rawValue, 0x0800)
        XCTAssertEqual(FinderFlags.nameLocked.rawValue, 0x1000)
        XCTAssertEqual(FinderFlags.hasBundle.rawValue, 0x2000)
        XCTAssertEqual(FinderFlags.isInvisible.rawValue, 0x4000)
        XCTAssertEqual(FinderFlags.isAlias.rawValue, 0x8000)
    }

    func testFinderFlagsContains() {
        let flags: FinderFlags = [.isInvisible, .hasBeenInited]
        XCTAssertTrue(flags.contains(.isInvisible))
        XCTAssertTrue(flags.contains(.hasBeenInited))
        XCTAssertFalse(flags.contains(.isAlias))
    }

    func testFinderFlagsLabelColor() {
        // Color is bits 1-3 (mask 0x000E)
        let flags = FinderFlags(rawValue: 0x0006)  // Color = 3
        XCTAssertEqual(flags.labelColor, 3)
    }

    func testFinderFlagsSetLabelColor() {
        var flags = FinderFlags()
        flags.setLabelColor(5)
        XCTAssertEqual(flags.labelColor, 5)
        XCTAssertEqual(flags.rawValue & 0x000E, 0x000A)  // 5 << 1 = 10 = 0x0A
    }

    func testFinderFlagsSetLabelColorPreservesOtherFlags() {
        var flags: FinderFlags = [.isInvisible, .hasBeenInited]
        flags.setLabelColor(2)
        XCTAssertTrue(flags.contains(.isInvisible))
        XCTAssertTrue(flags.contains(.hasBeenInited))
        XCTAssertEqual(flags.labelColor, 2)
    }

    // MARK: - FinderInfo Tests

    func testFinderInfoInit() {
        let info = FinderInfo()

        XCTAssertEqual(info.fileType.value, 0)
        XCTAssertEqual(info.creator.value, 0)
        XCTAssertEqual(info.finderFlags.rawValue, 0)
        XCTAssertEqual(info.location.v, 0)
        XCTAssertEqual(info.location.h, 0)
        XCTAssertEqual(info.reservedFolder, 0)
        XCTAssertEqual(info.iconID, 0)
        XCTAssertEqual(info.reserved.count, 6)
        XCTAssertEqual(info.scriptCode, 0)
        XCTAssertEqual(info.extendedFlags, 0)
        XCTAssertEqual(info.commentID, 0)
        XCTAssertEqual(info.homeDirectoryID, 0)
    }

    func testFinderInfoFromData() {
        var data = Data(count: 32)

        // Set file type to "TEXT"
        data[0] = 0x54  // T
        data[1] = 0x45  // E
        data[2] = 0x58  // X
        data[3] = 0x54  // T

        // Set creator to "ttxt"
        data[4] = 0x74  // t
        data[5] = 0x74  // t
        data[6] = 0x78  // x
        data[7] = 0x74  // t

        // Set flags (big-endian) - isInvisible
        data[8] = 0x40
        data[9] = 0x00

        // Set location v = 100 (big-endian)
        data[10] = 0x00
        data[11] = 0x64

        // Set location h = 200 (big-endian)
        data[12] = 0x00
        data[13] = 0xC8

        let info = FinderInfo(data: data)

        XCTAssertEqual(info.fileType, .text)
        XCTAssertEqual(info.creator, .simpleText)
        XCTAssertTrue(info.finderFlags.contains(.isInvisible))
        XCTAssertEqual(info.location.v, 100)
        XCTAssertEqual(info.location.h, 200)
    }

    func testFinderInfoData() {
        var info = FinderInfo()
        info.fileType = .text
        info.creator = .simpleText
        info.finderFlags = [.hasBeenInited]
        info.location = (v: 50, h: 100)

        let data = info.data

        XCTAssertEqual(data.count, 32)

        // Check file type
        XCTAssertEqual(data[0], 0x54)  // T
        XCTAssertEqual(data[1], 0x45)  // E
        XCTAssertEqual(data[2], 0x58)  // X
        XCTAssertEqual(data[3], 0x54)  // T

        // Check creator
        XCTAssertEqual(data[4], 0x74)  // t
        XCTAssertEqual(data[5], 0x74)  // t
        XCTAssertEqual(data[6], 0x78)  // x
        XCTAssertEqual(data[7], 0x74)  // t

        // Check flags (hasBeenInited = 0x0100)
        XCTAssertEqual(data[8], 0x01)
        XCTAssertEqual(data[9], 0x00)

        // Check location v = 50
        XCTAssertEqual(data[10], 0x00)
        XCTAssertEqual(data[11], 0x32)

        // Check location h = 100
        XCTAssertEqual(data[12], 0x00)
        XCTAssertEqual(data[13], 0x64)
    }

    func testFinderInfoRoundTrip() {
        var original = FinderInfo()
        original.fileType = .jpeg
        original.creator = HFSFourCharCode("GKON")
        original.finderFlags = [.hasBeenInited, .hasCustomIcon]
        original.location = (v: -100, h: 200)
        original.iconID = 42
        original.scriptCode = 0
        original.extendedFlags = 1
        original.commentID = 100
        original.homeDirectoryID = 12345

        let data = original.data
        let parsed = FinderInfo(data: data)

        XCTAssertEqual(parsed.fileType, original.fileType)
        XCTAssertEqual(parsed.creator, original.creator)
        XCTAssertEqual(parsed.finderFlags.rawValue, original.finderFlags.rawValue)
        XCTAssertEqual(parsed.location.v, original.location.v)
        XCTAssertEqual(parsed.location.h, original.location.h)
        XCTAssertEqual(parsed.iconID, original.iconID)
        XCTAssertEqual(parsed.scriptCode, original.scriptCode)
        XCTAssertEqual(parsed.extendedFlags, original.extendedFlags)
        XCTAssertEqual(parsed.commentID, original.commentID)
        XCTAssertEqual(parsed.homeDirectoryID, original.homeDirectoryID)
    }

    func testFinderInfoNegativeLocation() {
        var info = FinderInfo()
        info.location = (v: -50, h: -100)

        let data = info.data
        let parsed = FinderInfo(data: data)

        XCTAssertEqual(parsed.location.v, -50)
        XCTAssertEqual(parsed.location.h, -100)
    }

    // MARK: - Directory FinderInfo (DInfo) Tests

    func testDirectoryFinderInfoInit() {
        let info = FinderInfo(isDirectory: true)

        // Directories should return zero for fileType and creator
        XCTAssertEqual(info.fileType.value, 0)
        XCTAssertEqual(info.creator.value, 0)
        XCTAssertTrue(info.isDirectory)
        XCTAssertNotNil(info.windowRect)
        XCTAssertEqual(info.windowRect?.top, 0)
        XCTAssertEqual(info.windowRect?.left, 0)
        XCTAssertEqual(info.windowRect?.bottom, 0)
        XCTAssertEqual(info.windowRect?.right, 0)
    }

    func testDirectoryFinderInfoFromData() {
        var data = Data(count: 32)

        // Set windowRect: top=10, left=20, bottom=200, right=300
        // top (bytes 0-1)
        data[0] = 0x00
        data[1] = 0x0A  // 10
        // left (bytes 2-3)
        data[2] = 0x00
        data[3] = 0x14  // 20
        // bottom (bytes 4-5)
        data[4] = 0x00
        data[5] = 0xC8  // 200
        // right (bytes 6-7)
        data[6] = 0x01
        data[7] = 0x2C  // 300

        // Set flags (big-endian) - isInvisible
        data[8] = 0x40
        data[9] = 0x00

        // Set location v = 100 (big-endian)
        data[10] = 0x00
        data[11] = 0x64

        // Set location h = 200 (big-endian)
        data[12] = 0x00
        data[13] = 0xC8

        let info = FinderInfo(data: data, isDirectory: true)

        // Directory should return zero for fileType/creator
        XCTAssertEqual(info.fileType.value, 0)
        XCTAssertEqual(info.creator.value, 0)

        // But should correctly parse windowRect
        XCTAssertNotNil(info.windowRect)
        XCTAssertEqual(info.windowRect?.top, 10)
        XCTAssertEqual(info.windowRect?.left, 20)
        XCTAssertEqual(info.windowRect?.bottom, 200)
        XCTAssertEqual(info.windowRect?.right, 300)

        // Common fields should still work
        XCTAssertTrue(info.finderFlags.contains(.isInvisible))
        XCTAssertEqual(info.location.v, 100)
        XCTAssertEqual(info.location.h, 200)
    }

    func testDirectoryFinderInfoIgnoresTypeCreatorSetter() {
        var info = FinderInfo(isDirectory: true)

        // Setting type/creator on directory should be ignored
        info.fileType = .text
        info.creator = .simpleText

        // Should still return zero
        XCTAssertEqual(info.fileType.value, 0)
        XCTAssertEqual(info.creator.value, 0)
    }

    func testFileFinderInfoReturnsNilWindowRect() {
        let info = FinderInfo(isDirectory: false)
        XCTAssertNil(info.windowRect)
    }

    func testDirectoryFinderInfoDataRoundTrip() {
        var original = FinderInfo(isDirectory: true)

        // Set windowRect via direct data manipulation isn't possible through
        // public API yet, but we can verify the raw data is preserved
        original.finderFlags = [.hasBeenInited]
        original.location = (v: 50, h: 100)

        let data = original.data
        let parsed = FinderInfo(data: data, isDirectory: true)

        XCTAssertEqual(parsed.finderFlags.rawValue, original.finderFlags.rawValue)
        XCTAssertEqual(parsed.location.v, original.location.v)
        XCTAssertEqual(parsed.location.h, original.location.h)
        // Type/creator should still be zero
        XCTAssertEqual(parsed.fileType.value, 0)
        XCTAssertEqual(parsed.creator.value, 0)
    }

    func testSameDataDifferentInterpretation() {
        // Create data that could be either file or directory FinderInfo
        var data = Data(count: 32)

        // These bytes: TEXT as type, or top=0x5445, left=0x5854 as rect
        data[0] = 0x54  // T
        data[1] = 0x45  // E
        data[2] = 0x58  // X
        data[3] = 0x54  // T
        data[4] = 0x74  // t
        data[5] = 0x74  // t
        data[6] = 0x78  // x
        data[7] = 0x74  // t

        // Parse as file
        let fileInfo = FinderInfo(data: data, isDirectory: false)
        XCTAssertEqual(fileInfo.fileType, .text)
        XCTAssertEqual(fileInfo.creator, .simpleText)
        XCTAssertNil(fileInfo.windowRect)

        // Parse as directory
        let dirInfo = FinderInfo(data: data, isDirectory: true)
        XCTAssertEqual(dirInfo.fileType.value, 0)  // Zero for directories
        XCTAssertEqual(dirInfo.creator.value, 0)   // Zero for directories
        XCTAssertNotNil(dirInfo.windowRect)
        // The rect values are the raw bytes interpreted as Int16
        XCTAssertEqual(dirInfo.windowRect?.top, 0x5445)  // "TE"
        XCTAssertEqual(dirInfo.windowRect?.left, 0x5854)  // "XT"
    }

    // MARK: - Edge Cases

    func testHFSFourCharCodeAllNulls() {
        let code = HFSFourCharCode(0x00000000)
        XCTAssertEqual(code.stringValue, "....")
        XCTAssertEqual(code.bytes, [0, 0, 0, 0])
    }

    func testHFSFourCharCodeAllSpaces() {
        let code = HFSFourCharCode("    ")
        XCTAssertEqual(code.value, 0x20202020)
    }

    func testHFSFourCharCodeWithHighBitSet() {
        // Characters with bit 7 set (extended ASCII)
        let code = HFSFourCharCode(0x80818283)
        // These are non-printable, should be dots
        XCTAssertEqual(code.stringValue, "....")
    }
}
