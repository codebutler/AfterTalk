// DiskImageVolumeTests.swift
// AFPServerTests
//
// Comprehensive unit & end-to-end loopback AFP server tests for serving Classic Mac
// disk images (.dsk, .img, .iso, .toast, .hda, Disk Copy 4.2, and Disk Copy 6.x NDIF)
// as live read-only AFP volumes across AFP 1.1, 2.0, 2.1, 2.2, and 3.x.

#if !os(WASI)

import Foundation
import Testing
@testable import AFPProtocol
@testable import AFPServer
import AppleTalkCore
import ClassicMacArchives
import Utilities

@Suite("Classic Disk Image Read-Only AFP Volume Tests")
struct DiskImageVolumeTests {

    // MARK: - Synthetic Classic HFS & Container Builders

    /// Synthesizes a valid Classic Mac HFS volume containing:
    /// - MDB creation date (1999-10-05), modification date (2000-01-01), backup date (2000-06-15),
    ///   and blessed System Folder CNID (`16`) in `drFndrInfo[0]`.
    /// - Root directory record (`CNID 2`, parent `1`).
    /// - `"System Folder"` (`CNID 16`, blessed) containing `"Finder"` (`CNID 19`, `FNDR`/`MACS`,
    ///   dual forks).
    /// - `"Applications"` (`CNID 17`) containing `"SimpleText"` (`CNID 20`, `APPL`/`ttxt`, locked,
    ///   `.hasBundle` + `.hasCustomIcon`, data + resource forks, explicit creation/mod/backup dates).
    /// - `"Read Me"` (`CNID 18`, `TEXT`/`ttxt`, single extent data fork).
    /// - `"Fragmented.bin"` (`CNID 21`, `BINA`/`MACS`, 5 non-contiguous blocks exercising
    ///   Extents Overflow B-Tree range reads).
    static func buildSyntheticHFSVolume(
        volumeName: String = "Mac OS 9.2.2",
        fragmentedPayload: Data = Data((0..<2300).map { UInt8(($0 * 37 + 13) & 0xFF) })
    ) -> Data {
        let blockSize = 512
        let firstAllocSector = 4
        let totalAllocBlocks = 64
        var img = Data(count: (firstAllocSector + totalAllocBlocks) * blockSize)

        let createdDate = Date(timeIntervalSince1970: 939_081_600)  // 1999-10-05 00:00:00 UTC
        let modifiedDate = Date(timeIntervalSince1970: 946_684_800) // 2000-01-01 00:00:00 UTC (AFP epoch 0)
        let backupDate = Date(timeIntervalSince1970: 961_027_200)   // 2000-06-15 00:00:00 UTC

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

        func makeHeaderNode(firstLeaf: UInt32, lastLeaf: UInt32, totalNodes: UInt32, numRecs: UInt32) -> Data {
            var node = Data(count: 512)
            node[8] = 0x01
            node[11] = 3
            func put16(_ o: Int, _ v: UInt16) { node[o] = UInt8(v >> 8); node[o + 1] = UInt8(v & 0xFF) }
            func put32(_ o: Int, _ v: UInt32) {
                node[o] = UInt8((v >> 24) & 0xFF); node[o + 1] = UInt8((v >> 16) & 0xFF)
                node[o + 2] = UInt8((v >> 8) & 0xFF); node[o + 3] = UInt8(v & 0xFF)
            }
            put16(14 + 0, 1)
            put32(14 + 2, firstLeaf)
            put32(14 + 6, numRecs)
            put32(14 + 10, firstLeaf)
            put32(14 + 14, lastLeaf)
            put16(14 + 18, 512)
            put16(14 + 20, 37)
            put32(14 + 22, totalNodes)
            put16(510, 14)
            put16(508, 120)
            put16(506, 248)
            put16(504, 504)
            return node
        }

        func makeLeafNode(fLink: UInt32, bLink: UInt32, records: [Data]) -> Data {
            var node = Data(count: 512)
            func put16(_ o: Int, _ v: UInt16) { node[o] = UInt8(v >> 8); node[o + 1] = UInt8(v & 0xFF) }
            func put32(_ o: Int, _ v: UInt32) {
                node[o] = UInt8((v >> 24) & 0xFF); node[o + 1] = UInt8((v >> 16) & 0xFF)
                node[o + 2] = UInt8((v >> 8) & 0xFF); node[o + 3] = UInt8(v & 0xFF)
            }
            put32(0, fLink)
            put32(4, bLink)
            node[8] = 0xFF
            node[9] = 1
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
            key.append(UInt8(6 + nb.count))
            key.append(0)
            key.appendUInt32BE(parentID)
            key.append(UInt8(nb.count))
            key.append(contentsOf: nb)
            if key.count % 2 != 0 { key.append(0) }
            return key
        }

        func makeDirRecord(
            parentID: UInt32,
            dirID: UInt32,
            name: String,
            valence: UInt16,
            loc: (h: Int16, v: Int16),
            cr: Date = createdDate,
            md: Date = modifiedDate,
            bk: Date? = backupDate
        ) -> Data {
            var rec = makeCatalogKey(parentID: parentID, name: name)
            var body = Data(count: 70)
            body[0] = 1
            body[4] = UInt8(valence >> 8); body[5] = UInt8(valence & 0xFF)
            func put32(_ o: Int, _ v: UInt32) {
                body[o] = UInt8((v >> 24) & 0xFF)
                body[o + 1] = UInt8((v >> 16) & 0xFF)
                body[o + 2] = UInt8((v >> 8) & 0xFF)
                body[o + 3] = UInt8(v & 0xFF)
            }
            put32(6, dirID)
            put32(10, ClassicMacDate.macTimestamp(from: cr))
            put32(14, ClassicMacDate.macTimestamp(from: md))
            put32(18, ClassicMacDate.macTimestamp(from: bk))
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
            cr: Date = createdDate,
            md: Date = modifiedDate,
            bk: Date? = nil,
            dataLen: Int,
            rsrcLen: Int,
            dataExtents: [(UInt16, UInt16)],
            rsrcExtents: [(UInt16, UInt16)]
        ) -> Data {
            var rec = makeCatalogKey(parentID: parentID, name: name)
            var body = Data(count: 102)
            body[0] = 2
            body[2] = locked ? 0x01 : 0x00

            var fi = FinderInfo(isDirectory: false)
            fi.fileType = Utilities.FourCharCode(type)
            fi.creator = Utilities.FourCharCode(creator)
            fi.finderFlags = flags
            let fiData = fi.data
            body.replaceSubrange(4..<20, with: fiData.prefix(16))
            body.replaceSubrange(56..<72, with: fiData.suffix(16))

            func put32(_ o: Int, _ v: UInt32) {
                body[o] = UInt8((v >> 24) & 0xFF)
                body[o + 1] = UInt8((v >> 16) & 0xFF)
                body[o + 2] = UInt8((v >> 8) & 0xFF)
                body[o + 3] = UInt8(v & 0xFF)
            }
            put32(20, fileID)
            put32(26, UInt32(dataLen))
            put32(30, UInt32(((dataLen + 511) / 512) * 512))
            put32(36, UInt32(rsrcLen))
            put32(40, UInt32(((rsrcLen + 511) / 512) * 512))
            put32(44, ClassicMacDate.macTimestamp(from: cr))
            put32(48, ClassicMacDate.macTimestamp(from: md))
            put32(52, ClassicMacDate.macTimestamp(from: bk))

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

        // Fork payloads
        let readMeData = Data("Welcome to Classic Mac OS 9.2.2 Install CD!".utf8)
        let finderData = Data("Finder PPC Binary Payload".utf8)
        let finderRsrc = Data([0x00, 0x00, 0x01, 0x00, 0x46, 0x4E, 0x44, 0x52, 0xDE, 0xAD, 0xBE, 0xEF])
        let simpleTextData = Data("SimpleText data fork bytes".utf8)
        let simpleTextRsrc = Data([0x00, 0x00, 0x01, 0x00, 0xCA, 0xFE, 0xBA, 0xBE, 0x01, 0x02, 0x03, 0x04])

        // Blocks 0..1: Extents Overflow B-Tree
        // Blocks 2..5: Catalog B-Tree (header + 3 leaves)
        // Blocks 10..14: single-extent file forks
        // Blocks 20, 22, 24, 26, 28: Fragmented.bin (5 non-contiguous blocks)
        writeBlock(10, readMeData)
        writeBlock(11, finderData)
        writeBlock(12, finderRsrc)
        writeBlock(13, simpleTextData)
        writeBlock(14, simpleTextRsrc)

        let fragBlocks = [20, 22, 24, 26, 28]
        for (i, blk) in fragBlocks.enumerated() {
            let start = i * blockSize
            if start < fragmentedPayload.count {
                let end = min(start + blockSize, fragmentedPayload.count)
                writeBlock(blk, fragmentedPayload.subdata(in: start..<end))
            }
        }

        // Extents Overflow record for CNID 21 (Fragmented.bin) starting at FABN 3
        var overflowRec = Data()
        overflowRec.append(7)
        overflowRec.append(0x00)
        overflowRec.appendUInt32BE(21)
        overflowRec.appendUInt16BE(3)
        overflowRec.appendUInt16BE(26); overflowRec.appendUInt16BE(1)
        overflowRec.appendUInt16BE(28); overflowRec.appendUInt16BE(1)
        overflowRec.appendUInt16BE(0); overflowRec.appendUInt16BE(0)

        writeBlock(0, makeHeaderNode(firstLeaf: 1, lastLeaf: 1, totalNodes: 2, numRecs: 1))
        writeBlock(1, makeLeafNode(fLink: 0, bLink: 0, records: [overflowRec]))

        // Catalog records
        let recRoot = makeDirRecord(parentID: 1, dirID: 2, name: volumeName, valence: 4, loc: (10, 10))
        let recSystemDir = makeDirRecord(parentID: 2, dirID: 16, name: "System Folder", valence: 1, loc: (40, 20))
        let recAppsDir = makeDirRecord(parentID: 2, dirID: 17, name: "Applications", valence: 1, loc: (120, 20))
        let recReadMe = makeFileRecord(
            parentID: 2, fileID: 18, name: "Read Me",
            type: "TEXT", creator: "ttxt", flags: [.hasBeenInited],
            dataLen: readMeData.count, rsrcLen: 0,
            dataExtents: [(10, 1)], rsrcExtents: []
        )
        let recFinder = makeFileRecord(
            parentID: 16, fileID: 19, name: "Finder",
            type: "FNDR", creator: "MACS", flags: [.hasBundle],
            dataLen: finderData.count, rsrcLen: finderRsrc.count,
            dataExtents: [(11, 1)], rsrcExtents: [(12, 1)]
        )
        let recSimpleText = makeFileRecord(
            parentID: 17, fileID: 20, name: "SimpleText",
            type: "APPL", creator: "ttxt", flags: [.hasBundle, .hasCustomIcon],
            locked: true,
            cr: createdDate, md: modifiedDate, bk: backupDate,
            dataLen: simpleTextData.count, rsrcLen: simpleTextRsrc.count,
            dataExtents: [(13, 1)], rsrcExtents: [(14, 1)]
        )
        let recFragmented = makeFileRecord(
            parentID: 2, fileID: 21, name: "Fragmented.bin",
            type: "BINA", creator: "MACS", flags: [],
            dataLen: fragmentedPayload.count, rsrcLen: 0,
            dataExtents: [(20, 1), (22, 1), (24, 1)], rsrcExtents: []
        )

        writeBlock(2, makeHeaderNode(firstLeaf: 1, lastLeaf: 3, totalNodes: 4, numRecs: 7))
        writeBlock(3, makeLeafNode(fLink: 2, bLink: 0, records: [recRoot, recSystemDir, recAppsDir]))
        writeBlock(4, makeLeafNode(fLink: 3, bLink: 1, records: [recReadMe, recFinder]))
        writeBlock(5, makeLeafNode(fLink: 0, bLink: 2, records: [recSimpleText, recFragmented]))

        // Master Directory Block (MDB) at offset 1024
        let mdb = 1024
        writeBE16(mdb + 0, 0x4244) // 'BD' Classic HFS
        writeBE32(mdb + 2, ClassicMacDate.macTimestamp(from: createdDate))
        writeBE32(mdb + 6, ClassicMacDate.macTimestamp(from: modifiedDate))
        writeBE16(mdb + 12, 2)
        writeBE16(mdb + 18, UInt16(totalAllocBlocks))
        writeBE32(mdb + 20, UInt32(blockSize))
        writeBE16(mdb + 28, UInt16(firstAllocSector))
        writeBE32(mdb + 30, 22)
        writeBE16(mdb + 34, 40)
        let vnBytes = Array(MacRomanCodec.encodeWithReplacement(volumeName).prefix(27))
        img[mdb + 36] = UInt8(vnBytes.count)
        for (i, b) in vnBytes.enumerated() { img[mdb + 37 + i] = b }
        writeBE32(mdb + 66, ClassicMacDate.macTimestamp(from: backupDate)) // drVolBkUp
        writeBE32(mdb + 92, 16) // drFndrInfo[0] = blessed System Folder DirID (CNID 16)

        // Extents Overflow file (blocks 0..1 = 1024B)
        writeBE32(mdb + 130, 1024)
        writeBE16(mdb + 134, 0); writeBE16(mdb + 136, 2)

        // Catalog file (blocks 2..5 = 2048B)
        writeBE32(mdb + 146, 2048)
        writeBE16(mdb + 150, 2); writeBE16(mdb + 152, 4)

        return img
    }

    /// Wrap raw HFS volume in a 2048-byte-sector Apple Partition Map hybrid CD-ROM (`.iso`/`.toast`).
    static func wrapInHybridCDAPM2048(_ hfsData: Data) -> Data {
        let blk = 2048
        let partStartBlock = 3
        let partBlocks = (hfsData.count + blk - 1) / blk
        var disk = Data(count: partStartBlock * blk)
        func put32(_ o: Int, _ v: UInt32) {
            disk[o] = UInt8((v >> 24) & 0xFF)
            disk[o + 1] = UInt8((v >> 16) & 0xFF)
            disk[o + 2] = UInt8((v >> 8) & 0xFF)
            disk[o + 3] = UInt8(v & 0xFF)
        }
        // Leave block 0 zeroed (no 'ER' DDR) and put 'PM' at block 1 (offset 2048) to exercise 2048B fallback.
        let pm1 = blk
        disk[pm1] = 0x50; disk[pm1 + 1] = 0x4D
        put32(pm1 + 4, 2)
        for (i, b) in Array("Apple_partition_map".utf8).enumerated() { disk[pm1 + 48 + i] = b }

        let pm2 = blk * 2
        disk[pm2] = 0x50; disk[pm2 + 1] = 0x4D
        put32(pm2 + 4, 2)
        put32(pm2 + 8, UInt32(partStartBlock))
        put32(pm2 + 12, UInt32(partBlocks))
        for (i, b) in Array("Apple_HFS".utf8).enumerated() { disk[pm2 + 48 + i] = b }

        disk.append(hfsData)
        let rem = hfsData.count % blk
        if rem != 0 { disk.append(Data(count: blk - rem)) }
        return disk
    }

    /// Encode raw bytes using Apple Data Compression (ADC, NDIF chunk type `0x83`) literal runs.
    static func encodeADCLiterals(_ input: Data) -> Data {
        let bytes = [UInt8](input)
        var out = Data()
        var pos = 0
        while pos < bytes.count {
            let chunkLen = min(128, bytes.count - pos)
            out.append(UInt8(0x80 | (chunkLen - 1)))
            out.append(contentsOf: bytes[pos..<(pos + chunkLen)])
            pos += chunkLen
        }
        return out
    }

    /// Build a minimal valid Classic Mac Resource Fork containing a single resource.
    static func buildSingleResourceFork(type: String, id: Int16, data resData: Data) -> Data {
        let dataOffset: UInt32 = 256
        var dataSection = Data()
        dataSection.appendUInt32BE(UInt32(resData.count))
        dataSection.append(resData)

        let mapOffset = dataOffset + UInt32(dataSection.count)
        // Resource map: 24B header copy/handles + 2B attrs + 2B typeListOff(28) + 2B nameListOff
        var map = Data(count: 28)
        let typeListOff: UInt16 = 28
        // Type list: 2B (numTypes - 1 = 0) + 8B type entry (4B type, 2B count-1=0, 2B refListOff=10)
        // Ref list: 12B entry (2B id, 2B nameOff=0xFFFF, 1B attrs=0, 3B dataOff=0, 4B reserved=0)
        let nameListOff: UInt16 = typeListOff + 10 + 12
        map[24] = UInt8(typeListOff >> 8); map[25] = UInt8(typeListOff & 0xFF)
        map[26] = UInt8(nameListOff >> 8); map[27] = UInt8(nameListOff & 0xFF)
        map.appendUInt16BE(0) // 1 type
        map.append(contentsOf: Array(type.utf8.prefix(4)))
        map.appendUInt16BE(0) // 1 resource of this type
        map.appendUInt16BE(10) // ref list offset relative to type list
        map.appendUInt16BE(UInt16(bitPattern: id))
        map.appendUInt16BE(0xFFFF) // no name
        map.append(contentsOf: [0x00, 0x00, 0x00, 0x00]) // attrs + 24-bit data offset 0
        map.appendUInt32BE(0) // handle

        var fork = Data(count: Int(dataOffset))
        func put32(_ o: Int, _ v: UInt32) {
            fork[o] = UInt8((v >> 24) & 0xFF)
            fork[o + 1] = UInt8((v >> 16) & 0xFF)
            fork[o + 2] = UInt8((v >> 8) & 0xFF)
            fork[o + 3] = UInt8(v & 0xFF)
        }
        put32(0, dataOffset)
        put32(4, mapOffset)
        put32(8, UInt32(dataSection.count))
        put32(12, UInt32(map.count))
        fork.append(dataSection)
        fork.append(map)
        return fork
    }

    /// Wrap raw HFS volume in a Disk Copy 6.x NDIF (`bcem` v11) with raw (`0x02`), ADC (`0x83`),
    /// and zero-fill (`0x00`) chunks plus a non-zero `dataForkOffset` (`+0x4C` = 64 bytes).
    static func wrapInNDIFv11(_ hfsData: Data) -> (dataFork: Data, resourceFork: Data) {
        let totalBlocks = (hfsData.count + 511) / 512
        var padded = hfsData
        if padded.count < totalBlocks * 512 {
            padded.append(Data(count: totalBlocks * 512 - padded.count))
        }
        let baseOffset = 64
        var dataFork = Data(repeating: 0xAA, count: baseOffset) // exercises +0x4C dataForkOffset!

        // Chunk 0: blocks 0..<8 stored raw (0x02)
        let c0Blocks = min(8, totalBlocks)
        let c0Raw = padded.subdata(in: 0..<(c0Blocks * 512))
        let c0Off = 0
        dataFork.append(c0Raw)

        // Chunk 1: remaining blocks compressed with ADC (0x83)
        let c1Start = c0Blocks
        let c1Bytes = padded.subdata(in: (c1Start * 512)..<padded.count)
        let c1ADC = encodeADCLiterals(c1Bytes)
        let c1Off = dataFork.count - baseOffset
        dataFork.append(c1ADC)

        // Build 128-byte bcem v11 header + 3 chunk entries (0x02, 0x83, 0xFF)
        var bcem = Data(count: 128)
        func put16(_ o: Int, _ v: UInt16) { bcem[o] = UInt8(v >> 8); bcem[o + 1] = UInt8(v & 0xFF) }
        func put32(_ o: Int, _ v: UInt32) {
            bcem[o] = UInt8((v >> 24) & 0xFF)
            bcem[o + 1] = UInt8((v >> 16) & 0xFF)
            bcem[o + 2] = UInt8((v >> 8) & 0xFF)
            bcem[o + 3] = UInt8(v & 0xFF)
        }
        put16(0x00, 0x000B) // v11 (supports ADC 0x83)
        put32(0x44, UInt32(totalBlocks))
        put32(0x48, 64)
        put32(0x4C, UInt32(baseOffset)) // dataForkOffset
        put32(0x7C, 3) // 3 chunk entries including 0xFF terminator

        // Entry 0: raw
        bcem.appendUInt32BE((UInt32(0) << 8) | 0x02)
        bcem.appendUInt32BE(UInt32(c0Off))
        bcem.appendUInt32BE(UInt32(c0Raw.count))
        // Entry 1: ADC
        bcem.appendUInt32BE((UInt32(c1Start) << 8) | 0x83)
        bcem.appendUInt32BE(UInt32(c1Off))
        bcem.appendUInt32BE(UInt32(c1ADC.count))
        // Entry 2: End terminator 0xFF
        bcem.appendUInt32BE((UInt32(totalBlocks) << 8) | 0xFF)
        bcem.appendUInt32BE(0)
        bcem.appendUInt32BE(0)

        let rsrcFork = buildSingleResourceFork(type: "bcem", id: 128, data: bcem)
        return (dataFork, rsrcFork)
    }

    // MARK: - Minimal Stub Session for AFP 1.1 / 2.0 / 2.1 / 2.2 / 3.2 Direct Handler Tests

    private actor StubSession: AFPServerSession {
        nonisolated let sessionID: UInt8 = 1
        nonisolated let clientDescription = "disk-image-test"
        nonisolated let supportsAFP3: Bool
        nonisolated let maxReplyQuantum: Int = 131_072
        private var queue: [AFPIncomingCommand] = []
        private(set) var responses: [AFPServerResponse] = []

        init(supportsAFP3: Bool = true) {
            self.supportsAFP3 = supportsAFP3
        }

        func enqueue(_ payload: Data, writeData: Data? = nil) {
            queue.append(AFPIncomingCommand(commandCode: payload[0], payload: payload, writeData: writeData))
        }

        func receiveCommand() async throws -> AFPIncomingCommand {
            guard !queue.isEmpty else { throw CancellationError() }
            return queue.removeFirst()
        }

        func sendResponse(_ response: AFPServerResponse) async throws {
            responses.append(response)
        }

        func requestWriteData(bufferSize: Int) async throws -> Data { Data() }
        func sendAttention(_ flags: UInt16) async throws {}
        func close() async {}
    }

    private func send(_ payload: Data, to handler: AFPSessionHandler, session: StubSession) async -> AFPServerResponse {
        await session.enqueue(payload)
        await handler.runPending()
        return await session.responses.last!
    }

    private func pstr(_ s: String) -> [UInt8] {
        let b = Array(MacRomanCodec.encodeWithReplacement(s))
        return [UInt8(b.count)] + b
    }

    private func be16(_ v: UInt16) -> [UInt8] { [UInt8(v >> 8), UInt8(v & 0xFF)] }
    private func be32(_ v: UInt32) -> [UInt8] {
        [UInt8(v >> 24), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)]
    }

