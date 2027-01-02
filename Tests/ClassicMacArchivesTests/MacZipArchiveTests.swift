// MacZipArchiveTests.swift
// ClassicMacArchivesTests

import Dispatch
import Foundation
import Testing
import ClassicMacFormats
import Utilities
@testable import ClassicMacArchives

@Suite("MacZipArchive (__MACOSX AppleDouble) and Pure-Swift DEFLATE")
struct MacZipArchiveTests {

    // MARK: - Pure-Swift DEFLATE Codec

    @Test("DEFLATE round-trip across empty, tiny, repetitive, and pseudo-random payloads")
    func deflateRoundTrip() throws {
        let empty = Data()
        let emptyDeflated = DeflateCodec.deflateRaw(empty)
        #expect(try inflated(emptyDeflated) == empty)

        let tiny = Data([0x42])
        #expect(try inflated(DeflateCodec.deflateRaw(tiny)) == tiny)

        // Repetitive text should compress strongly (fixed Huffman + LZ77 hash chains)
        let repetitive = Data(String(repeating: "AfterTalk Classic Mac OS 9 AppleTalk Filing Protocol! ", count: 200).utf8)
        let repDeflated = DeflateCodec.deflateRaw(repetitive)
        #expect(repDeflated.count < repetitive.count / 5)
        #expect(try inflated(repDeflated) == repetitive)

        // Run-length overlap (length > distance == 1 and distance == 4)
        var patterned = Data(repeating: 0xAA, count: 4096)
        for i in 0..<2048 {
            patterned.append(UInt8(i % 4))
        }
        let patDeflated = DeflateCodec.deflateRaw(patterned)
        #expect(patDeflated.count < patterned.count / 4)
        #expect(try inflated(patDeflated) == patterned)

        // Pseudo-random incompressible buffer (deterministic LCG)
        var state: UInt64 = 0x1234_5678_9ABC_DEF0
        var randomBytes = [UInt8](repeating: 0, count: 8192)
        for i in 0..<randomBytes.count {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            randomBytes[i] = UInt8((state >> 33) & 0xFF)
        }
        let randomData = Data(randomBytes)
        #expect(try inflated(DeflateCodec.deflateRaw(randomData)) == randomData)
    }

    // MARK: - AppleDouble Entry ID 8 Dates

    @Test("AppleDouble v2 round-trip preserves FinderInfo, ResourceFork, and Entry ID 8 dates")
    func appleDoubleWithDatesRoundTrip() {
        var fi = FinderInfo(isDirectory: false)
        fi.fileType = ClassicMacFormats.FourCharCode("APPL")
        fi.creator = ClassicMacFormats.FourCharCode("RSED")
        fi.finderFlags = [.hasBundle, .hasCustomIcon]
        fi.finderFlags.setLabelColor(4)
        fi.location = (v: 64, h: 120)

        let rsrc = Data([0x00, 0x00, 0x01, 0x00, 0xDE, 0xAD, 0xBE, 0xEF])
        let created = Date(timeIntervalSince1970: 946_684_800)  // 2000-01-01 00:00:00 UTC
        let modified = Date(timeIntervalSince1970: 1_000_000_000) // 2001-09-09 01:46:40 UTC
        let dates = AppleDouble.FileDates(creationDate: created, modificationDate: modified)

        let encoded = AppleDouble.build(finderInfo: fi.data, resourceFork: rsrc, dates: dates)
        let parsed = AppleDouble.parse(encoded)
        #expect(parsed != nil)
        #expect(parsed?.finderInfo == fi.data)
        #expect(parsed?.resourceFork == rsrc)
        #expect(parsed?.dates?.creationDate == created)
        #expect(parsed?.dates?.modificationDate == modified)
        #expect(parsed?.dates?.backupDate == nil)
        #expect(parsed?.dates?.accessDate == nil)

        // Verify MacZipArchive.parse reads Entry ID 8 dates from a third-party __MACOSX sidecar
        // even when the ZIP entry carries no 0x5455 Extended Timestamp extra field.
        let zipWithAD8 = buildMultiEntryRawTestZip(entries: [
            (name: "LegacyDoc", payload: Data("Hello".utf8)),
            (name: "__MACOSX/._LegacyDoc", payload: encoded),
        ])
        let parsedZip = try! MacZipArchive.parse(zipWithAD8)
        #expect(parsedZip.hasMacOSXMetadata)
        #expect(parsedZip.entries.count == 1)
        #expect(parsedZip.entries[0].creationDate == created)
        #expect(parsedZip.entries[0].modificationDate == modified)
        #expect(parsedZip.entries[0].resourceFork == rsrc)
        #expect(parsedZip.entries[0].finderInfo?.data == fi.data)
    }

