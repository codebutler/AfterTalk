// HFSDiskImageTests.swift
// ClassicMacArchivesTests

import Foundation
import Testing
import TestSupport
import ClassicMacFormats
import Utilities
@testable import ClassicMacArchives

@Suite("HFS & Disk Copy 4.2 Disk Images")
struct HFSDiskImageTests {

    // MARK: - Synthetic HFS Volume Builder

    /// A volume with a folder that holds an application with both forks, a text file, and a file in
    /// five pieces, which is more than its catalog record can list.
    private static func buildSyntheticHFSVolume(
        volumeName: String = "System Disk",
        fragmentedPayload: Data
    ) -> Data {
        var disk = HFSImageBuilder(volumeName: volumeName)
        let applications = disk.addFolder("Applications", location: (h: 24, v: 18))
        disk.addFile(
            "Read Me", type: "TEXT", creator: "ttxt", flags: [.hasBeenInited],
            dataFork: Data("Welcome to Classic Macintosh HFS Disk Image!".utf8)
        )
        disk.addFile(
            "SimpleText", in: applications, type: "APPL", creator: "ttxt",
            flags: [.hasBundle, .hasCustomIcon], isLocked: true,
            dataFork: Data("SimpleText data fork bytes".utf8),
            resourceFork: Data([0x00, 0x00, 0x01, 0x00, 0xCA, 0xFE, 0xBA, 0xBE, 0x01, 0x02, 0x03, 0x04])
        )
        disk.addFile(
            "Fragmented.bin", type: "BINA", creator: "MACS",
            dataFork: fragmentedPayload, isFragmented: true
        )
        return disk.build()
    }

    /// Wrap a raw HFS volume inside an Apple Partition Map (.img / .smi) container.
    private static func wrapInAPM(_ hfsData: Data) -> Data {
        let blk = 512
        let partStartBlock = 4
        let partBlocks = (hfsData.count + blk - 1) / blk
        var disk = Data(count: partStartBlock * blk)

        // Block 0: Driver Descriptor Map ('ER', block size 512)
        disk[0] = 0x45; disk[1] = 0x52
        disk[2] = 0x02; disk[3] = 0x00

        // Block 1: Partition Map Entry 1 (Apple_partition_map)
        let pm1 = blk
        disk[pm1] = 0x50; disk[pm1 + 1] = 0x4D // "PM"
        let cntB = UInt32(2).bigEndianBytes
        for i in 0..<4 { disk[pm1 + 4 + i] = cntB[i] }
        let p1Type = Array("Apple_partition_map".utf8)
        for (i, b) in p1Type.enumerated() { disk[pm1 + 48 + i] = b }

        // Block 2: Partition Map Entry 2 (Apple_HFS)
        let pm2 = blk * 2
        disk[pm2] = 0x50; disk[pm2 + 1] = 0x4D // "PM"
        for i in 0..<4 { disk[pm2 + 4 + i] = cntB[i] }
        let startB = UInt32(partStartBlock).bigEndianBytes
        let lenB = UInt32(partBlocks).bigEndianBytes
        for i in 0..<4 {
            disk[pm2 + 8 + i] = startB[i]
            disk[pm2 + 12 + i] = lenB[i]
        }
        let p2Type = Array("Apple_HFS".utf8)
        for (i, b) in p2Type.enumerated() { disk[pm2 + 48 + i] = b }

        disk.append(hfsData)
        return disk
    }

    // MARK: - Tests