    private func buildLogin(version: String) -> Data {
        var bytes: [UInt8] = [0x12]
        bytes.append(contentsOf: pstr(version))
        bytes.append(contentsOf: pstr("No User Authent"))
        return Data(bytes)
    }

    private func buildOpenVol(bitmap: UInt16, name: String) -> Data {
        var bytes: [UInt8] = [0x18, 0x00]
        bytes.append(contentsOf: be16(bitmap))
        bytes.append(contentsOf: pstr(name))
        return Data(bytes)
    }

    // MARK: - 1. Direct Unit Tests: Metadata, CNIDs, Forks, Containers & Write Rejection

    @Test("DiskImageVolume preserves CNIDs, FinderInfo, dates, blessed DirID, forks, and rejects all writes with kFPVolLocked")
    func directDiskImageVolumeSemantics() async throws {
        let fragPayload = Data((0..<2300).map { UInt8(($0 * 19 + 7) & 0xFF) })
        let rawHFS = Self.buildSyntheticHFSVolume(volumeName: "Mac OS 9.2.2", fragmentedPayload: fragPayload)
        let vol = try DiskImageVolume(volumeID: 1, imageData: rawHFS)

        #expect(vol.name == "Mac OS 9.2.2")
        #expect(vol.isReadOnly == true)
        #expect(vol.isDiskImage == true)
        #expect(vol.isTimeMachineTarget == false)
        #expect(vol.blessedDirectoryID == 16)
        #expect(vol.containerFormat == .rawHFS)

        // VolumeInfo check
        let volInfo = try await vol.getVolumeInfo()
        #expect((volInfo.attributes & AFPVolumeAttributes.readOnly) != 0)
        #expect(volInfo.freeBytes == 0)
        #expect(volInfo.totalBytes == 64 * 512)
        #expect(volInfo.blockSize == 512)
        #expect(volInfo.blessedDirectoryID == 16)
        #expect(volInfo.backupDate != 0x8000_0000)

        // Root enumeration & CNID preservation
        let rootItems = try await vol.enumerate(directoryID: 2, path: "")
        #expect(rootItems.count == 4)
        let sysFolder = try #require(rootItems.first(where: { $0.name == "System Folder" }))
        #expect(sysFolder.nodeID == 16)
        #expect(sysFolder.parentDirectoryID == 2)
        #expect(sysFolder.isDirectory == true)
        #expect(sysFolder.offspringCount == 1)

        // Case-insensitive MacRoman FastRelString lookup
        let sysLookup = try await vol.getFileDirParams(directoryID: 2, path: "system folder")
        #expect(sysLookup.nodeID == 16)

        // Nested SimpleText: CNID, FinderInfo, locked attributes, dates, dual forks
        let simpleText = try await vol.getFileDirParams(directoryID: 17, path: "SimpleText")
        #expect(simpleText.nodeID == 20)
        #expect(simpleText.parentDirectoryID == 17)
        #expect(simpleText.dataForkLength == 26)
        #expect(simpleText.resourceForkLength == 12)
        #expect((simpleText.attributes & 0x01A0) == 0x01A0) // locked -> Write/Rename/DeleteInhibit
        #expect(simpleText.backupDate != 0x8000_0000)
        let fi = FinderInfo(data: simpleText.finderInfo, isDirectory: false)
        #expect(fi.fileType == FourCharCode("APPL"))
        #expect(fi.creator == FourCharCode("ttxt"))
        #expect(fi.finderFlags.contains(.hasBundle))
        #expect(fi.finderFlags.contains(.hasCustomIcon))

        // Range-based fork reads across Extents Overflow B-Tree boundaries
        let fragFork = try await vol.openFork(directoryID: 2, path: "Fragmented.bin", resourceFork: false, accessMode: 0x0001)
        #expect(try await fragFork.getLength() == Int64(fragPayload.count))
        let sliceA = try await fragFork.read(offset: 0, length: 700)
        let sliceB = try await fragFork.read(offset: 700, length: 1200)
        let sliceC = try await fragFork.read(offset: 1900, length: 1000)
        #expect(sliceA + sliceB + sliceC == fragPayload)
        // ForkHandle write & setLength must reject with kFPVolLocked (-5031)
        do {
            _ = try await fragFork.write(offset: 0, data: Data([1, 2, 3]))
            Issue.record("Expected kFPVolLocked on fork.write")
        } catch let err as AFPVolumeError {
            #expect(err.resultCode == AFPServerResultCode.volLocked.rawValue)
        }
        do {
            try await fragFork.setLength(10)
            Issue.record("Expected kFPVolLocked on fork.setLength")
        } catch let err as AFPVolumeError {
            #expect(err.resultCode == AFPServerResultCode.volLocked.rawValue)
        }
        try await fragFork.close()

        // Resource fork read
        let rsrcFork = try await vol.openFork(directoryID: 17, path: "SimpleText", resourceFork: true, accessMode: 0x0001)
        let rsrcBytes = try await rsrcFork.read(offset: 0, length: 64)
        #expect(rsrcBytes == Data([0x00, 0x00, 0x01, 0x00, 0xCA, 0xFE, 0xBA, 0xBE, 0x01, 0x02, 0x03, 0x04]))
        try await rsrcFork.close()

        // Every mutating volume call must throw kFPVolLocked (-5031)
        let mutatingCalls: [@Sendable () async throws -> Void] = [
            { try await vol.createFile(directoryID: 2, name: "NewFile") },
            { _ = try await vol.createDirectory(directoryID: 2, name: "NewDir") },
            { try await vol.delete(directoryID: 2, path: "Read Me") },
            { try await vol.rename(directoryID: 2, oldPath: "Read Me", newName: "Renamed") },
            { try await vol.move(directoryID: 2, path: "Read Me", to: 17, newName: nil) },
            { try await vol.setFileDirParams(directoryID: 2, path: "Read Me", params: SettableFileDirParams()) },
            { _ = try await vol.openFork(directoryID: 2, path: "Read Me", resourceFork: false, accessMode: 0x0003) },
        ]
        for call in mutatingCalls {
            do {
                try await call()
                Issue.record("Expected kFPVolLocked (-5031)")
            } catch let err as AFPVolumeError {
                #expect(err.resultCode == AFPServerResultCode.volLocked.rawValue)
            }
        }
    }

