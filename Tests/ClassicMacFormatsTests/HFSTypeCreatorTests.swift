// HFSTypeCreatorTests.swift
// Tests
//
// Unit tests for HFS Type/Creator codes and FinderInfo

import BinaryParsing
import Testing
import Foundation
@testable import ClassicMacFormats

// Use typealias to disambiguate from macOS system FourCharCode
typealias HFSFourCharCode = ClassicMacFormats.FourCharCode

@Suite(.serialized) struct HFSTypeCreatorTests {

    /// A named pipe (FIFO) in a shared folder must not be opened for magic-byte sniffing: opening a
    /// FIFO for reading blocks until a writer appears, which would stall the caller (and the whole
    /// volume, during automatic Type/Creator restoration). The detector should fall back to the
    /// extension without opening the file.
    @Test("FileTypeDetector.detect(path:) does not block on a FIFO", .timeLimit(.minutes(1)))
    func detectPathDoesNotBlockOnFIFO() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("aft-fifo-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let fifo = dir.appendingPathComponent("pipe.png")
        #expect(mkfifo(fifo.path, 0o600) == 0)
        // No writer is ever opened; detect must return promptly via the extension map.
        #expect(FileTypeDetector.detect(path: fifo.path)?.type == "PNGf")
    }

    @Test("Shared container formats are told apart by what is inside", arguments: [
        ("RIFF....WAVEfmt ", "a.wav", "WAVE"), ("RIFF....AVI LIST", "x", "VfW "), ("RIFF....WEBPVP8 ", "a.webp", nil),
        ("FORM....AIFFCOMM", "x", "AIFF"), ("FORM....ILBMBMHD", "a.iff", nil),
        ("\0\0\0 ftypM4A ", "x", "M4A "), ("\0\0\0 ftypisom", "song.m4a", "M4A "), ("\0\0\0 ftypqt  ", "x", "MooV"),
        ("\0\0\0 ftypheic", "photo", nil), ("PK\u{03}\u{04}........", "letter.docx", "WDBN"), ("PK\u{03}\u{04}........", "x", "ZIP "),
    ] as [(String, String, String?)])
    func containerFormats(start: String, name: String, type: String?) {
        #expect(FileTypeDetector.detect(data: Data(start.utf8), filename: name)?.type == type)
        // Also when the data is a slice of a larger buffer.
        #expect(FileTypeDetector.detect(data: Data("xx\(start)".utf8).dropFirst(2), filename: name)?.type == type)
    }

    @Test("Text that begins like a picture, music or an archive is not taken for one", arguments: [
        "BM and other letters to the editor", "ID3 tags explained for beginners", "StuffIt read me first",
    ])
    func textWithMagicStart(text: String) {
        #expect(FileTypeDetector.detect(data: Data(text.utf8), filename: "notes")?.type ?? "TEXT" == "TEXT")
    }

    @Test("Real pictures, music and archives are still found", arguments: [
        // 54 bytes before the pixels, and a BITMAPINFOHEADER of 40 bytes.
        (Data("BM".utf8) + Data([0x36, 0x10, 0, 0, 0, 0, 0, 0, 0x36, 0, 0, 0, 0x28, 0, 0, 0, 1, 0]), "BMPf"),
        (Data("ID3".utf8) + Data([3, 0, 0, 0, 0, 0x0F, 0x76]), "Mp3 "),
        (Data("StuffIt (c)1997-2002 Aladdin Systems, Inc.".utf8), "SIT!"),
    ] as [(Data, String)])
    func realMagicStart(data: Data, type: String) {
        #expect(FileTypeDetector.detect(data: data, filename: "x")?.type == type)
    }

    @Test("An item that is new to a Mac is not one the Finder knows")
    func flagsOfNewItem() {
        let flags: FinderFlags = [.hasBeenInited, .isOnDesk, .hasBundle, .isInvisible]
        #expect(flags.forNewItem == [.hasBundle, .isInvisible])
    }

    // MARK: - HFSFourCharCode Initialization Tests

    @Test func hfsFourCharCodeFromUInt32() {
        let code = HFSFourCharCode(0x54455854)  // "TEXT"
        #expect(code.value == 0x54455854)
        #expect(code.stringValue == "TEXT")
    }

    @Test func hfsFourCharCodeFromString() {
        let code = HFSFourCharCode("TEXT")
        #expect(code.value == 0x54455854)
        #expect(code.stringValue == "TEXT")
    }

