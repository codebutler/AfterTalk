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
import Foundation
@testable import AFPServer
@testable import AFPProtocol
@testable import AppleTalkCore

@Suite("DSI (AFP-over-TCP) Server End-to-End Tests")
struct DSIServerTests {

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aftertalk-dsi-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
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
            users: [AFPServerUser(username: "alice", password: "secret")]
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
        try await Task.sleep(for: .milliseconds(80))
        #expect(receivedAttention.codes.contains(AFPAttention.serverMessage))

        // Fetch server message via FPGetSrvrMsg (command 0x26, msgType=1 server msg, bitmap=0x0001 getMessage)
        let getMsgReply = try await client.command([0x26, 0x00, 0x00, 0x01, 0x00, 0x01])
        #expect(getMsgReply.count >= 5)
        let msgLen = Int(getMsgReply[4])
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
            allowGuest: true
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
            timeout: .milliseconds(300),
            retries: 1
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
