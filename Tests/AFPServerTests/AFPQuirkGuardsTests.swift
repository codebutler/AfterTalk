// AFPQuirkGuardsTests.swift
// AFPServerTests
//
// Comprehensive unit & loopback tests for Issue #353 Classic AFP Server quirk guards:
// - Per-volume legacy 2 GB / 4 GB free-space capping for System 7 / Mac OS 8–9 (`Netatalk #3038`)
// - AppleShare 3.7.4 framing (`<= 578B` ASP `FPGetSrvrInfo`) and icon safety (`volumeIconOffset >= 0x2A`)
// - Per-transport UAM policies (LocalTalk/EtherTalk classic UAMs vs TCP DHX2-only; `Netatalk #3280`)
// - AFP 2.x >31-char host filename CNID mangling, lookup, and drag-move preservation (`Netatalk #3574`)
// - Shift-JIS MacJapanese volume filename encoding & round-trip
// - Optional Fix-a-Fork automatic HFS Type/Creator restoration (never overwriting existing FinderInfo)

#if !os(WASI)

import Testing
import TestSupport
import Foundation
@testable import AFPServer
@testable import AFPProtocol
import AppleTalkCore
import ClassicMacFormats
import Utilities

/// Minimal mock `AFPServerSession` allowing tests to specify `transportKind` and drive
/// `AFPSessionHandler` directly over simulated LocalTalk / EtherTalk / TCP transports.
private actor QuirkMockSession: AFPServerSession {
    let sessionID: UInt8 = 1
    let workstationAddress: AppleTalkAddress?
    let clientDescription: String
    let supportsAFP3: Bool
    let transportKind: AFPTransportKind

    private var queuedCommands: [AFPIncomingCommand] = []
    private var responses: [AFPServerResponse] = []

    init(transportKind: AFPTransportKind, supportsAFP3: Bool = false) {
        self.transportKind = transportKind
        self.supportsAFP3 = supportsAFP3
        switch transportKind {
        case .localTalk:
            self.workstationAddress = AppleTalkAddress(network: 0, node: 42, socket: 0x20)
            self.clientDescription = "0.42.32"
        case .etherTalk:
            self.workstationAddress = AppleTalkAddress(network: 100, node: 42, socket: 0x20)
            self.clientDescription = "100.42.32"
        case .tcp:
            self.workstationAddress = nil
            self.clientDescription = "127.0.0.1:54321"
        }
    }

    func enqueue(_ payload: Data, writeData: Data? = nil) {
        queuedCommands.append(AFPIncomingCommand(
            commandCode: payload.first ?? 0,
            payload: payload,
            writeData: writeData
        ))
    }

    func popResponses() -> [AFPServerResponse] {
        defer { responses.removeAll() }
        return responses
    }

    func receiveCommand() async throws -> AFPIncomingCommand {
        guard !queuedCommands.isEmpty else { throw CancellationError() }
        return queuedCommands.removeFirst()
    }

    func sendResponse(_ response: AFPServerResponse) async throws {
        responses.append(response)
    }

    func requestWriteData(bufferSize: Int) async throws -> Data {
        Data()
    }

    func sendAttention(_ code: UInt16) async throws {}
    func beginDrain(reply: Int32) async {}
    func closeReason() async -> AFPServerSessionEndReason { .clientClosed }
    func close() async {}
}

/// Synthetic volume reporting huge 2 TiB capacity so 2 GB / 4 GB legacy caps can be verified
/// deterministically regardless of host CI runner disk size.
private struct HugeCapacityMockVolume: AFPServerVolume {
    let name: String
    let volumeID: UInt16
    let isReadOnly: Bool = false
    let legacyVolumeSizeCap: AFPLegacyVolumeSizeCap
    let freeBytes: UInt64
    let totalBytes: UInt64

    func getVolumeInfo() async throws -> VolumeInfo {
        var info = VolumeInfo()
        info.freeBytes = freeBytes
        info.totalBytes = totalBytes
        info.blockSize = 4096
        return info
    }

