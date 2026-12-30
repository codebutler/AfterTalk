// AUXAFPInteropTests.swift
// AFPServerTests
//
// Spec-verified protocol & wire-loopback interoperability tests for Apple A/UX 3.1.1
// AFP 2.0/2.1 client and server behavior (AppleShare 3.x / System 7.0.1 environment).
//
// NOTE: These are deterministic protocol-spec and in-process EtherTalk Phase 2 / ASP / AFP
// wire-loopback tests. They do NOT represent live hardware or Snow emulator execution.
//
// Authoritative specifications:
// - *Inside AppleTalk, Second Edition* (1990), Ch. 11 (ASP) & Ch. 13 (AFP 1.1 / 2.0):
//   - Version strings & UAMs: pp. 13-28–13-30, 13-104–13-107
//   - `FPCreateFile` soft vs. hard create (`CreateFlag = 0x80`): pp. 13-69–13-70
//   - `FPEnumerate` bitmap filtering, `ObjectTypeErr`, & ASP quantum `MaxReplySize`: pp. 13-73–13-76
//   - `FPGetFileDirParms` / `FPSetFileParms` / dual-fork / FinderInfo / MacRoman: pp. 13-13–13-22, 13-83–13-88
//   - `FPOpenVol` / `FPGetVolParms` 32-bit 2 GiB cap & AFP 2.2 bitmap gating: pp. 13-102–13-103, 13-121–13-122
// - *AppleTalk Filing Protocol Version 2.1* (1992): pp. 1–14, 28–30
// - `docs/reverse-engineering/06-afp-appleshare.md`

#if !os(WASI)

import Foundation
import Testing
@testable import AFPProtocol
@testable import AFPServer
@testable import AppleTalkCore
import Utilities

@Suite("A/UX 3.1.1 AFP 2.0/2.1 Protocol & Loopback Interop Tests", .timeLimit(.minutes(1)))
struct AUXAFPInteropTests {

    // MARK: - Helpers

    private actor StubSession: AFPServerSession {
        nonisolated let sessionID: UInt8 = 1
        nonisolated let clientDescription = "aux-3.1.1-test"
        nonisolated let supportsAFP3: Bool = false
        private var queue: [AFPIncomingCommand] = []
        private(set) var responses: [AFPServerResponse] = []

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

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aftertalk-aux-afp-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func send(
        _ payload: Data,
        writeData: Data? = nil,
        to handler: AFPSessionHandler,
        session: StubSession
    ) async -> AFPServerResponse {
        await session.enqueue(payload, writeData: writeData)
        await handler.runPending()
        return await session.responses.last!
    }

    private func pstr(_ s: String) -> [UInt8] {
        let encoded = Array(MacRomanCodec.encodeWithReplacement(s))
        return [UInt8(encoded.count)] + encoded
    }

    private func be16(_ v: UInt16) -> [UInt8] { [UInt8(v >> 8), UInt8(v & 0xFF)] }
    private func be32(_ v: UInt32) -> [UInt8] {
        [UInt8(v >> 24), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)]
    }

    private func buildLogin(version: String, uam: String, user: String? = nil, password: String? = nil) -> Data {
        var bytes: [UInt8] = [0x12]
        bytes.append(contentsOf: pstr(version))
        bytes.append(contentsOf: pstr(uam))
        if let user {
            bytes.append(contentsOf: pstr(user))
            if let password {
                if bytes.count % 2 != 0 { bytes.append(0) }
                var pw = Array(MacRomanCodec.encodeWithReplacement(password).prefix(8))
                while pw.count < 8 { pw.append(0) }
                bytes.append(contentsOf: pw)
            }
        }
        return Data(bytes)
    }

    private func buildOpenVol(bitmap: UInt16, name: String) -> Data {
        var bytes: [UInt8] = [0x18, 0x00]
        bytes.append(contentsOf: be16(bitmap))
        bytes.append(contentsOf: pstr(name))
        return Data(bytes)
    }

