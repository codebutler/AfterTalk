// MacBinaryAndBinHexTests.swift
// ClassicMacArchivesTests

import Foundation
import Testing
import ClassicMacFormats
import Utilities
@testable import ClassicMacArchives

@Suite("CRC, MacBinary, and BinHex 4.0")
struct MacBinaryAndBinHexTests {

    // MARK: - Standard CRC Check Vectors

    @Test("Standard CRC-16-CCITT, CRC-16-IBM, CRC-32, and Mac epoch date vectors")
    func standardCheckVectors() {
        let check = Data("123456789".utf8)
        #expect(ClassicMacCRC.ccitt(check) == 0x31C3)
        #expect(ClassicMacCRC.ibm(check) == 0xBB3D)
        #expect(ClassicMacCRC.crc32(check) == 0xCBF4_3926)

        // Mac epoch: Jan 1, 1970 00:00:00 == 2_082_844_800 seconds since 1904-01-01, on the Mac's own clock
        let unixEpoch = ClassicMacDate.date(fromMacTimestamp: 2_082_844_800, in: .gmt)
        #expect(unixEpoch?.timeIntervalSince1970 == 0)
        #expect(ClassicMacDate.macTimestamp(from: Date(timeIntervalSince1970: 0), in: .gmt) == 2_082_844_800)
        #expect(ClassicMacDate.date(fromMacTimestamp: 0) == nil)

        // Disk Copy 4.2 checksum on known words
        let dcData = Data([0x00, 0x02, 0x00, 0x04])
        // word 0 = 2 -> ror1 = 1; word 1 = 1+4=5 -> ror1 = 0x80000002
        #expect(ClassicMacCRC.diskCopy42Checksum(dcData) == 0x8000_0002)
    }

    @Test("Dates in archives are local time")
    func localDates() throws {
        let newYork = try #require(TimeZone(identifier: "America/New_York"))
        let noonInJuly = Date(timeIntervalSince1970: 1_784_131_200) // 2026-07-15 12:00 in New York
        // 2026-07-15 12:00 on the Mac's clock.
        let onTheMac: UInt32 = 1_784_116_800 + 2_082_844_800
        #expect(ClassicMacDate.date(fromMacTimestamp: onTheMac, in: newYork) == noonInJuly)
        #expect(ClassicMacDate.macTimestamp(from: noonInJuly, in: newYork) == onTheMac)

        // The same for the MS-DOS dates of a ZIP archive: hour 12, year 1980 + 46, month 7, day 15.
        let dos = MacZipArchive.dosTimeDate(from: noonInJuly, in: newYork)
        #expect(dos.time == 12 << 11 && dos.date == (46 << 9) | (7 << 5) | 15)
        #expect(MacZipArchive.dateFromDOSTime(time: dos.time, date: dos.date, in: newYork) == noonInJuly)
    }

    // MARK: - MacBinary I/II/III

    @Test("MacBinary III full round-trip preserving forks, MacRoman name, FinderInfo, dates, and comment")
    func macBinaryIIIRoundTrip() throws {
        var flags: FinderFlags = [.hasCustomIcon, .hasBeenInited, .hasBundle]
        flags.setLabelColor(6)

        let created = Date(timeIntervalSince1970: 946_684_800) // 2000-01-01 00:00:00 UTC
        let modified = Date(timeIntervalSince1970: 978_307_200) // 2001-01-01 00:00:00 UTC

        let original = ClassicMacFile(
            filename: "Café ReadMe",
            fileType: ClassicMacFormats.FourCharCode("APPL"),
            creator: ClassicMacFormats.FourCharCode("ttxt"),
            finderFlags: flags,
            location: (v: 42, h: 128),
            folderID: 7,
            isProtected: true,
            scriptCode: 0,
            extendedFlags: 0x04,
            creationDate: created,
            modificationDate: modified,
            dataFork: Data("Hello from Classic Mac OS 9!".utf8),
            resourceFork: Data([0x00, 0x00, 0x01, 0x00, 0xDE, 0xAD, 0xBE, 0xEF, 0xCA, 0xFE]),
            comment: "Classic Mac software archive"
        )

        let encoded = MacBinary.encode(original, version: .v3)
        #expect(MacBinary.detectVersion(encoded) == .v3)
        #expect(ClassicMacArchiveFormat.detect(data: encoded) == .macBinary)

        let decoded = try MacBinary.decode(encoded)
        #expect(decoded == original)
        #expect(decoded.finderInfo.fileType == ClassicMacFormats.FourCharCode("APPL"))
        #expect(decoded.finderInfo.creator == ClassicMacFormats.FourCharCode("ttxt"))
        #expect(decoded.finderInfo.finderFlags.labelColor == 6)
        #expect(decoded.finderInfo.location.v == 42)
        #expect(decoded.finderInfo.location.h == 128)
    }