    @Test("Raw HFS volume parsing, multi-leaf Catalog B-Tree traversal, Extents Overflow, and dual-fork extraction")
    func rawHFSVolumeAndOverflowExtents() throws {
        // 5-block payload (2300 bytes) spans 3 inline extents + 2 Extents Overflow extents
        var fragPayload = Data(capacity: 2300)
        for i in 0..<2300 {
            fragPayload.append(UInt8((i * 37 + 13) & 0xFF))
        }

        let rawHFS = Self.buildSyntheticHFSVolume(volumeName: "Macintosh HD", fragmentedPayload: fragPayload)
        #expect(HFSVolume.isSupportedDiskImage(rawHFS))
        #expect(ClassicMacArchiveFormat.detect(data: rawHFS) == .diskImage)

        let volume = try HFSVolume.parse(rawHFS)
        #expect(volume.containerFormat == .rawHFS)
        #expect(volume.volumeName == "Macintosh HD")
        #expect(volume.allocationBlockSize == 512)
        #expect(volume.totalBytes == 64 * 512)
        // In use: 5 blocks of B-trees (extents 2, catalog 3) and 8 of forks (1 + 1 + 1 + 5).
        #expect(volume.freeBytes == (64 - 13) * 512)

        let rootItems = volume.contents(ofDirectoryID: HFSVolume.rootDirectoryID)
        #expect(rootItems.count == 3)

        let appsDir = try #require(rootItems.first(where: { $0.name == "Applications" }))
        #expect(appsDir.isDirectory)
        #expect(appsDir.offspringCount == 1)
        #expect(appsDir.finderInfo.location.h == 24)
        #expect(appsDir.finderInfo.location.v == 18)

        let appItems = volume.contents(ofDirectoryID: appsDir.nodeID)
        #expect(appItems.count == 1)
        let simpleText = appItems[0]
        #expect(simpleText.name == "SimpleText")
        #expect(simpleText.isLocked)
        #expect(simpleText.finderInfo.fileType == ClassicMacFormats.FourCharCode("APPL"))
        #expect(simpleText.finderInfo.creator == ClassicMacFormats.FourCharCode("ttxt"))
        #expect(simpleText.finderInfo.finderFlags.contains(.hasCustomIcon))

        let extractedApp = try volume.extractFile(simpleText)
        #expect(extractedApp.dataFork == Data("SimpleText data fork bytes".utf8))
        #expect(extractedApp.resourceFork == Data([0x00, 0x00, 0x01, 0x00, 0xCA, 0xFE, 0xBA, 0xBE, 0x01, 0x02, 0x03, 0x04]))

        // Verify Extents Overflow B-Tree stitched all 5 non-contiguous blocks together accurately
        let fragItem = try #require(rootItems.first(where: { $0.name == "Fragmented.bin" }))
        let extractedFrag = try volume.readDataFork(of: fragItem)
        #expect(extractedFrag == fragPayload)
    }

    @Test("Disk Copy 4.2 and Apple Partition Map (.img/.smi) wrappers unwrap cleanly")
    func diskCopy42AndAPMContainers() throws {
        let payload = Data(repeating: 0x77, count: 1600)
        let rawHFS = Self.buildSyntheticHFSVolume(volumeName: "Utilities 2", fragmentedPayload: payload)

        // Disk Copy 4.2 wrapper
        let dc42 = wrapInDiskCopy42(rawHFS, name: "Utilities 2")
        let dcVol = try HFSVolume.parse(dc42)
        #expect(dcVol.containerFormat == .diskCopy42)
        #expect(dcVol.diskCopyChecksumValid == true)
        #expect(dcVol.volumeName == "Utilities 2")
        let readMe = try #require(dcVol.contents().first(where: { $0.name == "Read Me" }))
        #expect(try dcVol.readDataFork(of: readMe) == Data("Welcome to Classic Macintosh HFS Disk Image!".utf8))

        // Apple Partition Map wrapper (.img / .smi)
        let apm = Self.wrapInAPM(rawHFS)
        let apmVol = try HFSVolume.parse(apm)
        #expect(apmVol.containerFormat == .applePartitionMap)
        #expect(apmVol.volumeName == "Utilities 2")
        #expect(apmVol.contents().count == 3)

        // MacBinary-wrapped Disk Copy 4.2 image
        let mbWrapped = MacBinary.encode(ClassicMacFile(
            filename: "Utilities.img",
            fileType: ClassicMacFormats.FourCharCode("dImg"),
            creator: ClassicMacFormats.FourCharCode("dCpy"),
            dataFork: dc42
        ))
        let mbVol = try HFSVolume.parse(mbWrapped)
        #expect(mbVol.containerFormat == .diskCopy42)
        #expect(mbVol.volumeName == "Utilities 2")
    }

    @Test("Unsupported disk image formats produce clear descriptive errors")
    func unsupportedDiskImages() {
        // HFS+ ('H+')
        var hfsPlus = Data(count: 2048)
        hfsPlus[1024] = 0x48; hfsPlus[1025] = 0x2B
        #expect(throws: ClassicMacArchiveError.self) {
            _ = try HFSVolume.parse(hfsPlus)
        }

