// ClassicMacUnpackerTests.swift
// ClassicMacArchivesTests
//
// Comprehensive tests for ClassicMacUnpacker: nested multi-layer combinations
// (.hqx -> .bin -> .sit -> .img/.dsk, .smi NDIF dual-fork forwarding, .zip -> .sit),
// recursion depth caps (.keepAsLeaf and .fail), zip-bomb / RLE-bomb / size / file-count
// guards, non-fatal inner unsupported archives, and 100% fork/FinderInfo/timestamp preservation.

import Foundation
import Testing
import Utilities
@testable import ClassicMacArchives

@Suite("Recursive Classic Mac Archive Unpacker")
struct ClassicMacUnpackerTests {

    // MARK: - Synthetic Fixture Builders

    /// Build a minimal valid StuffIt Classic (`SIT!`/`rLau`, method 0 stored) archive containing
    /// files and optional folders, with accurate CRC-16-IBM header & fork checksums.
    private static func buildStuffItClassic(
        entries: [(name: String, isDirStart: Bool, isDirEnd: Bool, file: ClassicMacFile?)]
    ) -> Data {
        var body = Data()
        var topLevelCount: UInt16 = 0
        var dirDepth = 0

        for item in entries {
            var hdr = Data(count: 112)
            if item.isDirStart {
                if dirDepth == 0 { topLevelCount += 1 }
                dirDepth += 1
                hdr[0] = 32 // start folder
                hdr[1] = 32
                let nb = Array(MacRomanCodec.encodeWithReplacement(item.name).prefix(63))
                hdr[2] = UInt8(nb.count)
                for (i, b) in nb.enumerated() { hdr[3 + i] = b }
                let ts = ClassicMacDate.macTimestamp(from: Date(timeIntervalSince1970: 946_684_800)).bigEndianBytes
                for i in 0..<4 { hdr[76 + i] = ts[i]; hdr[80 + i] = ts[i] }
                let crc = ClassicMacCRC.ibm(hdr.subdata(in: 0..<110))
                hdr[110] = UInt8(crc >> 8); hdr[111] = UInt8(crc & 0xFF)
                body.append(hdr)
            } else if item.isDirEnd {
                dirDepth = max(0, dirDepth - 1)
                hdr[0] = 33 // end folder
                hdr[1] = 33
                let crc = ClassicMacCRC.ibm(hdr.subdata(in: 0..<110))
                hdr[110] = UInt8(crc >> 8); hdr[111] = UInt8(crc & 0xFF)
                body.append(hdr)
            } else if let file = item.file {
                if dirDepth == 0 { topLevelCount += 1 }
                hdr[0] = 0 // stored rsrc
                hdr[1] = 0 // stored data
                let nb = Array(MacRomanCodec.encodeWithReplacement(file.filename).prefix(63))
                hdr[2] = UInt8(nb.count)
                for (i, b) in nb.enumerated() { hdr[3 + i] = b }

                let ftB = file.fileType.value.bigEndianBytes
                let crB = file.creator.value.bigEndianBytes
                for i in 0..<4 { hdr[66 + i] = ftB[i]; hdr[70 + i] = crB[i] }
                let flB = file.finderFlags.rawValue.bigEndianBytes
                hdr[74] = flB[0]; hdr[75] = flB[1]

                let crTs = ClassicMacDate.macTimestamp(from: file.creationDate).bigEndianBytes
                let mdTs = ClassicMacDate.macTimestamp(from: file.modificationDate).bigEndianBytes
                for i in 0..<4 { hdr[76 + i] = crTs[i]; hdr[80 + i] = mdTs[i] }

                let rLen = UInt32(file.resourceFork.count).bigEndianBytes
                let dLen = UInt32(file.dataFork.count).bigEndianBytes
                for i in 0..<4 {
                    hdr[84 + i] = rLen[i]; hdr[88 + i] = dLen[i]
                    hdr[92 + i] = rLen[i]; hdr[96 + i] = dLen[i]
                }
                let rCRC = file.resourceFork.isEmpty ? UInt16(0) : ClassicMacCRC.ibm(file.resourceFork)
                let dCRC = file.dataFork.isEmpty ? UInt16(0) : ClassicMacCRC.ibm(file.dataFork)
                hdr[100] = UInt8(rCRC >> 8); hdr[101] = UInt8(rCRC & 0xFF)
                hdr[102] = UInt8(dCRC >> 8); hdr[103] = UInt8(dCRC & 0xFF)

                let hCRC = ClassicMacCRC.ibm(hdr.subdata(in: 0..<110))
                hdr[110] = UInt8(hCRC >> 8); hdr[111] = UInt8(hCRC & 0xFF)

                body.append(hdr)
                body.append(file.resourceFork)
                body.append(file.dataFork)
            }
        }

        var archive = Data(count: 22)
        archive.replaceSubrange(0..<4, with: Data("SIT!".utf8))
        archive[4] = UInt8(topLevelCount >> 8); archive[5] = UInt8(topLevelCount & 0xFF)
        let totalLen = UInt32(22 + body.count).bigEndianBytes
        for i in 0..<4 { archive[6 + i] = totalLen[i] }
        archive.replaceSubrange(10..<14, with: Data("rLau".utf8))
        archive[14] = 2 // format version 2
        archive.append(body)
        return archive
    }