    func enumerate(directoryID: UInt32, path: String) async throws -> [ServerFileInfo] { [] }
    func getFileDirParams(directoryID: UInt32, path: String) async throws -> ServerFileInfo {
        var fi = ServerFileInfo()
        fi.nodeID = 2
        fi.parentDirectoryID = 1
        fi.isDirectory = true
        fi.name = name
        return fi
    }
    func createFile(directoryID: UInt32, name: String) async throws {}
    func createDirectory(directoryID: UInt32, name: String) async throws -> UInt32 { 3 }
    func delete(directoryID: UInt32, path: String) async throws {}
    func rename(directoryID: UInt32, oldPath: String, newName: String) async throws {}
    func openFork(directoryID: UInt32, path: String, resourceFork: Bool, accessMode: UInt16) async throws -> any ForkHandle {
        throw AFPVolumeError.objectNotFound
    }
}

@Suite("Classic AFP Server Real-Hardware Quirk Guards (#353)")
struct AFPQuirkGuardsTests {
    @Test("A shortened name leads back to its file, also with # in the extension")
    func shortenedNameWithHashInExtension() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("aftertalk-hash-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let name = "A long document name that needs cutting.c#1"
        try Data("x".utf8).write(to: root.appendingPathComponent(name))
        let volume = LocalFilesystemVolume(name: "V", volumeID: 1, rootPath: root)
        let entry = try #require(try await volume.enumerate(directoryID: 2, path: "").first)
        let short = AFPLongNameMangler.mangledName(for: entry.name, nodeID: entry.nodeID)
        #expect(short.utf8.count <= 31)
        #expect(try await volume.getFileDirParams(directoryID: 2, path: short).name == name)
    }


    private func pstr(_ s: String) -> Data {
        let b = Array(s.utf8)
        return Data([UInt8(b.count)]) + Data(b)
    }