    private func buildGetVolParms(volID: UInt16, bitmap: UInt16) -> Data {
        var bytes: [UInt8] = [0x11, 0x00]
        bytes.append(contentsOf: be16(volID))
        bytes.append(contentsOf: be16(bitmap))
        return Data(bytes)
    }

    private func buildEnumerate(
        volID: UInt16,
        dirID: UInt32,
        fileBitmap: UInt16,
        dirBitmap: UInt16,
        reqCount: UInt16 = 50,
        startIndex: UInt16 = 1,
        maxReply: UInt16 = 4624,
        path: String = ""
    ) -> Data {
        var bytes: [UInt8] = [0x09, 0x00]
        bytes.append(contentsOf: be16(volID))
        bytes.append(contentsOf: be32(dirID))
        bytes.append(contentsOf: be16(fileBitmap))
        bytes.append(contentsOf: be16(dirBitmap))
        bytes.append(contentsOf: be16(reqCount))
        bytes.append(contentsOf: be16(startIndex))
        bytes.append(contentsOf: be16(maxReply))
        bytes.append(0x02) // kFPLongName
        bytes.append(contentsOf: pstr(path))
        return Data(bytes)
    }

    // MARK: - 1. Version & UAM Negotiation (A/UX 3.1.1 afpd & AppleShare 3.x Client)

    @Test("AFPVersionNegotiator selects AFP 2.0/2.1 and classic UAMs against A/UX 3.1.1 afpd advertisements")
    func auxAfpdVersionAndUAMNegotiation() {
        // Classic A/UX 3.1.1 / AppleShare 3.0.x server advertising AFPVersion 1.1, 2.0, 2.1
        let auxVersions21 = ["AFPVersion 1.1", "AFPVersion 2.0", "AFPVersion 2.1"]
        let selected21 = AFPVersionNegotiator.selectVersion(serverVersions: auxVersions21)
        #expect(selected21 == .afp21)
        #expect(AFPVersionNegotiator.versionString(for: .afp21, from: auxVersions21) == "AFPVersion 2.1")

        // Older A/UX / CAP afpd advertising only AFPVersion 1.1 and 2.0
        let auxVersions20 = ["AFPVersion 1.1", "AFPVersion 2.0"]
        let selected20 = AFPVersionNegotiator.selectVersion(serverVersions: auxVersions20)
        #expect(selected20 == .afp20)
        #expect(AFPVersionNegotiator.versionString(for: .afp20, from: auxVersions20) == "AFPVersion 2.0")

        // UAM selection prefers Randnum Exchange over Cleartxt Passwrd on AppleTalk
        let auxUAMs = ["No User Authent", "Cleartxt Passwrd", "Randnum Exchange"]
        #expect(AFPVersionNegotiator.selectUAM(from: auxUAMs, for: .appleTalk) == "Randnum Exchange")
        #expect(AFPVersionNegotiator.supportsUAM("No User Authent", serverUAMs: auxUAMs))
        #expect(AFPVersionNegotiator.supportsUAM("cleartxt passwrd", serverUAMs: auxUAMs))
    }