    @Test("Hybrid 2048B APM (.iso/.toast) and Disk Copy 6.x NDIF (bcem v11 + ADC) mount cleanly as DiskImageVolume")
    func hybridCDAndNDIFDiskImages() async throws {
        let rawHFS = Self.buildSyntheticHFSVolume(volumeName: "Install CD")

        // 1. 2048-byte sector APM hybrid CD-ROM (.iso / .toast)
        let isoData = Self.wrapInHybridCDAPM2048(rawHFS)
        let isoVol = try DiskImageVolume(volumeID: 1, imageData: isoData)
        #expect(isoVol.containerFormat == .applePartitionMap)
        #expect(isoVol.name == "Install CD")
        #expect(isoVol.blessedDirectoryID == 16)
        let isoRoot = try await isoVol.enumerate(directoryID: 2, path: "")
        #expect(isoRoot.count == 4)

        // 2. Disk Copy 6.x NDIF (bcem v11 with raw + ADC chunks + non-zero dataForkOffset)
        let (ndifData, ndifRsrc) = Self.wrapInNDIFv11(rawHFS)
        let ndifVol = try DiskImageVolume(volumeID: 2, imageData: ndifData, resourceFork: ndifRsrc)
        #expect(ndifVol.containerFormat == .ndif)
        #expect(ndifVol.name == "Install CD")
        let finderFork = try await ndifVol.openFork(directoryID: 16, path: "Finder", resourceFork: true, accessMode: 0x0001)
        let finderRsrc = try await finderFork.read(offset: 0, length: 64)
        #expect(finderRsrc == Data([0x00, 0x00, 0x01, 0x00, 0x46, 0x4E, 0x44, 0x52, 0xDE, 0xAD, 0xBE, 0xEF]))
        try await finderFork.close()

        // 3. MacBinary-wrapped NDIF (.img.bin) auto-unwraps both forks!
        let macBinNDIF = MacBinary.encode(ClassicMacFile(
            filename: "InstallCD.img",
            fileType: FourCharCode("rohd"),
            creator: FourCharCode("ddsk"),
            dataFork: ndifData,
            resourceFork: ndifRsrc
        ))
        let mbNdifVol = try DiskImageVolume(volumeID: 3, imageData: macBinNDIF)
        #expect(mbNdifVol.containerFormat == .ndif)
        #expect(mbNdifVol.name == "Install CD")

        // 4. AppleDouble sidecar ._NDIF.img loaded via AFPVolumeFactory.makeDiskImageVolume
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aftertalk-ndif-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let imgURL = tmpDir.appendingPathComponent("ClassicCD.img")
        let sidecarURL = tmpDir.appendingPathComponent("._ClassicCD.img")
        try ndifData.write(to: imgURL)
        try AppleDouble.build(finderInfo: nil, resourceFork: ndifRsrc).write(to: sidecarURL)

        let diskVolFromFile = try AFPVolumeFactory.makeDiskImageVolume(at: imgURL.path, volumeID: 4)
        #expect(diskVolFromFile.name == "Install CD")
        #expect(diskVolFromFile.containerFormat == .ndif)

        // 5. CLI --image spec parsing (plain path vs path:CustomName)
        let plainSpec = AFPVolumeFactory.parseImageSpec(imgURL.path)
        #expect(plainSpec.path == imgURL.path)
        #expect(plainSpec.explicitName == nil)
        let namedSpec = AFPVolumeFactory.parseImageSpec("\(imgURL.path):Custom CD Name")
        #expect(namedSpec.path == imgURL.path)
        #expect(namedSpec.explicitName == "Custom CD Name")
    }

