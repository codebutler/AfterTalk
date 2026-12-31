// LiveP2PIntegrationTests.swift
// AppleTalkP2PTests
//
// End-to-end test over a Nostr relay on this computer: WebRTC DataChannel (libdatachannel),
// NBP discovery, AFPServerCore + AFPClient file download & upload, and revocation.
//
// It runs only when `AFTERTALK_P2P_TEST_RELAY` names a loopback relay, for example
// `ws://127.0.0.1:7777`. Tests never contact internet nodes, so any other host is refused and
// STUN is off.

import Foundation
import Testing
import Logging
import AppleTalkCore
import AppleTalkP2P
import AFPProtocol
import AFPServer

@Suite("P2P Integration over a Loopback Relay")
struct LiveP2PIntegrationTests {

    @Test("Nostr relay + WebRTC DataChannel + NBP + AFP download/upload + ACLs + Revocation")
    func fullLiveNostrAndAFPEndToEnd() async throws {
        guard let relay = ProcessInfo.processInfo.environment["AFTERTALK_P2P_TEST_RELAY"] else { return }
        let relayHost = URLComponents(string: relay)?.host
        try #require(relayHost == "127.0.0.1" || relayHost == "localhost", "The test relay must be on this computer")

        let aliceID = try NodeIdentity()
        let bobID = try NodeIdentity()
        let aliceStore = TrustStore(storageURL: nil)
        let bobStore = TrustStore(storageURL: nil)

        // Unique run suffix so directory discovery proves we found this Bob
        let runTag = String(UUID().uuidString.prefix(6))
        let aliceName = "AliceLive-\(runTag)"
        let bobName = "BobLive-\(runTag)"

        let aliceMgr = P2PManager(
            identity: aliceID,
            trustStore: aliceStore,
            config: P2PNodeConfig(displayName: aliceName, zoneName: "AliceLive", visibility: .unlisted, relays: [relay], powDifficulty: 8),
            enableSTUN: false
        )
        let bobMgr = P2PManager(
            identity: bobID,
            trustStore: bobStore,
            config: P2PNodeConfig(displayName: bobName, zoneName: "BobLive", visibility: .discoverable, relays: [relay], powDifficulty: 8),
            enableSTUN: false
        )

        print("[LIVE] Starting Bob & Alice on \(relay)")
        await bobMgr.start()
        await aliceMgr.start()
        defer {
            Task {
                await aliceMgr.stop()
                await bobMgr.stop()
            }
        }

        // 1. Wait for both nodes to connect to the relay
        var aliceRelays = 0
        var bobRelays = 0
        for _ in 0..<40 {
            aliceRelays = (await aliceMgr.snapshot()).connectedRelayCount
            bobRelays = (await bobMgr.snapshot()).connectedRelayCount
            if aliceRelays >= 1 && bobRelays >= 1 { break }
            try await Task.sleep(for: .milliseconds(250))
        }
        print("[LIVE] Relay connections: Alice=\(aliceRelays), Bob=\(bobRelays)")
        #expect(aliceRelays >= 1, "Alice failed to connect to the relay")
        #expect(bobRelays >= 1, "Bob failed to connect to the relay")

        // 2. Re-publish Bob's presence now that Alice is subscribed, and verify real Directory discovery!
        await bobMgr.setVisibility(.discoverable)
        var foundBobInDir = false
        for _ in 0..<30 {
            let dir = (await aliceMgr.snapshot()).directoryPeers
            if dir.contains(where: { $0.peerID == bobID.peerID && $0.displayName == bobName }) {
                foundBobInDir = true
                break
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        print("[LIVE] Directory discovery over the relay: foundBob=\(foundBobInDir)")
        #expect(foundBobInDir, "Alice did not discover Bob's signed presence card over the relay")

        // 3. Alice sends a real X25519-sealed Trust Request to Bob over the relay!
        _ = try await aliceMgr.sendTrustRequest(peerReference: bobID.peerCode, note: "Live Nostr test \(runTag)")
        var bobGotReq = false
        for _ in 0..<30 {
            if bobStore.incomingRequests.contains(where: { $0.peerID == aliceID.peerID }) {
                bobGotReq = true
                break
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        print("[LIVE] Sealed Trust Inbox over the relay: bobGotReq=\(bobGotReq)")
        #expect(bobGotReq, "Bob did not receive Alice's sealed Trust Request over the relay")

        // 4. Bob approves Alice -> real pairwise ECDH SDP offer/answer over the relay -> real WebRTCDataChannelTransport!
        _ = try await bobMgr.approveRequest(
            peerID: aliceID.peerID,
            permissions: PeerPermissions(allowAppleShare: true, allowPrinting: false, allowRouterBridge: false),
            shareOverrides: ["DropBox": .readWrite, "Secret": .hidden]
        )

        var aState: PeerConnectionState = .offline
        var bState: PeerConnectionState = .offline
        for _ in 0..<40 {
            aState = (await aliceMgr.snapshot()).connectionStates[bobID.peerID] ?? .offline
            bState = (await bobMgr.snapshot()).connectionStates[aliceID.peerID] ?? .offline
            if aState.isConnected && bState.isConnected { break }
            try await Task.sleep(for: .milliseconds(250))
        }
        print("[LIVE] WebRTC DataChannel tunnel state: Alice=\(aState.displayLabel), Bob=\(bState.displayLabel)")
        #expect(aState.isConnected, "Alice did not reach connected state over real WebRTC DataChannel")
        #expect(bState.isConnected, "Bob did not reach connected state over real WebRTC DataChannel")

        // 5. Start a REAL AFPServerCore on Bob backed by `bobMgr.datagramService` with DropBox (R/W) & Secret (Hidden)
        let tmpRoot = FileManager.default.temporaryDirectory.appendingPathComponent("live-p2p-afp-\(runTag)")
        let dropDir = tmpRoot.appendingPathComponent("DropBox")
        let secretDir = tmpRoot.appendingPathComponent("Secret")
        try FileManager.default.createDirectory(at: dropDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: secretDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpRoot) }

        let bobPayload = Data((0..<12_288).map { UInt8(($0 * 37 + 13) & 0xFF) })
        try bobPayload.write(to: dropDir.appendingPathComponent("HelloFromBob.bin"))
        try Data("Top secret".utf8).write(to: secretDir.appendingPathComponent("Secrets.txt"))

        let volDrop = LocalFilesystemVolume(name: "DropBox", volumeID: 1, rootPath: dropDir, readOnly: false)
        let volSecret = LocalFilesystemVolume(name: "Secret", volumeID: 2, rootPath: secretDir, readOnly: false)

        var afpConfig = AFPServerConfig(
            serverName: bobName,
            interface: "p2p",
            localNode: bobID.defaultVirtualNode,
            network: bobID.defaultVirtualNetwork,
            enableAppleTalk: true,
            enableTCP: false,
            allowGuest: true
        )
        afpConfig.dynamicAccessResolver = bobMgr.makeAFPAccessResolver { vid in
            if vid == 1 { return ("DropBox", .trustedReadOnly, false) }
            if vid == 2 { return ("Secret", .localLANOnly, false) }
            return nil
        }
        afpConfig.sessionOriginResolver = { addr in
            guard let net = addr?.network, net != 0 else { return .localLAN }
            // Tag Alice's virtual network as verified .p2pTrusted
            return .p2pTrusted(peerID: aliceID.peerID, displayName: aliceName)
        }

        let bobIO = bobMgr.datagramService
        let afpServer = try await AFPServerCore(
            config: afpConfig,
            volumes: [volDrop, volSecret],
            ioFactory: { bobIO }
        )
        await bobMgr.attachAFPServer(afpServer)
        let serverTask = Task {
            try? await afpServer.start()
        }
        await afpServer.waitUntilListening()
        defer {
            serverTask.cancel()
            Task { await afpServer.stop() }
        }

        // 6. Real AFPClient over AppleTalkTransport using `aliceMgr.datagramService` connects directly to Bob's SLS!
        let bobSLS = AppleTalkAddress(network: bobID.defaultVirtualNetwork, node: bobID.defaultVirtualNode, socket: 250)
        let aliceIO = aliceMgr.datagramService
        let aspTransport = AppleTalkTransport(
            interface: "p2p",
            serverSLS: bobSLS,
            sourceSocket: 0x35,
            localNode: aliceID.defaultVirtualNode,
            ioFactory: { aliceIO }
        )
        let client = AFPClient(transport: aspTransport)
        try await client.connect()
        try await client.loginGuest()

        // Verify FPGetSrvrParms returns ONLY "DropBox" and HIDES "Secret"!
        let volumes = try await client.getVolumes()
        let volNames = volumes.map { $0.name }
        print("[LIVE] Alice sees AFP volumes over P2P: \(volNames)")
        #expect(volNames.contains("DropBox"))
        #expect(!volNames.contains("Secret"), "Hidden localLANOnly share MUST NOT be visible to P2P peer!")

        // Verify direct FPOpenVol("Secret") is also refused!
        var secretRefused = false
        do {
            _ = try await client.openVolume(name: "Secret")
        } catch {
            secretRefused = true
        }
        print("[LIVE] Direct FPOpenVol('Secret') refused=\(secretRefused)")
        #expect(secretRefused, "Hidden share must refuse FPOpenVol even if client guesses its name!")

        // Verify Bob's AFPServerCore attributes the live session to Alice's display name!
        let liveSessions = await afpServer.sessions()
        print("[LIVE] Bob's active AFP sessions: \(liveSessions.map { "\($0.peerDisplayName ?? $0.clientDescription)" })")
        #expect(liveSessions.contains { $0.peerID == aliceID.peerID && $0.peerDisplayName == aliceName })

        // Mount DropBox, download 12KB HelloFromBob.bin, verify byte-for-byte identical!
        let volID = try await client.openVolume(name: "DropBox")
        let files = try await client.enumerate(volumeID: volID, directoryID: 2)
        #expect(files.contains { $0.name == "HelloFromBob.bin" })

        let readFork = try await client.openFork(volumeID: volID, directoryID: 2, path: "HelloFromBob.bin", resourceFork: false, accessMode: .readOnly)
        var downloaded = Data()
        var offset: Int32 = 0
        while true {
            let chunk = try await client.read(forkRefNum: readFork, offset: offset, length: 4096)
            if chunk.isEmpty { break }
            downloaded.append(chunk)
            offset += Int32(chunk.count)
            if downloaded.count >= bobPayload.count { break }
        }
        try await client.closeFork(readFork)
        print("[LIVE] Downloaded \(downloaded.count) bytes from Bob over real Nostr+UDP P2P tunnel (match=\(downloaded == bobPayload))")
        #expect(downloaded == bobPayload)

        // Upload a file from Alice back to Bob's DropBox and verify on Bob's disk!
        let alicePayload = Data("Hello Bob from Alice over real serverless P2P AppleTalk! \(runTag)".utf8)
        try await client.createFile(volumeID: volID, directoryID: 2, name: "FromAlice.txt")
        let writeFork = try await client.openFork(volumeID: volID, directoryID: 2, path: "FromAlice.txt", resourceFork: false, accessMode: .readWrite)
        _ = try await client.write(forkRefNum: writeFork, offset: 0, data: alicePayload)
        try await client.closeFork(writeFork)

        let diskData = try Data(contentsOf: dropDir.appendingPathComponent("FromAlice.txt"))
        print("[LIVE] Uploaded \(diskData.count) bytes to Bob's disk (match=\(diskData == alicePayload))")
        #expect(diskData == alicePayload)

        // 7. Bob revokes Alice -> active AFP session & P2P tunnel drop immediately!
        await bobMgr.revokePeer(peerID: aliceID.peerID)
        let revokeDeadline = ContinuousClock.now + .seconds(5)
        var postRevokeSessions = await afpServer.sessions()
        while !postRevokeSessions.isEmpty && ContinuousClock.now < revokeDeadline {
            try await Task.sleep(for: .milliseconds(25))
            postRevokeSessions = await afpServer.sessions()
        }
        print("[LIVE] Post-revocation AFP sessions on Bob: \(postRevokeSessions.count)")
        #expect(postRevokeSessions.isEmpty)

        await client.disconnect()
        await afpServer.stop()
        await aliceMgr.stop()
        await bobMgr.stop()
    }
}