    @Test("MacBinary II round-trip and CRC mismatch detection")
    func macBinaryIIAndCRCCheck() throws {
        let original = ClassicMacFile(
            filename: "SimpleText",
            fileType: ClassicMacFormats.FourCharCode("APPL"),
            creator: ClassicMacFormats.FourCharCode("ttxt"),
            finderFlags: [.hasBundle],
            dataFork: Data(repeating: 0x5A, count: 300),
            resourceFork: Data(repeating: 0xA5, count: 150)
        )

        var encoded = MacBinary.encode(original, version: .v2)
        #expect(MacBinary.detectVersion(encoded) == .v2)

        let decoded = try MacBinary.decode(encoded)
        #expect(decoded.filename == "SimpleText")
        #expect(decoded.dataFork == original.dataFork)
        #expect(decoded.resourceFork == original.resourceFork)

        // Corrupt a header byte -> CRC mismatch must throw
        encoded[65] ^= 0xFF
        #expect(throws: ClassicMacArchiveError.self) {
            _ = try MacBinary.decode(encoded)
        }
    }

    /// `writeMacBinary` in Retro68's ResourceFile.cc fills in the CRC, but not the two version bytes before it.
    @Test("A MacBinary file from the Retro68 compiler is recognized")
    func macBinaryFromRetro68() throws {
        var encoded = MacBinary.encode(
            ClassicMacFile(
                filename: "AfterTalk Chat",
                fileType: ClassicMacFormats.FourCharCode("APPL"),
                creator: ClassicMacFormats.FourCharCode("ATch"),
                dataFork: Data(),
                resourceFork: Data(repeating: 0xA5, count: 150)
            ), version: .v2)
        encoded.replaceSubrange(122..<124, with: [0, 0])
        // The old CRC is of other bytes.
        #expect(MacBinary.detectVersion(encoded) == nil)

        let crc = ClassicMacCRC.ccitt(encoded.subdata(in: 0..<124))
        encoded.replaceSubrange(124..<126, with: [UInt8(crc >> 8), UInt8(crc & 0xFF)])
        #expect(MacBinary.detectVersion(encoded) == .v2)
        #expect(try MacBinary.decode(encoded).resourceFork.count == 150)
    }

    @Test("MacBinary I heuristic detection and decoding")
    func macBinaryIHeuristic() throws {
        let original = ClassicMacFile(
            filename: "LegacyApp",
            fileType: ClassicMacFormats.FourCharCode("TEXT"),
            creator: ClassicMacFormats.FourCharCode("MACA"),
            finderFlags: [.hasBeenInited], // high byte only in MacBinary I
            dataFork: Data("MacBinary I payload".utf8),
            resourceFork: Data([1, 2, 3, 4])
        )
        let encoded = MacBinary.encode(original, version: .v1)
        #expect(MacBinary.detectVersion(encoded) == .v1)

        let decoded = try MacBinary.decode(encoded)
        #expect(decoded.filename == "LegacyApp")
        #expect(decoded.fileType == ClassicMacFormats.FourCharCode("TEXT"))
        #expect(decoded.creator == ClassicMacFormats.FourCharCode("MACA"))
        #expect(decoded.dataFork == original.dataFork)
        #expect(decoded.resourceFork == original.resourceFork)
    }

    // MARK: - BinHex 4.0

    @Test("BinHex 4.0 round-trip with email preamble, CRLF line endings, RLE90 runs, and literal 0x90")
    func binHex4RoundTrip() throws {
        var dataFork = Data()
        dataFork.append(contentsOf: "Header ".utf8)
        dataFork.append(contentsOf: repeatElement(UInt8(0x41), count: 20)) // RLE90 run
        dataFork.append(0x90) // literal 0x90
        dataFork.append(contentsOf: repeatElement(UInt8(0x90), count: 7))  // repeated literal 0x90
        dataFork.append(contentsOf: " Tail".utf8)

        let rsrcFork = Data([0x00, 0x00, 0x01, 0x00] + Array(repeating: UInt8(0x00), count: 40) + [0x12, 0x34])

        var flags: FinderFlags = [.hasBundle, .hasCustomIcon]
        flags.setLabelColor(3)
        let original = ClassicMacFile(
            filename: "ResEdit 2.1.3",
            fileType: ClassicMacFormats.FourCharCode("APPL"),
            creator: ClassicMacFormats.FourCharCode("RSED"),
            finderFlags: flags,
            dataFork: dataFork,
            resourceFork: rsrcFork
        )

        let encoded = BinHex4.encode(original)
        // Wrap with email noise and CRLF line breaks
        let wrappedString = "From: vintage@apple.com\r\nSubject: ResEdit\r\n\r\n"
            + (String(data: encoded, encoding: .ascii) ?? "").replacingOccurrences(of: "\n", with: "\r\n")
            + "\r\n-- \r\nSent from Quadra 800\r\n"
        let wrappedData = Data(wrappedString.utf8)

        #expect(BinHex4.isBinHex(wrappedData))
        #expect(ClassicMacArchiveFormat.detect(data: wrappedData) == .binHex)

        let decoded = try BinHex4.decode(wrappedData)
        #expect(decoded.filename == original.filename)
        #expect(decoded.fileType == original.fileType)
        #expect(decoded.creator == original.creator)
        #expect(decoded.finderFlags == original.finderFlags)
        #expect(decoded.dataFork == original.dataFork)
        #expect(decoded.resourceFork == original.resourceFork)
    }

    @Test("BinHex 4.0 rejects corrupted CRC")
    func binHex4CorruptedCRC() throws {
        let original = ClassicMacFile(
            filename: "Test.txt",
            fileType: .text,
            creator: .simpleText,
            dataFork: Data("Hello BinHex CRC test!".utf8),
            resourceFork: Data([0xAA, 0xBB, 0xCC, 0xDD])
        )
        var encodedStr = String(data: BinHex4.encode(original), encoding: .ascii)!
        // Flip one valid alphabet character inside the body between the two colons
        let firstColon = encodedStr.firstIndex(of: ":")!
        let targetIdx = encodedStr.index(firstColon, offsetBy: 12)
        let replacement: Character = (encodedStr[targetIdx] == "A") ? "B" : "A"
        encodedStr.replaceSubrange(targetIdx...targetIdx, with: String(replacement))

        #expect(throws: ClassicMacArchiveError.self) {
            _ = try BinHex4.decode(Data(encodedStr.utf8))
        }
    }

    @Test("MacBinary and BinHex 4.0 preserve full 63-byte filenames without 31-byte HFS truncation")
    func full63ByteFilenamePreservation() throws {
        // 63-byte MacRoman filename (well over HFS's 31-byte limit)
        let name63 = String(repeating: "A", count: 55) + "_1234567"
        #expect(name63.count == 63)

        let original = ClassicMacFile(
            filename: name63,
            fileType: ClassicMacFormats.FourCharCode("TEXT"),
            creator: ClassicMacFormats.FourCharCode("ttxt"),
            dataFork: Data("Long filename payload".utf8)
        )

        let mbDecoded = try MacBinary.decode(MacBinary.encode(original, version: .v3))
        #expect(mbDecoded.filename == name63)

        let hqxDecoded = try BinHex4.decode(BinHex4.encode(original))
        #expect(hqxDecoded.filename == name63)
    }

    @Test("BinHex 4.0 RLE90 decoder enforces maxDecodedBytes budget before expanding RLE bombs")
    func binHexRLEBombRejected() {
        // 1 literal byte + ten 255-byte RLE runs = 2541 bytes from only 21 compressed bytes
        var rleBomb = Data([0x41])
        for _ in 0..<10 {
            rleBomb.append(contentsOf: [0x90, 0xFF])
        }

        #expect(throws: ClassicMacArchiveError.self) {
            _ = try BinHex4.decodeRLE90(rleBomb, maxDecodedBytes: 128)
        }

        // Also test via full BinHex4.decode with a tight maxDecodedBytes budget
        let file = ClassicMacFile(
            filename: "Large.txt",
            fileType: ClassicMacFormats.FourCharCode("TEXT"),
            creator: ClassicMacFormats.FourCharCode("ttxt"),
            dataFork: Data(repeating: 0x42, count: 500)
        )
        let hqx = BinHex4.encode(file)
        #expect(throws: ClassicMacArchiveError.self) {
            _ = try BinHex4.decode(hqx, maxDecodedBytes: 128)
        }
    }
}