    // MARK: - 2. Loopback TCP/DSI End-to-End Test (AFPClient <-> AFPServerCore + DiskImageVolume)

    @Test("Loopback AFPServerCore serves HFS disk image over DSI/TCP: kReadOnly, forks, FinderInfo, kFPVolLocked, FPCatSearch")
    func loopbackDSIDiskImageServer() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aftertalk-diskvol-e2e-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let fragPayload = Data((0..<2300).map { UInt8(($0 * 29 + 5) & 0xFF) })
        let isoBytes = Self.wrapInHybridCDAPM2048(
            Self.buildSyntheticHFSVolume(volumeName: "Mac OS 9.2.2", fragmentedPayload: fragPayload)
        )
        let isoURL = tmpDir.appendingPathComponent("MacOS922.iso")
        try isoBytes.write(to: isoURL)

        let diskVol = try DiskImageVolume(volumeID: 1, imageURL: isoURL)
        let config = AFPServerConfig(
            serverName: "DiskImage Test Server",
            interface: "",
            localNode: 1,
            enableAppleTalk: false,
            enableTCP: true,
            tcpHost: "127.0.0.1",
            tcpPort: 0,
            advertisedTCPAddresses: ["127.0.0.1"],
            enableBonjour: false,
            enableSLP: false,
            supportedUAMs: [AFPServerUAM.guest.rawValue],
            allowGuest: true,
            volumeAccess: [1: AFPVolumeAccess(guestReadOnly: false)]
        )