    @Test("AFP 2.0 and AFP 2.1 sessions authenticate via Guest, Cleartext, and Randnum Exchange and enforce 2 GiB volume cap")
    func afp20And21AuthAndVolumeSemantics() async throws {
        let rootDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let volume = LocalFilesystemVolume(name: "AUXShare", volumeID: 1, rootPath: rootDir)
        let store = InMemoryAFPUserStore(users: [AFPServerUser(username: "auxuser", password: "unixpw")])
        let config = AFPServerConfig(
            serverName: "AfterTalk AUX",
            enableAppleTalk: true,
            enableTCP: false,
            supportedVersions: ["AFPVersion 2.1", "AFPVersion 2.0", "AFPVersion 1.1"],
            supportedUAMs: ["No User Authent", "Cleartxt Passwrd", "Randnum Exchange", "2-Way Randnum exchange"],
            allowGuest: true,
            userStore: store
        )

        // --- AFP 2.0 Randnum Exchange login ---
        let s20 = StubSession()
        let h20 = AFPSessionHandler(session: s20, id: 1, config: config, volumes: [volume], shared: AFPServerSharedState(users: config.users, volumes: [volume], volumeAccess: config.volumeAccess))

        let stage1 = await send(buildLogin(version: "AFPVersion 2.0", uam: "Randnum Exchange", user: "AUXUSER"), to: h20, session: s20)
        #expect(stage1.errorCode == AFPServerResultCode.authContinue.rawValue)
        #expect(stage1.payload.count == 10)
        let contID = stage1.payload.readUInt16(at: 0)
        let challenge = Data(stage1.payload.subdata(in: 2..<10))
        let encrypted = try RandNumAuth.encryptChallenge(challenge: challenge, password: "unixpw", shiftKey: false)
        var stage2 = Data([0x13, 0x00])
        stage2.append(contentsOf: be16(contID))
        stage2.append(encrypted)
        #expect(await send(stage2, to: h20, session: s20).errorCode == 0)

        // Open volume on AFP 2.0: bit 0 ReadOnly only in attributes (no AFP 2.1 SupportsCatSearch bit 3)
        let open20 = await send(buildOpenVol(bitmap: 0x01E1, name: "auxshare"), to: h20, session: s20)
        #expect(open20.errorCode == 0)
        let attrs20 = open20.payload.readUInt16(at: 2)
        #expect(attrs20 == 0x0000)

        // AFP 2.0 rejects AFP 2.2 64-bit volume bits (0x0200 / 0x0400 / 0x0800) with kFPBitmapErr (-5004)
        #expect(await send(buildGetVolParms(volID: 1, bitmap: 0x0600), to: h20, session: s20).errorCode == AFPServerResultCode.bitmapErr.rawValue)
        #expect(await send(buildGetVolParms(volID: 1, bitmap: 0x0800), to: h20, session: s20).errorCode == AFPServerResultCode.bitmapErr.rawValue)

        // AFP 2.0 rejects FPGetSrvrMsg (0x26, added in AFP 2.1) with kFPCallNotSupported (-5024)
        let msgReq = Data([0x26, 0x00, 0x00, 0x00, 0x00, 0x01])
        #expect(await send(msgReq, to: h20, session: s20).errorCode == AFPServerResultCode.callNotSupported.rawValue)

        // 2 GiB clamping verification (Inside AppleTalk Ch. 13 p. 13-103; System 7.0.1 / A/UX Finder safety)
        let clamped = AFPSessionHandler.volumeSizes(free: 100_000_000_000, total: 500_000_000_000)
        #expect(clamped.free == UInt32(Int32.max))
        #expect(clamped.total == UInt32(Int32.max))

        // --- AFP 2.1 Cleartext login ---
        let s21 = StubSession()
        let h21 = AFPSessionHandler(session: s21, id: 2, config: config, volumes: [volume], shared: AFPServerSharedState(users: config.users, volumes: [volume], volumeAccess: config.volumeAccess))
        #expect(await send(buildLogin(version: "AFPVersion 2.1", uam: "Cleartxt Passwrd", user: "auxuser", password: "unixpw"), to: h21, session: s21).errorCode == 0)

        let open21 = await send(buildOpenVol(bitmap: 0x0021, name: "AUXShare"), to: h21, session: s21)
        #expect(open21.errorCode == 0)
        let attrs21 = open21.payload.readUInt16(at: 2)
        // AFP 2.1 advertises kSupportsCatSearch (0x0008), and MUST NOT advertise AFP 3.x bits (0x0020/0x0040)
        #expect((attrs21 & AFPVolumeAttributes.supportsCatSearch) != 0)
        #expect((attrs21 & (AFPVolumeAttributes.supportsUnixPrivs | AFPVolumeAttributes.supportsUTF8Names)) == 0)
        // AFP 2.1 also rejects AFP 2.2 64-bit bits (0x0E00)
        #expect(await send(buildGetVolParms(volID: 1, bitmap: 0x0200), to: h21, session: s21).errorCode == AFPServerResultCode.bitmapErr.rawValue)
    }

