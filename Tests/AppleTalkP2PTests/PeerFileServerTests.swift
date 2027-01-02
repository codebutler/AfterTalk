// PeerFileServerTests.swift
// AppleTalkP2PTests
//
// The desktop app's file server and Chooser on the links to peers, with no network interface and no LAN
// bridge (docs/P2P_PROTOCOL.md §7.2).

import AFPProtocol
import AFPSession
import AppleTalkCore
import Foundation
import Testing
import TestSupport
@testable import AFPServer
@testable import AppleTalkP2P

@Suite("File server for peers", .serialized, .timeLimit(.minutes(1)))
struct PeerFileServerTests {
    private func manager(
        _ id: NodeIdentity, _ store: TrustStore, _ name: String, _ hub: InMemorySignalingHub, _ net: InMemoryPeerNetwork
    ) async -> P2PManager {
        P2PManager(
            identity: id, trustStore: store,
            config: P2PNodeConfig(displayName: name, zoneName: name, visibility: .unlisted, powDifficulty: 1),
            signaling: await hub.makeClient(), inMemoryPeerNetwork: net, enableSTUN: false
        )
    }

    private func poll(_ what: String, _ condition: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(15)
        while ContinuousClock.now < deadline {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        Issue.record("Timed out: \(what)")
    }

    /// Looks up `=:AFPServer@*` like the Chooser does.
    private func lookUpServers(from node: AppleTalkSocketHost) async throws -> [NBPTuple] {
        let socket = try node.openSocket()
        defer { socket.closeNow() }
        let reply = Task { () -> [NBPTuple] in
            while let datagram = try? await socket.readDDP() {
                let tuples = NBPParser.parseLookupReply(datagram.payload)
                if !tuples.isEmpty { return tuples }
            }
            return []
        }
        try await socket.sendDDP(
            destination: AppleTalkAddress(network: 0, node: 0xFF, socket: NBPConstants.nisSocket),
            sourceSocket: socket.number, protocolType: DDPConstants.protocolNBP,
            payload: NBPBuilder.lookupPacket(
                object: "=", type: "AFPServer", zone: "*", id: 7, address: socket.boundAddress
            )
        )
        let timeout = Task {
            try await Task.sleep(for: .milliseconds(500))
            socket.closeNow()
        }
        defer { timeout.cancel() }
        return await reply.value
    }

    @Test("A peer finds the attached file server, copies files both ways, and loses it when it is detached")
    func peerFindsAndUsesServer() async throws {
        let hub = InMemorySignalingHub()
        let net = InMemoryPeerNetwork()
        let (aliceID, bobID) = (try NodeIdentity(), try NodeIdentity())
        let bobStore = TrustStore(storageURL: nil)
        let alice = await manager(aliceID, TrustStore(storageURL: nil), "Alice", hub, net)
        let bob = await manager(bobID, bobStore, "Bob", hub, net)

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("peer-afp-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let payload = Data((0..<12_288).map { UInt8(truncatingIfNeeded: $0 &* 37 &+ 13) })
        try payload.write(to: root.appendingPathComponent("From Bob"))

        // Bob's server listens on TCP only, as on a Mac where AfterTalk may not use the network interfaces.
        var config = AFPServerConfig(serverName: "Bob's Mac", enableAppleTalk: false, enableTCP: true, allowGuest: true)
        config.tcpPort = 0
        config.tcpHost = "127.0.0.1"
        config.enableBonjour = false
        config.enableSLP = false
        config.dynamicAccessResolver = bob.makeAFPAccessResolver { _ in ("Shared", .trustedReadWrite, false) }
        bob.addPeerChecks(to: &config)
        let server = try await AFPServerCore(
            config: config,
            volumes: [LocalFilesystemVolume(name: "Shared", volumeID: 1, rootPath: root, readOnly: false)]
        )
        let serving = Task { try await server.start() }
        defer { serving.cancel() }
        #expect(await server.waitUntilListening())

        await alice.start()
        await bob.start()
        let aliceNode = try await alice.startAppleTalkNode()
        let bobNode = try await bob.startAppleTalkNode()
        await bob.attachAFPServer(server, offersToPeers: true)

        _ = try await alice.sendTrustRequest(peerReference: bobID.peerCode, note: "")
        try await poll("Bob gets the request") { !bobStore.incomingRequests.isEmpty }
        _ = try await bob.approveRequest(
            peerID: aliceID.peerID, permissions: PeerPermissions(allowAppleShare: true), shareOverrides: [:]
        )
        try await poll("both links are up") {
            let states = (await alice.snapshot().connectionStates, await bob.snapshot().connectionStates)
            return states.0[bobID.peerID]?.isConnected == true && states.1[aliceID.peerID]?.isConnected == true
        }

        // Alice lets Bob use nothing here. That must not keep her from what Bob shares.
        await alice.updatePeerPermissions(peerID: bobID.peerID) {
            $0 = PeerPermissions(allowAppleShare: false, allowPrinting: false, allowRouterBridge: false)
        }

        var found: [NBPTuple] = []
        try await poll("Alice finds Bob's server") {
            found = try await lookUpServers(from: aliceNode)
            return !found.isEmpty
        }
        let entry = try #require(found.first)
        #expect(found.count == 1)
        #expect(entry.object == "Bob's Mac")
        #expect(entry.network == bobID.defaultVirtualNetwork)
        #expect(entry.socket == P2PManager.afpSocket)

        let socket = try aliceNode.openSocket()
        let client = AFPClient(transport: AppleTalkTransport(
            interface: PeerAppleTalkNode.interface,
            serverSLS: AppleTalkAddress(network: entry.network, node: entry.node, socket: entry.socket),
            sourceSocket: 0, localNode: 0, ioFactory: { socket }
        ))
        try await client.connect()
        try await client.loginGuest()
        #expect(try await client.getVolumes().map(\.name) == ["Shared"])
        #expect(await server.sessions().first?.peerID == aliceID.peerID)
        let volume = try await client.openVolume(name: "Shared")
        let fork = try await client.openFork(
            volumeID: volume, directoryID: 2, path: "From Bob", resourceFork: false, accessMode: .readOnly
        )
        var copied = Data()
        while copied.count < payload.count {
            let chunk = try await client.read(forkRefNum: fork, offset: Int32(copied.count), length: 4096)
            if chunk.isEmpty { break }
            copied.append(chunk)
        }
        try await client.closeFork(fork)
        #expect(copied == payload)

        try await client.createFile(volumeID: volume, directoryID: 2, name: "From Alice")
        let writeFork = try await client.openFork(
            volumeID: volume, directoryID: 2, path: "From Alice", resourceFork: false, accessMode: .readWrite
        )
        // One FPWrite takes at most one ASP quantum, and returns where the next one starts.
        var written: Int32 = 0
        while Int(written) < payload.count {
            let end = try await client.write(
                forkRefNum: writeFork, offset: written, data: Data(payload.dropFirst(Int(written)))
            )
            try #require(end > written)
            written = end
        }
        try await client.closeFork(writeFork)
        #expect(try Data(contentsOf: root.appendingPathComponent("From Alice")) == payload)

        // Alice can also open an ADSP connection to Bob, as to a StyleWriter that he shares, but not Bob to her.
        let listener = try await ADSPListener.listen(on: bobNode.openSocket())
        async let accepted = listener.accept()
        let caller = try await ADSPConnection.connect(to: #require(listener.localAddress), over: aliceNode.openSocket())
        try await caller.send(Data("Hello".utf8), eom: true)
        #expect(try await accepted.receive()?.data == Data("Hello".utf8))
        let aliceListener = try await ADSPListener.listen(on: aliceNode.openSocket())
        let aliceAddress = try #require(aliceListener.localAddress)
        await #expect(throws: (any Error).self) {
            try await ADSPConnection.connect(
                to: aliceAddress, over: bobNode.openSocket(),
                configuration: ADSPConfiguration(openRetryInterval: .milliseconds(50), maxOpenRetries: 2)
            )
        }
        await caller.close()
        await listener.close()
        await aliceListener.close()

        // Detaching ends the session, and the server still serves the local network.
        #expect(await server.sessions().count == 1)
        await bob.attachAFPServer(nil)
        #expect(await server.sessions().isEmpty)
        #expect(try await lookUpServers(from: aliceNode).isEmpty)
        await client.disconnect()
        #expect(await server.waitUntilListening(), "The server still serves the local network")

        await server.stop()
        await alice.stop()
        await bob.stop()
    }

    @Test("A local computer that uses a peer's network number gets no more than it would with its own", arguments: [false, true])
    func peerNumberOnLocalNetwork(guestsAllowed: Bool) async throws {
        let hub = InMemorySignalingHub()
        let net = InMemoryPeerNetwork()
        let (aliceID, bobID) = (try NodeIdentity(), try NodeIdentity())
        let bobStore = TrustStore(storageURL: nil)
        let alice = await manager(aliceID, TrustStore(storageURL: nil), "Alice", hub, net)
        let bob = await manager(bobID, bobStore, "Bob", hub, net)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("spoof-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("secret".utf8).write(to: root.appendingPathComponent("Private"))

        // One user with a password.
        var config = AFPServerConfig(serverName: "Bob's Mac", enableAppleTalk: false, enableTCP: true, allowGuest: guestsAllowed)
        config.users = [AFPServerUser(username: "bob", password: "correct horse")]
        config.volumeAccess = [1: AFPVolumeAccess(guestAllowed: guestsAllowed)]
        config.tcpPort = 0
        config.tcpHost = "127.0.0.1"
        config.enableBonjour = false
        config.enableSLP = false
        config.dynamicAccessResolver = bob.makeAFPAccessResolver { _ in ("Shared", .trustedReadWrite, false) }
        bob.addPeerChecks(to: &config)
        let server = try await AFPServerCore(
            config: config,
            volumes: [LocalFilesystemVolume(name: "Shared", volumeID: 1, rootPath: root, readOnly: false)]
        )
        let serving = Task { try await server.start() }
        defer { serving.cancel() }
        #expect(await server.waitUntilListening())
        await alice.start(); await bob.start()
        _ = try await alice.startAppleTalkNode()
        _ = try await bob.startAppleTalkNode()
        await bob.attachAFPServer(server, offersToPeers: true)
        _ = try await alice.sendTrustRequest(peerReference: bobID.peerCode, note: "")
        try await poll("request") { !bobStore.incomingRequests.isEmpty }
        _ = try await bob.approveRequest(
            peerID: aliceID.peerID, permissions: PeerPermissions(allowAppleShare: true), shareOverrides: [:]
        )
        try await poll("link") { await bob.snapshot().connectionStates[aliceID.peerID]?.isConnected == true }

        // The LAN: Bob's EtherTalk node, and a stranger's computer.
        let lan = VirtualEthernet()
        let bobLAN = lan.node(1)
        _ = try await bobLAN.start()
        let serverSocket = try await bobLAN.bindSocket(250)
        let sls = serverSocket.boundAddress
        _ = try await server.addListener(on: serverSocket)

        func attempt(_ last: UInt8, network: UInt16?) async throws -> AFPClient {
            let node = lan.node(last)
            _ = try await node.start(networkRange: network.map { $0...$0 })
            let client = AFPClient(transport: AppleTalkTransport(serverSLS: sls, socket: try await node.openSocket()))
            try await client.connect()
            try await client.loginGuest()
            return client
        }
        for network in [nil, aliceID.defaultVirtualNetwork] {
            guard guestsAllowed else {
                await #expect(throws: (any Error).self) { try await attempt(network == nil ? 0x50 : 0x66, network: network) }
                continue
            }
            // Guests may only read, although the peer itself may also write.
            let client = try await attempt(network == nil ? 0x50 : 0x66, network: network)
            let volume = try await client.openVolume(name: "Shared")
            #expect(try await client.enumerate(volumeID: volume, directoryID: 2).map(\.name) == ["Private"])
            await #expect(throws: (any Error).self) {
                try await client.createFile(volumeID: volume, directoryID: 2, name: "Planted")
            }
            await client.disconnect()
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == ["Private"])
        await server.stop(); await alice.stop(); await bob.stop()
    }
}