        let server = try await AFPServerCore(config: config, volumes: [diskVol])
        let serverTask = Task { try? await server.start() }
        await server.waitUntilListening()
        defer {
            Task {
                await server.stop()
                serverTask.cancel()
            }
        }

        let port = try #require(await server.boundTCPPort)
        let transport = DSITransport(host: "127.0.0.1", port: port)
        let client = AFPClient(transport: transport)
        try await client.connect()
        try await client.loginGuest()

        // 1. Server lists the disk image volume
        let vols = try await client.getVolumes()
        #expect(vols.map(\.name) == ["Mac OS 9.2.2"])

        // 2. Open volume & verify FPGetVolParms reports kReadOnly, kSupportsCatSearch, 0 free bytes, backup date
        let volID = try await client.openVolume(name: "Mac OS 9.2.2")
        let volParams = try await client.getVolumeParams(volID)
        #expect(volParams.attributes.contains(.readOnly))
        #expect(volParams.attributes.contains(.supportsCatSearch))
        #expect(volParams.freeBytes == 0)
        #expect(volParams.totalBytes == 64 * 512)
        // Also query FPGetVolParms explicitly with .backupDate (0x0010) to verify MDB drVolBkUp on the wire
        let bkBitmap: VolumeBitmap = [.volumeID, .attributes, .creationDate, .modificationDate, .backupDate]
        let bkRaw = try await client.command(Array(AFPCommandBuilder.getVolumeParams(volumeID: volID, bitmap: bkBitmap)))
        let bkParsed = try AFPCommandBuilder.parseOpenVolume(data: Data(bkRaw), bitmap: bkBitmap)
        #expect(bkParsed.backupDate == Date(timeIntervalSince1970: 961_027_200))