    @Test func hfsFourCharCodeFromShortString() {
        // Short strings should be space-padded
        let code = HFSFourCharCode("Hi")
        #expect(code.stringValue == "Hi  ")  // Padded with spaces
    }

    @Test func hfsFourCharCodeFromEmptyString() {
        let code = HFSFourCharCode("")
        #expect(code.stringValue == "    ")  // All spaces
    }

    @Test func hfsFourCharCodeFromLongString() {
        // Only first 4 characters used
        let code = HFSFourCharCode("TEXTFILE")
        #expect(code.stringValue == "TEXT")
    }

    @Test func hfsFourCharCodeFromBytes() {
        let code = HFSFourCharCode(bytes: [0x54, 0x45, 0x58, 0x54])  // "TEXT"
        #expect(code.value == 0x54455854)
        #expect(code.stringValue == "TEXT")
    }

    @Test func hfsFourCharCodeFromData() {
        let data = Data([0x41, 0x50, 0x50, 0x4C])  // "APPL"
        let code = HFSFourCharCode(data: data)
        #expect(code.stringValue == "APPL")
    }

    // MARK: - HFSFourCharCode Output Tests

    @Test func hfsFourCharCodeStringValue() {
        let code = HFSFourCharCode("TEST")
        #expect(code.stringValue == "TEST")
    }

    @Test func hfsFourCharCodeStringValueNonPrintable() {
        // Non-printable characters should be replaced with '.'
        let code = HFSFourCharCode(0x01020304)
        #expect(code.stringValue == "....")
    }

    @Test func hfsFourCharCodeStringValueMixed() {
        // Mix of printable and non-printable
        let code = HFSFourCharCode(0x41000042)  // 'A', 0, 0, 'B'
        #expect(code.stringValue == "A..B")
    }

    @Test func hfsFourCharCodeBytes() {
        let code = HFSFourCharCode("TEXT")
        #expect(code.bytes == [0x54, 0x45, 0x58, 0x54])
    }

    @Test func hfsFourCharCodeData() {
        let code = HFSFourCharCode("APPL")
        #expect(code.data == Data([0x41, 0x50, 0x50, 0x4C]))
    }

    @Test func hfsFourCharCodeDescription() {
        let code = HFSFourCharCode("TEXT")
        #expect(code.description == "'TEXT'")
    }

    // MARK: - HFSFourCharCode Equality and Hashing

    @Test func hfsFourCharCodeEquality() {
        let code1 = HFSFourCharCode("TEXT")
        let code2 = HFSFourCharCode("TEXT")
        let code3 = HFSFourCharCode("APPL")

        #expect(code1 == code2)
        #expect(code1 != code3)
    }

    @Test func hfsFourCharCodeHashing() {
        let code1 = HFSFourCharCode("TEXT")
        let code2 = HFSFourCharCode("TEXT")

        var set = Set<HFSFourCharCode>()
        set.insert(code1)
        set.insert(code2)

        #expect(set.count == 1, "Equal codes should hash to same value")
    }

    // MARK: - Common Type Codes

    @Test func commonTypeCodes() {
        #expect(HFSFourCharCode.text.stringValue == "TEXT")
        #expect(HFSFourCharCode.binary.stringValue == "BINA")
        #expect(HFSFourCharCode.application.stringValue == "APPL")
        #expect(HFSFourCharCode.folder.stringValue == "fold")
        #expect(HFSFourCharCode.jpeg.stringValue == "JPEG")
        #expect(HFSFourCharCode.gif.stringValue == "GIFf")
        #expect(HFSFourCharCode.png.stringValue == "PNGf")
        #expect(HFSFourCharCode.pdf.stringValue == "PDF ")
        #expect(HFSFourCharCode.mp3.stringValue == "MPG3")
        #expect(HFSFourCharCode.aiff.stringValue == "AIFF")
        #expect(HFSFourCharCode.wave.stringValue == "WAVE")
        #expect(HFSFourCharCode.movie.stringValue == "MooV")
        #expect(HFSFourCharCode.stuffit.stringValue == "SITD")
        #expect(HFSFourCharCode.zip.stringValue == "ZIP ")
    }