    /// Build a compact synthetic Classic HFS volume (`'BD'`) containing `"Apps/RetroApp"` (dual-fork
    /// `'APPL'`/`'RAPP'`, locked, custom FinderFlags) and `"Read Me"` (`'TEXT'`/`'ttxt'`).
    private static func buildSyntheticHFS(
        volumeName: String = "Retro Disk",
        appData: Data = Data("RetroApp executable data".utf8),
        appRsrc: Data = Data([0x00, 0x00, 0x01, 0x00, 0xDE, 0xAD, 0xBE, 0xEF, 0x42, 0x99]),
        readmeData: Data = Data("Read Me from HFS volume".utf8),
        timestamp: Date = Date(timeIntervalSince1970: 946_684_800)
    ) -> Data {
        let blockSize = 512
        let firstAllocSector = 4
        let totalAllocBlocks = 32
        var img = Data(count: (firstAllocSector + totalAllocBlocks) * blockSize)

        func writeBE16(_ off: Int, _ v: UInt16) {
            img[off] = UInt8(v >> 8); img[off + 1] = UInt8(v & 0xFF)
        }
        func writeBE32(_ off: Int, _ v: UInt32) {
            let b = v.bigEndianBytes
            for i in 0..<4 { img[off + i] = b[i] }
        }
        func writeBlock(_ allocBlock: Int, _ data: Data) {
            let start = (firstAllocSector + allocBlock) * blockSize
            let len = min(data.count, blockSize)
            img.replaceSubrange(start..<(start + len), with: data.prefix(len))
        }
        func makeHeaderNode(firstLeaf: UInt32, totalNodes: UInt32, numRecs: UInt32) -> Data {
            var node = Data(count: 512)
            node[8] = 0x01
            node[11] = 3
            func put16(_ o: Int, _ v: UInt16) { node[o] = UInt8(v >> 8); node[o + 1] = UInt8(v & 0xFF) }
            func put32(_ o: Int, _ v: UInt32) {
                let b = v.bigEndianBytes
                for i in 0..<4 { node[o + i] = b[i] }
            }
            put16(14, 1)
            put32(16, firstLeaf)
            put32(20, numRecs)
            put32(24, firstLeaf)
            put32(28, firstLeaf)
            put16(32, 512)
            put16(34, 37)
            put32(36, totalNodes)
            put16(510, 14); put16(508, 120); put16(506, 248); put16(504, 504)
            return node
        }
        func makeLeafNode(records: [Data]) -> Data {
            var node = Data(count: 512)
            func put16(_ o: Int, _ v: UInt16) { node[o] = UInt8(v >> 8); node[o + 1] = UInt8(v & 0xFF) }
            node[8] = 0xFF; node[9] = 1
            put16(10, UInt16(records.count))
            var cursor = 14
            for (i, rec) in records.enumerated() {
                put16(512 - 2 * (i + 1), UInt16(cursor))
                node.replaceSubrange(cursor..<(cursor + rec.count), with: rec)
                cursor += rec.count
            }
            put16(512 - 2 * (records.count + 1), UInt16(cursor))
            return node
        }
        func makeKey(parentID: UInt32, name: String) -> Data {
            let nb = Array(MacRomanCodec.encodeWithReplacement(name).prefix(31))
            var key = Data()
            key.append(UInt8(6 + nb.count))
            key.append(0)
            key.appendUInt32BE(parentID)
            key.append(UInt8(nb.count))
            key.append(contentsOf: nb)
            if key.count % 2 != 0 { key.append(0) }
            return key
        }
        let macTS = ClassicMacDate.macTimestamp(from: timestamp)

        // Dir record: "Apps" (CNID 16, parent 2)
        var dirRec = makeKey(parentID: 2, name: "Apps")
        var dirBody = Data(count: 70)
        dirBody[0] = 1
        dirBody[5] = 1 // valence
        let d16 = UInt32(16).bigEndianBytes
        let tsB = macTS.bigEndianBytes
        for i in 0..<4 { dirBody[6 + i] = d16[i]; dirBody[10 + i] = tsB[i]; dirBody[14 + i] = tsB[i] }
        var dirFI = FinderInfo(isDirectory: true)
        dirFI.finderFlags.setLabelColor(4)
        dirBody.replaceSubrange(22..<38, with: dirFI.data.prefix(16))
        dirBody.replaceSubrange(38..<54, with: dirFI.data.suffix(16))
        dirRec.append(dirBody)

        func makeFileRec(
            parentID: UInt32, fileID: UInt32, name: String, type: String, creator: String,
            flags: FinderFlags, locked: Bool, dataLen: Int, rsrcLen: Int,
            dataBlk: UInt16?, rsrcBlk: UInt16?
        ) -> Data {
            var rec = makeKey(parentID: parentID, name: name)
            var body = Data(count: 102)
            body[0] = 2
            body[2] = locked ? 0x01 : 0x00
            var fi = FinderInfo(isDirectory: false)
            fi.fileType = Utilities.FourCharCode(type)
            fi.creator = Utilities.FourCharCode(creator)
            fi.finderFlags = flags
            body.replaceSubrange(4..<20, with: fi.data.prefix(16))
            body.replaceSubrange(56..<72, with: fi.data.suffix(16))
            func put32(_ o: Int, _ v: UInt32) {
                let b = v.bigEndianBytes
                for i in 0..<4 { body[o + i] = b[i] }
            }
            put32(20, fileID)
            put32(26, UInt32(dataLen)); put32(30, UInt32(((dataLen + 511) / 512) * 512))
            put32(36, UInt32(rsrcLen)); put32(40, UInt32(((rsrcLen + 511) / 512) * 512))
            put32(44, macTS); put32(48, macTS)
            if let db = dataBlk {
                body[74] = UInt8(db >> 8); body[75] = UInt8(db & 0xFF)
                body[76] = 0; body[77] = 1
            }
            if let rb = rsrcBlk {
                body[86] = UInt8(rb >> 8); body[87] = UInt8(rb & 0xFF)
                body[88] = 0; body[89] = 1
            }
            rec.append(body)
            return rec
        }

        writeBlock(10, readmeData)
        writeBlock(11, appData)
        writeBlock(12, appRsrc)

        // Empty extents overflow B-Tree (blocks 0..1)
        writeBlock(0, makeHeaderNode(firstLeaf: 1, totalNodes: 2, numRecs: 0))
        writeBlock(1, makeLeafNode(records: []))

        // Catalog B-Tree (blocks 2..3)
        var appFlags: FinderFlags = [.hasBundle, .hasCustomIcon]
        appFlags.setLabelColor(6)
        let fReadme = makeFileRec(
            parentID: 2, fileID: 17, name: "Read Me", type: "TEXT", creator: "ttxt",
            flags: [.hasBeenInited], locked: false,
            dataLen: readmeData.count, rsrcLen: 0, dataBlk: 10, rsrcBlk: nil
        )
        let fApp = makeFileRec(
            parentID: 16, fileID: 18, name: "RetroApp", type: "APPL", creator: "RAPP",
            flags: appFlags, locked: true,
            dataLen: appData.count, rsrcLen: appRsrc.count, dataBlk: 11, rsrcBlk: 12
        )
        writeBlock(2, makeHeaderNode(firstLeaf: 1, totalNodes: 2, numRecs: 3))
        writeBlock(3, makeLeafNode(records: [dirRec, fReadme, fApp]))

        // Master Directory Block at byte offset 1024
        let mdb = 1024
        writeBE16(mdb + 0, 0x4244) // 'BD'
        writeBE32(mdb + 2, macTS)
        writeBE32(mdb + 6, macTS)
        writeBE16(mdb + 18, UInt16(totalAllocBlocks))
        writeBE32(mdb + 20, UInt32(blockSize))
        writeBE16(mdb + 28, UInt16(firstAllocSector))
        writeBE16(mdb + 34, 20)
        let vnb = Array(MacRomanCodec.encodeWithReplacement(volumeName).prefix(27))
        img[mdb + 36] = UInt8(vnb.count)
        for (i, b) in vnb.enumerated() { img[mdb + 37 + i] = b }
        // Extents overflow file: 2 blocks @ 0
        writeBE32(mdb + 130, 1024); writeBE16(mdb + 134, 0); writeBE16(mdb + 136, 2)
        // Catalog file: 2 blocks @ 2
        writeBE32(mdb + 146, 1024); writeBE16(mdb + 150, 2); writeBE16(mdb + 152, 2)
        return img
    }

