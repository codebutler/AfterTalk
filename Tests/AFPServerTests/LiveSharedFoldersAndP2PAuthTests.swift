// LiveSharedFoldersAndP2PAuthTests.swift
// AFPServerTests
//
// End-to-end TCP/DSI loopback and session tests for Issue #219:
// - Live adding a shared folder while a client session is connected
// - Live removing a shared folder (hides from FPGetSrvrParms, rejects FPOpenVol,
//   cleanly closes/invalidates open forks & volume IDs without affecting other mounts)
// - Live metadata updates (read-only toggle enforced on active sessions & open write forks,
//   live volume rename reflected in FPGetSrvrParms / FPGetVolParms)
// - Verified P2P peer Guest ("No User Authent") bypass in FPGetSrvrInfo & FPLogin when
//   LAN allowGuest == false, while local LAN/TCP Guest login remains rejected.

#if !os(WASI)

import Testing
import TestSupport
import Foundation
import Utilities
@testable import AFPServer
@testable import AFPProtocol
@testable import AppleTalkCore

@Suite("Issue #219: Live Shared Folders & P2P Guest Bypass Tests", .timeLimit(.minutes(1)))
struct LiveSharedFoldersAndP2PAuthTests {

    /// Minimal in-memory `AFPServerSession` for deterministic session-origin unit testing.
    private final class OriginScriptedSession: AFPServerSession, @unchecked Sendable {
        let sessionID: UInt8
        let clientDescription: String
        let sessionOrigin: AFPSessionOrigin
        let workstationAddress: AppleTalkAddress?
        private var queue: [AFPIncomingCommand]
        var responses: [AFPServerResponse] = []