    // MARK: - 2. FPEnumerate Bitmap Filtering & ObjectTypeErr (Inside AppleTalk p. 13-74)

    @Test("FPEnumerate filters strictly by empty fileBitmap or dirBitmap and returns kFPObjectTypeErr on a file")
    func enumerateBitmapFilteringAndObjectTypeErr() async throws {
        let rootDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let volume = LocalFilesystemVolume(name: "AUXEnum", volumeID: 1, rootPath: rootDir)
        let config = AFPServerConfig(serverName: "AUX", enableAppleTalk: true, enableTCP: false, allowGuest: true, volumeAccess: [1: AFPVolumeAccess(guestReadOnly: false)])
        let session = StubSession()
        let handler = AFPSessionHandler(session: session, id: 1, config: config, volumes: [volume], shared: AFPServerSharedState(users: [], volumes: [volume], volumeAccess: config.volumeAccess))

        #expect(await send(buildLogin(version: "AFPVersion 2.1", uam: "No User Authent"), to: handler, session: session).errorCode == 0)
        #expect(await send(buildOpenVol(bitmap: 0x0020, name: "AUXEnum"), to: handler, session: session).errorCode == 0)

        try await volume.createFile(directoryID: 2, name: "README.txt")
        try await volume.createFile(directoryID: 2, name: "Makefile")
        _ = try await volume.createDirectory(directoryID: 2, name: "bin")

        // 1. fileBitmap == 0, dirBitmap != 0 -> ONLY directories returned (count == 1)
        let dirsOnly = await send(buildEnumerate(volID: 1, dirID: 2, fileBitmap: 0x0000, dirBitmap: 0x0140), to: handler, session: session)
        #expect(dirsOnly.errorCode == 0)
        #expect(dirsOnly.payload.readUInt16(at: 4) == 1)
        // StartIndex 2 must return kFPObjectNotFound (-5018) because only 1 directory exists
        let dirsPage2 = await send(buildEnumerate(volID: 1, dirID: 2, fileBitmap: 0x0000, dirBitmap: 0x0140, startIndex: 2), to: handler, session: session)
        #expect(dirsPage2.errorCode == AFPServerResultCode.objectNotFound.rawValue)

        // 2. fileBitmap != 0, dirBitmap == 0 -> ONLY files returned (count == 2)
        let filesOnly = await send(buildEnumerate(volID: 1, dirID: 2, fileBitmap: 0x0140, dirBitmap: 0x0000), to: handler, session: session)
        #expect(filesOnly.errorCode == 0)
        #expect(filesOnly.payload.readUInt16(at: 4) == 2)

        // 3. FPEnumerate targeting a regular file returns kFPObjectTypeErr (-5025, Inside AppleTalk p. 13-74)
        let enumFile = await send(buildEnumerate(volID: 1, dirID: 2, fileBitmap: 0x0140, dirBitmap: 0x0140, path: "README.txt"), to: handler, session: session)
        #expect(enumFile.errorCode == AFPServerResultCode.objectTypeErr.rawValue)
    }

    // MARK: - 3. FPCreateFile Soft vs. Hard Create (Inside AppleTalk pp. 13-69–13-70)