    /// Wrap a raw HFS image inside an authentic 84-byte Disk Copy 4.2 header with valid ROR-1 checksum.
    private static func wrapInDiskCopy42(_ hfsData: Data, diskName: String = "Retro Disk") -> Data {
        var hdr = Data(count: 84)
        let nb = Array(diskName.utf8.prefix(63))
        hdr[0] = UInt8(nb.count)
        for (i, b) in nb.enumerated() { hdr[1 + i] = b }
        let dLen = UInt32(hfsData.count).bigEndianBytes
        let cksum = ClassicMacCRC.diskCopy42Checksum(hfsData).bigEndianBytes
        for i in 0..<4 {
            hdr[64 + i] = dLen[i]
            hdr[72 + i] = cksum[i]
        }
        hdr[80] = 3    // 1440K MFM encoding
        hdr[81] = 0x22 // Mac format
        hdr[82] = 0x01; hdr[83] = 0x00 // DC42 private magic
        var out = hdr
        out.append(hfsData)
        return out
    }

    /// Build a minimal valid Resource Fork containing a single `'bcem'` ID 128 NDIF v11 resource
    /// referencing uncompressed (`0x02`) raw blocks in the companion data fork.
    private static func buildNDIFResourceFork(forRawHFS rawHFS: Data, volumeName: String = "NDIF Disk") -> Data {
        let totalBlocks = UInt32(rawHFS.count / 512)

        // NDIF v11 'bcem' resource: 128B header + 2 * 12B chunk descriptors (raw 0x02 + end 0xFF)
        var bcem = Data(count: 128 + 24)
        bcem[0] = 0x00; bcem[1] = 0x0B // version 11 (0x000B)
        let nb = Array(volumeName.utf8.prefix(63))
        bcem[4] = UInt8(nb.count)
        for (i, b) in nb.enumerated() { bcem[5 + i] = b }
        func put32(_ d: inout Data, _ o: Int, _ v: UInt32) {
            let b = v.bigEndianBytes
            for i in 0..<4 { d[o + i] = b[i] }
        }
        put32(&bcem, 0x44, totalBlocks)
        put32(&bcem, 0x48, totalBlocks)
        put32(&bcem, 0x4C, 0) // dataForkOffset = 0
        put32(&bcem, 0x7C, 2) // numChunks = 2
        // Chunk 0: startBlock=0, type=0x02 (uncompressed), offset=0, length=rawHFS.count
        put32(&bcem, 0x80, 0x0000_0002)
        put32(&bcem, 0x84, 0)
        put32(&bcem, 0x88, UInt32(rawHFS.count))
        // Chunk 1: terminator startBlock=totalBlocks, type=0xFF
        put32(&bcem, 0x8C, (totalBlocks << 8) | 0xFF)
        put32(&bcem, 0x90, UInt32(rawHFS.count))
        put32(&bcem, 0x94, 0)

        // Minimal Classic Mac Resource Fork framing (Inside Macintosh: More Macintosh Toolbox Ch. 1)
        let dataOffset: UInt32 = 256
        let dataLen = UInt32(4 + bcem.count)
        let mapOffset = dataOffset + dataLen
        var rsrcData = Data(count: Int(dataOffset))
        // Header (16 bytes)
        put32(&rsrcData, 0, dataOffset)
        put32(&rsrcData, 4, mapOffset)
        put32(&rsrcData, 8, dataLen)
        // Resource data entry: 4B length + bcem bytes
        var entry = Data()
        entry.appendUInt32BE(UInt32(bcem.count))
        entry.append(bcem)
        rsrcData.append(entry)

        // Resource Map: 24B header + 2B typeListOffset (28) + 2B nameListOffset (50)
        // + typeList: 2B count-1 (0) + 8B ('bcem', count-1=0, refListOff=10)
        // + refList: 12B (id=128, nameOff=0xFFFF, attrs+dataOff=0, reserved=0)
        var map = Data(count: 28 + 2 + 8 + 12)
        map[24] = 0; map[25] = 28 // typeList offset
        map[26] = 0; map[27] = 50 // nameList offset
        map[28] = 0; map[29] = 0  // 1 type (count - 1 = 0)
        map.replaceSubrange(30..<34, with: Data("bcem".utf8))
        map[34] = 0; map[35] = 0  // 1 resource of type 'bcem'
        map[36] = 0; map[37] = 10 // refList offset relative to typeList start (2 + 8 = 10)
        map[38] = 0; map[39] = 128 // resource ID 128
        map[40] = 0xFF; map[41] = 0xFF // no name
        // dataOffset = 0, reserved = 0 (bytes 42..49 already 0)
        put32(&rsrcData, 12, UInt32(map.count))
        rsrcData.append(map)
        return rsrcData
    }