    // MARK: - Single File Round-Trip

    @Test("Single Classic Mac file round-trips losslessly with data fork, resource fork, FinderInfo, and dates")
    func singleFileRoundTrip() throws {
        var flags: FinderFlags = [.hasCustomIcon, .hasBeenInited, .hasBundle]
        flags.setLabelColor(6)

        let created = Date(timeIntervalSince1970: 946_684_800)  // 2000-01-01 00:00:00 UTC
        let modified = Date(timeIntervalSince1970: 978_307_200) // 2001-01-01 00:00:00 UTC

        let original = ClassicMacFile(
            filename: "ResEdit 2.1.3",
            fileType: ClassicMacFormats.FourCharCode("APPL"),
            creator: ClassicMacFormats.FourCharCode("RSED"),
            finderFlags: flags,
            location: (v: 48, h: 96),
            folderID: 3,
            scriptCode: 0,
            extendedFlags: 0x02,
            creationDate: created,
            modificationDate: modified,
            dataFork: Data(String(repeating: "68k PowerPC code fork payload\n", count: 64).utf8),
            resourceFork: Data([0x00, 0x00, 0x01, 0x00]) + Data(repeating: 0x5A, count: 512)
        )

        for compress in [true, false] {
            let zipData = try MacZipArchive.encode(original, compress: compress)
            #expect(MacZipArchive.isZip(zipData))
            #expect(MacZipArchive.containsMacOSXMetadata(zipData))
            #expect(ClassicMacArchiveFormat.detect(data: zipData) == .macZip)
            #expect(ClassicMacArchiveFormat.detect(filename: "ResEdit.zip") == .macZip)

            let parsed = try MacZipArchive.parse(zipData)
            #expect(parsed.hasMacOSXMetadata)
            #expect(parsed.entries.count == 1)

            let entry = try #require(parsed.entries.first)
            #expect(entry.pathComponents == ["ResEdit 2.1.3"])
            #expect(!entry.isDirectory)
            #expect(entry.hasAppleDoubleMetadata)
            #expect(entry.dataFork == original.dataFork)
            #expect(entry.resourceFork == original.resourceFork)
            #expect(entry.finderInfo?.data == original.finderInfo.data)
            #expect(entry.creationDate == created)
            #expect(entry.modificationDate == modified)

            let restored = entry.toClassicMacFile()
            #expect(restored == original)
        }
    }

    // MARK: - Nested Folder Tree Round-Trip