    @Test func commonCreatorCodes() {
        #expect(HFSFourCharCode.simpleText.stringValue == "ttxt")
        #expect(HFSFourCharCode.finder.stringValue == "MACS")
        #expect(HFSFourCharCode.unknown.stringValue == "????")
    }

    // MARK: - UTI Mapping Tests

    @Test func uniformTypeIdentifier() {
        #expect(HFSFourCharCode.text.uniformTypeIdentifier == "public.plain-text")
        #expect(HFSFourCharCode.jpeg.uniformTypeIdentifier == "public.jpeg")
        #expect(HFSFourCharCode.gif.uniformTypeIdentifier == "com.compuserve.gif")
        #expect(HFSFourCharCode.png.uniformTypeIdentifier == "public.png")
        #expect(HFSFourCharCode.pdf.uniformTypeIdentifier == "com.adobe.pdf")
        #expect(HFSFourCharCode.mp3.uniformTypeIdentifier == "public.mp3")
        #expect(HFSFourCharCode.aiff.uniformTypeIdentifier == "public.aiff-audio")
        #expect(HFSFourCharCode.wave.uniformTypeIdentifier == "com.microsoft.waveform-audio")
        #expect(HFSFourCharCode.movie.uniformTypeIdentifier == "com.apple.quicktime-movie")
        #expect(HFSFourCharCode.zip.uniformTypeIdentifier == "com.pkware.zip-archive")
    }

    @Test func uniformTypeIdentifierUnknown() {
        let unknown = HFSFourCharCode("XXXX")
        #expect(unknown.uniformTypeIdentifier == nil)
    }

    @Test func fromUTI() {
        #expect(HFSFourCharCode.fromUTI("public.plain-text") == .text)
        #expect(HFSFourCharCode.fromUTI("public.jpeg") == .jpeg)
        #expect(HFSFourCharCode.fromUTI("com.compuserve.gif") == .gif)
        #expect(HFSFourCharCode.fromUTI("public.png") == .png)
        #expect(HFSFourCharCode.fromUTI("com.adobe.pdf") == .pdf)
        #expect(HFSFourCharCode.fromUTI("unknown.uti") == nil)
    }

    @Test func fromExtension() {
        #expect(HFSFourCharCode.fromExtension("txt") == .text)
        #expect(HFSFourCharCode.fromExtension("TEXT") == .text)  // Case insensitive
        #expect(HFSFourCharCode.fromExtension("jpg") == .jpeg)
        #expect(HFSFourCharCode.fromExtension("jpeg") == .jpeg)
        #expect(HFSFourCharCode.fromExtension("gif") == .gif)
        #expect(HFSFourCharCode.fromExtension("png") == .png)
        #expect(HFSFourCharCode.fromExtension("pdf") == .pdf)
        #expect(HFSFourCharCode.fromExtension("mp3") == .mp3)
        #expect(HFSFourCharCode.fromExtension("aif") == .aiff)
        #expect(HFSFourCharCode.fromExtension("aiff") == .aiff)
        #expect(HFSFourCharCode.fromExtension("wav") == .wave)
        #expect(HFSFourCharCode.fromExtension("mov") == .movie)
        #expect(HFSFourCharCode.fromExtension("zip") == .zip)
        #expect(HFSFourCharCode.fromExtension("sit") == .stuffit)
        #expect(HFSFourCharCode.fromExtension("unknown") == .binary)  // Default
    }

    // MARK: - FinderFlags Tests

    @Test func finderFlagsInit() {
        let flags = FinderFlags()
        #expect(flags.rawValue == 0)
    }

    @Test func finderFlagsRawValue() {
        let flags = FinderFlags(rawValue: 0x4000)
        #expect(flags.contains(.isInvisible))
    }

    @Test func finderFlagsConstants() {
        #expect(FinderFlags.isOnDesk.rawValue == 0x0001)
        #expect(FinderFlags.color.rawValue == 0x000E)
        #expect(FinderFlags.requiresSwitchLaunch.rawValue == 0x0020)
        #expect(FinderFlags.isShared.rawValue == 0x0040)
        #expect(FinderFlags.hasNoINITs.rawValue == 0x0080)
        #expect(FinderFlags.hasBeenInited.rawValue == 0x0100)
        #expect(FinderFlags.hasCustomIcon.rawValue == 0x0400)
        #expect(FinderFlags.isStationery.rawValue == 0x0800)
        #expect(FinderFlags.nameLocked.rawValue == 0x1000)
        #expect(FinderFlags.hasBundle.rawValue == 0x2000)
        #expect(FinderFlags.isInvisible.rawValue == 0x4000)
        #expect(FinderFlags.isAlias.rawValue == 0x8000)
    }