    // MARK: - Multi-Layer Unpacking Tests

    @Test("3-layer chain (.sit inside .bin inside .hqx) preserves dual forks, FinderInfo, and timestamps")
    func threeLayerHqxBinSitChain() throws {
        var flags: FinderFlags = [.hasBundle, .hasCustomIcon]
        flags.setLabelColor(5)
        let created = Date(timeIntervalSince1970: 946_684_800)  // 2000-01-01
        let modified = Date(timeIntervalSince1970: 978_307_200) // 2001-01-01

        let app = ClassicMacFile(
            filename: "ResEdit",
            fileType: Utilities.FourCharCode("APPL"),
            creator: Utilities.FourCharCode("RSED"),
            finderFlags: flags,
            creationDate: created,
            modificationDate: modified,
            dataFork: Data("ResEdit data payload".utf8),
            resourceFork: Data([0x00, 0x00, 0x01, 0x00, 0xAA, 0xBB, 0xCC, 0xDD])
        )
        let readme = ClassicMacFile(
            filename: "Read Me",
            fileType: Utilities.FourCharCode("TEXT"),
            creator: Utilities.FourCharCode("ttxt"),
            creationDate: created,
            modificationDate: modified,
            dataFork: Data("Welcome to ResEdit 2.1.3".utf8)
        )

        let sitData = Self.buildStuffItClassic(entries: [
            ("ResEdit Folder", true, false, nil),
            ("ResEdit", false, false, app),
            ("Read Me", false, false, readme),
            ("", false, true, nil),
        ])
        let sitFile = ClassicMacFile(
            filename: "ResEdit.sit",
            fileType: Utilities.FourCharCode("SITD"),
            creator: Utilities.FourCharCode("SIT!"),
            dataFork: sitData
        )
        let binData = MacBinary.encode(sitFile, version: .v3)
        let binFile = ClassicMacFile(
            filename: "ResEdit.sit.bin",
            fileType: Utilities.FourCharCode("mBIN"),
            creator: Utilities.FourCharCode("SIT!"),
            dataFork: binData
        )
        let hqxData = BinHex4.encode(binFile)

        let result = try ClassicMacUnpacker.unpack(dataFork: hqxData, filename: "ResEdit.sit.bin.hqx")
        #expect(result.layers.count == 3)
        #expect(result.maxDepthReached == 3)
        #expect(!result.hitDepthLimit)
        #expect(result.layerChainSummary == "BinHex 4.0 → MacBinary III → StuffIt Classic")
        #expect(result.fileCount == 2)
        #expect(result.directoryCount == 1)
        #expect(result.warnings.isEmpty)

        guard case .directory(let folder) = try #require(result.nodes.first) else {
            Issue.record("Expected top-level directory 'ResEdit Folder'")
            return
        }
        #expect(folder.name == "ResEdit Folder")
        #expect(folder.children.count == 2)