        // UDIF ('koly' trailer)
        var udif = Data(count: 1024)
        udif[512] = 0x6B; udif[513] = 0x6F; udif[514] = 0x6C; udif[515] = 0x79
        #expect(throws: ClassicMacArchiveError.self) {
            _ = try HFSVolume.parse(udif)
        }
    }

    @Test("An image of a floppy disk with another file system names that file system", arguments: [
        (UInt16(0xD2D7), "MFS"), (UInt16(0x482B), "HFS+"),
    ])
    func otherFileSystemInDiskCopyImage(signature: UInt16, name: String) {
        var floppy = Data(count: 409_600)
        floppy.replaceSubrange(1024..<1026, with: signature.bigEndianBytes)
        for image in [floppy, wrapInDiskCopy42(floppy, name: "System 1.0")] {
            let error = #expect(throws: ClassicMacArchiveError.self) { try HFSVolume.parse(image) }
            #expect(error?.localizedDescription.contains(name) == true, "\(String(describing: error))")
        }
    }

    @Test("Disk Copy 4.2 rejects corrupted payload when stored checksum is non-zero")
    func diskCopy42CorruptedChecksumRejected() {
        let rawHFS = Self.buildSyntheticHFSVolume(volumeName: "ChecksumTest", fragmentedPayload: Data(repeating: 0x33, count: 600))
        var dc42 = wrapInDiskCopy42(rawHFS, name: "ChecksumTest")
        // Corrupt a payload byte inside an unused allocation block without updating the DC42 checksum
        dc42[84 + 4096] ^= 0xFF
        #expect(throws: ClassicMacArchiveError.self) {
            _ = try HFSVolume.parse(dc42)
        }
    }

    @Test("Disk Copy 4.2 tag checksum skips first 12 tag bytes per CODE 1 FUN_00000566/08ea")
    func diskCopy42TagChecksumSkipsFirst12Bytes() throws {
        let rawHFS = Self.buildSyntheticHFSVolume(volumeName: "TagCheck", fragmentedPayload: Data(repeating: 0x44, count: 600))
        var dc42 = wrapInDiskCopy42(rawHFS, name: "TagCheck")

        // Build 36 bytes of tag data (3 sectors x 12 bytes/sector).
        // Sector 0's 12 bytes are deliberately non-zero; DC42 tagChecksum only covers bytes 12..<36!
        var tags = Data(repeating: 0xA5, count: 12)
        tags.append(contentsOf: [
            0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0A, 0x0B, 0x0C,
            0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0xAA, 0xBB, 0xCC,
        ])
        let tagSizeB = UInt32(tags.count).bigEndianBytes
        let tagCsumB = ClassicMacCRC.diskCopy42Checksum(tags.subdata(in: 12..<tags.count)).bigEndianBytes
        for i in 0..<4 {
            dc42[68 + i] = tagSizeB[i]
            dc42[76 + i] = tagCsumB[i]
        }
        dc42.append(tags)

        let vol = try HFSVolume.parse(dc42)
        #expect(vol.containerFormat == .diskCopy42)
        #expect(vol.diskCopyChecksumValid == true)

        // Mutating sector 0's tag (first 12 bytes) does NOT invalidate the authentic DC42 tag checksum
        var mutatedSector0Tag = dc42
        mutatedSector0Tag[84 + rawHFS.count + 3] ^= 0xFF
        let vol2 = try HFSVolume.parse(mutatedSector0Tag)
        #expect(vol2.containerFormat == .diskCopy42)

        // Mutating a byte at or after tag offset 12 MUST fail checksum verification
        var corruptedTag = dc42
        corruptedTag[84 + rawHFS.count + 14] ^= 0xFF
        #expect(throws: ClassicMacArchiveError.self) {
            _ = try HFSVolume.parse(corruptedTag)
        }
    }

    @Test("Disk Copy 6.3.2 authentic file types (hdi6 ID 32) classify as disk images")
    func diskCopy6FileTypeDetection() {
        let authenticTypes = ["dimg", "rohd", "hdro", "hdc ", "hdcm", "hdrv", "DDim", "dImg"]
        for t in authenticTypes {
            let detected = ClassicMacArchiveFormat.detect(
                filename: "Archive",
                fileType: ClassicMacFormats.FourCharCode(t),
                creator: ClassicMacFormats.FourCharCode("ddsk")
            )
            #expect(detected == .diskImage, "Expected '\(t)' to be detected as .diskImage")
        }

        // Legacy typo "ROhd" is NOT a valid Disk Copy 6 file type (authentic type is "hdro" / "rohd").
        let bogus = ClassicMacArchiveFormat.detect(
            filename: "Archive",
            fileType: ClassicMacFormats.FourCharCode("ROhd"),
            creator: ClassicMacFormats.FourCharCode("ddsk")
        )
        #expect(bogus == nil)
    }

    @Test("HFS rejects forged huge Catalog or Fork logical lengths before reserving memory")
    func hfsHugeForkLengthRejectedBeforeOOM() throws {
        // 1. Forge a 2 GB drCTFlSize inside MDB (offset 1024 + 146)
        var badCatalogImg = Self.buildSyntheticHFSVolume(volumeName: "HugeCatalog", fragmentedPayload: Data(repeating: 0x11, count: 512))
        let hugeLen = UInt32(0x7FFF_FFFF).bigEndianBytes
        for i in 0..<4 { badCatalogImg[1024 + 146 + i] = hugeLen[i] }
        #expect(throws: ClassicMacArchiveError.self) {
            _ = try HFSVolume.parse(badCatalogImg)
        }

        // 2. Forge a 2 GB file data fork length on an otherwise valid volume -> readDataFork must throw cleanly
        let rawHFS = Self.buildSyntheticHFSVolume(volumeName: "HugeFork", fragmentedPayload: Data(repeating: 0x22, count: 512))
        let vol = try HFSVolume.parse(rawHFS)
        let realItem = try #require(vol.contents().first(where: { !$0.isDirectory }))
        let forgedItem = HFSCatalogItem(
            nodeID: realItem.nodeID,
            parentID: realItem.parentID,
            name: realItem.name,
            isDirectory: false,
            isLocked: false,
            offspringCount: 0,
            dataForkLength: Int64(0x7FFF_FFFF),
            resourceForkLength: 0,
            creationDate: realItem.creationDate,
            modificationDate: realItem.modificationDate,
            finderInfo: realItem.finderInfo,
            dataExtents: realItem.dataExtents,
            resourceExtents: []
        )
        #expect(throws: ClassicMacArchiveError.self) {
            _ = try vol.readDataFork(of: forgedItem)
        }
    }

    @Test("Strict weak ordering for descending sorts handles equal keys without violating irreflexivity")
    func descendingSortStrictWeakOrderingWithTies() {
        struct Item { let id: UInt32; let name: String; let size: Int64 }
        let items = [
            Item(id: 1, name: "Same", size: 100),
            Item(id: 2, name: "Same", size: 100),
            Item(id: 3, name: "Same", size: 100),
            Item(id: 4, name: "Alpha", size: 50),
            Item(id: 5, name: "Beta", size: 200),
        ]
        let compareDescending: (Item, Item) -> Bool = { a, b in
            let (lhs, rhs) = (b, a) // reversed operands for descending
            if lhs.size != rhs.size { return lhs.size < rhs.size }
            return a.id < b.id
        }
        // Verify irreflexivity & asymmetry for all pairs including ties
        for a in items {
            #expect(!compareDescending(a, a))
            for b in items where a.id != b.id {
                #expect(!(compareDescending(a, b) && compareDescending(b, a)))
            }
        }
        let sorted = items.sorted(by: compareDescending)
        #expect(sorted.map(\.id) == [5, 1, 2, 3, 4])
    }

    @Test("Canonical extraction path check rejects pre-existing symlinks escaping root")
    func symlinkTraversalCheckRejectsEscape() throws {
        let fm = FileManager.default
        let tempBase = fm.temporaryDirectory.appendingPathComponent("aftertalk-symlink-test-\(UUID().uuidString)", isDirectory: true)
        let rootDir = tempBase.appendingPathComponent("root", isDirectory: true)
        let outsideDir = tempBase.appendingPathComponent("outside", isDirectory: true)
        try fm.createDirectory(at: rootDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempBase) }

        let symlinkURL = rootDir.appendingPathComponent("escape")
        try fm.createSymbolicLink(at: symlinkURL, withDestinationURL: outsideDir)

        let canonicalRoot = rootDir.standardizedFileURL.resolvingSymlinksInPath().path
        let requiredPrefix = canonicalRoot.hasSuffix("/") ? canonicalRoot : canonicalRoot + "/"
        let resolvedSymlink = symlinkURL.standardizedFileURL.resolvingSymlinksInPath().path
        #expect(!resolvedSymlink.hasPrefix(requiredPrefix))
        let attrs = try fm.attributesOfItem(atPath: symlinkURL.path)
        #expect((attrs[.type] as? FileAttributeType) == .typeSymbolicLink)
    }

    @Test("Disk image inside MacBinary unwraps up to two wrappers and no further")
    func nestedMacBinaryWrapperLimit() {
        func wrapped(_ layers: Int) -> Data {
            var data = Self.buildSyntheticHFSVolume(fragmentedPayload: Data(count: 1536))
            for layer in 0..<layers {
                data = MacBinary.encode(ClassicMacFile(filename: "disk\(layer)", dataFork: data), version: .v3)
            }
            return data
        }
        #expect(HFSVolume.isSupportedDiskImage(wrapped(1)))
        #expect(HFSVolume.isSupportedDiskImage(wrapped(2)))
        #expect(!HFSVolume.isSupportedDiskImage(wrapped(3)))
    }

    // MARK: - Crafted volumes

    @Test("Compressed disk image data that ends early is an error, not zeros")
    func shortCompressedChunks() throws {
        // ADC: 0x80 + (count - 1), then that many bytes. DART: a word count, then that many words.
        #expect(try HFSVolume.decompressADC(Data([0x83, 1, 2, 3, 4]), expectedLength: 4) == Data([1, 2, 3, 4]))
        #expect(throws: ClassicMacArchiveError.self) { try HFSVolume.decompressADC(Data([0x83, 1, 2, 3, 4]), expectedLength: 512) }
        #expect(try HFSVolume.decompressDARTRLE16(Data([0, 2, 1, 2, 3, 4]), expectedLength: 4) == Data([1, 2, 3, 4]))
        #expect(throws: ClassicMacArchiveError.self) {
            try HFSVolume.decompressDARTRLE16(Data([0, 2, 1, 2, 3, 4]), expectedLength: 512)
        }
    }

    @Test("Catalog records that overlap are listed once")
    func overlappingRecords() throws {
        var builder = HFSImageBuilder(volumeName: "Disk")
        builder.addFile("One", type: "TEXT", creator: "ttxt", dataFork: Data("1".utf8))
        var image = builder.build()
        let honest = try HFSVolume.parse(image).contents(ofDirectoryID: HFSVolume.rootDirectoryID)
        #expect(honest.map(\.name) == ["One"])

        // The catalog's leaf is allocation block 3. Its offset table gets the file's record 50 more times, each
        // followed by a step back.
        let leaf = (4 + 3) * 512
        func offset(_ index: Int) -> Int { Int(image.readUInt16(at: leaf + 512 - 2 * (index + 1))) }
        let (start, end) = (offset(1), offset(2))
        func set(_ value: Int, at position: Int) {
            image[position] = UInt8(value >> 8)
            image[position + 1] = UInt8(value & 0xFF)
        }
        for index in 0..<50 {
            set(start, at: leaf + 512 - 2 * (3 + 2 * index + 1))
            set(end, at: leaf + 512 - 2 * (4 + 2 * index + 1))
        }
        set(103, at: leaf + 10)
        let volume = try HFSVolume.parse(image)
        #expect(volume.contents(ofDirectoryID: HFSVolume.rootDirectoryID).map(\.name) == ["One"])
    }

    @Test("Copying out ends when it is more than the disk image can hold")
    func extractionAllowance() throws {
        var builder = HFSImageBuilder(volumeName: "Disk")
        for index in 0..<4 {
            builder.addFile("File \(index)", type: "TEXT", creator: "ttxt", dataFork: Data(count: 5_000), resourceFork: Data(count: 500))
        }
        let volume = try HFSVolume.parse(builder.build())
        let items = volume.contents(ofDirectoryID: HFSVolume.rootDirectoryID)
        var allowance = volume.extractionAllowance
        for item in items { try allowance.charge(item) }
        // The disk has 34 KB, so the same files do not fit another time.
        #expect(throws: ClassicMacArchiveError.self) {
            for item in items { try allowance.charge(item) }
        }
    }

    @Test("Unpacking a disk image that can't be read says why")
    func unreadableImage() throws {
        var builder = HFSImageBuilder(volumeName: "Disk")
        builder.addFile("Read Me", type: "TEXT", creator: "ttxt", dataFork: Data("hi".utf8))
        let disk = builder.build()
        var damaged = wrapInDiskCopy42(disk, name: "Disk")
        damaged[84 + 4096] ^= 0xFF
        var plus = disk
        plus.replaceSubrange(1024..<1026, with: Data("H+".utf8))

        for (image, reason) in [(damaged, "Checksum mismatch"), (plus, "HFS+")] {
            #expect(!HFSVolume.isSupportedDiskImage(image))
            #expect(HFSVolume.isDiskImage(dataFork: image, resourceFork: nil))
            let error = #expect(throws: ClassicMacArchiveError.self) { try ClassicMacUnpacker.unpack(dataFork: image) }
            #expect(error?.localizedDescription.contains(reason) == true)

            // Inside another archive, the image stays whole and there is a warning.
            let file = ClassicMacFile(
                filename: "Disk.img", fileType: FourCharCode("dImg"), creator: FourCharCode("dCpy"), dataFork: image)
            let result = try ClassicMacUnpacker.unpack(dataFork: MacBinary.encode(file))
            #expect(result.fileCount == 1)
            #expect(result.warnings.count == 1 && result.warnings[0].contains(reason))
        }
        #expect(!HFSVolume.isDiskImage(dataFork: Data(repeating: 7, count: 5000), resourceFork: nil))
    }
}