    @Test("Nested folder tree round-trips with mixed forked/plain files, folder FinderInfo, and timestamps")
    func nestedFolderTreeRoundTrip() throws {
        let dirDate = Date(timeIntervalSince1970: 960_000_000)
        let appCreate = Date(timeIntervalSince1970: 950_000_000)
        let appMod = Date(timeIntervalSince1970: 955_000_000)
        let txtMod = Date(timeIntervalSince1970: 965_000_000)

        var rootDirFI = FinderInfo(isDirectory: true)
        rootDirFI.finderFlags.setLabelColor(2)
        rootDirFI.windowRect = (top: 60, left: 80, bottom: 380, right: 560)

        var appFI = FinderInfo(isDirectory: false)
        appFI.fileType = ClassicMacFormats.FourCharCode("APPL")
        appFI.creator = ClassicMacFormats.FourCharCode("ttxt")
        appFI.finderFlags = [.hasBundle]

        var docFI = FinderInfo(isDirectory: false)
        docFI.fileType = ClassicMacFormats.FourCharCode("TEXT")
        docFI.creator = ClassicMacFormats.FourCharCode("ttxt")

        let inputEntries: [MacZipEntry] = [
            MacZipEntry(
                pathComponents: ["Macintosh Apps"],
                isDirectory: true,
                finderInfo: rootDirFI,
                creationDate: dirDate,
                modificationDate: dirDate
            ),
            MacZipEntry(
                pathComponents: ["Macintosh Apps", "Tools"],
                isDirectory: true,
                creationDate: dirDate,
                modificationDate: dirDate
            ),
            MacZipEntry(
                pathComponents: ["Macintosh Apps", "Tools", "SimpleText"],
                isDirectory: false,
                dataFork: Data("SimpleText data".utf8),
                resourceFork: Data(repeating: 0xCC, count: 1024),
                finderInfo: appFI,
                creationDate: appCreate,
                modificationDate: appMod
            ),
            MacZipEntry(
                pathComponents: ["Macintosh Apps", "ReadMe.txt"],
                isDirectory: false,
                dataFork: Data("Welcome to Classic Mac OS 9!\r".utf8),
                resourceFork: Data(),
                finderInfo: docFI,
                creationDate: appCreate,
                modificationDate: txtMod
            ),
            // Plain file with no resource fork and no FinderInfo -> no sidecar required
            MacZipEntry(
                pathComponents: ["Macintosh Apps", "plain.dat"],
                isDirectory: false,
                dataFork: Data([0x01, 0x02, 0x03, 0x04]),
                resourceFork: Data(),
                finderInfo: nil,
                creationDate: nil,
                modificationDate: txtMod
            ),
        ]

        let zipData = try MacZipArchive.encode(inputEntries, compress: true)
        #expect(MacZipArchive.containsMacOSXMetadata(zipData))

        let parsed = try MacZipArchive.parse(zipData)
        #expect(parsed.hasMacOSXMetadata)
        #expect(parsed.entries.count == inputEntries.count)

        let byPath = Dictionary(uniqueKeysWithValues: parsed.entries.map { ($0.relativePath, $0) })

        let rootDir = try #require(byPath["Macintosh Apps"])
        #expect(rootDir.isDirectory)
        #expect(rootDir.finderInfo?.data == rootDirFI.data)
        #expect(rootDir.creationDate == dirDate)
        #expect(rootDir.modificationDate == dirDate)

        let toolsDir = try #require(byPath["Macintosh Apps/Tools"])
        #expect(toolsDir.isDirectory)
        #expect(!toolsDir.hasAppleDoubleMetadata)

        let app = try #require(byPath["Macintosh Apps/Tools/SimpleText"])
        #expect(!app.isDirectory)
        #expect(app.hasAppleDoubleMetadata)
        #expect(app.dataFork == Data("SimpleText data".utf8))
        #expect(app.resourceFork == Data(repeating: 0xCC, count: 1024))
        #expect(app.finderInfo?.data == appFI.data)
        #expect(app.creationDate == appCreate)
        #expect(app.modificationDate == appMod)

        let readme = try #require(byPath["Macintosh Apps/ReadMe.txt"])
        #expect(readme.hasAppleDoubleMetadata)
        #expect(readme.resourceFork.isEmpty)
        #expect(readme.finderInfo?.data == docFI.data)

        let plain = try #require(byPath["Macintosh Apps/plain.dat"])
        #expect(!plain.hasAppleDoubleMetadata)
        #expect(plain.finderInfo == nil)
        #expect(plain.resourceFork.isEmpty)
        #expect(plain.dataFork == Data([0x01, 0x02, 0x03, 0x04]))
        #expect(plain.modificationDate == txtMod)
    }

    // MARK: - Plain ZIP Without __MACOSX

    @Test("Plain .zip without __MACOSX sidecars parses cleanly with hasMacOSXMetadata == false")
    func plainZipWithoutMacOSX() throws {
        let entries = [
            MacZipEntry(pathComponents: ["docs"], isDirectory: true),
            MacZipEntry(
                pathComponents: ["docs", "notes.txt"],
                isDirectory: false,
                dataFork: Data("Just plain UTF-8 text without any Mac metadata.".utf8)
            ),
        ]

        let zipData = try MacZipArchive.encode(entries, compress: true)
        #expect(MacZipArchive.isZip(zipData))
        #expect(!MacZipArchive.containsMacOSXMetadata(zipData))

        let parsed = try MacZipArchive.parse(zipData)
        #expect(!parsed.hasMacOSXMetadata)
        #expect(parsed.entries.count == 2)
        #expect(parsed.entries[0].isDirectory)
        #expect(parsed.entries[1].relativePath == "docs/notes.txt")
        #expect(parsed.entries[1].dataFork == Data("Just plain UTF-8 text without any Mac metadata.".utf8))
        #expect(parsed.entries[1].resourceFork.isEmpty)
        #expect(parsed.entries[1].finderInfo == nil)
        #expect(!parsed.entries[1].hasAppleDoubleMetadata)
    }

