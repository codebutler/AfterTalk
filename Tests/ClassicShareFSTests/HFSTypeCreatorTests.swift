// HFSTypeCreatorTests.swift
// Tests
//
// Unit tests for HFS Type/Creator codes and FinderInfo

import XCTest
@testable import Utilities

final class HFSTypeCreatorTests: XCTestCase {

    // MARK: - FourCharCode Initialization Tests

    func testFourCharCodeFromUInt32() {
        let code = FourCharCode(0x54455854)  // "TEXT"
        XCTAssertEqual(code.value, 0x54455854)
        XCTAssertEqual(code.stringValue, "TEXT")
    }

    func testFourCharCodeFromString() {
        let code = FourCharCode("TEXT")
        XCTAssertEqual(code.value, 0x54455854)
        XCTAssertEqual(code.stringValue, "TEXT")
    }

    func testFourCharCodeFromShortString() {
        // Short strings should be space-padded
        let code = FourCharCode("Hi")
        XCTAssertEqual(code.stringValue, "Hi  ")  // Padded with spaces
    }

    func testFourCharCodeFromEmptyString() {
        let code = FourCharCode("")
        XCTAssertEqual(code.stringValue, "    ")  // All spaces
    }

    func testFourCharCodeFromLongString() {
        // Only first 4 characters used
        let code = FourCharCode("TEXTFILE")
        XCTAssertEqual(code.stringValue, "TEXT")
    }

    func testFourCharCodeFromBytes() {
        let code = FourCharCode(bytes: [0x54, 0x45, 0x58, 0x54])  // "TEXT"
        XCTAssertEqual(code.value, 0x54455854)
        XCTAssertEqual(code.stringValue, "TEXT")
    }

    func testFourCharCodeFromData() {
        let data = Data([0x41, 0x50, 0x50, 0x4C])  // "APPL"
        let code = FourCharCode(data: data)
        XCTAssertEqual(code.stringValue, "APPL")
    }

    // MARK: - FourCharCode Output Tests

    func testFourCharCodeStringValue() {
        let code = FourCharCode("TEST")
        XCTAssertEqual(code.stringValue, "TEST")
    }

    func testFourCharCodeStringValueNonPrintable() {
        // Non-printable characters should be replaced with '.'
        let code = FourCharCode(0x01020304)
        XCTAssertEqual(code.stringValue, "....")
    }

    func testFourCharCodeStringValueMixed() {
        // Mix of printable and non-printable
        let code = FourCharCode(0x41000042)  // 'A', 0, 0, 'B'
        XCTAssertEqual(code.stringValue, "A..B")
    }

    func testFourCharCodeBytes() {
        let code = FourCharCode("TEXT")
        XCTAssertEqual(code.bytes, [0x54, 0x45, 0x58, 0x54])
    }

    func testFourCharCodeData() {
        let code = FourCharCode("APPL")
        XCTAssertEqual(code.data, Data([0x41, 0x50, 0x50, 0x4C]))
    }

    func testFourCharCodeDescription() {
        let code = FourCharCode("TEXT")
        XCTAssertEqual(code.description, "'TEXT'")
    }

    // MARK: - FourCharCode Equality and Hashing

    func testFourCharCodeEquality() {
        let code1 = FourCharCode("TEXT")
        let code2 = FourCharCode("TEXT")
        let code3 = FourCharCode("APPL")

        XCTAssertEqual(code1, code2)
        XCTAssertNotEqual(code1, code3)
    }

    func testFourCharCodeHashing() {
        let code1 = FourCharCode("TEXT")
        let code2 = FourCharCode("TEXT")

        var set = Set<FourCharCode>()
        set.insert(code1)
        set.insert(code2)

        XCTAssertEqual(set.count, 1, "Equal codes should hash to same value")
    }

    // MARK: - Common Type Codes

    func testCommonTypeCodes() {
        XCTAssertEqual(FourCharCode.text.stringValue, "TEXT")
        XCTAssertEqual(FourCharCode.binary.stringValue, "BINA")
        XCTAssertEqual(FourCharCode.application.stringValue, "APPL")
        XCTAssertEqual(FourCharCode.folder.stringValue, "fold")
        XCTAssertEqual(FourCharCode.jpeg.stringValue, "JPEG")
        XCTAssertEqual(FourCharCode.gif.stringValue, "GIFf")
        XCTAssertEqual(FourCharCode.png.stringValue, "PNGf")
        XCTAssertEqual(FourCharCode.pdf.stringValue, "PDF ")
        XCTAssertEqual(FourCharCode.mp3.stringValue, "MPG3")
        XCTAssertEqual(FourCharCode.aiff.stringValue, "AIFF")
        XCTAssertEqual(FourCharCode.wave.stringValue, "WAVE")
        XCTAssertEqual(FourCharCode.movie.stringValue, "MooV")
        XCTAssertEqual(FourCharCode.stuffit.stringValue, "SITD")
        XCTAssertEqual(FourCharCode.zip.stringValue, "ZIP ")
    }

