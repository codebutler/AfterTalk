// DiskImageVolumeTests.swift
// AFPServerTests
//
// Comprehensive unit & end-to-end loopback AFP server tests for serving Classic Mac
// disk images (.dsk, .img, .iso, .toast, .hda, Disk Copy 4.2, and Disk Copy 6.x NDIF)
// as live read-only AFP volumes across AFP 1.1, 2.0, 2.1, 2.2, and 3.x.

#if !os(WASI)

import Foundation
import Testing
import TestSupport
@testable import AFPProtocol
@testable import AFPServer
import AppleTalkCore
import ClassicMacArchives
import Utilities

@Suite("Classic Disk Image Read-Only AFP Volume Tests")
struct DiskImageVolumeTests {

    // MARK: - Synthetic Classic HFS & Container Builders

    /// A startup CD with a System Folder, a folder that holds a locked application, a text file, and
    /// a file in five pieces, which is more than its catalog record can list.
    static func buildSyntheticHFSVolume(
        volumeName: String = "Mac OS 9.2.2",
        fragmentedPayload: Data = Data((0..<2300).map { UInt8(($0 * 37 + 13) & 0xFF) })
    ) -> Data {
        var disk = HFSImageBuilder(volumeName: volumeName)
        disk.createdDate = Date(timeIntervalSince1970: 939_081_600)  // 1999-10-05
        disk.modifiedDate = Date(timeIntervalSince1970: 946_684_800) // 2000-01-01
        disk.backupDate = Date(timeIntervalSince1970: 961_027_200)   // 2000-06-15

        // The tests look items up by these IDs, which follow the order here: 16, 17 and so on.
        let systemFolder = disk.addFolder("System Folder", location: (h: 40, v: 20))
        disk.systemFolderID = systemFolder
        let applications = disk.addFolder("Applications", location: (h: 120, v: 20))
        disk.addFile(
            "Read Me", type: "TEXT", creator: "ttxt", flags: [.hasBeenInited],
            dataFork: Data("Welcome to Classic Mac OS 9.2.2 Install CD!".utf8)
        )
        disk.addFile(
            "Finder", in: systemFolder, type: "FNDR", creator: "MACS", flags: [.hasBundle],
            dataFork: Data("Finder PPC Binary Payload".utf8),
            resourceFork: Data([0x00, 0x00, 0x01, 0x00, 0x46, 0x4E, 0x44, 0x52, 0xDE, 0xAD, 0xBE, 0xEF])
        )
        disk.addFile(
            "SimpleText", in: applications, type: "APPL", creator: "ttxt",
            flags: [.hasBundle, .hasCustomIcon], isLocked: true, backupDate: disk.backupDate,
            dataFork: Data("SimpleText data fork bytes".utf8),
            resourceFork: Data([0x00, 0x00, 0x01, 0x00, 0xCA, 0xFE, 0xBA, 0xBE, 0x01, 0x02, 0x03, 0x04])
        )
        disk.addFile(
            "Fragmented.bin", type: "BINA", creator: "MACS",
            dataFork: fragmentedPayload, isFragmented: true
        )
        return disk.build()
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