    @Test("FPCreateFile handles soft create, hard create reset (data/rsrc/FinderInfo), kFPFileBusy, and kFPObjectTypeErr")
    func createFileHardAndSoftSemantics() async throws {
        let rootDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let volume = LocalFilesystemVolume(name: "AUXCreate", volumeID: 1, rootPath: rootDir)
        let config = AFPServerConfig(serverName: "AUX", enableAppleTalk: true, enableTCP: false, allowGuest: true, volumeAccess: [1: AFPVolumeAccess(guestReadOnly: false)])
        let session = StubSession()
        let handler = AFPSessionHandler(session: session, id: 1, config: config, volumes: [volume], shared: AFPServerSharedState(users: [], volumes: [volume], volumeAccess: config.volumeAccess))

        #expect(await send(buildLogin(version: "AFPVersion 2.1", uam: "No User Authent"), to: handler, session: session).errorCode == 0)
        #expect(await send(buildOpenVol(bitmap: 0x0020, name: "AUXCreate"), to: handler, session: session).errorCode == 0)
        _ = try await volume.createDirectory(directoryID: 2, name: "etc")

        // Create initial file and write data + resource fork + FinderInfo
        let softCreate = AFPCommandBuilder.createFile(volumeID: 1, directoryID: 2, name: "hosts", softCreate: true)
        #expect(await send(softCreate, to: handler, session: session).errorCode == 0)

        let dataFork = try await volume.openFork(directoryID: 2, path: "hosts", resourceFork: false, accessMode: 0x0003)
        _ = try await dataFork.write(offset: 0, data: Data("127.0.0.1 localhost\n".utf8))
        try await dataFork.close()

        let rsrcFork = try await volume.openFork(directoryID: 2, path: "hosts", resourceFork: true, accessMode: 0x0003)
        _ = try await rsrcFork.write(offset: 0, data: Data([0xDE, 0xAD, 0xBE, 0xEF]))
        try await rsrcFork.close()

        var setParams = SettableFileDirParams()
        setParams.bitmap = SettableFileDirParams.finderInfoBit
        var fi = Data(count: 32)
        fi.replaceSubrange(0..<8, with: Data("TEXTttxt".utf8))
        setParams.finderInfo = fi
        try await volume.setFileDirParams(directoryID: 2, path: "hosts", params: setParams)

        // 1. Soft create over existing file -> kFPObjectExists (-5017)
        #expect(await send(softCreate, to: handler, session: session).errorCode == AFPServerResultCode.objectExists.rawValue)

        // 2. Soft & Hard create over existing directory -> kFPObjectTypeErr (-5025)
        let softOverDir = AFPCommandBuilder.createFile(volumeID: 1, directoryID: 2, name: "etc", softCreate: true)
        let hardOverDir = AFPCommandBuilder.createFile(volumeID: 1, directoryID: 2, name: "etc", softCreate: false)
        #expect(await send(softOverDir, to: handler, session: session).errorCode == AFPServerResultCode.objectTypeErr.rawValue)
        #expect(await send(hardOverDir, to: handler, session: session).errorCode == AFPServerResultCode.objectTypeErr.rawValue)

        // 3. Hard create while file fork is open -> kFPFileBusy (-5010, Inside AppleTalk p. 13-69)
        let openCmd = AFPCommandBuilder.openFork(volumeID: 1, directoryID: 2, path: "hosts", resourceFork: false, accessMode: .readOnly)
        let openResp = await send(openCmd, to: handler, session: session)
        #expect(openResp.errorCode == 0)
        let forkRef = openResp.payload.readUInt16(at: 2)

        let hardCreate = AFPCommandBuilder.createFile(volumeID: 1, directoryID: 2, name: "hosts", softCreate: false)
        #expect(await send(hardCreate, to: handler, session: session).errorCode == AFPServerResultCode.fileBusy.rawValue)

        // Close fork, then hard create succeeds and resets both forks + FinderInfo to 0
        #expect(await send(AFPCommandBuilder.closeFork(forkRefNum: forkRef), to: handler, session: session).errorCode == 0)
        #expect(await send(hardCreate, to: handler, session: session).errorCode == 0)

        let recreated = try await volume.getFileDirParams(directoryID: 2, path: "hosts")
        #expect(recreated.dataForkLength == 0)
        #expect(recreated.resourceForkLength == 0)
        #expect(recreated.finderInfo == Data(count: 32))
    }