    func testCommonCreatorCodes() {
        XCTAssertEqual(FourCharCode.simpleText.stringValue, "ttxt")
        XCTAssertEqual(FourCharCode.finder.stringValue, "MACS")
        XCTAssertEqual(FourCharCode.unknown.stringValue, "????")
    }

    // MARK: - UTI Mapping Tests

    func testUniformTypeIdentifier() {
        XCTAssertEqual(FourCharCode.text.uniformTypeIdentifier, "public.plain-text")
        XCTAssertEqual(FourCharCode.jpeg.uniformTypeIdentifier, "public.jpeg")
        XCTAssertEqual(FourCharCode.gif.uniformTypeIdentifier, "com.compuserve.gif")
        XCTAssertEqual(FourCharCode.png.uniformTypeIdentifier, "public.png")
        XCTAssertEqual(FourCharCode.pdf.uniformTypeIdentifier, "com.adobe.pdf")
        XCTAssertEqual(FourCharCode.mp3.uniformTypeIdentifier, "public.mp3")
        XCTAssertEqual(FourCharCode.aiff.uniformTypeIdentifier, "public.aiff-audio")
        XCTAssertEqual(FourCharCode.wave.uniformTypeIdentifier, "com.microsoft.waveform-audio")
        XCTAssertEqual(FourCharCode.movie.uniformTypeIdentifier, "com.apple.quicktime-movie")
        XCTAssertEqual(FourCharCode.zip.uniformTypeIdentifier, "com.pkware.zip-archive")
    }

    func testUniformTypeIdentifierUnknown() {
        let unknown = FourCharCode("XXXX")
        XCTAssertNil(unknown.uniformTypeIdentifier)
    }

    func testFromUTI() {
        XCTAssertEqual(FourCharCode.fromUTI("public.plain-text"), .text)
        XCTAssertEqual(FourCharCode.fromUTI("public.jpeg"), .jpeg)
        XCTAssertEqual(FourCharCode.fromUTI("com.compuserve.gif"), .gif)
        XCTAssertEqual(FourCharCode.fromUTI("public.png"), .png)
        XCTAssertEqual(FourCharCode.fromUTI("com.adobe.pdf"), .pdf)
        XCTAssertNil(FourCharCode.fromUTI("unknown.uti"))
    }

    func testFromExtension() {
        XCTAssertEqual(FourCharCode.fromExtension("txt"), .text)
        XCTAssertEqual(FourCharCode.fromExtension("TEXT"), .text)  // Case insensitive
        XCTAssertEqual(FourCharCode.fromExtension("jpg"), .jpeg)
        XCTAssertEqual(FourCharCode.fromExtension("jpeg"), .jpeg)
        XCTAssertEqual(FourCharCode.fromExtension("gif"), .gif)
        XCTAssertEqual(FourCharCode.fromExtension("png"), .png)
        XCTAssertEqual(FourCharCode.fromExtension("pdf"), .pdf)
        XCTAssertEqual(FourCharCode.fromExtension("mp3"), .mp3)
        XCTAssertEqual(FourCharCode.fromExtension("aif"), .aiff)
        XCTAssertEqual(FourCharCode.fromExtension("aiff"), .aiff)
        XCTAssertEqual(FourCharCode.fromExtension("wav"), .wave)
        XCTAssertEqual(FourCharCode.fromExtension("mov"), .movie)
        XCTAssertEqual(FourCharCode.fromExtension("zip"), .zip)
        XCTAssertEqual(FourCharCode.fromExtension("sit"), .stuffit)
        XCTAssertEqual(FourCharCode.fromExtension("unknown"), .binary)  // Default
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
        original.creator = FourCharCode("GKON")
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

    // MARK: - Edge Cases

    func testFourCharCodeAllNulls() {
        let code = FourCharCode(0x00000000)
        XCTAssertEqual(code.stringValue, "....")
        XCTAssertEqual(code.bytes, [0, 0, 0, 0])
    }

    func testFourCharCodeAllSpaces() {
        let code = FourCharCode("    ")
        XCTAssertEqual(code.value, 0x20202020)
    }

    func testFourCharCodeWithHighBitSet() {
        // Characters with bit 7 set (extended ASCII)
        let code = FourCharCode(0x80818283)
        // These are non-printable, should be dots
        XCTAssertEqual(code.stringValue, "....")
    }
}