        // 3. Enumerate root & nested folders, verifying CNIDs & 32-byte FinderInfo
        let rootEntries = try await client.enumerate(volumeID: volID, directoryID: 2)
        #expect(rootEntries.count == 4)
        let apps = try #require(rootEntries.first(where: { $0.name == "Applications" }))
        #expect(apps.isDirectory)
        #expect(apps.nodeID == 17)

        let appEntries = try await client.enumerate(volumeID: volID, directoryID: apps.nodeID)
        #expect(appEntries.count == 1)
        let simpleText = appEntries[0]
        #expect(simpleText.name == "SimpleText")
        #expect(simpleText.nodeID == 20)
        #expect(simpleText.finderInfo?.fileType == FourCharCode("APPL"))
        #expect(simpleText.finderInfo?.creator == FourCharCode("ttxt"))
        #expect(simpleText.dataForkLength == 26)
        #expect(simpleText.resourceForkLength == 12)

        // 4. Read both data fork and resource fork over AFP
        let dataRef = try await client.openFork(volumeID: volID, directoryID: apps.nodeID, path: "SimpleText", resourceFork: false, accessMode: .read)
        let dataBytes = try await client.read(forkRefNum: dataRef, offset: 0, length: 64)
        #expect(dataBytes == Data("SimpleText data fork bytes".utf8))
        try await client.closeFork(dataRef)

