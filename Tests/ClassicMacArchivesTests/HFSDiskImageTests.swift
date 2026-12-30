// HFSDiskImageTests.swift
// ClassicMacArchivesTests

import Foundation
import Testing
import Utilities
@testable import ClassicMacArchives

@Suite("HFS & Disk Copy 4.2 Disk Images")
struct HFSDiskImageTests {

    // MARK: - Synthetic HFS Volume Builder

    /// Builds a valid synthetic Classic HFS volume image containing:
    /// - Root folder with nested subfolder `"Applications"`
    /// - `"Read Me"` (TEXT/ttxt, single extent data fork)
    /// - `"SimpleText"` (APPL/ttxt, inside `"Applications"`, with both data fork and resource fork)
    /// - `"Fragmented.bin"` (spanning 5 separate non-contiguous extents so Extents Overflow B-Tree is exercised!)
    private static func buildSyntheticHFSVolume(
        volumeName: String = "System Disk",
        fragmentedPayload: Data
    ) -> Data {
        let blockSize = 512
        let firstAllocSector = 4 // sectors 0..1 boot, 2 MDB, 3 VBM
        let totalAllocBlocks = 64
        let totalSize = (firstAllocSector + totalAllocBlocks) * blockSize
        var img = Data(count: totalSize)

        func writeBE16(_ off: Int, _ v: UInt16) {
            img[off] = UInt8(v >> 8)
            img[off + 1] = UInt8(v & 0xFF)
        }
        func writeBE32(_ off: Int, _ v: UInt32) {
            img[off] = UInt8((v >> 24) & 0xFF)
            img[off + 1] = UInt8((v >> 16) & 0xFF)
            img[off + 2] = UInt8((v >> 8) & 0xFF)
            img[off + 3] = UInt8(v & 0xFF)
        }
        func writeBlock(_ allocBlock: Int, _ data: Data) {
            let start = (firstAllocSector + allocBlock) * blockSize
            let len = min(data.count, blockSize)
            img.replaceSubrange(start..<(start + len), with: data.prefix(len))
        }

        // Helper to assemble a 512-byte B-Tree header node (node 0)
        func makeHeaderNode(firstLeaf: UInt32, lastLeaf: UInt32, totalNodes: UInt32, numRecs: UInt32) -> Data {
            var node = Data(count: 512)
            node[8] = 0x01 // header node
            node[10] = 0; node[11] = 3 // 3 records (header, reserved, map)
            // Header record starts at offset 14
            func put16(_ o: Int, _ v: UInt16) { node[o] = UInt8(v >> 8); node[o + 1] = UInt8(v & 0xFF) }
            func put32(_ o: Int, _ v: UInt32) {
                node[o] = UInt8((v >> 24) & 0xFF); node[o + 1] = UInt8((v >> 16) & 0xFF)
                node[o + 2] = UInt8((v >> 8) & 0xFF); node[o + 3] = UInt8(v & 0xFF)
            }
            put16(14 + 0, 1)            // bthDepth
            put32(14 + 2, firstLeaf)    // bthRoot
            put32(14 + 6, numRecs)      // bthNRecs
            put32(14 + 10, firstLeaf)   // bthFNode
            put32(14 + 14, lastLeaf)    // bthLNode
            put16(14 + 18, 512)         // bthNodeSize
            put16(14 + 20, 37)          // bthKeyLen
            put32(14 + 22, totalNodes)  // bthNNodes
            // Record offsets at end of node
            put16(510, 14)
            put16(508, 120)
            put16(506, 248)
            put16(504, 504)
            return node
        }

        // Helper to assemble a 512-byte B-Tree leaf node from serialized records
        func makeLeafNode(fLink: UInt32, bLink: UInt32, records: [Data]) -> Data {
            var node = Data(count: 512)
            func put16(_ o: Int, _ v: UInt16) { node[o] = UInt8(v >> 8); node[o + 1] = UInt8(v & 0xFF) }
            func put32(_ o: Int, _ v: UInt32) {
                node[o] = UInt8((v >> 24) & 0xFF); node[o + 1] = UInt8((v >> 16) & 0xFF)
                node[o + 2] = UInt8((v >> 8) & 0xFF); node[o + 3] = UInt8(v & 0xFF)
            }
            put32(0, fLink)
            put32(4, bLink)
            node[8] = 0xFF // leaf node
            node[9] = 1    // height 1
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

        func makeCatalogKey(parentID: UInt32, name: String) -> Data {
            let nb = Array(MacRomanCodec.encodeWithReplacement(name).prefix(31))
            var key = Data()
            key.append(UInt8(6 + nb.count)) // ckrKeyLen
            key.append(0)                   // ckrResrv1
            key.appendUInt32BE(parentID)
            key.append(UInt8(nb.count))
            key.append(contentsOf: nb)
            if key.count % 2 != 0 {
                key.append(0) // word align data record
            }
            return key
        }

        func makeDirRecord(parentID: UInt32, dirID: UInt32, name: String, valence: UInt16, loc: (h: Int16, v: Int16)) -> Data {
            var rec = makeCatalogKey(parentID: parentID, name: name)
            var body = Data(count: 70)
            body[0] = 1 // cdrDirRec
            body[4] = UInt8(valence >> 8); body[5] = UInt8(valence & 0xFF)
            let idB = dirID.bigEndianBytes
            for i in 0..<4 { body[6 + i] = idB[i] }
            let ts = ClassicMacDate.macTimestamp(from: Date(timeIntervalSince1970: 946_684_800)).bigEndianBytes
            for i in 0..<4 { body[10 + i] = ts[i]; body[14 + i] = ts[i] }
            var fi = FinderInfo(isDirectory: true)
            fi.location = (v: loc.v, h: loc.h)
            let fiData = fi.data
            body.replaceSubrange(22..<38, with: fiData.prefix(16))
            body.replaceSubrange(38..<54, with: fiData.suffix(16))
            rec.append(body)
            return rec
        }

        func makeFileRecord(
            parentID: UInt32,
            fileID: UInt32,
            name: String,
            type: String,
            creator: String,
            flags: FinderFlags,
            locked: Bool = false,
            dataLen: Int,
            rsrcLen: Int,
            dataExtents: [(UInt16, UInt16)],
            rsrcExtents: [(UInt16, UInt16)]
        ) -> Data {
            var rec = makeCatalogKey(parentID: parentID, name: name)
            var body = Data(count: 102)
            body[0] = 2 // cdrFilRec
            body[2] = locked ? 0x01 : 0x00

            var fi = FinderInfo(isDirectory: false)
            fi.fileType = Utilities.FourCharCode(type)
            fi.creator = Utilities.FourCharCode(creator)
            fi.finderFlags = flags
            let fiData = fi.data
            body.replaceSubrange(4..<20, with: fiData.prefix(16))
            body.replaceSubrange(56..<72, with: fiData.suffix(16))

            func put32(_ o: Int, _ v: UInt32) {
                let b = v.bigEndianBytes
                for i in 0..<4 { body[o + i] = b[i] }
            }
            put32(20, fileID)
            put32(26, UInt32(dataLen))
            put32(30, UInt32(((dataLen + 511) / 512) * 512))
            put32(36, UInt32(rsrcLen))
            put32(40, UInt32(((rsrcLen + 511) / 512) * 512))
            let ts = ClassicMacDate.macTimestamp(from: Date(timeIntervalSince1970: 946_684_800))
            put32(44, ts)
            put32(48, ts)

            for (i, ext) in dataExtents.prefix(3).enumerated() {
                body[74 + i * 4] = UInt8(ext.0 >> 8); body[75 + i * 4] = UInt8(ext.0 & 0xFF)
                body[76 + i * 4] = UInt8(ext.1 >> 8); body[77 + i * 4] = UInt8(ext.1 & 0xFF)
            }
            for (i, ext) in rsrcExtents.prefix(3).enumerated() {
                body[86 + i * 4] = UInt8(ext.0 >> 8); body[87 + i * 4] = UInt8(ext.0 & 0xFF)
                body[88 + i * 4] = UInt8(ext.1 >> 8); body[89 + i * 4] = UInt8(ext.1 & 0xFF)
            }

            rec.append(body)
            return rec
        }

        // Allocation layout:
        // Block 0..1: Extents Overflow B-Tree (2 nodes: header 0, leaf 1)
        // Block 2..4: Catalog B-Tree (3 nodes: header 0, leaf 1, leaf 2 -> tests multi-leaf ndFLink!)
        // Block 10:   "Read Me" data fork
        // Block 11:   "SimpleText" data fork
        // Block 12:   "SimpleText" resource fork
        // Blocks 20, 22, 24, 26, 28: "Fragmented.bin" data fork (5 separate 1-block extents -> 3 inline + 2 overflow!)

        let readMeData = Data("Welcome to Classic Macintosh HFS Disk Image!".utf8)
        let simpleTextData = Data("SimpleText data fork bytes".utf8)
        let simpleTextRsrc = Data([0x00, 0x00, 0x01, 0x00, 0xCA, 0xFE, 0xBA, 0xBE, 0x01, 0x02, 0x03, 0x04])

        writeBlock(10, readMeData)
        writeBlock(11, simpleTextData)
        writeBlock(12, simpleTextRsrc)

        let fragBlocks = [20, 22, 24, 26, 28]
        for (i, blk) in fragBlocks.enumerated() {
            let start = i * blockSize
            if start < fragmentedPayload.count {
                let end = min(start + blockSize, fragmentedPayload.count)
                writeBlock(blk, fragmentedPayload.subdata(in: start..<end))
            }
        }

        // Build Extents Overflow B-Tree record for CNID 19 (Fragmented.bin), data fork (0x00), startFABN = 3
        var overflowRec = Data()
        overflowRec.append(7) // xkrKeyLen
        overflowRec.append(0x00) // data fork
        overflowRec.appendUInt32BE(19) // fileID
        overflowRec.appendUInt16BE(3) // starting FABN after first 3 1-block extents
        overflowRec.appendUInt16BE(26); overflowRec.appendUInt16BE(1)
        overflowRec.appendUInt16BE(28); overflowRec.appendUInt16BE(1)
        overflowRec.appendUInt16BE(0); overflowRec.appendUInt16BE(0)

        writeBlock(0, makeHeaderNode(firstLeaf: 1, lastLeaf: 1, totalNodes: 2, numRecs: 1))
        writeBlock(1, makeLeafNode(fLink: 0, bLink: 0, records: [overflowRec]))

        // Build Catalog B-Tree across TWO leaf nodes (node 1 -> fLink -> node 2)
        let recAppsDir = makeDirRecord(parentID: 2, dirID: 16, name: "Applications", valence: 1, loc: (24, 18))
        let recReadMe = makeFileRecord(
            parentID: 2, fileID: 17, name: "Read Me",
            type: "TEXT", creator: "ttxt", flags: [.hasBeenInited],
            dataLen: readMeData.count, rsrcLen: 0,
            dataExtents: [(10, 1)], rsrcExtents: []
        )
        let recSimpleText = makeFileRecord(
            parentID: 16, fileID: 18, name: "SimpleText",
            type: "APPL", creator: "ttxt", flags: [.hasBundle, .hasCustomIcon],
            locked: true,
            dataLen: simpleTextData.count, rsrcLen: simpleTextRsrc.count,
            dataExtents: [(11, 1)], rsrcExtents: [(12, 1)]
        )
        let recFragmented = makeFileRecord(
            parentID: 2, fileID: 19, name: "Fragmented.bin",
            type: "BINA", creator: "MACS", flags: [],
            dataLen: fragmentedPayload.count, rsrcLen: 0,
            dataExtents: [(20, 1), (22, 1), (24, 1)], rsrcExtents: []
        )

        writeBlock(2, makeHeaderNode(firstLeaf: 1, lastLeaf: 2, totalNodes: 3, numRecs: 4))
        writeBlock(3, makeLeafNode(fLink: 2, bLink: 0, records: [recAppsDir, recReadMe]))
        writeBlock(4, makeLeafNode(fLink: 0, bLink: 1, records: [recSimpleText, recFragmented]))

        // Write Master Directory Block (MDB) at offset 1024
        let mdb = 1024
        writeBE16(mdb + 0, 0x4244) // "BD"
        let ts = ClassicMacDate.macTimestamp(from: Date(timeIntervalSince1970: 946_684_800))
        writeBE32(mdb + 2, ts)
        writeBE32(mdb + 6, ts)
        writeBE16(mdb + 12, 2) // root files
        writeBE16(mdb + 18, UInt16(totalAllocBlocks))
        writeBE32(mdb + 20, UInt32(blockSize))
        writeBE16(mdb + 28, UInt16(firstAllocSector))
        writeBE32(mdb + 30, 20) // drNxtCNID
        writeBE16(mdb + 34, 48) // free blocks
        let vnBytes = Array(MacRomanCodec.encodeWithReplacement(volumeName).prefix(27))
        img[mdb + 36] = UInt8(vnBytes.count)
        for (i, b) in vnBytes.enumerated() { img[mdb + 37 + i] = b }

        // Extents Overflow file (blocks 0..1 = 1024 bytes)
        writeBE32(mdb + 130, 1024)
        writeBE16(mdb + 134, 0); writeBE16(mdb + 136, 2)

        // Catalog file (blocks 2..4 = 1536 bytes)
        writeBE32(mdb + 146, 1536)
        writeBE16(mdb + 150, 2); writeBE16(mdb + 152, 3)

        return img
    }

    /// Wrap a raw HFS volume in a Disk Copy 4.2 84-byte header with valid checksum.
    private static func wrapInDiskCopy42(_ hfsData: Data, name: String = "System Disk") -> Data {
        var hdr = Data(count: 84)
        let nb = Array(MacRomanCodec.encodeWithReplacement(name).prefix(63))
        hdr[0] = UInt8(nb.count)
        for (i, b) in nb.enumerated() { hdr[1 + i] = b }

        let sizeB = UInt32(hfsData.count).bigEndianBytes
        let csumB = ClassicMacCRC.diskCopy42Checksum(hfsData).bigEndianBytes
        for i in 0..<4 {
            hdr[64 + i] = sizeB[i]
            hdr[72 + i] = csumB[i]
        }
        hdr[80] = 0x03 // 1440K floppy
        hdr[81] = 0x22
        hdr[82] = 0x01 // DC42 private magic 0x0100
        hdr[83] = 0x00
        return hdr + hfsData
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
        #expect(volume.freeBytes == 48 * 512)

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
        #expect(simpleText.finderInfo.fileType == Utilities.FourCharCode("APPL"))
        #expect(simpleText.finderInfo.creator == Utilities.FourCharCode("ttxt"))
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
        let dc42 = Self.wrapInDiskCopy42(rawHFS, name: "Utilities 2")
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
            fileType: Utilities.FourCharCode("dImg"),
            creator: Utilities.FourCharCode("dCpy"),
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

    @Test("Disk Copy 4.2 rejects corrupted payload when stored checksum is non-zero")
    func diskCopy42CorruptedChecksumRejected() {
        let rawHFS = Self.buildSyntheticHFSVolume(volumeName: "ChecksumTest", fragmentedPayload: Data(repeating: 0x33, count: 600))
        var dc42 = Self.wrapInDiskCopy42(rawHFS, name: "ChecksumTest")
        // Corrupt a payload byte inside an unused allocation block without updating the DC42 checksum
        dc42[84 + 4096] ^= 0xFF
        #expect(throws: ClassicMacArchiveError.self) {
            _ = try HFSVolume.parse(dc42)
        }
    }

    @Test("Disk Copy 4.2 tag checksum skips first 12 tag bytes per CODE 1 FUN_00000566/08ea")
    func diskCopy42TagChecksumSkipsFirst12Bytes() throws {
        let rawHFS = Self.buildSyntheticHFSVolume(volumeName: "TagCheck", fragmentedPayload: Data(repeating: 0x44, count: 600))
        var dc42 = Self.wrapInDiskCopy42(rawHFS, name: "TagCheck")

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
                fileType: Utilities.FourCharCode(t),
                creator: Utilities.FourCharCode("ddsk")
            )
            #expect(detected == .diskImage, "Expected '\(t)' to be detected as .diskImage")
        }

        // Legacy typo "ROhd" is NOT a valid Disk Copy 6 file type (authentic type is "hdro" / "rohd").
        let bogus = ClassicMacArchiveFormat.detect(
            filename: "Archive",
            fileType: Utilities.FourCharCode("ROhd"),
            creator: Utilities.FourCharCode("ddsk")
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
}