        let filesByName = Dictionary(uniqueKeysWithValues: result.flattenedFiles.map { ($0.file.filename, $0.file) })
        let unpackedApp = try #require(filesByName["ResEdit"])
        #expect(unpackedApp.fileType == Utilities.FourCharCode("APPL"))
        #expect(unpackedApp.creator == Utilities.FourCharCode("RSED"))
        #expect(unpackedApp.finderFlags == flags)
        #expect(unpackedApp.finderInfo.finderFlags.labelColor == 5)
        #expect(unpackedApp.dataFork == app.dataFork)
        #expect(unpackedApp.resourceFork == app.resourceFork)
        #expect(unpackedApp.creationDate == created)
        #expect(unpackedApp.modificationDate == modified)

        let unpackedReadme = try #require(filesByName["Read Me"])
        #expect(unpackedReadme.dataFork == readme.dataFork)
        #expect(unpackedReadme.fileType == Utilities.FourCharCode("TEXT"))
        #expect(unpackedReadme.creator == Utilities.FourCharCode("ttxt"))
    }

    @Test("4-layer Macintosh Garden chain (.img inside .sit inside .bin inside .hqx) unpacks HFS volume cleanly")
    func fourLayerHqxBinSitDiskCopyChain() throws {
        let appData = Data("Marathon Infinity data fork".utf8)
        let appRsrc = Data([0x00, 0x00, 0x01, 0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66])
        let rawHFS = Self.buildSyntheticHFS(volumeName: "Marathon Disk", appData: appData, appRsrc: appRsrc)
        let dc42 = Self.wrapInDiskCopy42(rawHFS, diskName: "Marathon Disk")

        let imgFile = ClassicMacFile(
            filename: "Marathon.img",
            fileType: Utilities.FourCharCode("dImg"),
            creator: Utilities.FourCharCode("dCpy"),
            dataFork: dc42
        )
        let sitData = Self.buildStuffItClassic(entries: [
            ("Marathon.img", false, false, imgFile),
        ])
        let sitFile = ClassicMacFile(
            filename: "Marathon.img.sit",
            fileType: Utilities.FourCharCode("SITD"),
            creator: Utilities.FourCharCode("SIT!"),
            dataFork: sitData
        )
        let binData = MacBinary.encode(sitFile, version: .v3)
        let binFile = ClassicMacFile(filename: "Marathon.img.sit.bin", dataFork: binData)
        let hqxData = BinHex4.encode(binFile)

        let result = try ClassicMacUnpacker.unpack(dataFork: hqxData, filename: "Marathon.img.sit.bin.hqx")
        #expect(result.maxDepthReached == 4)
        #expect(!result.hitDepthLimit)
        #expect(result.layerChainSummary == "BinHex 4.0 → MacBinary III → StuffIt Classic → Disk Copy 4.2")
        #expect(result.fileCount == 2)
        #expect(result.directoryCount == 2) // "Marathon Disk" + "Apps"

        let paths = Set(result.flattenedFiles.map { $0.pathComponents.joined(separator: "/") })
        #expect(paths.contains("Marathon Disk/Read Me"))
        #expect(paths.contains("Marathon Disk/Apps/RetroApp"))

        let unpackedApp = try #require(result.flattenedFiles.first(where: { $0.file.filename == "RetroApp" })?.file)
        #expect(unpackedApp.fileType == Utilities.FourCharCode("APPL"))
        #expect(unpackedApp.creator == Utilities.FourCharCode("RAPP"))
        #expect(unpackedApp.isProtected == true)
        #expect(unpackedApp.finderFlags.contains(.hasBundle))
        #expect(unpackedApp.finderFlags.contains(.hasCustomIcon))
        #expect(unpackedApp.finderFlags.labelColor == 6)
        #expect(unpackedApp.dataFork == appData)
        #expect(unpackedApp.resourceFork == appRsrc)
    }

    @Test("NDIF (.smi/.img with resource-fork 'bcem') inside MacBinary inside BinHex preserves resource fork across layers")
    func ndifSelfMountingImageInsideBinHexAndMacBinary() throws {
        let rawHFS = Self.buildSyntheticHFS(volumeName: "System 7.5 Update")
        let ndifRsrc = Self.buildNDIFResourceFork(forRawHFS: rawHFS, volumeName: "System 7.5 Update")
        let smiFile = ClassicMacFile(
            filename: "System 7.5.smi",
            fileType: Utilities.FourCharCode("APPL"),
            creator: Utilities.FourCharCode("oneb"),
            dataFork: rawHFS,
            resourceFork: ndifRsrc
        )
        #expect(ClassicMacArchiveFormat.detect(
            filename: "System 7.5",
            fileType: smiFile.fileType,
            creator: smiFile.creator
        ) == .diskImage)

        let binData = MacBinary.encode(smiFile, version: .v3)
        let hqxData = BinHex4.encode(ClassicMacFile(filename: "System 7.5.smi.bin", dataFork: binData))

        let result = try ClassicMacUnpacker.unpack(dataFork: hqxData, filename: "System 7.5.smi.bin.hqx")
        #expect(result.layerChainSummary == "BinHex 4.0 → MacBinary III → Disk Copy 6 NDIF")
        #expect(result.fileCount == 2)
        let app = try #require(result.flattenedFiles.first(where: { $0.file.filename == "RetroApp" })?.file)
        #expect(app.fileType == Utilities.FourCharCode("APPL"))
        #expect(!app.resourceFork.isEmpty)
    }

    @Test("ZIP archive wrapping a StuffIt archive and lossless Mac .zip unpack cleanly")
    func zipWrappingStuffItAndMacZip() throws {
        let innerFile = ClassicMacFile(
            filename: "SimpleText",
            fileType: Utilities.FourCharCode("APPL"),
            creator: Utilities.FourCharCode("ttxt"),
            finderFlags: [.hasBundle],
            dataFork: Data("SimpleText data".utf8),
            resourceFork: Data([0x01, 0x02, 0x03, 0x04])
        )
        let sitData = Self.buildStuffItClassic(entries: [("SimpleText", false, false, innerFile)])
        let zipData = try MacZipArchive.encode([
            MacZipEntry(pathComponents: ["Release", "SimpleText.sit"], dataFork: sitData),
        ], compress: true)

        let result = try ClassicMacUnpacker.unpack(dataFork: zipData, filename: "SimpleText.sit.zip")
        #expect(result.layerChainSummary == "ZIP → StuffIt Classic")
        #expect(result.fileCount == 1)
        let extracted = try #require(result.flattenedFiles.first)
        #expect(extracted.pathComponents == ["Release", "SimpleText"])
        #expect(extracted.file.fileType == Utilities.FourCharCode("APPL"))
        #expect(extracted.file.resourceFork == Data([0x01, 0x02, 0x03, 0x04]))
    }

    // MARK: - Depth Cap & Bomb Safety Guards

    @Test("Recursion depth cap stops cleanly in .keepAsLeaf mode and throws in .fail mode")
    func recursionDepthCapEnforcement() throws {
        // Wrap a leaf file inside 5 nested MacBinary III layers.
        var current = ClassicMacFile(
            filename: "DeepLeaf",
            fileType: Utilities.FourCharCode("TEXT"),
            creator: Utilities.FourCharCode("ttxt"),
            dataFork: Data("Reached the center of the onion!".utf8),
            resourceFork: Data([0x99, 0x88])
        )
        var wrapped = Data()
        for layer in 1...5 {
            wrapped = MacBinary.encode(current, version: .v3)
            current = ClassicMacFile(filename: "Layer\(layer).bin", dataFork: wrapped)
        }

        // Default maxDepth = 4, .keepAsLeaf: peels 4 layers, leaves 5th MacBinary as leaf with hitDepthLimit = true.
        let capped = try ClassicMacUnpacker.unpack(dataFork: wrapped, filename: "Onion.bin")
        #expect(capped.layers.count == 4)
        #expect(capped.maxDepthReached == 4)
        #expect(capped.hitDepthLimit == true)
        #expect(capped.fileCount == 1)
        #expect(!capped.warnings.isEmpty)
        let remainingLeaf = try #require(capped.flattenedFiles.first?.file)
        #expect(MacBinary.detectVersion(remainingLeaf.dataFork) == .v3)

        // Strict .fail policy with maxDepth = 4 must throw archiveLimitExceeded.
        var strictOpts = ClassicMacUnpackOptions(maxDepth: 4, depthLimitPolicy: .fail)
        #expect(throws: ClassicMacArchiveError.self) {
            _ = try ClassicMacUnpacker.unpack(dataFork: wrapped, filename: "Onion.bin", options: strictOpts)
        }

        // Raising maxDepth to 5 peels all 5 layers and recovers DeepLeaf intact.
        strictOpts.maxDepth = 5
        let full = try ClassicMacUnpacker.unpack(dataFork: wrapped, filename: "Onion.bin", options: strictOpts)
        #expect(full.layers.count == 5)
        #expect(!full.hitDepthLimit)
        let leaf = try #require(full.flattenedFiles.first?.file)
        #expect(leaf.filename == "DeepLeaf")
        #expect(leaf.dataFork == Data("Reached the center of the onion!".utf8))
        #expect(leaf.resourceFork == Data([0x99, 0x88]))
    }

    @Test("Zip-bomb and unpacked byte size guard rejects oversized payloads")
    func zipBombAndSizeLimitGuard() throws {
        // High-ratio compressible Deflate payload (256 KiB of zeros -> tiny .zip).
        let hugeZeros = Data(repeating: 0x00, count: 256 * 1024)
        let zipBomb = try MacZipArchive.encode([
            MacZipEntry(pathComponents: ["bomb.dat"], dataFork: hugeZeros),
        ], compress: true)
        #expect(zipBomb.count < 4096)

        let tightOpts = ClassicMacUnpackOptions(
            maxDepth: 4,
            maxTotalBytes: 8 * 1024,
            maxSingleFileBytes: 8 * 1024
        )
        do {
            _ = try ClassicMacUnpacker.unpack(dataFork: zipBomb, filename: "bomb.zip", options: tightOpts)
            Issue.record("Expected ClassicMacArchiveError.archiveLimitExceeded for zip bomb")
        } catch let err as ClassicMacArchiveError {
            if case .archiveLimitExceeded = err {
                // Expected!
            } else {
                Issue.record("Expected archiveLimitExceeded, got \(err)")
            }
        }
    }

    @Test("Entry-count bomb guard rejects archives exceeding maxFileCount")
    func fileCountLimitGuard() throws {
        var entries: [MacZipEntry] = []
        for i in 0..<20 {
            entries.append(MacZipEntry(
                pathComponents: ["file_\(i).txt"],
                dataFork: Data("item \(i)".utf8)
            ))
        }
        let zipData = try MacZipArchive.encode(entries, compress: true)
        let opts = ClassicMacUnpackOptions(maxFileCount: 8)
        do {
            _ = try ClassicMacUnpacker.unpack(dataFork: zipData, filename: "many.zip", options: opts)
            Issue.record("Expected ClassicMacArchiveError.archiveLimitExceeded for entry count")
        } catch let err as ClassicMacArchiveError {
            if case .archiveLimitExceeded = err {
                // Expected!
            } else {
                Issue.record("Expected archiveLimitExceeded, got \(err)")
            }
        }
    }

    @Test("Unsupported inner archive (.sitx) is kept intact as a leaf with a warning while siblings unpack")
    func unsupportedInnerArchivePreservedWithWarning() throws {
        let sitxStub = Data("StuffIt!unsupported-vX-payload".utf8)
        let goodReadme = Data("Release notes".utf8)
        let zipData = try MacZipArchive.encode([
            MacZipEntry(pathComponents: ["ReadMe.txt"], dataFork: goodReadme),
            MacZipEntry(pathComponents: ["Future.sitx"], dataFork: sitxStub),
        ], compress: true)

        let result = try ClassicMacUnpacker.unpack(dataFork: zipData, filename: "Bundle.zip")
        #expect(result.fileCount == 2)
        #expect(result.warnings.count == 1)
        let byName = Dictionary(uniqueKeysWithValues: result.flattenedFiles.map { ($0.file.filename, $0.file) })
        #expect(byName["ReadMe.txt"]?.dataFork == goodReadme)
        #expect(byName["Future.sitx"]?.dataFork == sitxStub)
    }

    @Test("Option toggles disable disk image / ZIP peeling and stripArchiveExtensions works cleanly")
    func optionTogglesAndExtensionStripping() throws {
        let rawHFS = Self.buildSyntheticHFS(volumeName: "InnerVol")
        let imgFile = ClassicMacFile(filename: "Disk.img", dataFork: rawHFS)
        let sitData = Self.buildStuffItClassic(entries: [("Disk.img", false, false, imgFile)])

        let noDiskOpts = ClassicMacUnpackOptions(unpackDiskImages: false)
        let result = try ClassicMacUnpacker.unpack(dataFork: sitData, filename: "Disk.img.sit", options: noDiskOpts)
        #expect(result.layers.count == 1)
        #expect(result.layerChainSummary == "StuffIt Classic")
        #expect(result.flattenedFiles.first?.file.filename == "Disk.img")

        #expect(ClassicMacUnpacker.stripArchiveExtensions(from: "Marathon.img.sit.bin.hqx") == "Marathon")
        #expect(ClassicMacUnpacker.stripArchiveExtensions(from: "SimpleText.hqx") == "SimpleText")
        #expect(ClassicMacUnpacker.stripArchiveExtensions(from: "ReadMe.txt") == "ReadMe.txt")
    }

    // MARK: - Hostile and Damaged Inner Files

    @Test("Damaged or look-alike inner archives stay as files with a warning while siblings unpack")
    func damagedInnerArchivesKeptAsLeaves() throws {
        let readme = Data("To decode, look for (This file must be converted with BinHex 4.0) in the text.".utf8)
        var damaged = Self.buildStuffItClassic(entries: [
            (name: "Folder", isDirStart: true, isDirEnd: false, file: nil),
            (name: "a", isDirStart: false, isDirEnd: false, file: ClassicMacFile(filename: "a", dataFork: Data("first".utf8))),
            (name: "", isDirStart: false, isDirEnd: true, file: nil),
            (name: "b", isDirStart: false, isDirEnd: false, file: ClassicMacFile(filename: "b", dataFork: Data("second".utf8))),
        ])
        damaged[damaged.count - 1] ^= 0xFF // breaks the CRC of the last fork, after "a" was extracted
        let zip = try MacZipArchive.encode([
            MacZipEntry(pathComponents: ["ReadMe"], dataFork: readme),
            MacZipEntry(pathComponents: ["Damaged.sit"], dataFork: damaged),
            MacZipEntry(pathComponents: ["Good.txt"], dataFork: Data("good".utf8)),
        ], compress: true)

        let result = try ClassicMacUnpacker.unpack(dataFork: zip, filename: "Bundle.zip")
        let files = Dictionary(uniqueKeysWithValues: result.flattenedFiles.map { ($0.file.filename, $0.file.dataFork) })
        #expect(files == ["ReadMe": readme, "Damaged.sit": damaged, "Good.txt": Data("good".utf8)])
        #expect(result.warnings.count == 2)
        // Nothing from the abandoned peel is counted.
        #expect(result.fileCount == 3)
        #expect(result.directoryCount == 0)
        #expect(result.layers.count == 1)
    }

    /// Overwrites big-endian words of the `'bcem'` resource made by ``buildNDIFResourceFork``.
    private static func patchBcem(_ rsrc: Data, _ words: [Int: UInt32]) -> Data {
        var out = rsrc
        for (offset, value) in words {
            let start = 256 + 4 + offset
            out.replaceSubrange(start..<(start + 4), with: value.bigEndianBytes)
        }
        return out
    }

    @Test("NDIF expansion is charged to the unpack budget before it is allocated")
    func ndifExpansionChargedToBudget() throws {
        let hfs = Self.buildSyntheticHFS(volumeName: "Small")
        // Declares 524,288 blocks (256 MiB) although only a few are backed by data.
        let rsrc = Self.patchBcem(Self.buildNDIFResourceFork(forRawHFS: hfs), [0x44: 524_288])
        #expect(HFSVolume.isSupportedDiskImage(dataFork: hfs, resourceFork: rsrc))
        do {
            _ = try ClassicMacUnpacker.unpack(
                dataFork: hfs,
                resourceFork: rsrc,
                filename: "disk.img",
                options: ClassicMacUnpackOptions(maxTotalBytes: 16 * 1024 * 1024)
            )
            Issue.record("Expected archiveLimitExceeded")
        } catch ClassicMacArchiveError.archiveLimitExceeded {
            // Expected
        }
    }

    @Test("NDIF chunk table that goes backwards is rejected")
    func ndifOverlappingChunksRejected() {
        let hfs = Self.buildSyntheticHFS(volumeName: "Small")
        // Use the header of a larger table: chunk 0 covers blocks 0..<4, chunk 1 restarts at block 2.
        var bcem = Data(count: 128 + 36)
        func put(_ offset: Int, _ value: UInt32) {
            bcem.replaceSubrange(offset..<(offset + 4), with: value.bigEndianBytes)
        }
        bcem[1] = 0x0B
        put(0x44, UInt32(hfs.count / 512))
        put(0x7C, 4)
        bcem.append(Data(count: 12))
        put(0x80, 0x0000_0002); put(0x84, 0); put(0x88, 2048)   // blocks 0..<4
        put(0x8C, 0x0000_0400); put(0x90, 0); put(0x94, 0)      // empty: the next start is lower
        put(0x98, 0x0000_0202); put(0x9C, 0); put(0xA0, 2048)   // blocks 2..<6 overlap
        put(0xA4, 0x0000_06FF)

        let template = Self.buildNDIFResourceFork(forRawHFS: hfs)
        let mapStart = Int(template.readUInt32(at: 4))
        var rsrc = Data(count: 256)
        rsrc.append(UInt32(bcem.count).bigEndianBytes.reduce(into: Data()) { $0.append($1) })
        rsrc.append(bcem)
        let newMapStart = rsrc.count
        rsrc.append(template.subdata(in: mapStart..<template.count))
        for (offset, value) in [(0, 256), (4, newMapStart), (8, 4 + bcem.count), (12, template.count - mapStart)] {
            rsrc.replaceSubrange(offset..<(offset + 4), with: UInt32(value).bigEndianBytes)
        }

        do {
            _ = try HFSVolume.parse(dataFork: hfs, resourceFork: rsrc)
            Issue.record("Expected corruptedStructure")
        } catch ClassicMacArchiveError.corruptedStructure(let detail) {
            #expect(detail.contains("overlap"))
        } catch {
            Issue.record("Expected corruptedStructure, got \(error)")
        }
        #expect(!HFSVolume.isSupportedDiskImage(dataFork: hfs, resourceFork: rsrc))
    }
}

@Suite("ZIP content inside archives")
struct NestedZipTests {
    @Test("A document that uses ZIP stays whole, an archive is unpacked")
    func documents() throws {
        let inner = try MacZipArchive.encode(ClassicMacFile(filename: "word.xml", dataFork: Data("<w/>".utf8)))
        func names(_ filename: String) throws -> [String] {
            let outer = MacBinary.encode(ClassicMacFile(filename: filename, dataFork: inner), version: .v3)
            return try ClassicMacUnpacker.unpack(dataFork: outer, filename: "wrapped.bin").flattenedFiles.map(\.file.filename)
        }
        #expect(try names("Report.docx") == ["Report.docx"])
        #expect(try names("Files.zip") == ["word.xml"])
    }
}