        let rsrcRef = try await client.openFork(volumeID: volID, directoryID: apps.nodeID, path: "SimpleText", resourceFork: true, accessMode: .read)
        let rsrcBytes = try await client.read(forkRefNum: rsrcRef, offset: 0, length: 64)
        #expect(rsrcBytes == Data([0x00, 0x00, 0x01, 0x00, 0xCA, 0xFE, 0xBA, 0xBE, 0x01, 0x02, 0x03, 0x04]))
        try await client.closeFork(rsrcRef)

        // 5. Read fragmented multi-extent file via multiple chunks
        let fragRef = try await client.openFork(volumeID: volID, directoryID: 2, path: "Fragmented.bin", resourceFork: false, accessMode: .read)
        let part1 = try await client.read(forkRefNum: fragRef, offset: 0, length: 1024)
        let part2 = try await client.read(forkRefNum: fragRef, offset: 1024, length: 2048)
        #expect(part1 + part2 == fragPayload)
        try await client.closeFork(fragRef)

        // 6. Verify write attempts fail with kFPVolLocked (-5031)
        do {
            try await client.createFile(volumeID: volID, directoryID: 2, name: "Blocked.txt")
            Issue.record("Expected createFile on disk image to fail with kFPVolLocked (-5031)")
        } catch AFPError.afpError(let code, _) {
            #expect(code == AFPServerResultCode.volLocked.rawValue)
        }

        do {
            _ = try await client.createDirectory(volumeID: volID, directoryID: 2, name: "BlockedDir")
            Issue.record("Expected createDirectory on disk image to fail with kFPVolLocked (-5031)")
        } catch AFPError.afpError(let code, _) {
            #expect(code == AFPServerResultCode.volLocked.rawValue)
        }

        do {
            try await client.delete(volumeID: volID, directoryID: 2, path: "Read Me")
            Issue.record("Expected delete on disk image to fail with kFPVolLocked (-5031)")
        } catch AFPError.afpError(let code, _) {
            #expect(code == AFPServerResultCode.volLocked.rawValue)
        }

        do {
            try await client.rename(volumeID: volID, directoryID: 2, oldPath: "Read Me", newName: "Changed")
            Issue.record("Expected rename on disk image to fail with kFPVolLocked (-5031)")
        } catch AFPError.afpError(let code, _) {
            #expect(code == AFPServerResultCode.volLocked.rawValue)
        }

        do {
            _ = try await client.openFork(volumeID: volID, directoryID: 2, path: "Read Me", resourceFork: false, accessMode: .readWrite)
            Issue.record("Expected write-mode openFork on disk image to fail with kFPVolLocked (-5031)")
        } catch AFPError.afpError(let code, _) {
            #expect(code == AFPServerResultCode.volLocked.rawValue)
        }