    @Test func finderFlagsContains() {
        let flags: FinderFlags = [.isInvisible, .hasBeenInited]
        #expect(flags.contains(.isInvisible))
        #expect(flags.contains(.hasBeenInited))
        #expect(!flags.contains(.isAlias))
    }

    @Test func finderFlagsLabelColor() {
        // Color is bits 1-3 (mask 0x000E)
        let flags = FinderFlags(rawValue: 0x0006)  // Color = 3
        #expect(flags.labelColor == 3)
    }

    @Test func finderFlagsSetLabelColor() {
        var flags = FinderFlags()
        flags.setLabelColor(5)
        #expect(flags.labelColor == 5)
        #expect(flags.rawValue & 0x000E == 0x000A)  // 5 << 1 = 10 = 0x0A
    }

    @Test func finderFlagsSetLabelColorPreservesOtherFlags() {
        var flags: FinderFlags = [.isInvisible, .hasBeenInited]
        flags.setLabelColor(2)
        #expect(flags.contains(.isInvisible))
        #expect(flags.contains(.hasBeenInited))
        #expect(flags.labelColor == 2)
    }

    // MARK: - FinderInfo Tests

    @Test func finderInfoInit() {
        let info = FinderInfo()

        #expect(info.fileType.value == 0)
        #expect(info.creator.value == 0)
        #expect(info.finderFlags.rawValue == 0)
        #expect(info.location.v == 0)
        #expect(info.location.h == 0)
        #expect(info.reservedFolder == 0)
        #expect(info.iconID == 0)
        #expect(info.reserved.count == 6)
        #expect(info.scriptCode == 0)
        #expect(info.extendedFlags == 0)
        #expect(info.commentID == 0)
        #expect(info.homeDirectoryID == 0)
    }

    @Test func finderInfoFromData() {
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

        #expect(info.fileType == .text)
        #expect(info.creator == .simpleText)
        #expect(info.finderFlags.contains(.isInvisible))
        #expect(info.location.v == 100)
        #expect(info.location.h == 200)
    }

    @Test func finderInfoData() {
        var info = FinderInfo()
        info.fileType = .text
        info.creator = .simpleText
        info.finderFlags = [.hasBeenInited]
        info.location = (v: 50, h: 100)

        let data = info.data

        #expect(data.count == 32)

        // Check file type
        #expect(data[0] == 0x54)  // T
        #expect(data[1] == 0x45)  // E
        #expect(data[2] == 0x58)  // X
        #expect(data[3] == 0x54)  // T

        // Check creator
        #expect(data[4] == 0x74)  // t
        #expect(data[5] == 0x74)  // t
        #expect(data[6] == 0x78)  // x
        #expect(data[7] == 0x74)  // t

        // Check flags (hasBeenInited = 0x0100)
        #expect(data[8] == 0x01)
        #expect(data[9] == 0x00)

        // Check location v = 50
        #expect(data[10] == 0x00)
        #expect(data[11] == 0x32)

        // Check location h = 100
        #expect(data[12] == 0x00)
        #expect(data[13] == 0x64)
    }

    @Test func finderInfoRoundTrip() {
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

        #expect(parsed.fileType == original.fileType)
        #expect(parsed.creator == original.creator)
        #expect(parsed.finderFlags.rawValue == original.finderFlags.rawValue)
        #expect(parsed.location.v == original.location.v)
        #expect(parsed.location.h == original.location.h)
        #expect(parsed.iconID == original.iconID)
        #expect(parsed.scriptCode == original.scriptCode)
        #expect(parsed.extendedFlags == original.extendedFlags)
        #expect(parsed.commentID == original.commentID)
        #expect(parsed.homeDirectoryID == original.homeDirectoryID)
    }

    @Test func finderInfoNegativeLocation() {
        var info = FinderInfo()
        info.location = (v: -50, h: -100)

        let data = info.data
        let parsed = FinderInfo(data: data)

        #expect(parsed.location.v == -50)
        #expect(parsed.location.h == -100)
    }

    // MARK: - Directory FinderInfo (DInfo) Tests