        init(
            sessionID: UInt8 = 1,
            origin: AFPSessionOrigin,
            workstationAddress: AppleTalkAddress? = nil,
            commands: [AFPIncomingCommand]
        ) {
            self.sessionID = sessionID
            self.sessionOrigin = origin
            self.workstationAddress = workstationAddress
            self.clientDescription = origin.peerDisplayName ?? "lan-client"
            self.queue = commands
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

    // MARK: - 1. Live Adding Volume

    @Test("Live adding a volume while connected makes it visible in FPGetSrvrParms and mountable via FPOpenVol")
    func liveAddVolumeWhileConnected() async throws {
        let alphaDir = try makeTempDir("alpha")
        let betaDir = try makeTempDir("beta")
        defer {
            try? FileManager.default.removeItem(at: alphaDir)
            try? FileManager.default.removeItem(at: betaDir)
        }

        try Data("Hello from Beta".utf8).write(to: betaDir.appendingPathComponent("welcome.txt"))

        let alphaVol = LocalFilesystemVolume(name: "Alpha", volumeID: 1, rootPath: alphaDir, readOnly: false)
        let config = AFPServerConfig(
            serverName: "LiveAdd Server",
            enableAppleTalk: false,
            enableTCP: true,
            tcpHost: "127.0.0.1",
            tcpPort: 0,
            advertisedTCPAddresses: ["127.0.0.1"],
            enableBonjour: false,
            enableSLP: false,
            allowGuest: true
        )

        let server = try await AFPServerCore(config: config, volumes: [alphaVol])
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
        try await client.loginGuest()

        // Initially only Alpha is advertised
        let initialVols = try await client.getVolumes()
        #expect(initialVols.map(\.name) == ["Alpha"])

        // Live-add Beta without restarting the server or disconnecting the client
        let betaID = await server.allocateVolumeID()
        #expect(betaID != 1)
        let betaVol = LocalFilesystemVolume(name: "Beta", volumeID: betaID, rootPath: betaDir, readOnly: false)
        await server.addVolume(betaVol)

        // Existing connected session immediately sees Beta in FPGetSrvrParms and can mount & read it
        let updatedVols = try await client.getVolumes()
        #expect(updatedVols.map(\.name) == ["Alpha", "Beta"])

        let mountedBetaID = try await client.openVolume(name: "Beta")
        #expect(mountedBetaID == betaID)
        let items = try await client.enumerate(volumeID: mountedBetaID, directoryID: 2)
        #expect(items.map(\.name) == ["welcome.txt"])

        let forkRef = try await client.openFork(
            volumeID: mountedBetaID,
            directoryID: 2,
            path: "welcome.txt",
            resourceFork: false,
            accessMode: .readOnly
        )
        let content = try await client.read(forkRefNum: forkRef, offset: 0, length: 64)
        #expect(String(decoding: content, as: UTF8.self) == "Hello from Beta")
        try await client.closeFork(forkRef)
        try await client.closeVolume(mountedBetaID)

        await client.disconnect()
        await server.stop()
        serverTask.cancel()
    }

    // MARK: - 2. Live Removing Volume & Invalidating Open Forks

    @Test("Live removing a volume hides it, rejects FPOpenVol, and invalidates its open forks while leaving other mounts intact")
    func liveRemoveVolumeInvalidatesForksAndPreservesOtherMounts() async throws {
        let alphaDir = try makeTempDir("rem-alpha")
        let betaDir = try makeTempDir("rem-beta")
        defer {
            try? FileManager.default.removeItem(at: alphaDir)
            try? FileManager.default.removeItem(at: betaDir)
        }

        try Data("Alpha stays alive".utf8).write(to: alphaDir.appendingPathComponent("keep.txt"))
        try Data("Beta will vanish".utf8).write(to: betaDir.appendingPathComponent("gone.txt"))

        let alphaVol = LocalFilesystemVolume(name: "Alpha", volumeID: 1, rootPath: alphaDir, readOnly: false)
        let betaVol = LocalFilesystemVolume(name: "Beta", volumeID: 2, rootPath: betaDir, readOnly: false)
        let config = AFPServerConfig(
            serverName: "LiveRemove Server",
            enableAppleTalk: false,
            enableTCP: true,
            tcpHost: "127.0.0.1",
            tcpPort: 0,
            advertisedTCPAddresses: ["127.0.0.1"],
            enableBonjour: false,
            enableSLP: false,
            allowGuest: true,
            volumeAccess: [1: AFPVolumeAccess(guestReadOnly: false), 2: AFPVolumeAccess(guestReadOnly: false)]
        )

        let server = try await AFPServerCore(config: config, volumes: [alphaVol, betaVol])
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
        try await client.loginGuest()

        // Mount both Alpha and Beta, and open a fork on each
        let alphaVolID = try await client.openVolume(name: "Alpha")
        let betaVolID = try await client.openVolume(name: "Beta")
        let alphaFork = try await client.openFork(
            volumeID: alphaVolID,
            directoryID: 2,
            path: "keep.txt",
            resourceFork: false,
            accessMode: .readOnly
        )
        let betaFork = try await client.openFork(
            volumeID: betaVolID,
            directoryID: 2,
            path: "gone.txt",
            resourceFork: false,
            accessMode: .readWrite
        )

        // Remove Beta live
        let removed = await server.removeVolume(volumeID: betaVolID)
        #expect(removed == true)

        // 1. FPGetSrvrParms no longer advertises Beta
        let remaining = try await client.getVolumes()
        #expect(remaining.map(\.name) == ["Alpha"])

        // 2. New FPOpenVol("Beta") is rejected after live removal
        do {
            _ = try await client.openVolume(name: "Beta")
            Issue.record("Expected FPOpenVol('Beta') to fail after live removal")
        } catch let err as AFPError {
            #expect(err.resultCode == AFPResultCode.objectNotFound.rawValue)
        }

        // 3. Stale Beta fork & volume handles fail cleanly with kFPParamErr (-5019)
        do {
            _ = try await client.read(forkRefNum: betaFork, offset: 0, length: 16)
            Issue.record("Expected FPRead on invalidated fork to fail with kFPParamErr")
        } catch let err as AFPError {
            #expect(err.resultCode == AFPResultCode.paramErr.rawValue)
        }

        do {
            _ = try await client.write(forkRefNum: betaFork, offset: 0, data: Data("nope".utf8))
            Issue.record("Expected FPWrite on invalidated fork to fail with kFPParamErr")
        } catch let err as AFPError {
            #expect(err.resultCode == AFPResultCode.paramErr.rawValue)
        }

        do {
            _ = try await client.enumerate(volumeID: betaVolID, directoryID: 2)
            Issue.record("Expected FPEnumerate on invalidated volumeID to fail with kFPParamErr")
        } catch let err as AFPError {
            #expect(err.resultCode == AFPResultCode.paramErr.rawValue)
        }

        // 4. Alpha volume and its already-open fork remain completely unaffected!
        let alphaBytes = try await client.read(forkRefNum: alphaFork, offset: 0, length: 64)
        #expect(String(decoding: alphaBytes, as: UTF8.self) == "Alpha stays alive")
        try await client.closeFork(alphaFork)

        try await client.createFile(volumeID: alphaVolID, directoryID: 2, name: "still-writable.txt")
        let alphaItems = try await client.enumerate(volumeID: alphaVolID, directoryID: 2)
        #expect(alphaItems.map(\.name).sorted() == ["keep.txt", "still-writable.txt"])

        try await client.closeVolume(alphaVolID)
        await client.disconnect()
        await server.stop()
        serverTask.cancel()
    }

    // MARK: - 3. Live Read-Only Toggle & Live Rename

    @Test("Live read-only toggle enforces write rejection on active sessions and already-open write forks; live rename updates advertised name")
    func liveReadOnlyToggleAndRename() async throws {
        let rootDir = try makeTempDir("ro-toggle")
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let vol = LocalFilesystemVolume(name: "Editable", volumeID: 1, rootPath: rootDir, readOnly: false)
        let config = AFPServerConfig(
            serverName: "LiveEdit Server",
            enableAppleTalk: false,
            enableTCP: true,
            tcpHost: "127.0.0.1",
            tcpPort: 0,
            advertisedTCPAddresses: ["127.0.0.1"],
            enableBonjour: false,
            enableSLP: false,
            allowGuest: true,
            volumeAccess: [1: AFPVolumeAccess(guestReadOnly: false)]
        )

        let server = try await AFPServerCore(config: config, volumes: [vol])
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
        try await client.loginGuest()

        let volID = try await client.openVolume(name: "Editable")
        try await client.createFile(volumeID: volID, directoryID: 2, name: "notes.txt")
        let writeFork = try await client.openFork(
            volumeID: volID,
            directoryID: 2,
            path: "notes.txt",
            resourceFork: false,
            accessMode: .readWrite
        )
        let written1 = try await client.write(forkRefNum: writeFork, offset: 0, data: Data("v1".utf8))
        #expect(written1 == 2)

        // Toggle volume read-only LIVE while session & write fork remain open
        let toggledRO = await server.updateVolume(volumeID: volID, isReadOnly: true)
        #expect(toggledRO == true)

        // FPWrite on already-open write fork must fail with kFPVolLocked (-5031)
        do {
            _ = try await client.write(forkRefNum: writeFork, offset: 2, data: Data("v2".utf8))
            Issue.record("Expected FPWrite on open fork to fail with kFPVolLocked after live read-only toggle")
        } catch let err as AFPError {
            #expect(err.resultCode == AFPResultCode.volLocked.rawValue)
        }

        // FPCreateFile must also fail with kFPVolLocked (-5031)
        do {
            try await client.createFile(volumeID: volID, directoryID: 2, name: "blocked.txt")
            Issue.record("Expected FPCreateFile to fail with kFPVolLocked after live read-only toggle")
        } catch let err as AFPError {
            #expect(err.resultCode == AFPResultCode.volLocked.rawValue)
        }

        // FPGetVolParms(bitmap=0x0001 attributes) reports ReadOnly bit (0x0001) set
        let roParmsReply = try await client.command([0x11, 0x00, 0x00, 0x01, 0x00, 0x01])
        try #require(roParmsReply.count >= 4)
        let roAttrs = UInt16(roParmsReply[2]) << 8 | UInt16(roParmsReply[3])
        #expect((roAttrs & 0x0001) != 0)

        // Toggle back to read-write AND rename volume LIVE
        let restored = await server.updateVolume(volumeID: volID, name: "RenamedShare", isReadOnly: false)
        #expect(restored == true)

        // FPGetSrvrParms immediately advertises the new name
        let listed = try await client.getVolumes()
        #expect(listed.map(\.name) == ["RenamedShare"])

        // FPGetVolParms(bitmap=0x0001) clears ReadOnly bit (0x0001)
        let rwParmsReply = try await client.command([0x11, 0x00, 0x00, 0x01, 0x00, 0x01])
        try #require(rwParmsReply.count >= 4)
        let rwAttrs = UInt16(rwParmsReply[2]) << 8 | UInt16(rwParmsReply[3])
        #expect((rwAttrs & 0x0001) == 0)

        // Writes succeed again on both the open fork and new files
        let written2 = try await client.write(forkRefNum: writeFork, offset: 2, data: Data("v2".utf8))
        #expect(written2 == 4)
        try await client.closeFork(writeFork)
        try await client.createFile(volumeID: volID, directoryID: 2, name: "allowed-again.txt")

        try await client.closeVolume(volID)
        await client.disconnect()
        await server.stop()
        serverTask.cancel()
    }

    // MARK: - 4. Verified P2P Peer Guest Bypass

    @Test("FPGetSrvrInfo & FPLogin accept Guest for verified P2P peers when allowGuest == false while rejecting local LAN Guest")
    func p2pPeerGuestBypassWhenAllowGuestFalse() async throws {
        let pubDir = try makeTempDir("p2p-pub")
        let privDir = try makeTempDir("p2p-priv")
        defer {
            try? FileManager.default.removeItem(at: pubDir)
            try? FileManager.default.removeItem(at: privDir)
        }

        let pubVol = LocalFilesystemVolume(name: "PeerShare", volumeID: 1, rootPath: pubDir, readOnly: false)
        let privVol = LocalFilesystemVolume(name: "LANOnly", volumeID: 2, rootPath: privDir, readOnly: false)

        var config = AFPServerConfig(
            serverName: "Protected LAN Server",
            enableAppleTalk: false,
            enableTCP: true,
            tcpHost: "127.0.0.1",
            tcpPort: 0,
            advertisedTCPAddresses: ["127.0.0.1"],
            enableBonjour: false,
            enableSLP: false,
            supportedUAMs: AFPServerUAM.allNames,
            allowGuest: false,
            users: [AFPServerUser(username: "owner", password: "secret")]
        )
        config.volumeAccess = [
            1: AFPVolumeAccess(guestAllowed: false, guestReadOnly: false, p2pAudience: .publicReadOnly),
            2: AFPVolumeAccess(guestAllowed: false, guestReadOnly: false, p2pAudience: .localLANOnly),
        ]

        // A. Verify advertisedUAMs & FPGetSrvrInfo payload UAM list by origin
        let trustedOrigin = AFPSessionOrigin.p2pTrusted(peerID: "peer-alice", displayName: "Alice's Mac")
        let publicOrigin = AFPSessionOrigin.p2pPublicGuest(peerID: "peer-guest", displayName: "Visitor")
        #expect(!config.advertisedUAMs(for: .localLAN).contains("No User Authent"))
        #expect(config.advertisedUAMs(for: trustedOrigin).contains("No User Authent"))
        #expect(config.advertisedUAMs(for: publicOrigin).contains("No User Authent"))

        let server = try await AFPServerCore(config: config, volumes: [pubVol, privVol])
        let lanInfoData = await server.buildServerInfo(forTCP: false, tcpPort: nil, origin: .localLAN)
        let p2pInfoData = await server.buildServerInfo(forTCP: false, tcpPort: nil, origin: trustedOrigin)
        let lanInfo = try AFPServerInfo(data: lanInfoData)
        let p2pInfo = try AFPServerInfo(data: p2pInfoData)
        #expect(!lanInfo.uamList.contains("No User Authent"))
        #expect(p2pInfo.uamList.contains("No User Authent"))
        // The TCP address is for the local network only.
        #expect(lanInfo.serverFlags.contains(.supportsTCP) && !lanInfo.networkAddresses.isEmpty)
        #expect(!p2pInfo.serverFlags.contains(.supportsTCP) && p2pInfo.networkAddresses.isEmpty)
        #expect(!p2pInfo.afpVersions.contains("AFP2.2"))

        // B. Direct AFPSessionHandler: local LAN Guest login is rejected with kFPBadUAM (-5002)
        let guestLoginCmd = AFPIncomingCommand(
            commandCode: 0x12,
            payload: AFPCommandBuilder.loginGuest(afpVersion: "AFPVersion 2.1")
        )
        let getSrvrParmsCmd = AFPIncomingCommand(commandCode: 0x10, payload: Data([0x10, 0x00]))
        let openPeerShareCmd = AFPIncomingCommand(
            commandCode: 0x18,
            payload: AFPCommandBuilder.openVolume(name: "PeerShare")
        )
        let openLANOnlyCmd = AFPIncomingCommand(
            commandCode: 0x18,
            payload: AFPCommandBuilder.openVolume(name: "LANOnly")
        )

        let lanSession = OriginScriptedSession(
            sessionID: 1,
            origin: .localLAN,
            commands: [guestLoginCmd]
        )
        let lanHandler = AFPSessionHandler(
            session: lanSession,
            id: 1,
            config: config,
            shared: AFPServerSharedState(users: config.users, volumes: [pubVol, privVol], volumeAccess: config.volumeAccess)
        )
        await lanHandler.run()
        try #require(lanSession.responses.count == 1)
        #expect(lanSession.responses[0].errorCode == AFPResultCode.badUAM.rawValue)

        // C. Verified .p2pTrusted Guest login succeeds, sees ONLY PeerShare, mounts PeerShare, rejects LANOnly
        let trustedSession = OriginScriptedSession(
            sessionID: 2,
            origin: trustedOrigin,
            commands: [guestLoginCmd, getSrvrParmsCmd, openPeerShareCmd, openLANOnlyCmd]
        )
        let trustedHandler = AFPSessionHandler(
            session: trustedSession,
            id: 2,
            config: config,
            shared: AFPServerSharedState(users: config.users, volumes: [pubVol, privVol], volumeAccess: config.volumeAccess)
        )
        await trustedHandler.run()
        try #require(trustedSession.responses.count == 4)
        #expect(trustedSession.responses[0].errorCode == 0)
        #expect(trustedSession.responses[1].errorCode == 0)
        // FPGetSrvrParms: 4B timestamp + 1B count (1) + 1B flags + 1B len + "PeerShare"
        #expect(trustedSession.responses[1].payload.count >= 5)
        #expect(trustedSession.responses[1].payload[4] == 1)
        #expect(trustedSession.responses[2].errorCode == 0)
        #expect(trustedSession.responses[3].errorCode == AFPResultCode.accessDenied.rawValue)

        // D. Verified .p2pPublicGuest Guest login also succeeds when allowGuest == false
        let publicSession = OriginScriptedSession(
            sessionID: 3,
            origin: publicOrigin,
            commands: [guestLoginCmd, getSrvrParmsCmd, openPeerShareCmd]
        )
        let publicHandler = AFPSessionHandler(
            session: publicSession,
            id: 3,
            config: config,
            shared: AFPServerSharedState(users: config.users, volumes: [pubVol, privVol], volumeAccess: config.volumeAccess)
        )
        await publicHandler.run()
        try #require(publicSession.responses.count == 3)
        #expect(publicSession.responses[0].errorCode == 0)
        #expect(publicSession.responses[1].errorCode == 0)
        #expect(publicSession.responses[2].errorCode == 0)

        // E. Live TCP/DSI loopback: LAN TCP Guest login is still rejected when allowGuest == false
        let serverTask = Task { try? await server.start() }
        await server.waitUntilListening()
        defer {
            Task {
                await server.stop()
                serverTask.cancel()
            }
        }
        let port = try #require(await server.boundTCPPort)
        let tcpClient = AFPClient(transport: DSITransport(host: "127.0.0.1", port: port))
        try await tcpClient.connect()
        let tcpInfo = try #require(await tcpClient.serverInfo)
        #expect(!tcpInfo.uamList.contains("No User Authent"))
        do {
            try await tcpClient.loginGuest()
            Issue.record("Expected local TCP Guest login to be rejected when allowGuest == false")
        } catch AFPError.unsupportedUAM {
            // Client refuses because FPGetSrvrInfo omitted "No User Authent"
        }
        // Even if a LAN client bypasses FPGetSrvrInfo and sends raw FPLogin("No User Authent"),
        // the server rejects it with kFPBadUAM (-5002).
        do {
            _ = try await tcpClient.command(Array(AFPCommandBuilder.loginGuest(afpVersion: "AFP2.2")))
            Issue.record("Expected raw wire Guest login over LAN TCP to fail with kFPBadUAM (-5002)")
        } catch let err as AFPError {
            #expect(err.resultCode == AFPResultCode.badUAM.rawValue)
        }
        // Registered user still logs in cleanly over TCP
        try await tcpClient.login(username: "owner", password: "secret")
        let tcpVols = try await tcpClient.getVolumes()
        #expect(tcpVols.map(\.name) == ["PeerShare", "LANOnly"])
        await tcpClient.disconnect()

        await server.stop()
        serverTask.cancel()
    }

    // MARK: - 5. FPMapID / FPMapName do not enumerate usernames for guests or P2P peers

    @Test("FPMapID and FPMapName only map the caller's own user for guests and non-LAN sessions")
    func mapIDAndMapNameDoNotEnumerateUsers() async throws {
        let rootDir = try makeTempDir("mapid")
        defer { try? FileManager.default.removeItem(at: rootDir) }
        let volume = LocalFilesystemVolume(name: "Vol", volumeID: 1, rootPath: rootDir, readOnly: false)
        var config = AFPServerConfig(
            serverName: "MapID Server",
            enableAppleTalk: false,
            enableTCP: false,
            enableBonjour: false,
            enableSLP: false,
            supportedUAMs: AFPServerUAM.allNames,
            allowGuest: true,
            users: [
                AFPServerUser(username: "alice", password: "pw"),
                AFPServerUser(username: "backup", password: "pw2"),
            ]
        )
        // The scripted session has no AppleTalk address, so it counts as TCP; allow cleartext there.
        config.transportUAMPolicy = AFPTransportUAMPolicy(tcpUAMs: AFPServerUAM.allNames)

        func mapID(_ function: UInt8, _ id: UInt32) -> AFPIncomingCommand {
            var payload = Data([0x15, function])
            payload.append(contentsOf: [UInt8(id >> 24), UInt8((id >> 16) & 0xFF), UInt8((id >> 8) & 0xFF), UInt8(id & 0xFF)])
            return AFPIncomingCommand(commandCode: 0x15, payload: payload)
        }
        func mapNamePascal(_ name: String) -> AFPIncomingCommand {
            var payload = Data([0x16, 0x03, UInt8(name.utf8.count)])
            payload.append(contentsOf: Array(name.utf8))
            return AFPIncomingCommand(commandCode: 0x16, payload: payload)
        }
        func mapNameUTF8(_ name: String) -> AFPIncomingCommand {
            var payload = Data([0x16, 0x01])
            payload.append(contentsOf: [UInt8(name.utf8.count >> 8), UInt8(name.utf8.count & 0xFF)])
            payload.append(contentsOf: Array(name.utf8))
            return AFPIncomingCommand(commandCode: 0x16, payload: payload)
        }
        func run(origin: AFPSessionOrigin, login: Data, _ commands: [AFPIncomingCommand]) async -> [AFPServerResponse] {
            let session = OriginScriptedSession(
                origin: origin,
                commands: [AFPIncomingCommand(commandCode: 0x12, payload: login)] + commands
            )
            let handler = AFPSessionHandler(
                session: session,
                id: 1,
                config: config,
                shared: AFPServerSharedState(users: config.users, volumes: [volume], volumeAccess: config.volumeAccess)
            )
            await handler.run()
            return session.responses
        }
        func pascalName(_ response: AFPServerResponse) -> String {
            let len = Int(response.payload[0])
            return String(decoding: response.payload[1..<(1 + len)], as: UTF8.self)
        }

        let guestLogin = AFPCommandBuilder.loginGuest(afpVersion: "AFP3.1")
        let notFound = AFPResultCode.itemNotFound.rawValue
        let probes = [
            mapID(1, 0), mapID(1, 2), mapID(1, 3), mapID(3, 3),
            mapNamePascal("backup"), mapNameUTF8("alice"), mapNamePascal("guest"),
        ]

        // Guests (LAN, trusted P2P peer, public P2P guest) learn nothing beyond the guest ID 0.
        let guestOrigins: [AFPSessionOrigin] = [
            .localLAN,
            .p2pTrusted(peerID: "peer-alice", displayName: "Alice's Mac"),
            .p2pPublicGuest(peerID: "peer-guest", displayName: "Visitor"),
        ]
        for origin in guestOrigins {
            let responses = await run(origin: origin, login: guestLogin, probes)
            try #require(responses.count == 1 + probes.count)
            #expect(responses[0].errorCode == 0)
            #expect(responses[1].errorCode == 0)
            #expect(responses[1].payload == Data([0]))
            for response in responses[2...] {
                #expect(response.errorCode == notFound)
            }
        }

        // A registered user over a P2P origin maps only their own ID and name.
        let aliceLogin = AFPCommandBuilder.loginCleartext(afpVersion: "AFP3.1", username: "alice", password: "pw")
        let p2pUser = await run(
            origin: .p2pTrusted(peerID: "peer-alice", displayName: "Alice's Mac"),
            login: aliceLogin,
            [mapID(1, 2), mapID(1, 3), mapNamePascal("ALICE"), mapNamePascal("backup"), mapNameUTF8("backup")]
        )
        try #require(p2pUser.count == 6)
        #expect(p2pUser[0].errorCode == 0)
        #expect(p2pUser[1].errorCode == 0)
        #expect(pascalName(p2pUser[1]) == "alice")
        #expect(p2pUser[2].errorCode == notFound)
        #expect(p2pUser[3].errorCode == 0)
        #expect(p2pUser[3].payload == Data([0, 0, 0, 2]))
        #expect(p2pUser[4].errorCode == notFound)
        #expect(p2pUser[5].errorCode == notFound)

        // A registered LAN user keeps classic AppleShare mapping of every account.
        let lanUser = await run(
            origin: .localLAN,
            login: aliceLogin,
            [mapID(1, 2), mapID(1, 3), mapNamePascal("backup")]
        )
        try #require(lanUser.count == 4)
        #expect(lanUser[0].errorCode == 0)
        #expect(pascalName(lanUser[1]) == "alice")
        #expect(lanUser[2].errorCode == 0)
        #expect(pascalName(lanUser[2]) == "backup")
        #expect(lanUser[3].errorCode == 0)
        #expect(lanUser[3].payload == Data([0, 0, 0, 3]))
    }
}
#endif

@Suite("Volume names for older Macs")
struct ClassicVolumeNameTests {
    @Test("A volume with a long name is listed with a name that opens it")
    func longNames() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("aft-names-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let names = ["Accounting Department 2025 A", "Accounting Department 2025 B", "Short"]
        let shared = AFPServerSharedState(
            users: [],
            volumes: names.enumerated().map {
                LocalFilesystemVolume(name: $1, volumeID: UInt16($0 + 1), rootPath: root, readOnly: true)
            },
            volumeAccess: [:]
        )
        let encoding = MacScriptEncoding.macRoman
        let entries = shared.allVolumes()
        let listed = entries.map { encoding.decodeLossy(shared.classicName(of: $0, encoding: encoding)) }
        #expect(Set(listed).count == 3)
        #expect(listed.allSatisfy { $0.count <= 27 })
        #expect(listed[2] == "Short")
        for (entry, name) in zip(entries, listed) {
            #expect(shared.volume(named: name, classicEncoding: encoding)?.volumeID == entry.volumeID, "\(name)")
            #expect(shared.volume(named: entry.name)?.volumeID == entry.volumeID)
        }
    }
    @Test("The shortened name of a removed volume is not given to another one")
    func namesAreNotReused() {
        let root = FileManager.default.temporaryDirectory
        func volume(_ name: String, _ id: UInt16) -> LocalFilesystemVolume {
            LocalFilesystemVolume(name: name, volumeID: id, rootPath: root, readOnly: true)
        }
        let encoding = MacScriptEncoding.macRoman
        let shared = AFPServerSharedState(
            users: [],
            volumes: [volume("Accounting Department 2025 A", 1), volume("Accounting Department 2025 B", 2)],
            volumeAccess: [:]
        )
        func listed() -> [String] {
            shared.allVolumes().map { encoding.decodeLossy(shared.classicName(of: $0, encoding: encoding)) }
        }
        let before = listed()
        _ = shared.removeVolume(volumeID: 1)
        #expect(listed() == [before[1]])
        #expect(shared.volume(named: before[0], classicEncoding: encoding) == nil)

        // Shared again, it has a new ID and its old name.
        shared.addVolume(volume("Accounting Department 2025 A", 3))
        #expect(listed() == [before[1], before[0]])
    }
}
