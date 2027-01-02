// DSIServerTests.swift
// AFPServerTests
//
// Real loopback TCP end-to-end tests:
// DSITransport + AFPClient <-> DSIServer + AFPServerCore + LocalFilesystemVolume.
// Exercises GetStatus (AFP 2.2 + TCP network address tags), guest & password login,
// open volume, enumerate, create file, large write (> 64 KB), read, resource fork,
// rename, delete, DSIAttention + server message, dual-transport (LToUDP + TCP),
// and clean disconnect.

#if !os(WASI)

import Testing
import TestSupport
import Foundation
@testable import AFPServer
@testable import AFPProtocol
@testable import AppleTalkCore

@Suite("DSI (AFP-over-TCP) Server End-to-End Tests")
struct DSIServerTests {

    @Test("Waiting for a server whose port is taken says that it is not listening", .timeLimit(.minutes(1)))
    func portTaken() async throws {
        func server(port: UInt16) async throws -> AFPServerCore {
            try await AFPServerCore(config: AFPServerConfig(
                serverName: "Port", enableAppleTalk: false, enableTCP: true, tcpHost: "127.0.0.1", tcpPort: port,
                enableBonjour: false, enableSLP: false, allowGuest: true
            ), volumes: [])
        }
        let first = try await server(port: 0)
        let running = Task { try? await first.start() }
        #expect(await first.waitUntilListening())
        let second = try await server(port: try #require(await first.boundTCPPort))
        let failing = Task { try await second.start() }
        #expect(await !second.waitUntilListening())
        await #expect(throws: (any Error).self) { try await failing.value }
        // Also for someone who asks later.
        #expect(await !second.waitUntilListening())
        await first.stop()
        await running.value
        #expect(await !first.waitUntilListening())
    }

    @Test("Full end-to-end TCP/DSI lifecycle: GetStatus, guest login, >64KB write/read, resource fork, rename, delete, attention")
    func fullLoopbackLifecycle() async throws {
        let rootDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let volume = LocalFilesystemVolume(name: "TestShare", volumeID: 1, rootPath: rootDir, readOnly: false)
        let config = AFPServerConfig(
            serverName: "AfterTalk TCP",
            interface: "",
            localNode: 1,
            enableAppleTalk: false,
            enableTCP: true,
            tcpHost: "127.0.0.1",
            tcpPort: 0,
            advertisedTCPAddresses: ["127.0.0.1"],
            enableBonjour: false,
            enableSLP: false,
            supportedUAMs: AFPServerUAM.allNames,
            allowGuest: true,
            users: [AFPServerUser(username: "alice", password: "secret")],
            volumeAccess: [1: AFPVolumeAccess(guestReadOnly: false)]
        )

        let server = try await AFPServerCore(config: config, volumes: [volume])
        let serverTask = Task { try? await server.start() }
        await server.waitUntilListening()
        defer {
            Task {
                await server.stop()
                serverTask.cancel()
            }
        }

        let port = try #require(await server.boundTCPPort)
        #expect(port > 0)

        // 1. Connect via real loopback TCP (DSITransport + AFPClient)
        let transport = DSITransport(host: "127.0.0.1", port: port)
        let receivedAttention = AttentionBox()
        await transport.onAttention { code in
            receivedAttention.record(code)
        }

        let client = AFPClient(transport: transport)
        try await client.connect()

        // Verify GetStatus metadata (AFP 2.2, supportsTCP, signature, network addresses)
        let info = try #require(await client.serverInfo)
        #expect(info.serverName == "AfterTalk TCP")
        #expect(info.afpVersions.contains("AFP2.2"))
        #expect(info.afpVersions.contains("AFPVersion 2.1"))
        #expect(info.serverFlags.contains(.supportsTCP))
        #expect(info.serverFlags.contains(.supportsServerSignature))
        #expect(info.serverSignature?.count == 16)
        #expect(!info.networkAddresses.isEmpty)
        if case .ip(let ip, let advertisedPort) = info.networkAddresses.first {
            #expect(ip == "127.0.0.1")
            #expect(advertisedPort == port)
        } else {
            Issue.record("Expected IPv4 network address in FPGetSrvrInfo")
        }

        // 2. Guest login & open volume
        try await client.loginGuest()
        let volumes = try await client.getVolumes()
        #expect(volumes.map(\.name) == ["TestShare"])

        let volID = try await client.openVolume(name: "TestShare")
        let initialItems = try await client.enumerate(volumeID: volID, directoryID: 2)
        #expect(initialItems.isEmpty)

        // 3. Create file & write > 64 KB (96 KB) via DSIWrite
        try await client.createFile(volumeID: volID, directoryID: 2, name: "bigfile.bin")
        let dataForkRef = try await client.openFork(
            volumeID: volID,
            directoryID: 2,
            path: "bigfile.bin",
            resourceFork: false,
            accessMode: .readWrite
        )

        let totalSize = 96 * 1024 // 96 KB (> 64 KB!)
        var expectedBytes = Data(capacity: totalSize)
        for i in 0..<totalSize {
            expectedBytes.append(UInt8((i &* 37 &+ 13) & 0xFF))
        }

        // Write in chunks respecting transport.maximumWriteSize (like real clients do)
        let chunkMax = await client.maximumWriteSize
        #expect(chunkMax >= 32 * 1024)
        var writtenOffset: Int32 = 0
        while Int(writtenOffset) < expectedBytes.count {
            let start = Int(writtenOffset)
            let end = min(start + chunkMax, expectedBytes.count)
            let chunk = Data(expectedBytes[start..<end])
            let nextOff = try await client.write(forkRefNum: dataForkRef, offset: writtenOffset, data: chunk)
            #expect(nextOff == Int32(end))
            writtenOffset = nextOff
        }
        try await client.flushFork(dataForkRef)

        // Read back full 96 KB and verify byte-for-byte
        var readBack = Data()
        var readOff: Int32 = 0
        while readBack.count < totalSize {
            let piece = try await client.read(forkRefNum: dataForkRef, offset: readOff, length: 16384)
            if piece.isEmpty { break }
            readBack.append(piece)
            readOff += Int32(piece.count)
        }
        #expect(readBack == expectedBytes)
        try await client.closeFork(dataForkRef)

        // 4. Resource fork write & read back
        let rsrcPayload = Data([0x00, 0x00, 0x01, 0x00] + Array("RESOURCE-FORK-PAYLOAD".utf8))
        let rsrcRef = try await client.openFork(
            volumeID: volID,
            directoryID: 2,
            path: "bigfile.bin",
            resourceFork: true,
            accessMode: .readWrite
        )
        let rsrcWritten = try await client.write(forkRefNum: rsrcRef, offset: 0, data: rsrcPayload)
        #expect(rsrcWritten == Int32(rsrcPayload.count))
        let rsrcRead = try await client.read(forkRefNum: rsrcRef, offset: 0, length: Int32(rsrcPayload.count))
        #expect(rsrcRead == rsrcPayload)
        try await client.closeFork(rsrcRef)

        // 5. Enumerate & verify file present
        let listed = try await client.enumerate(volumeID: volID, directoryID: 2)
        #expect(listed.map(\.name) == ["bigfile.bin"])

        // 6. Rename & verify
        try await client.rename(volumeID: volID, directoryID: 2, oldPath: "bigfile.bin", newName: "renamed.bin")
        let afterRename = try await client.enumerate(volumeID: volID, directoryID: 2)
        #expect(afterRename.map(\.name) == ["renamed.bin"])

        // 7. Server attention message (DSIAttention -> 0x2000)
        let sentCount = await server.sendServerMessage("Maintenance in 5 minutes")
        #expect(sentCount == 1)
        let attnDeadline = ContinuousClock.now + .seconds(3)
        while !receivedAttention.codes.contains(AFPAttention.serverMessage) && ContinuousClock.now < attnDeadline {
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(receivedAttention.codes.contains(AFPAttention.serverMessage))

        // Fetch server message via FPGetSrvrMsg (command 0x26, msgType=1 server msg, bitmap=0x0001 getMessage)
        let getMsgReply = try await client.command([0x26, 0x00, 0x00, 0x01, 0x00, 0x01])
        try #require(getMsgReply.count >= 5)
        let msgLen = Int(getMsgReply[4])
        try #require(getMsgReply.count >= 5 + msgLen)
        let msgStr = String(decoding: getMsgReply[5..<(5 + msgLen)], as: UTF8.self)
        #expect(msgStr == "Maintenance in 5 minutes")

        // 8. Delete & clean disconnect
        try await client.delete(volumeID: volID, directoryID: 2, path: "renamed.bin")
        let afterDelete = try await client.enumerate(volumeID: volID, directoryID: 2)
        #expect(afterDelete.isEmpty)

        try await client.closeVolume(volID)
        await client.disconnect()

        await server.stop()
        serverTask.cancel()
    }

    @Test("Authenticated password login over TCP/DSI succeeds for valid user and rejects wrong password")
    func passwordAuthenticationOverDSI() async throws {
        let rootDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let volume = LocalFilesystemVolume(name: "PrivateVol", volumeID: 1, rootPath: rootDir, readOnly: false)
        let config = AFPServerConfig(
            serverName: "Auth TCP Server",
            interface: "",
            localNode: 1,
            enableAppleTalk: false,
            enableTCP: true,
            tcpHost: "127.0.0.1",
            tcpPort: 0,
            advertisedTCPAddresses: ["127.0.0.1"],
            enableBonjour: false,
            enableSLP: false,
            supportedUAMs: AFPServerUAM.allNames,
            allowGuest: false,
            users: [AFPServerUser(username: "macuser", password: "p@ssword")]
        )

        let server = try await AFPServerCore(config: config, volumes: [volume])
        let serverTask = Task { try? await server.start() }
        await server.waitUntilListening()
        defer {
            Task {
                await server.stop()
                serverTask.cancel()
            }
        }

        let port = try #require(await server.boundTCPPort)

        // Wrong password must fail
        let badClient = AFPClient(transport: DSITransport(host: "127.0.0.1", port: port))
        try await badClient.connect()
        do {
            try await badClient.login(username: "macuser", password: "wrong")
            Issue.record("Expected wrong password to fail")
        } catch {
            // Expected kFPUserNotAuth
        }
        await badClient.disconnect()

        // Correct password succeeds (negotiates 2-Way Randnum / Randnum / Cleartext)
        let goodClient = AFPClient(transport: DSITransport(host: "127.0.0.1", port: port))
        try await goodClient.connect()
        try await goodClient.login(username: "macuser", password: "p@ssword")
        let vols = try await goodClient.getVolumes()
        #expect(vols.map(\.name) == ["PrivateVol"])

        let sessions = await server.sessions()
        #expect(sessions.count == 1)
        #expect(sessions.first?.userName == "macuser")
        #expect(sessions.first?.clientDescription.contains("127.0.0.1:") == true)

        await goodClient.disconnect()
        await server.stop()
        serverTask.cancel()
    }

    @Test("Dual-transport AFPServerCore serves LToUDP/ASP and TCP/DSI simultaneously with TCP address tag")
    func dualTransportASPAndDSISimultaneously() async throws {
        let rootDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let bus = LToUDPPacketBus()
        let volume = LocalFilesystemVolume(name: "DualShare", volumeID: 1, rootPath: rootDir, readOnly: false)
        let config = AFPServerConfig(
            serverName: "DualServer",
            interface: "ltoudp",
            localNode: 150,
            network: 0,
            enableAppleTalk: true,
            enableTCP: true,
            tcpHost: "127.0.0.1",
            tcpPort: 0,
            advertisedTCPAddresses: ["127.0.0.1"],
            enableBonjour: false,
            enableSLP: false,
            supportedUAMs: ["No User Authent"],
            allowGuest: true,
            volumeAccess: [1: AFPVolumeAccess(guestReadOnly: false)]
        )

        let server = try await AFPServerCore(
            config: config,
            volumes: [volume],
            ioFactory: {
                LToUDPService(
                    isServerNode: true,
                    preferredNode: 150,
                    senderID: 0x9999_0150,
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

        let tcpPort = try #require(await server.boundTCPPort)

        // Client 1 connects over LToUDP/ASP and creates a file (and sees the TCP auto-upgrade address!)
        let aspClient = AFPClient(transport: AppleTalkTransport(
            interface: "ltoudp",
            serverSLS: AppleTalkAddress(network: 0, node: 150, socket: 250),
            sourceSocket: 244,
            localNode: 20,
            ioFactory: {
                LToUDPService(
                    preferredNode: 20,
                    senderID: 0x9999_0020,
                    probeCount: 2,
                    probeInterval: .milliseconds(5),
                    bus: bus
                )
            }
        ))
        try await aspClient.connect()
        let aspInfo = try #require(await aspClient.serverInfo)
        #expect(aspInfo.serverFlags.contains(.supportsTCP))
        #expect(!aspInfo.networkAddresses.isEmpty)

        try await aspClient.loginGuest()
        let aspVol = try await aspClient.openVolume(name: "DualShare")
        try await aspClient.createFile(volumeID: aspVol, directoryID: 2, name: "from-appletalk.txt")

        // Client 2 connects over TCP/DSI simultaneously and sees the file created over AppleTalk!
        let tcpClient = AFPClient(transport: DSITransport(host: "127.0.0.1", port: tcpPort))
        try await tcpClient.connect()
        try await tcpClient.loginGuest()
        let tcpVol = try await tcpClient.openVolume(name: "DualShare")
        let items = try await tcpClient.enumerate(volumeID: tcpVol, directoryID: 2)
        #expect(items.map(\.name) == ["from-appletalk.txt"])

        await tcpClient.disconnect()
        await aspClient.disconnect()
        await server.stop()
        serverTask.cancel()
    }

    @Test("AFPServerCore advertises TCP/DSI service via SLPServiceAgent and stops cleanly")
    func slpAdvertisementIntegration() async throws {
        let rootDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let volume = LocalFilesystemVolume(name: "SLPShare", volumeID: 1, rootPath: rootDir, readOnly: false)
        let config = AFPServerConfig(
            serverName: "SLP Test Mac",
            interface: "",
            localNode: 1,
            enableAppleTalk: false,
            enableTCP: true,
            tcpHost: "127.0.0.1",
            tcpPort: 0,
            advertisedTCPAddresses: ["127.0.0.1"],
            enableBonjour: false,
            enableSLP: true,
            slpPort: 0, // ephemeral UDP port for privilege-free test
            supportedUAMs: ["No User Authent"],
            allowGuest: true
        )

        let server = try await AFPServerCore(config: config, volumes: [volume])
        let serverTask = Task { try? await server.start() }
        await server.waitUntilListening()
        defer {
            Task {
                await server.stop()
                serverTask.cancel()
            }
        }

        let tcpPort = try #require(await server.boundTCPPort)
        let agent = try #require(await server.activeSLPAgent)
        let slpPort = await agent.boundPort
        #expect(await server.isSLPActive == true)
        #expect(slpPort > 0)

        // Discover the live AFPServerCore via SLPUserAgent (both SLPv2 & SLPv1)
        let ua = SLPUserAgent(targetPort: slpPort, unicastHost: "127.0.0.1")
        let discovered = try await ua.discoverAFPServers(
            versions: [.v2, .v1],
            timeout: .seconds(1),
            retries: 2
        )
        let entry = try #require(discovered.first)
        #expect(entry.name == "SLP Test Mac")
        #expect(entry.host == "127.0.0.1")
        #expect(entry.port == tcpPort)

        // Verify we can actually connect to the SLP-discovered host & port via DSITransport
        let client = AFPClient(transport: DSITransport(host: entry.host, port: entry.port))
        try await client.connect()
        try await client.loginGuest()
        let vols = try await client.getVolumes()
        #expect(vols.map(\.name) == ["SLPShare"])
        await client.disconnect()

        await server.stop()
        serverTask.cancel()
        #expect(await server.isSLPActive == false)
    }

    @Test("AppleShare 3.7.4/3.8.8 mount flow: FPGetSrvrInfo non-zero volumeIconOffset >= 0x2a, exact FPOpenVol(0x01FF) byte layout, FPGetVolParms(0x0600/0x0800/0x0FFF), and bitmap validation")
    func appleShare374MountWireLayoutAndAFP22VolParms() async throws {
        let rootDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let volume = LocalFilesystemVolume(name: "AfterTalk RW", volumeID: 1, rootPath: rootDir, readOnly: false)
        let config = AFPServerConfig(
            serverName: "AfterTalk",
            interface: "",
            localNode: 1,
            enableAppleTalk: false,
            enableTCP: true,
            tcpHost: "127.0.0.1",
            tcpPort: 0,
            advertisedTCPAddresses: ["127.0.0.1"],
            enableBonjour: false,
            enableSLP: false,
            supportedUAMs: AFPServerUAM.allNames,
            allowGuest: true,
            users: [AFPServerUser(username: "testuser", password: "aft12345")]
        )

        let server = try await AFPServerCore(config: config, volumes: [volume])

        // 1. Verify raw FPGetSrvrInfo header includes non-zero volumeIconOffset >= 0x2a (42)
        //    and 256-byte ICN# (prevents AppleShare 3.7.4/3.8.8 FSMT 1801 `lea (-0x2a, A2), A1`
        //    NULL-dereference Bus Error at 0xFFFFFFD6 on AFP2.2).
        let rawSrvrInfo = server.buildServerInfo(forTCP: true, tcpPort: 548)
        let volIconOffset = UInt16(rawSrvrInfo[6]) << 8 | UInt16(rawSrvrInfo[7])
        #expect(volIconOffset >= UInt16(AFPServerCore.minimumSafeVolumeIconOffset))
        #expect(Int(volIconOffset) + 256 <= rawSrvrInfo.count)
        let parsedSrvrInfo = try AFPServerInfo(data: rawSrvrInfo)
        #expect(parsedSrvrInfo.volumeIconAndMask?.count == 256)
        #expect(parsedSrvrInfo.serverSignature?.count == 16)
        #expect(parsedSrvrInfo.afpVersions.contains("AFP2.2"))

        // Even a synthetic minimal server config (empty machineType, empty UAMs) must still
        // guarantee volumeIconOffset >= 0x2a.
        let minimalServer = try await AFPServerCore(
            config: AFPServerConfig(
                serverName: "A",
                enableAppleTalk: false,
                enableTCP: true,
                tcpHost: "127.0.0.1",
                tcpPort: 0,
                enableBonjour: false,
                enableSLP: false,
                machineType: "",
                supportedVersions: ["AFP2.2"],
                supportedUAMs: [],
                allowGuest: false
            ),
            volumes: [volume]
        )
        let minimalInfo = minimalServer.buildServerInfo(forTCP: true, tcpPort: 548)
        let minimalIconOffset = UInt16(minimalInfo[6]) << 8 | UInt16(minimalInfo[7])
        #expect(minimalIconOffset >= 0x2A)
        #expect(try AFPServerInfo(data: minimalInfo).volumeIconAndMask?.count == 256)

        // Start live TCP/DSI server
        let serverTask = Task { try? await server.start() }
        await server.waitUntilListening()
        defer {
            Task {
                await server.stop()
                serverTask.cancel()
            }
        }
        let port = try #require(await server.boundTCPPort)

        let client = AFPClient(transport: DSITransport(host: "127.0.0.1", port: port))
        try await client.connect()
        let liveInfo = try #require(await client.serverInfo)
        #expect(liveInfo.volumeIconAndMask?.count == 256)

        try await client.login(username: "testuser", password: "aft12345")

        // 2. Exact FPOpenVol(bitmap = 0x01FF) byte-for-byte wire layout (AppleShare 3.7.4 FSMT 1801)
        let openVol01FF = AFPCommandBuilder.openVolume(
            name: "AfterTalk RW",
            bitmap: VolumeBitmap(rawValue: 0x01FF)
        )
        let reply01FF = try await client.command([UInt8](openVol01FF))
        // Expected size: 2 (bitmap) + 2 (attrs) + 2 (sig) + 12 (dates) + 2 (volID)
        //              + 4 (bytesFree) + 4 (bytesTotal) + 2 (nameOffset) + 1 + 12 ("AfterTalk RW") = 43 bytes
        #expect(reply01FF.count == 43)
        #expect(UInt16(reply01FF[0]) << 8 | UInt16(reply01FF[1]) == 0x01FF)  // Echoed bitmap
        #expect(UInt16(reply01FF[4]) << 8 | UInt16(reply01FF[5]) == 0x0002)  // Signature = Fixed Dir IDs (HFS)
        let backupDate = UInt32(reply01FF[14]) << 24 | UInt32(reply01FF[15]) << 16 | UInt32(reply01FF[16]) << 8 | UInt32(reply01FF[17])
        #expect(backupDate == 0x8000_0000)                                    // Never backed up
        let volID = UInt16(reply01FF[18]) << 8 | UInt16(reply01FF[19])
        #expect(volID == 1)
        let nameOffset01FF = UInt16(reply01FF[28]) << 8 | UInt16(reply01FF[29])
        #expect(nameOffset01FF == 28)                                         // Relative to byte 2 -> byte 30
        let nameStart = 2 + Int(nameOffset01FF)
        #expect(reply01FF[nameStart] == 12)
        #expect(String(decoding: reply01FF[(nameStart + 1)..<(nameStart + 13)], as: UTF8.self) == "AfterTalk RW")

        let decoded01FF = try AFPBinaryDecoder.parseOpenVolume(Data(reply01FF), bitmap: VolumeBitmap(rawValue: 0x01FF))
        #expect(decoded01FF.volumeID == 1)
        #expect(decoded01FF.signature == 2)
        #expect(decoded01FF.name == "AfterTalk RW")

        // 3. Exact AppleShare 3.7.4 AFP2.2 follow-up: FPGetVolParms(volID, bitmap = 0x0600)
        //    (ExtBytesFree 8B + ExtBytesTotal 8B -> exact 18-byte reply)
        let getVol0600 = AFPCommandBuilder.getVolumeParams(volumeID: volID, bitmap: [.extBytesFree, .extBytesTotal])
        let reply0600 = try await client.command([UInt8](getVol0600))
        #expect(reply0600.count == 18)
        #expect(UInt16(reply0600[0]) << 8 | UInt16(reply0600[1]) == 0x0600)
        let decoded0600 = try AFPBinaryDecoder.parseOpenVolume(Data(reply0600), bitmap: [.extBytesFree, .extBytesTotal])
        #expect(decoded0600.totalBytes >= decoded0600.freeBytes)
        #expect(decoded0600.totalBytes > 0)

        // 4. Exact AppleShare 3.8.8 AFP2.2 follow-up: FPGetVolParms(volID, bitmap = 0x0800)
        //    (BlockSize 4B -> exact 6-byte reply)
        let getVol0800 = AFPCommandBuilder.getVolumeParams(volumeID: volID, bitmap: .blockSize)
        let reply0800 = try await client.command([UInt8](getVol0800))
        #expect(reply0800.count == 6)
        #expect(UInt16(reply0800[0]) << 8 | UInt16(reply0800[1]) == 0x0800)
        let decoded0800 = try AFPBinaryDecoder.parseOpenVolume(Data(reply0800), bitmap: .blockSize)
        #expect(decoded0800.blockSize == 4096)

        // 5. Combined AFP 2.2 bitmap (0x0FFF: Name + ExtBytesFree + ExtBytesTotal + BlockSize)
        //    Verifies deferred nameOffset = 48 (points past 8B + 8B + 4B fixed AFP 2.2 fields!)
        let getVol0FFF = AFPCommandBuilder.getVolumeParams(volumeID: volID, bitmap: VolumeBitmap(rawValue: 0x0FFF))
        let reply0FFF = try await client.command([UInt8](getVol0FFF))
        #expect(reply0FFF.count == 63) // 2 + 28 (bits 0..8) + 8 + 8 + 4 + 1 + 12 = 63
        let nameOffset0FFF = UInt16(reply0FFF[28]) << 8 | UInt16(reply0FFF[29])
        #expect(nameOffset0FFF == 48) // 28 + 8 (extFree) + 8 (extTotal) + 4 (blockSize)
        let decoded0FFF = try AFPBinaryDecoder.parseOpenVolume(Data(reply0FFF), bitmap: VolumeBitmap(rawValue: 0x0FFF))
        #expect(decoded0FFF.name == "AfterTalk RW")
        #expect(decoded0FFF.blockSize == 4096)
        #expect(decoded0FFF.totalBytes >= decoded0FFF.freeBytes)

        // 6. Bitmap validation per Inside AppleTalk pp. 13-102, 13-121 & ASIP 6.2.0 @ 10078050:
        //    - FPOpenVol without bit 5 (VolID 0x0020) -> kFPBitmapErr (-5004)
        let badOpenVol = AFPCommandBuilder.openVolume(name: "AfterTalk RW", bitmap: .attributes)
        do {
            _ = try await client.command([UInt8](badOpenVol))
            Issue.record("Expected kFPBitmapErr (-5004) for FPOpenVol without VolID bit")
        } catch let err as AFPError {
            #expect(err.resultCode == AFPResultCode.bitmapErr.rawValue)
        }

        //    - FPGetVolParms with reserved bit 0x1000 -> kFPBitmapErr (-5004)
        let badVolParms = AFPCommandBuilder.getVolumeParams(volumeID: volID, bitmap: VolumeBitmap(rawValue: 0x1000))
        do {
            _ = try await client.command([UInt8](badVolParms))
            Issue.record("Expected kFPBitmapErr (-5004) for reserved volume bitmap bit")
        } catch let err as AFPError {
            #expect(err.resultCode == AFPResultCode.bitmapErr.rawValue)
        }

        await client.disconnect()

        // 7. AFP 2.1 session MUST reject AFP 2.2 bits (0x0600/0x0800) with kFPBitmapErr (-5004)
        //    per ASIP 6.2.0 AddVolParam__10AFPRequest @ 10078050 (`if (afpVersion < 3 && (bitmap & 0xfe00) != 0)`).
        let afp21Client = AFPClient(transport: DSITransport(host: "127.0.0.1", port: port))
        try await afp21Client.connect()
        let login21 = AFPCommandBuilder.loginGuest(afpVersion: "AFPVersion 2.1")
        _ = try await afp21Client.command([UInt8](login21))
        let open21 = try await afp21Client.command([UInt8](AFPCommandBuilder.openVolume(
            name: "AfterTalk RW",
            bitmap: VolumeBitmap(rawValue: 0x01FF)
        )))
        #expect(open21.count == 43)
        let vol21 = UInt16(open21[18]) << 8 | UInt16(open21[19])
        do {
            _ = try await afp21Client.command([UInt8](AFPCommandBuilder.getVolumeParams(
                volumeID: vol21,
                bitmap: [.extBytesFree, .extBytesTotal]
            )))
            Issue.record("Expected kFPBitmapErr (-5004) for AFP 2.2 bitmap 0x0600 on AFPVersion 2.1 session")
        } catch let err as AFPError {
            #expect(err.resultCode == AFPResultCode.bitmapErr.rawValue)
        }
        await afp21Client.disconnect()

        await server.stop()
        serverTask.cancel()
    }

    @Test("CLI/MCP mutable --auth-user config advertises supportsChangePassword (0x0002) and persists live FPChangePassword over DSI")
    func mutableAuthUserSupportsChangePasswordLoopback() async throws {
        let rootDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let volume = LocalFilesystemVolume(name: "AfterTalk RW", volumeID: 1, rootPath: rootDir, readOnly: false)
        let users = AFPServerConfig.makeUsers(username: "testuser", password: "aft12345")
        let config = AFPServerConfig(
            serverName: "AfterTalk CLI",
            interface: "",
            localNode: 1,
            enableAppleTalk: false,
            enableTCP: true,
            tcpHost: "127.0.0.1",
            tcpPort: 0,
            advertisedTCPAddresses: ["127.0.0.1"],
            enableBonjour: false,
            enableSLP: false,
            supportedUAMs: AFPServerUAM.allNames,
            allowGuest: true,
            users: users,
            userStore: InMemoryAFPUserStore(users: users)
        )

        let server = try await AFPServerCore(config: config, volumes: [volume])
        let serverTask = Task { try? await server.start() }
        await server.waitUntilListening()
        defer {
            Task {
                await server.stop()
                serverTask.cancel()
            }
        }
        let port = try #require(await server.boundTCPPort)

        // Connect and verify FPGetSrvrInfo advertises supportsChangePassword (0x0002)
        // so Mac OS 8.1 Chooser's "Set Password..." button is enabled.
        let client = AFPClient(transport: DSITransport(host: "127.0.0.1", port: port))
        try await client.connect()
        let srvrInfo = try #require(await client.serverInfo)
        #expect(srvrInfo.serverFlags.contains(.supportsChangeablePasswords))
        #expect(await client.supportsChangePassword == true)

        // Authenticate and change password end-to-end
        try await client.login(username: "testuser", password: "aft12345")
        try await client.changePassword(username: "testuser", oldPassword: "aft12345", newPassword: "newpw789")
        await client.disconnect()

        // Reconnect and verify old password is rejected and new password succeeds
        let verifyOld = AFPClient(transport: DSITransport(host: "127.0.0.1", port: port))
        try await verifyOld.connect()
        do {
            try await verifyOld.login(username: "testuser", password: "aft12345")
            Issue.record("Old password should no longer authenticate after FPChangePassword")
        } catch let err as AFPError {
            #expect(err.resultCode == AFPResultCode.userNotAuth.rawValue)
        }
        await verifyOld.disconnect()

        let verifyNew = AFPClient(transport: DSITransport(host: "127.0.0.1", port: port))
        try await verifyNew.connect()
        try await verifyNew.login(username: "testuser", password: "newpw789")
        let vols = try await verifyNew.getVolumes()
        #expect(vols.map(\.name) == ["AfterTalk RW"])
        await verifyNew.disconnect()

        await server.stop()
        serverTask.cancel()
    }

    /// A TCP client that sends what it is told and reads nothing.
    private final class SilentClient {
        private let descriptor: Int32

        init(port: UInt16) throws {
            #if canImport(Glibc)
            descriptor = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
            #else
            descriptor = socket(AF_INET, SOCK_STREAM, 0)
            #endif
            var address = sockaddr_in()
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = port.bigEndian
            address.sin_addr.s_addr = inet_addr("127.0.0.1")
            let connected = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard connected == 0 else { throw POSIXError(.ECONNREFUSED) }
        }

        func send(_ command: DSICommand, requestID: UInt16, payload: Data = Data()) {
            let packet = DSIPacketBuilder.requestHeader(
                command: command, requestID: requestID, writeOffset: 0, payloadLength: UInt32(payload.count)
            ) + payload
            _ = packet.withUnsafeBytes { write(descriptor, $0.baseAddress!, $0.count) }
        }

        deinit { close(descriptor) }
    }

    @Test("A client that asks for the server's status before it is known gets it, and no empty one", .timeLimit(.minutes(1)))
    func earlyStatus() async throws {
        let server = DSIServer(name: "S", host: "127.0.0.1", port: 0)
        try await server.startListening()
        let client = DSISession(host: "127.0.0.1", port: await server.boundPort)
        try await client.connect()
        let status = Task { try await client.getServerStatus() }
        try await Task.sleep(for: .milliseconds(200))
        await server.setServerInfo { Data([1, 2, 3]) }
        #expect(try await status.value == Data([1, 2, 3]))
        await client.disconnect()
        await server.stopListening()
    }

    @Test("A client that stops reading holds up neither the other sessions nor the server's stop", .timeLimit(.minutes(1)))
    func stalledClient() async throws {
        // Everybody is overdue as soon as maintenance runs; the test runs it by hand.
        let server = DSIServer(
            name: "S", host: "127.0.0.1", port: 0,
            timing: ASPServerTiming(tickleInterval: .seconds(3600), maintenanceTimeout: .zero)
        )
        try await server.startListening()
        var incoming = server.incomingSessions.makeAsyncIterator()

        /// Opens a session and queues far more reply than the socket buffers of both ends hold.
        func stall() async throws -> SilentClient {
            let client = try SilentClient(port: await server.boundPort)
            client.send(.openSession, requestID: 1)
            let session = try #require(await incoming.next())
            client.send(.command, requestID: 2, payload: Data([0x10, 0]))
            _ = try await session.receiveCommand()
            try await session.sendResponse(AFPServerResponse(errorCode: 0, payload: Data(count: 64 << 20)))
            return client
        }

        let clock = ContinuousClock()
        let first = try await stall(), second = try await stall()
        let maintenance = await clock.measure { await server.maintainSessions() }
        #expect(maintenance < .seconds(15))
        #expect(await server.sessionIDs.isEmpty)

        let third = try await stall()
        let stop = await clock.measure { await server.stopListening() }
        #expect(stop < .seconds(15))
        withExtendedLifetime((first, second, third)) {}
    }
}

private final class AttentionBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _codes: [UInt16] = []

    func record(_ code: UInt16) {
        lock.withLock { _codes.append(code) }
    }

    var codes: [UInt16] {
        lock.withLock { _codes }
    }
}

#endif // !os(WASI)