    @Test func directoryFinderInfoInit() {
        let info = FinderInfo(isDirectory: true)

        // Directories should return zero for fileType and creator
        #expect(info.fileType.value == 0)
        #expect(info.creator.value == 0)
        #expect(info.isDirectory)
        #expect(info.windowRect != nil)
        #expect(info.windowRect?.top == 0)
        #expect(info.windowRect?.left == 0)
        #expect(info.windowRect?.bottom == 0)
        #expect(info.windowRect?.right == 0)
    }

    @Test func directoryFinderInfoFromData() {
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
        #expect(info.fileType.value == 0)
        #expect(info.creator.value == 0)

        // But should correctly parse windowRect
        #expect(info.windowRect != nil)
        #expect(info.windowRect?.top == 10)
        #expect(info.windowRect?.left == 20)
        #expect(info.windowRect?.bottom == 200)
        #expect(info.windowRect?.right == 300)

        // Common fields should still work
        #expect(info.finderFlags.contains(.isInvisible))
        #expect(info.location.v == 100)
        #expect(info.location.h == 200)
    }

    @Test func directoryFinderInfoIgnoresTypeCreatorSetter() {
        var info = FinderInfo(isDirectory: true)

        // Setting type/creator on directory should be ignored
        info.fileType = .text
        info.creator = .simpleText

        // Should still return zero
        #expect(info.fileType.value == 0)
        #expect(info.creator.value == 0)
    }

    @Test func fileFinderInfoReturnsNilWindowRect() {
        let info = FinderInfo(isDirectory: false)
        #expect(info.windowRect == nil)
    }

    @Test func directoryFinderInfoDataRoundTrip() {
        var original = FinderInfo(isDirectory: true)

        // Set windowRect via direct data manipulation isn't possible through
        // public API yet, but we can verify the raw data is preserved
        original.finderFlags = [.hasBeenInited]
        original.location = (v: 50, h: 100)

        let data = original.data
        let parsed = FinderInfo(data: data, isDirectory: true)

        #expect(parsed.finderFlags.rawValue == original.finderFlags.rawValue)
        #expect(parsed.location.v == original.location.v)
        #expect(parsed.location.h == original.location.h)
        // Type/creator should still be zero
        #expect(parsed.fileType.value == 0)
        #expect(parsed.creator.value == 0)
    }

    @Test func sameDataDifferentInterpretation() {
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
        #expect(fileInfo.fileType == .text)
        #expect(fileInfo.creator == .simpleText)
        #expect(fileInfo.windowRect == nil)

        // Parse as directory
        let dirInfo = FinderInfo(data: data, isDirectory: true)
        #expect(dirInfo.fileType.value == 0)  // Zero for directories
        #expect(dirInfo.creator.value == 0)   // Zero for directories
        #expect(dirInfo.windowRect != nil)
        // The rect values are the raw bytes interpreted as Int16
        #expect(dirInfo.windowRect?.top == 0x5445)  // "TE"
        #expect(dirInfo.windowRect?.left == 0x5854)  // "XT"
    }

    // MARK: - Edge Cases

    @Test func hfsFourCharCodeAllNulls() {
        let code = HFSFourCharCode(0x00000000)
        #expect(code.stringValue == "....")
        #expect(code.bytes == [0, 0, 0, 0])
    }

    @Test func hfsFourCharCodeAllSpaces() {
        let code = HFSFourCharCode("    ")
        #expect(code.value == 0x20202020)
    }

    @Test func hfsFourCharCodeWithHighBitSet() {
        // Characters with bit 7 set (extended ASCII)
        let code = HFSFourCharCode(0x80818283)
        // These are non-printable, should be dots
        #expect(code.stringValue == "....")
    }

    // MARK: - Additional UTI Mapping Tests

    @Test func fromUTIAllMappings() {
        // Test all the UTI mappings that were missing
        #expect(HFSFourCharCode.fromUTI("public.mp3") == .mp3)
        #expect(HFSFourCharCode.fromUTI("public.aiff-audio") == .aiff)
        #expect(HFSFourCharCode.fromUTI("com.microsoft.waveform-audio") == .wave)
        #expect(HFSFourCharCode.fromUTI("com.apple.quicktime-movie") == .movie)
        #expect(HFSFourCharCode.fromUTI("com.pkware.zip-archive") == .zip)
    }