        try await client.closeVolume(volID)
        await client.disconnect()
    }

    // MARK: - 3. Multi-Version Compatibility (AFP 1.1, 2.0, 2.1, 2.2, 3.2) & FPCatSearch / FPCatSearchExt

    @Test("DiskImageVolume works across AFP 1.1, 2.0, 2.1, 2.2, and 3.2 including FPCatSearch & FPCatSearchExt")
    func multiVersionAndCatSearchVerification() async throws {
        let rawHFS = Self.buildSyntheticHFSVolume(volumeName: "System Disk")
        let diskVol = try DiskImageVolume(volumeID: 1, imageData: rawHFS)

        // Check AFP 1.1 (volLocked -> kFPAccessDenied -5000, attributes bit 0 only)
        // vs AFP 2.0 / 2.1 / 2.2 / 3.2 (volLocked -> kFPVolLocked -5031)
        let versions: [(wire: String, expectVolLockedCode: Int32, expectCatSearchAttr: Bool, isAFP3: Bool)] = [
            ("AFPVersion 1.1", AFPServerResultCode.accessDenied.rawValue, false, false),
            ("AFPVersion 2.0", AFPServerResultCode.volLocked.rawValue, false, false),
            ("AFPVersion 2.1", AFPServerResultCode.volLocked.rawValue, true, false),
            ("AFP2.2", AFPServerResultCode.volLocked.rawValue, true, false),
            ("AFP3.2", AFPServerResultCode.volLocked.rawValue, true, true),
        ]

        for v in versions {
            let session = StubSession(supportsAFP3: v.isAFP3)
            let config = AFPServerConfig(
                serverName: "MultiVer",
                supportedVersions: [v.wire],
                supportedUAMs: [AFPServerUAM.guest.rawValue],
                allowGuest: true,
                volumeAccess: [1: AFPVolumeAccess(guestReadOnly: false)]
            )
            let handler = AFPSessionHandler(
                session: session,
                id: 1,
                config: config,
                volumes: [diskVol],
                shared: AFPServerSharedState(users: [], volumes: [diskVol], volumeAccess: config.volumeAccess)
            )

            let loginResp = await send(buildLogin(version: v.wire), to: handler, session: session)
            #expect(loginResp.errorCode == 0, "Login failed for \(v.wire)")

            // FPOpenVol requesting Attributes (0x0001) + VolumeID (0x0020)
            let openResp = await send(buildOpenVol(bitmap: 0x0021, name: "System Disk"), to: handler, session: session)
            #expect(openResp.errorCode == 0, "OpenVol failed for \(v.wire)")
            let volAttrs = openResp.payload.readUInt16(at: 2)
            #expect((volAttrs & AFPVolumeAttributes.readOnly) != 0, "\(v.wire) must advertise kReadOnly")
            #expect(((volAttrs & AFPVolumeAttributes.supportsCatSearch) != 0) == v.expectCatSearchAttr)

            // FPCreateFile must return -5000 on AFP 1.1 and -5031 on AFP 2.0+
            var createCmd = Data([0x07, 0x00])
            createCmd.append(contentsOf: be16(1))
            createCmd.append(contentsOf: be32(2))
            createCmd.append(2) // kFPLongName
            createCmd.append(contentsOf: pstr("Forbidden.txt"))
            let createResp = await send(createCmd, to: handler, session: session)
            #expect(createResp.errorCode == v.expectVolLockedCode, "Expected \(v.expectVolLockedCode) for \(v.wire), got \(createResp.errorCode)")

            // Exercise FPCatSearch (AFP 2.1) and FPCatSearchExt (AFP 3.2)
            if v.wire == "AFPVersion 2.1" {
                let searchReq = AFPCatSearchRequest(
                    isExtended: false,
                    volumeID: 1,
                    requestedMatches: 10,
                    fileResultBitmap: AFPCatSearchBitmap.parentDirID | AFPCatSearchBitmap.longName,
                    dirResultBitmap: 0,
                    requestBitmap: AFPCatSearchBitmap.partialName | UInt32(AFPCatSearchBitmap.longName),
                    spec1: AFPCatSearchSpec(longName: "simple"),
                    spec2: AFPCatSearchSpec()
                )
                let catResp = await send(searchReq.encode(), to: handler, session: session)
                // EOF reached after returning the 1 matching file
                #expect(catResp.errorCode == AFPServerResultCode.eofErr.rawValue)
                let parsed = try AFPCatSearchReply.decode(from: catResp.payload, isExtended: false)
                #expect(parsed.matches.count == 1)
                #expect(parsed.matches[0].parentDirID == 17)
                #expect(parsed.matches[0].longName == "SimpleText")
            }

            if v.wire == "AFP3.2" {
                // Search by 32-byte FinderInfo Type 'APPL' + Creator 'ttxt' mask!
                var targetFI = Data(count: 32)
                targetFI.replaceSubrange(0..<4, with: Data("APPL".utf8))
                targetFI.replaceSubrange(4..<8, with: Data("ttxt".utf8))
                var maskFI = Data(count: 32)
                maskFI.replaceSubrange(0..<8, with: Data(repeating: 0xFF, count: 8))

                let searchExtReq = AFPCatSearchRequest(
                    isExtended: true,
                    volumeID: 1,
                    requestedMatches: 10,
                    fileResultBitmap: AFPCatSearchBitmap.parentDirID | AFPCatSearchBitmap.utf8Name | AFPCatSearchBitmap.nodeID,
                    dirResultBitmap: 0,
                    requestBitmap: UInt32(AFPCatSearchBitmap.finderInfo),
                    spec1: AFPCatSearchSpec(finderInfo: targetFI),
                    spec2: AFPCatSearchSpec(finderInfo: maskFI)
                )
                let catExtResp = await send(searchExtReq.encode(), to: handler, session: session)
                #expect(catExtResp.errorCode == AFPServerResultCode.eofErr.rawValue)
                let parsed = try AFPCatSearchReply.decode(from: catExtResp.payload, isExtended: true)
                #expect(parsed.matches.count == 1)
                #expect(parsed.matches[0].nodeID == 20)
                #expect(parsed.matches[0].utf8Name == "SimpleText")
            }
        }
    }
}

#endif