    // MARK: - 4. Full End-to-End AppleTalk / ASP / AFP 2.1 Loopback (MacRoman, Forks, FinderInfo, ASP MaxReplySize)

    @Test("End-to-end AppleTalk/ASP AFP 2.1 loopback: ASP MaxReplySize 4624, MacRoman/Unix '/' mapping, forks & FinderInfo")
    func fullAppleTalkASPAFP21Loopback() async throws {
        let rootDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let bus = LToUDPPacketBus()
        let volume = LocalFilesystemVolume(name: "AUX_HD", volumeID: 1, rootPath: rootDir, readOnly: false)
        let config = AFPServerConfig(
            serverName: "AUX-Server",
            interface: "ltoudp",
            localNode: 150,
            network: 0,
            enableAppleTalk: true,
            enableTCP: false,
            machineType: "A/UX",
            supportedVersions: ["AFPVersion 2.1", "AFPVersion 2.0", "AFPVersion 1.1"],
            supportedUAMs: ["No User Authent", "Cleartxt Passwrd", "Randnum Exchange"],
            allowGuest: true,
            users: [AFPServerUser(username: "root", password: "auxpass")]
        )

        let server = try await AFPServerCore(
            config: config,
            volumes: [volume],
            ioFactory: {
                LToUDPService(
                    isServerNode: true,
                    preferredNode: 150,
                    senderID: 0x3110_0150,
                    probeCount: 2,
                    probeInterval: .milliseconds(5),
                    bus: bus
                )
            }
        )
        let serverTask = Task { try? await server.start() }
        await server.waitUntilListening()
        defer {
            Task {
                await server.stop()
                serverTask.cancel()
            }
        }

        let appleTalkTransport = AppleTalkTransport(
            interface: "ltoudp",
            serverSLS: AppleTalkAddress(network: 0, node: 150, socket: 250),
            sourceSocket: 244,
            localNode: 31,
            ioFactory: {
                LToUDPService(
                    preferredNode: 31,
                    senderID: 0x3110_0031,
                    probeCount: 2,
                    probeInterval: .milliseconds(5),
                    bus: bus
                )
            }
        )
        let client = AFPClient(transport: appleTalkTransport)
        try await client.connect()

        // Verify ASP FPGetSrvrInfo strips AFP 3.x and negotiates AFPVersion 2.1
        let info = try #require(await client.serverInfo)
        #expect(info.machineType == "A/UX")
        #expect(info.afpVersions.contains("AFPVersion 2.1"))
        #expect(info.afpVersions.contains("AFPVersion 2.0"))
        #expect(!info.afpVersions.contains("AFP3.2"))
        #expect(info.volumeIconAndMask?.count == 256)
        #expect(await client.afpVersion == .afp21)

        // Login with Randnum Exchange (automatically preferred over Cleartxt Passwrd)
        try await client.login(username: "root", password: "auxpass")
        let volID = try await client.openVolume(name: "AUX_HD")

        // Get volume params on AFP 2.1 (must not send AFP 2.2 BlockSize bit 0x0800)
        let volParams = try await client.getVolumeParams(volID)
        #expect(volParams.volumeID == volID)
        #expect(volParams.totalBytes <= UInt64(Int32.max))

        // MacRoman + Unix slash mapping ('/' in Mac name <-> ':' on POSIX host) + case-insensitive lookup
        let macFileName = "Notes 3/1/1 Café"
        try await client.createFile(volumeID: volID, directoryID: 2, name: macFileName)

        // Write Data Fork and Resource Fork + FinderInfo
        let dataRef = try await client.openFork(volumeID: volID, directoryID: 2, path: macFileName, resourceFork: false, accessMode: .readWrite)
        let dataPayload = Data("Apple A/UX 3.1.1 Unix + System 7.0.1\n".utf8)
        _ = try await client.write(forkRefNum: dataRef, offset: 0, data: dataPayload)
        try await client.closeFork(dataRef)

        let rsrcRef = try await client.openFork(volumeID: volID, directoryID: 2, path: macFileName, resourceFork: true, accessMode: .readWrite)
        let rsrcPayload = Data([0x00, 0x00, 0x01, 0x00, 0x41, 0x55, 0x58, 0x33])
        _ = try await client.write(forkRefNum: rsrcRef, offset: 0, data: rsrcPayload)
        try await client.closeFork(rsrcRef)

        var finderInfo = FinderInfo(data: Data(count: 32), isDirectory: false)
        finderInfo.fileType = FourCharCode("TEXT")
        finderInfo.creator = FourCharCode("ttxt")
        try await client.setFileDirParams(volumeID: volID, directoryID: 2, path: macFileName, finderInfo: finderInfo)

        // Enumerate and verify case-insensitive MacRoman lookup + dual forks + FinderInfo
        let items = try await client.enumerate(volumeID: volID, directoryID: 2)
        #expect(items.count == 1)
        #expect(items[0].name == macFileName)
        #expect(items[0].dataForkLength == Int64(dataPayload.count))
        #expect(items[0].resourceForkLength == Int64(rsrcPayload.count))
        #expect(items[0].finderInfo?.fileType == FourCharCode("TEXT"))
        #expect(items[0].finderInfo?.creator == FourCharCode("ttxt"))

        // Case-insensitive MacRoman lookup (including Table D-2 é <-> É)
        let fetched = try await client.getFileDirParams(volumeID: volID, directoryID: 2, path: "notes 3/1/1 CAFÉ")
        #expect(fetched.name == macFileName)

        // Read back both forks
        let readDataRef = try await client.openFork(volumeID: volID, directoryID: 2, path: macFileName, resourceFork: false, accessMode: .readOnly)
        let readData = try await client.read(forkRefNum: readDataRef, offset: 0, length: 256)
        try await client.closeFork(readDataRef)
        #expect(readData == dataPayload)

        let readRsrcRef = try await client.openFork(volumeID: volID, directoryID: 2, path: macFileName, resourceFork: true, accessMode: .readOnly)
        let readRsrc = try await client.read(forkRefNum: readRsrcRef, offset: 0, length: 256)
        try await client.closeFork(readRsrcRef)
        #expect(readRsrc == rsrcPayload)

        // Hard create via client replaces existing file cleanly
        try await client.createFile(volumeID: volID, directoryID: 2, name: macFileName, hardCreate: true)
        let afterHard = try await client.getFileDirParams(volumeID: volID, directoryID: 2, path: macFileName)
        #expect(afterHard.dataForkLength == 0)
        #expect(afterHard.resourceForkLength == 0)

        await client.disconnect()
        await server.stop()
        serverTask.cancel()
    }

    @Test("AFPCommandBuilder.enumerate honors ASP 4624-byte MaxReplySize (8 x 578B ATP quantum)")
    func enumerateASPMaxReplySizeWireEncoding() {
        let aspCmd = AFPCommandBuilder.enumerate(
            volumeID: 1,
            directoryID: 2,
            fileBitmap: .classicFile,
            directoryBitmap: .classicDirectory,
            maxReplySize: UInt16(kATPMaxTransactionPayload),
            path: ""
        )
        // FPEnumerate layout: cmd(0) pad(1) vol(2..3) dir(4..7) fbm(8..9) dbm(10..11) req(12..13) start(14..15) maxReply(16..17)
        #expect(aspCmd.readUInt16(at: 16) == 4624)
        #expect(kATPMaxTransactionPayload == 4624)
    }
}

#endif // !os(WASI)