    private func be16(_ v: UInt16) -> [UInt8] {
        [UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)]
    }

    private func be32(_ v: UInt32) -> [UInt8] {
        [
            UInt8((v >> 24) & 0xFF),
            UInt8((v >> 16) & 0xFF),
            UInt8((v >> 8) & 0xFF),
            UInt8(v & 0xFF),
        ]
    }

    private func readBE64(_ data: Data, at offset: Int) -> UInt64 {
        let hi = UInt64(data.readUInt32(at: offset))
        let lo = UInt64(data.readUInt32(at: offset + 4))
        return (hi << 32) | lo
    }

    private func makeGuestLoginPayload(version: String = "AFP2.2") -> Data {
        var d = Data([0x12]) // FPLogin
        d.append(pstr(version))
        d.append(pstr("No User Authent"))
        return d
    }

    private func makeOpenVolPayload(name: String, bitmap: UInt16 = 0x0020) -> Data {
        var d = Data([0x18, 0x00]) // FPOpenVol
        d.append(contentsOf: be16(bitmap))
        d.append(pstr(name))
        return d
    }

    // MARK: - 1. Legacy 2 GB / 4 GB Volume Space Capping (Netatalk #3038)

    @Test("AFPLegacyVolumeSizeCap computes consistent non-underflowing 32-bit & 64-bit sizes")
    func legacyVolumeCapMath() {
        let tb2: UInt64 = 2_000_000_000_000
        let tb1: UInt64 = 1_000_000_000_000

        // .none preserves true 64-bit sizes while keeping System 7 32-bit clamp
        let none = AFPLegacyVolumeSizeCap.none.apply(free: tb1, total: tb2)
        #expect(none.free32 == UInt32(Int32.max))
        #expect(none.total32 == UInt32(Int32.max))
        #expect(none.extFree == tb1)
        #expect(none.extTotal == tb2)

        // .cap2GB caps BOTH 32-bit and 64-bit to 0x7FFF_FFFF
        let cap2 = AFPLegacyVolumeSizeCap.cap2GB.apply(free: tb1, total: tb2)
        #expect(cap2.free32 == UInt32(Int32.max))
        #expect(cap2.total32 == UInt32(Int32.max))
        #expect(cap2.extFree == AFPLegacyVolumeSizeCap.limit2GB)
        #expect(cap2.extTotal == AFPLegacyVolumeSizeCap.limit2GB)

        // .cap4GB caps BOTH 32-bit and 64-bit to 0xFFFF_F000 (4 GiB - 4 KiB)
        let cap4 = AFPLegacyVolumeSizeCap.cap4GB.apply(free: tb1, total: tb2)
        #expect(cap4.free32 == UInt32(AFPLegacyVolumeSizeCap.limit4GB))
        #expect(cap4.total32 == UInt32(AFPLegacyVolumeSizeCap.limit4GB))
        #expect(cap4.extFree == AFPLegacyVolumeSizeCap.limit4GB)
        #expect(cap4.extTotal == AFPLegacyVolumeSizeCap.limit4GB)

        // Small disk (300 MB free, 1 GB total) is never inflated under 2 GB or 4 GB cap
        let small = AFPLegacyVolumeSizeCap.cap2GB.apply(free: 300_000_000, total: 1_000_000_000)
        #expect(small.free32 == 300_000_000)
        #expect(small.total32 == 1_000_000_000)
        #expect(small.extFree == 300_000_000)
        #expect(small.extTotal == 1_000_000_000)
    }

    @Test("FPGetVolParms reports per-volume 2 GB and 4 GB caps on both 32-bit and 64-bit bitmaps")
    func fpGetVolParmsLegacyCapWire() async throws {
        let vol2GB = HugeCapacityMockVolume(
            name: "Sys7Vol",
            volumeID: 1,
            legacyVolumeSizeCap: .cap2GB,
            freeBytes: 1_500_000_000_000,
            totalBytes: 2_000_000_000_000
        )
        let vol4GB = HugeCapacityMockVolume(
            name: "OS9Vol",
            volumeID: 2,
            legacyVolumeSizeCap: .cap4GB,
            freeBytes: 1_500_000_000_000,
            totalBytes: 2_000_000_000_000
        )

        let session = QuirkMockSession(transportKind: .etherTalk)
        let handler = AFPSessionHandler(session: session, serverName: "CapServer", volumes: [vol2GB, vol4GB])

        // Login as guest with AFP2.2 (enables 64-bit ExtBytesFree/ExtBytesTotal bits 0x0600)
        await session.enqueue(makeGuestLoginPayload(version: "AFP2.2"))
        // Open both volumes requesting 32-bit + 64-bit space (0x0020 | 0x0040 | 0x0080 | 0x0200 | 0x0400 = 0x06E0)
        await session.enqueue(makeOpenVolPayload(name: "Sys7Vol", bitmap: 0x06E0))
        await session.enqueue(makeOpenVolPayload(name: "OS9Vol", bitmap: 0x06E0))
        await handler.runPending()

        let replies = await session.popResponses()
        #expect(replies.count == 3)
        #expect(replies[0].errorCode == 0)
        #expect(replies[1].errorCode == 0)
        #expect(replies[2].errorCode == 0)

        // Layout: bitmap(2) | volID(2) | free32(4) | total32(4) | extFree(8) | extTotal(8) = 28 bytes
        let p2 = replies[1].payload
        #expect(p2.count == 28)
        #expect(p2.readUInt32(at: 4) == UInt32(AFPLegacyVolumeSizeCap.limit2GB))
        #expect(p2.readUInt32(at: 8) == UInt32(AFPLegacyVolumeSizeCap.limit2GB))
        #expect(readBE64(p2, at: 12) == AFPLegacyVolumeSizeCap.limit2GB)
        #expect(readBE64(p2, at: 20) == AFPLegacyVolumeSizeCap.limit2GB)

        let p4 = replies[2].payload
        #expect(p4.count == 28)
        #expect(p4.readUInt32(at: 4) == UInt32(AFPLegacyVolumeSizeCap.limit4GB))
        #expect(p4.readUInt32(at: 8) == UInt32(AFPLegacyVolumeSizeCap.limit4GB))
        #expect(readBE64(p4, at: 12) == AFPLegacyVolumeSizeCap.limit4GB)
        #expect(readBE64(p4, at: 20) == AFPLegacyVolumeSizeCap.limit4GB)
    }

    // MARK: - 2. AppleShare 3.7.4 Framing & Icon Safety (06-afp-appleshare.md §5.5)

    @Test("ASP FPGetSrvrInfo stays <= 578B and includes 256B ICN# at volumeIconOffset >= 0x2A")
    func appleShare374FramingAndIconSafety() async throws {
        // Stress-test ASP GetStatus with maximum-length server name, all 6 UAMs, non-548 TCP port,
        // and 8 advertised IPv4 addresses.
        let config = AFPServerConfig(
            serverName: "AppleShareMaxLengthServerName31",
            enableAppleTalk: false,
            enableTCP: true,
            tcpHost: "127.0.0.1",
            tcpPort: 1548,
            advertisedTCPAddresses: [
                "192.168.1.10", "192.168.1.11", "192.168.1.12", "192.168.1.13",
                "192.168.1.14", "192.168.1.15", "192.168.1.16", "192.168.1.17",
            ],
            enableBonjour: false,
            enableSLP: false,
            supportedUAMs: AFPServerUAM.allNames,
            allowGuest: true
        )
        let server = try await AFPServerCore(config: config, volumes: [])
        let aspStatus = server.buildServerInfo(forTCP: false, tcpPort: 1548, origin: .localLAN, transportKind: .etherTalk)

        #expect(aspStatus.count <= kATPMaxPayloadSize) // <= 578 bytes!
        let iconOffset = Int(aspStatus.readUInt16(at: 6))
        #expect(iconOffset >= AFPServerCore.minimumSafeVolumeIconOffset) // >= 0x2A
        #expect(aspStatus.count >= iconOffset + 256)
        #expect(aspStatus.subdata(in: iconOffset..<(iconOffset + 256)) == AFPServerCore.defaultVolumeIcon)

        // Standalone AFPSessionHandler fallback (without AFPServerCore) must ALSO include ICN# >= 0x2A
        let mockSess = QuirkMockSession(transportKind: .etherTalk)
        let handler = AFPSessionHandler(session: mockSess, serverName: "Hi", volumes: [])
        await mockSess.enqueue(Data([0x0F])) // FPGetSrvrInfo
        await handler.runPending()
        let replies = await mockSess.popResponses()
        #expect(replies.count == 1)
        #expect(replies[0].errorCode == 0)
        let standaloneInfo = replies[0].payload
        let standaloneIconOffset = Int(standaloneInfo.readUInt16(at: 6))
        #expect(standaloneIconOffset >= AFPServerCore.minimumSafeVolumeIconOffset)
        #expect(standaloneInfo.count >= standaloneIconOffset + 256)
    }

    // MARK: - 3. Per-Transport UAM Policies (Netatalk #3280)

    @Test("Per-transport UAM policy allows Guest/Cleartext on LocalTalk while enforcing DHX2-only on TCP")
    func perTransportUAMPolicy() async throws {
        let rootDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let vol = LocalFilesystemVolume(name: "PolicyVol", volumeID: 1, rootPath: rootDir)
        let config = AFPServerConfig(
            serverName: "PolicySrv",
            enableAppleTalk: false,
            enableTCP: true,
            tcpHost: "127.0.0.1",
            tcpPort: 0,
            advertisedTCPAddresses: ["127.0.0.1"],
            enableBonjour: false,
            enableSLP: false,
            supportedUAMs: AFPServerUAM.allNames,
            transportUAMPolicy: .strictTCP,
            allowGuest: true,
            users: [AFPServerUser(username: "alice", password: "SuperSecretPassword2026")]
        )

        let server = try await AFPServerCore(config: config, volumes: [vol])

        // Check FPGetSrvrInfo advertisement per transport
        let ltUAMs = config.advertisedUAMs(for: .localLAN, transport: .localTalk)
        let tcpUAMs = config.advertisedUAMs(for: .localLAN, transport: .tcp)
        #expect(ltUAMs.contains(AFPServerUAM.guest.rawValue))
        #expect(ltUAMs.contains(AFPServerUAM.cleartext.rawValue))
        #expect(tcpUAMs == [AFPServerUAM.dhx2.rawValue])

        let serverTask = Task { try? await server.start() }
        await server.waitUntilListening()
        let port = try #require(await server.boundTCPPort)

        // TCP client attempting Guest login MUST fail (server only advertised DHX2)
        let tcpGuest = AFPClient(transport: DSITransport(host: "127.0.0.1", port: port))
        try await tcpGuest.connect()
        #expect(await tcpGuest.supportedUAMs == [AFPServerUAM.dhx2.rawValue])
        do {
            try await tcpGuest.loginGuest()
            Issue.record("Expected TCP Guest login to fail under strictTCP UAM policy")
        } catch {
            // Expected client-side or server-side UAM rejection
        }
        await tcpGuest.disconnect()

        // Verify server-side enforcement even if a non-compliant TCP client sends raw FPLogin(Guest)
        let rawTCPSession = QuirkMockSession(transportKind: .tcp, supportsAFP3: true)
        let rawTCPShared = AFPServerSharedState(users: config.users, volumes: [vol])
        let rawTCPHandler = AFPSessionHandler(session: rawTCPSession, id: 2, config: config, shared: rawTCPShared)
        await rawTCPSession.enqueue(makeGuestLoginPayload(version: "AFP2.2"))
        await rawTCPHandler.runPending()
        let rawTCPReplies = await rawTCPSession.popResponses()
        #expect(rawTCPReplies.count == 1)
        #expect(rawTCPReplies[0].errorCode == AFPResultCode.badUAM.rawValue)

        // TCP client authenticating with DHX2 MUST succeed
        let tcpDHX2 = AFPClient(transport: DSITransport(host: "127.0.0.1", port: port))
        try await tcpDHX2.connect()
        try await tcpDHX2.login(username: "alice", password: "SuperSecretPassword2026")
        let vols = try await tcpDHX2.getVolumes()
        #expect(vols.map(\.name) == ["PolicyVol"])
        await tcpDHX2.disconnect()

        await server.stop()
        serverTask.cancel()

        // LocalTalk session using the exact same config MUST accept Guest login
        let ltSession = QuirkMockSession(transportKind: .localTalk)
        let ltShared = AFPServerSharedState(users: config.users, volumes: [vol])
        let ltHandler = AFPSessionHandler(session: ltSession, id: 1, config: config, shared: ltShared)
        await ltSession.enqueue(makeGuestLoginPayload(version: "AFPVersion 2.1"))
        await ltHandler.runPending()
        let ltReplies = await ltSession.popResponses()
        #expect(ltReplies.count == 1)
        #expect(ltReplies[0].errorCode == 0)
    }

    // MARK: - 4. AFP 2.x >31-Char CNID Mangling & Drag-Move Preservation (Netatalk #3574)

    @Test("AFP 2.x mangles >31-char host filenames with CNID and preserves full host filename on drag-move")
    func afp2xLongNameMangleAndMovePreservation() async throws {
        let rootDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let longHostName = "this file has a very long name with more than 30 characters.txt"
        #expect(longHostName.utf8.count > 31)
        let fileURL = rootDir.appendingPathComponent(longHostName)
        try Data("hello long filename".utf8).write(to: fileURL)

        let destDir = rootDir.appendingPathComponent("DestFolder")
        try FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)

        let vol = LocalFilesystemVolume(name: "LongVol", volumeID: 1, rootPath: rootDir)
        let session = QuirkMockSession(transportKind: .etherTalk, supportsAFP3: false)
        let handler = AFPSessionHandler(session: session, serverName: "LongSrv", volumes: [vol], volumeAccess: [1: AFPVolumeAccess(guestReadOnly: false)])

        // 1. Login with AFPVersion 2.1 and open LongVol
        await session.enqueue(makeGuestLoginPayload(version: "AFPVersion 2.1"))
        await session.enqueue(makeOpenVolPayload(name: "LongVol", bitmap: 0x0020))

        // 2. Enumerate root requesting LongName (0x0040) + NodeID (0x0100) = 0x0140
        var enumCmd = Data([0x09, 0x00]) // FPEnumerate
        enumCmd.append(contentsOf: be16(1)) // volID
        enumCmd.append(contentsOf: be32(2)) // root dirID
        enumCmd.append(contentsOf: be16(0x0140)) // fileBitmap
        enumCmd.append(contentsOf: be16(0x0140)) // dirBitmap
        enumCmd.append(contentsOf: be16(10)) // reqCount
        enumCmd.append(contentsOf: be16(1)) // startIndex
        enumCmd.append(contentsOf: be16(4096)) // maxReply
        enumCmd.append(contentsOf: [0x02, 0x00]) // empty LongName path
        await session.enqueue(enumCmd)
        await handler.runPending()

        let initReplies = await session.popResponses()
        #expect(initReplies.count == 3)
        #expect(initReplies[0].errorCode == 0)
        #expect(initReplies[1].errorCode == 0)
        #expect(initReplies[2].errorCode == 0)

        // Parse enumerated entries to discover the mangled name & DestFolder's NodeID
        let enumPayload = initReplies[2].payload
        let itemCount = Int(enumPayload.readUInt16(at: 4))
        #expect(itemCount == 2)

        var mangledFileName: String?
        var fileNodeID: UInt32?
        var destDirID: UInt32?
        var cursor = 6
        for _ in 0..<itemCount {
            let entryLen = Int(enumPayload[cursor])
            let isDir = (enumPayload[cursor + 1] & 0x80) != 0
            let paramsStart = cursor + 2
            let nameRelOffset = Int(enumPayload.readUInt16(at: paramsStart))
            let nodeID = enumPayload.readUInt32(at: paramsStart + 2)
            let nameLen = Int(enumPayload[paramsStart + nameRelOffset])
            let nameBytes = enumPayload.subdata(in: (paramsStart + nameRelOffset + 1)..<(paramsStart + nameRelOffset + 1 + nameLen))
            let name = String(decoding: nameBytes, as: UTF8.self)
            #expect(nameBytes.count <= 31)
            if isDir {
                if name == "DestFolder" { destDirID = nodeID }
            } else {
                mangledFileName = name
                fileNodeID = nodeID
            }
            cursor += entryLen
        }

        let mangled = try #require(mangledFileName)
        let nodeID = try #require(fileNodeID)
        let destID = try #require(destDirID)
        #expect(mangled.count <= 31)
        #expect(mangled.hasSuffix(".txt"))
        #expect(AFPLongNameMangler.parseMangledCNID(from: mangled) == nodeID)
        #expect(AFPLongNameMangler.nodeID(forMangledName: mangled) { $0 == nodeID ? longHostName : nil } == nodeID)
        // A name that only looks mangled belongs to no item.
        #expect(AFPLongNameMangler.nodeID(forMangledName: mangled) { _ in "Other.txt" } == nil)

        // 3. Look up the file by its mangled AFP 2.x name (FPGetFileDirParms)
        var getParms = Data([0x22, 0x00])
        getParms.append(contentsOf: be16(1))
        getParms.append(contentsOf: be32(2))
        getParms.append(contentsOf: be16(0x0240)) // LongName + DataForkLen
        getParms.append(contentsOf: be16(0x0040))
        getParms.append(0x02) // kFPLongName
        getParms.append(pstr(mangled))
        await session.enqueue(getParms)

        // 4. Drag-move via FPMoveAndRename passing newName == mangled (Classic Finder behavior!)
        var moveCmd = Data([0x17, 0x00]) // FPMoveAndRename
        moveCmd.append(contentsOf: be16(1)) // volID
        moveCmd.append(contentsOf: be32(2)) // sourceDir = root
        moveCmd.append(contentsOf: be32(destID)) // destDir = DestFolder
        moveCmd.append(0x02); moveCmd.append(pstr(mangled)) // sourcePath
        moveCmd.append(contentsOf: [0x02, 0x00]) // destPath (empty = DestFolder itself)
        moveCmd.append(0x02); moveCmd.append(pstr(mangled)) // newName == mangled name!
        await session.enqueue(moveCmd)
        await handler.runPending()

        let opReplies = await session.popResponses()
        #expect(opReplies.count == 2)
        #expect(opReplies[0].errorCode == 0)
        #expect(opReplies[1].errorCode == 0)

        // Verify the FULL 62-char host filename was preserved inside DestFolder (Netatalk #3574)!
        let movedFullURL = destDir.appendingPathComponent(longHostName)
        let movedMangledURL = destDir.appendingPathComponent(mangled)
        #expect(FileManager.default.fileExists(atPath: movedFullURL.path))
        #expect(!FileManager.default.fileExists(atPath: movedMangledURL.path))
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))

        // 5. Explicit rename during move MUST still honor the new name
        var renameMove = Data([0x17, 0x00])
        renameMove.append(contentsOf: be16(1))
        renameMove.append(contentsOf: be32(destID))
        renameMove.append(contentsOf: be32(2))
        renameMove.append(0x02); renameMove.append(pstr(mangled))
        renameMove.append(contentsOf: [0x02, 0x00])
        renameMove.append(0x02); renameMove.append(pstr("ShortName.txt"))
        await session.enqueue(renameMove)
        await handler.runPending()

        let renameReplies = await session.popResponses()
        #expect(renameReplies.count == 1)
        #expect(renameReplies[0].errorCode == 0)
        #expect(FileManager.default.fileExists(atPath: rootDir.appendingPathComponent("ShortName.txt").path))
        #expect(!FileManager.default.fileExists(atPath: movedFullURL.path))
    }

    // MARK: - 5. Shift-JIS Volume Encoding Round-Trip

    @Test("Shift-JIS AFP 2.1 session creates and enumerates Japanese filenames using Shift-JIS wire bytes")
    func shiftJISVolumeRoundTrip() async throws {
        let rootDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let vol = LocalFilesystemVolume(
            name: "JPVol",
            volumeID: 1,
            rootPath: rootDir,
            macEncoding: .shiftJIS
        )
        let cfg = AFPServerConfig(
            serverName: "JPServer",
            enableAppleTalk: false,
            enableTCP: false,
            macEncoding: .shiftJIS,
            volumeAccess: [1: AFPVolumeAccess(guestReadOnly: false)]
        )
        let session = QuirkMockSession(transportKind: .etherTalk, supportsAFP3: false)
        let shared = AFPServerSharedState(users: cfg.users, volumes: [vol], volumeAccess: cfg.volumeAccess)
        let handler = AFPSessionHandler(session: session, id: 1, config: cfg, shared: shared)

        let jpName = "日本語.txt"
        let jpWire = try #require(MacScriptEncoding.shiftJIS.encode(jpName))

        await session.enqueue(makeGuestLoginPayload(version: "AFPVersion 2.1"))
        await session.enqueue(makeOpenVolPayload(name: "JPVol", bitmap: 0x0020))

        // FPCreateFile with Shift-JIS LongName
        var createCmd = Data([0x07, 0x00])
        createCmd.append(contentsOf: be16(1))
        createCmd.append(contentsOf: be32(2))
        createCmd.append(0x02) // kFPLongName
        createCmd.append(UInt8(jpWire.count))
        createCmd.append(jpWire)
        await session.enqueue(createCmd)

        // FPGetFileDirParms with Shift-JIS LongName
        var getCmd = Data([0x22, 0x00])
        getCmd.append(contentsOf: be16(1))
        getCmd.append(contentsOf: be32(2))
        getCmd.append(contentsOf: be16(0x0040))
        getCmd.append(contentsOf: be16(0x0040))
        getCmd.append(0x02)
        getCmd.append(UInt8(jpWire.count))
        getCmd.append(jpWire)
        await session.enqueue(getCmd)

        await handler.runPending()
        let replies = await session.popResponses()
        #expect(replies.count == 4)
        #expect(replies[0].errorCode == 0)
        #expect(replies[1].errorCode == 0)
        #expect(replies[2].errorCode == 0)
        #expect(replies[3].errorCode == 0)

        // Verify host file created with exact Unicode filename and wire reply contains Shift-JIS bytes
        #expect(FileManager.default.fileExists(atPath: rootDir.appendingPathComponent(jpName).path))
        let getReply = replies[3].payload
        // fileBitmap(2) | dirBitmap(2) | fileDirFlag(1) | pad(1) | nameOffset(2) | pstr(name)
        let nameOffset = Int(getReply.readUInt16(at: 6))
        let namePos = 6 + nameOffset
        let returnedLen = Int(getReply[namePos])
        let returnedBytes = getReply.subdata(in: (namePos + 1)..<(namePos + 1 + returnedLen))
        #expect(returnedBytes == jpWire)
    }

    // MARK: - 6. Fix-a-Fork Automatic HFS Type/Creator Restoration

    @Test("Fix-a-Fork restores missing HFS Type/Creator without overwriting persisted FinderInfo")
    func fixAForkAutomaticTypeCreatorRestoration() async throws {
        let rootDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: rootDir) }

        // StuffIt archive (magic "SIT!") and plain text file with NO FinderInfo xattr
        let sitURL = rootDir.appendingPathComponent("Archive.sit")
        try Data("SIT!dummyarchivebytes".utf8).write(to: sitURL)
        let txtURL = rootDir.appendingPathComponent("Notes.txt")
        try Data("Hello from Classic Mac\r".utf8).write(to: txtURL)

        // Volume with Fix-a-Fork DISABLED leaves bytes 0..<8 zeroed
        let plainVol = LocalFilesystemVolume(name: "Plain", volumeID: 1, rootPath: rootDir, autoRestoreTypeCreator: false)
        let plainSit = try await plainVol.getFileDirParams(directoryID: 2, path: "Archive.sit")
        #expect(plainSit.finderInfo.prefix(8) == Data(count: 8))

        // Volume with Fix-a-Fork ENABLED restores 'SIT!'/'SIT!' and 'TEXT'/'ttxt'
        let fixVol = LocalFilesystemVolume(name: "Fixed", volumeID: 2, rootPath: rootDir, autoRestoreTypeCreator: true)
        let fixedSit = try await fixVol.getFileDirParams(directoryID: 2, path: "Archive.sit")
        let sitFI = FinderInfo(data: fixedSit.finderInfo, isDirectory: false)
        #expect(sitFI.fileType == FourCharCode("SIT!"))
        #expect(sitFI.creator == FourCharCode("SIT!"))

        let fixedTxt = try await fixVol.getFileDirParams(directoryID: 2, path: "Notes.txt")
        let txtFI = FinderInfo(data: fixedTxt.finderInfo, isDirectory: false)
        #expect(txtFI.fileType == FourCharCode("TEXT"))
        #expect(txtFI.creator == FourCharCode("ttxt"))

        // Explicit FPSetFileDirParms FinderInfo MUST NOT be overwritten by Fix-a-Fork
        var customFI = FinderInfo(isDirectory: false)
        customFI.fileType = FourCharCode("CUST")
        customFI.creator = FourCharCode("MYAP")
        var setParams = SettableFileDirParams()
        setParams.bitmap = SettableFileDirParams.finderInfoBit
        setParams.finderInfo = customFI.data
        try await fixVol.setFileDirParams(directoryID: 2, path: "Notes.txt", params: setParams)

        let afterSet = try await fixVol.getFileDirParams(directoryID: 2, path: "Notes.txt")
        let afterFI = FinderInfo(data: afterSet.finderInfo, isDirectory: false)
        #expect(afterFI.fileType == FourCharCode("CUST"))
        #expect(afterFI.creator == FourCharCode("MYAP"))
    }
}

#endif