    @Test func uniformTypeIdentifierApplication() {
        #expect(HFSFourCharCode.application.uniformTypeIdentifier == "com.apple.application")
    }

    @Test func fromExtensionAllMappings() {
        // Test extensions that were missing coverage
        #expect(HFSFourCharCode.fromExtension("wave") == .wave)
        #expect(HFSFourCharCode.fromExtension("qt") == .movie)
        #expect(HFSFourCharCode.fromExtension("app") == .application)
        #expect(HFSFourCharCode.fromExtension("application") == .application)
    }

    // MARK: - Directory FinderInfo windowRect Setter Tests

    @Test func directoryFinderInfoSetWindowRect() {
        var info = FinderInfo(isDirectory: true)

        // Set window rect
        info.windowRect = (top: 100, left: 200, bottom: 400, right: 600)

        // Verify the values were set
        #expect(info.windowRect?.top == 100)
        #expect(info.windowRect?.left == 200)
        #expect(info.windowRect?.bottom == 400)
        #expect(info.windowRect?.right == 600)
    }

    @Test func directoryFinderInfoSetWindowRectNegative() {
        var info = FinderInfo(isDirectory: true)

        // Set window rect with negative values
        info.windowRect = (top: -50, left: -100, bottom: 200, right: 300)

        #expect(info.windowRect?.top == -50)
        #expect(info.windowRect?.left == -100)
        #expect(info.windowRect?.bottom == 200)
        #expect(info.windowRect?.right == 300)
    }

    @Test func directoryFinderInfoSetWindowRectRoundTrip() {
        var info = FinderInfo(isDirectory: true)
        info.windowRect = (top: 10, left: 20, bottom: 200, right: 300)
        info.finderFlags = [.hasBeenInited]
        info.location = (v: 50, h: 100)

        let data = info.data
        let parsed = FinderInfo(data: data, isDirectory: true)

        #expect(parsed.windowRect?.top == 10)
        #expect(parsed.windowRect?.left == 20)
        #expect(parsed.windowRect?.bottom == 200)
        #expect(parsed.windowRect?.right == 300)
        #expect(parsed.finderFlags.contains(.hasBeenInited))
        #expect(parsed.location.v == 50)
        #expect(parsed.location.h == 100)
    }

    @Test func fileFinderInfoSetWindowRectIgnored() {
        var info = FinderInfo(isDirectory: false)

        // Setting windowRect on a file should be ignored
        info.windowRect = (top: 100, left: 200, bottom: 400, right: 600)

        // windowRect should still be nil for files
        #expect(info.windowRect == nil)
    }

    @Test func directoryFinderInfoSetWindowRectNilIgnored() {
        var info = FinderInfo(isDirectory: true)
        info.windowRect = (top: 100, left: 200, bottom: 400, right: 600)

        // Setting nil should be ignored (guard fails)
        info.windowRect = nil

        // Values should remain
        #expect(info.windowRect?.top == 100)
    }

    // MARK: - Reading a FourCharCode

    @Test func fourCharCodeParsing() throws {
        let data = Data([0x54, 0x45, 0x58, 0x54])  // "TEXT"
        let result = try data.withParserSpan { input in
            try HFSFourCharCode(parsing: &input)
        }
        #expect(result == HFSFourCharCode.text)
        #expect(result.stringValue == "TEXT")
    }

    @Test func fourCharCodeParsingSequential() throws {
        // "TEXT" followed by "APPL"
        let data = Data([0x54, 0x45, 0x58, 0x54, 0x41, 0x50, 0x50, 0x4C])
        let (type, creator) = try data.withParserSpan { input in
            let type = try HFSFourCharCode(parsing: &input)
            let creator = try HFSFourCharCode(parsing: &input)
            return (type, creator)
        }
        #expect(type == HFSFourCharCode.text)
        #expect(creator == HFSFourCharCode.application)
    }

    @Test func fourCharCodeParsingInsufficientData() throws {
        let data = Data([0x54, 0x45, 0x58])  // Only 3 bytes
        #expect(throws: (any Error).self) {
            try data.withParserSpan { input in
                try HFSFourCharCode(parsing: &input)
            }
        }
    }

    @Test func fourCharCodeParsingZero() throws {
        let data = Data([0x00, 0x00, 0x00, 0x00])
        let result = try data.withParserSpan { input in
            try HFSFourCharCode(parsing: &input)
        }
        #expect(result.value == 0)
    }
}