    @Test("Size limits count the forks, not the Finder information, and apply before a file is unpacked")
    func sizeLimits() throws {
        var finderInfo = FinderInfo(isDirectory: false)
        finderInfo.fileType = ClassicMacFormats.FourCharCode(0x5445_5854) // 'TEXT'
        let zip = try MacZipArchive.encode([
            MacZipEntry(
                pathComponents: ["a"], isDirectory: false, dataFork: Data(count: 6000),
                resourceFork: Data(count: 5000), finderInfo: finderInfo
            ),
        ])
        #expect(try MacZipArchive.parse(zip, maxEntryBytes: 6000, maxTotalBytes: 11000).entries.count == 1)
        for (entry, total) in [(5999, 11000), (6000, 5999), (6000, 6500)] {
            var unpacked = 0
            #expect(throws: ClassicMacArchiveError.self) {
                _ = try MacZipArchive.parse(
                    zip, maxEntryBytes: entry, maxTotalBytes: total, maxEntries: 10, skippingUnsupported: false,
                    expandedBytes: &unpacked
                )
            }
            #expect(unpacked <= total, "\(entry), \(total)")
        }
    }

    // MARK: - Path Traversal & Corruption Security Guards

    @Test("Rejects path traversal, absolute paths, backslashes, and NUL bytes during parse")
    func pathTraversalRejection() throws {
        let dangerousPaths = [
            "../evil.txt",
            "folder/../../escape.txt",
            "/etc/passwd",
            "\\windows\\system32\\cmd.exe",
            "dir/./sneaky.txt",
            "../\u{301}evil.txt",
            "/\u{301}evil.txt",
            "a\\\u{301}evil.txt",
            "bad\0name.txt",
        ]

        for badPath in dangerousPaths {
            let craftedZip = buildRawTestZip(entryName: badPath, payload: Data("nope".utf8))
            #expect(throws: ClassicMacArchiveError.self) {
                _ = try MacZipArchive.parse(craftedZip)
            }
        }
    }

    @Test("Rejects CRC-32 mismatch, encrypted entries, and unsupported compression methods")
    func integrityAndFeatureGuards() throws {
        // 1. CRC mismatch
        var badCRC = buildRawTestZip(entryName: "hello.txt", payload: Data("Hello!".utf8))
        // Corrupt the stored payload byte right after the 30-byte local header + 9-byte filename
        badCRC[39] ^= 0xFF
        #expect(throws: ClassicMacArchiveError.self) {
            _ = try MacZipArchive.parse(badCRC)
        }

        // 2. Encrypted entry (general purpose bit 0 = 0x0001)
        let encrypted = buildRawTestZip(entryName: "secret.txt", payload: Data("abc".utf8), flags: 0x0001)
        #expect(throws: ClassicMacArchiveError.self) {
            _ = try MacZipArchive.parse(encrypted)
        }

        // 3. Unsupported compression method (e.g. 99 = AES)
        let badMethod = buildRawTestZip(entryName: "aes.txt", payload: Data("abc".utf8), method: 99)
        #expect(throws: ClassicMacArchiveError.self) {
            _ = try MacZipArchive.parse(badMethod)
        }
    }

    @Test("A directory with fewer entries than announced is refused, and unknown methods can be skipped")
    func incompleteArchives() throws {
        var short = try MacZipArchive.encode([MacZipEntry(pathComponents: ["a"], dataFork: Data("a".utf8))])
        // Entry counts in the end-of-central-directory record, at offsets 8 and 10 of the last 22 bytes.
        short[short.count - 14] = 9
        short[short.count - 12] = 9
        #expect(throws: ClassicMacArchiveError.self) { _ = try MacZipArchive.parse(short) }

        // Two files, the first with an unknown method in its local and central header.
        var mixed = try MacZipArchive.encode([
            MacZipEntry(pathComponents: ["odd"], dataFork: Data("odd".utf8)),
            MacZipEntry(pathComponents: ["fine"], dataFork: Data("fine".utf8)),
        ], compress: false)
        mixed[8] = 99
        let central = try #require(mixed.range(of: Data([0x50, 0x4B, 0x01, 0x02])))
        mixed[central.lowerBound + 10] = 99
        #expect(throws: ClassicMacArchiveError.self) { _ = try MacZipArchive.parse(mixed) }
        let archive = try MacZipArchive.parse(mixed, skippingUnsupported: true)
        #expect(archive.entries.map(\.pathComponents) == [["fine"]])
        #expect(archive.skippedEntries == ["odd"])
    }

    // MARK: - macOS Native ditto / unzip Interop Tests

    #if os(macOS)
    /// Runs a host command off Swift's cooperative thread pool so blocking `Process.waitUntilExit()`
    /// never stalls `LIBDISPATCH_COOPERATIVE_POOL_STRICT=1` runners.
    private static func runExternalCommand(executablePath: String, arguments: [String]) async throws -> Int32 {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let proc = Process()
                    proc.executableURL = URL(fileURLWithPath: executablePath)
                    proc.arguments = arguments
                    proc.standardOutput = Pipe()
                    proc.standardError = Pipe()
                    try proc.run()
                    proc.waitUntilExit()
                    continuation.resume(returning: proc.terminationStatus)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    @Test("Generated Mac .zip passes /usr/bin/unzip -t and /usr/bin/ditto -xk restores resource fork + FinderInfo")
    func macOSDittoAndUnzipInterop() async throws {
        let fm = FileManager.default
        let tmpRoot = fm.temporaryDirectory.appendingPathComponent("aftertalk-maczip-interop-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmpRoot) }

        var flags: FinderFlags = [.hasBundle, .hasCustomIcon]
        flags.setLabelColor(5)
        let original = ClassicMacFile(
            filename: "ClassicApp",
            fileType: ClassicMacFormats.FourCharCode("APPL"),
            creator: ClassicMacFormats.FourCharCode("AFTK"),
            finderFlags: flags,
            location: (v: 20, h: 40),
            creationDate: Date(timeIntervalSince1970: 946_684_800),
            modificationDate: Date(timeIntervalSince1970: 978_307_200),
            dataFork: Data(String(repeating: "Classic Mac executable data fork ", count: 50).utf8),
            resourceFork: Data([0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x20]) + Data(repeating: 0x77, count: 280)
        )

        let entries: [MacZipEntry] = [
            MacZipEntry(pathComponents: ["Suite"], isDirectory: true),
            MacZipEntry(pathComponents: ["Suite", original.filename], file: original),
        ]
        let zipBytes = try MacZipArchive.encode(entries, compress: true)
        let zipURL = tmpRoot.appendingPathComponent("Suite.zip")
        try zipBytes.write(to: zipURL)

        // 1. Validate ZIP structure and CRC-32 with system `/usr/bin/unzip -t`
        let unzipStatus = try await Self.runExternalCommand(
            executablePath: "/usr/bin/unzip",
            arguments: ["-t", zipURL.path]
        )
        #expect(unzipStatus == 0)

        // 2. Extract with `/usr/bin/ditto -xk` (same engine as macOS Finder Archive Utility)
        let extractDir = tmpRoot.appendingPathComponent("extracted", isDirectory: true)
        try fm.createDirectory(at: extractDir, withIntermediateDirectories: true)
        let dittoStatus = try await Self.runExternalCommand(
            executablePath: "/usr/bin/ditto",
            arguments: ["-xk", zipURL.path, extractDir.path]
        )
        #expect(dittoStatus == 0)

        let extractedApp = extractDir.appendingPathComponent("Suite/ClassicApp")
        #expect(fm.fileExists(atPath: extractedApp.path))
        #expect(try Data(contentsOf: extractedApp) == original.dataFork)

        // Verify macOS Finder/ditto restored native ResourceFork & 32-byte FinderInfo xattrs!
        let restoredRsrc = MetadataPreserver.readResourceFork(at: extractedApp.path)
        #expect(restoredRsrc == original.resourceFork)

        let restoredFI = MetadataPreserver.getFinderInfo(at: extractedApp.path)
        #expect(restoredFI?.fileType == ClassicMacFormats.FourCharCode("APPL"))
        #expect(restoredFI?.creator == ClassicMacFormats.FourCharCode("AFTK"))
        #expect(restoredFI?.finderFlags == flags)
        #expect(restoredFI?.data == original.finderInfo.data)
    }

    @Test("Parses real macOS /usr/bin/ditto -ck --sequesterRsrc archive (bit-3 data descriptors + __MACOSX ATTR)")
    func parseRealMacOSDittoArchive() async throws {
        let fm = FileManager.default
        let tmpRoot = fm.temporaryDirectory.appendingPathComponent("aftertalk-ditto-src-\(UUID().uuidString)", isDirectory: true)
        let srcFolder = tmpRoot.appendingPathComponent("DemoFolder", isDirectory: true)
        try fm.createDirectory(at: srcFolder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmpRoot) }

        let srcFile = srcFolder.appendingPathComponent("ReadMe")
        let expectedData = Data("Created on macOS and zipped with ditto -ck --sequesterRsrc\r".utf8)
        let expectedRsrc = Data([0x00, 0x00, 0x01, 0x00, 0xDE, 0xAD, 0xBE, 0xEF, 0x11, 0x22, 0x33, 0x44])
        var expectedFI = FinderInfo(isDirectory: false)
        expectedFI.fileType = ClassicMacFormats.FourCharCode("TEXT")
        expectedFI.creator = ClassicMacFormats.FourCharCode("ttxt")
        expectedFI.finderFlags = [.hasCustomIcon]
        expectedFI.finderFlags.setLabelColor(3)

        try expectedData.write(to: srcFile)
        try expectedRsrc.write(to: URL(fileURLWithPath: srcFile.path + "/..namedfork/rsrc"))
        MetadataPreserver.setFinderInfo(expectedFI, at: srcFile.path)

        let dittoZip = tmpRoot.appendingPathComponent("DemoFolder.zip")
        let dittoStatus = try await Self.runExternalCommand(
            executablePath: "/usr/bin/ditto",
            arguments: ["-ck", "--sequesterRsrc", "--keepParent", srcFolder.path, dittoZip.path]
        )
        #expect(dittoStatus == 0)

        let zipData = try Data(contentsOf: dittoZip)
        #expect(MacZipArchive.isZip(zipData))
        #expect(MacZipArchive.containsMacOSXMetadata(zipData))

        let parsed = try MacZipArchive.parse(zipData)
        #expect(parsed.hasMacOSXMetadata)

        let fileEntry = try #require(parsed.entries.first(where: { $0.relativePath == "DemoFolder/ReadMe" }))
        #expect(fileEntry.hasAppleDoubleMetadata)
        #expect(fileEntry.dataFork == expectedData)
        #expect(fileEntry.resourceFork == expectedRsrc)
        #expect(fileEntry.finderInfo?.fileType == ClassicMacFormats.FourCharCode("TEXT"))
        #expect(fileEntry.finderInfo?.creator == ClassicMacFormats.FourCharCode("ttxt"))
        #expect(fileEntry.finderInfo?.finderFlags.labelColor == 3)
        #expect(fileEntry.finderInfo?.data == expectedFI.data)
    }
    #endif

    // MARK: - Raw ZIP Builder Helper for Negative Tests

    /// Minimal single-entry raw ZIP builder that bypasses `MacZipArchive.encode`'s path/flag validation
    /// so negative tests can craft traversal paths, encrypted flags, and unsupported methods.
    private func buildRawTestZip(
        entryName: String,
        payload: Data,
        flags: UInt16 = 0x0800,
        method: UInt16 = 0
    ) -> Data {
        let nameBytes = Data(entryName.utf8)
        let crc = ClassicMacCRC.crc32(payload)
        var out = Data()

        func u16(_ v: UInt16) {
            out.append(UInt8(v & 0xFF))
            out.append(UInt8((v >> 8) & 0xFF))
        }
        func u32(_ v: UInt32) {
            out.append(UInt8(v & 0xFF))
            out.append(UInt8((v >> 8) & 0xFF))
            out.append(UInt8((v >> 16) & 0xFF))
            out.append(UInt8((v >> 24) & 0xFF))
        }

        // Local File Header
        u32(0x0403_4B50)
        u16(20)
        u16(flags)
        u16(method)
        u16(0)
        u16(0x0021)
        u32(crc)
        u32(UInt32(payload.count))
        u32(UInt32(payload.count))
        u16(UInt16(nameBytes.count))
        u16(0)
        out.append(nameBytes)
        out.append(payload)

        let cdStart = UInt32(out.count)
        // Central Directory Header
        u32(0x0201_4B50)
        u16(0x0314)
        u16(20)
        u16(flags)
        u16(method)
        u16(0)
        u16(0x0021)
        u32(crc)
        u32(UInt32(payload.count))
        u32(UInt32(payload.count))
        u16(UInt16(nameBytes.count))
        u16(0)
        u16(0)
        u16(0)
        u16(0)
        u32(UInt32(0o100644) << 16)
        u32(0)
        out.append(nameBytes)

        let cdSize = UInt32(out.count) - cdStart
        // EOCD
        u32(0x0605_4B50)
        u16(0)
        u16(0)
        u16(1)
        u16(1)
        u32(cdSize)
        u32(cdStart)
        u16(0)
        return out
    }

    private func buildMultiEntryRawTestZip(entries: [(name: String, payload: Data)]) -> Data {
        var out = Data()
        var cd = Data()

        func appendU16(_ buf: inout Data, _ v: UInt16) {
            buf.append(UInt8(v & 0xFF))
            buf.append(UInt8((v >> 8) & 0xFF))
        }
        func appendU32(_ buf: inout Data, _ v: UInt32) {
            buf.append(UInt8(v & 0xFF))
            buf.append(UInt8((v >> 8) & 0xFF))
            buf.append(UInt8((v >> 16) & 0xFF))
            buf.append(UInt8((v >> 24) & 0xFF))
        }

        for item in entries {
            let nameBytes = Data(item.name.utf8)
            let crc = ClassicMacCRC.crc32(item.payload)
            let localOffset = UInt32(out.count)

            appendU32(&out, 0x0403_4B50)
            appendU16(&out, 20)
            appendU16(&out, 0x0800)
            appendU16(&out, 0)
            appendU16(&out, 0)
            appendU16(&out, 0x0021)
            appendU32(&out, crc)
            appendU32(&out, UInt32(item.payload.count))
            appendU32(&out, UInt32(item.payload.count))
            appendU16(&out, UInt16(nameBytes.count))
            appendU16(&out, 0)
            out.append(nameBytes)
            out.append(item.payload)

            appendU32(&cd, 0x0201_4B50)
            appendU16(&cd, 0x0314)
            appendU16(&cd, 20)
            appendU16(&cd, 0x0800)
            appendU16(&cd, 0)
            appendU16(&cd, 0)
            appendU16(&cd, 0x0021)
            appendU32(&cd, crc)
            appendU32(&cd, UInt32(item.payload.count))
            appendU32(&cd, UInt32(item.payload.count))
            appendU16(&cd, UInt16(nameBytes.count))
            appendU16(&cd, 0)
            appendU16(&cd, 0)
            appendU16(&cd, 0)
            appendU16(&cd, 0)
            appendU32(&cd, UInt32(0o100644) << 16)
            appendU32(&cd, localOffset)
            cd.append(nameBytes)
        }

        let cdStart = UInt32(out.count)
        let cdSize = UInt32(cd.count)
        out.append(cd)
        appendU32(&out, 0x0605_4B50)
        appendU16(&out, 0)
        appendU16(&out, 0)
        appendU16(&out, UInt16(entries.count))
        appendU16(&out, UInt16(entries.count))
        appendU32(&out, cdSize)
        appendU32(&out, cdStart)
        appendU16(&out, 0)
        return out
    }
}

private func inflated(_ data: Data) throws -> Data {
    Data(try Inflate.raw([UInt8](data), maxOutputBytes: 128 << 20).output)
}
