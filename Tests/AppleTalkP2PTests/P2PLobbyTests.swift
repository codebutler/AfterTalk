// P2PLobbyTests.swift
// AppleTalkP2PTests
//
// The chat Lobby on the links between peers.

#if !os(WASI)

@testable import AfterTalkChat
import Foundation
import HybridCrypto
import TestSupport
import Testing
@testable import AppleTalkP2P

private func eventually(_ condition: () async -> Bool) async -> Bool {
    let end = ContinuousClock.now + .seconds(30)
    while ContinuousClock.now < end {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return await condition()
}

/// Nodes that reach each other in memory.
private struct Peers {
    let hub = InMemorySignalingHub()
    let network = InMemoryPeerNetwork()

    func node(
        _ name: String, trusting others: [NodeIdentity], as identity: NodeIdentity, visibility: PeerVisibility = .unlisted
    ) -> P2PManager {
        let store = TrustStore(storageURL: nil)
        for other in others {
            store.rememberKeys(other.keys.publicKeys)
            _ = store.recordIncomingRequest(
                peerID: other.peerID, displayName: "Peer", zoneName: "", note: "", inviteToken: nil,
                privacyPolicy: .directoryAndCodes
            )
            _ = store.approveIncoming(peerID: other.peerID, permissions: .defaultTrusted)
        }
        return P2PManager(
            identity: identity, trustStore: store,
            config: P2PNodeConfig(
                displayName: name, zoneName: name, visibility: visibility, powDifficulty: 4,
                autoLANBridge: P2PAutoLANBridgeConfig(enabled: false)
            ),
            signaling: InMemorySignalingClient(hub: hub), inMemoryPeerNetwork: network, enableSTUN: false
        )
    }
}

@Suite("P2P: Lobby", .timeLimit(.minutes(2)))
struct P2PLobbyTests {
    private let person = LobbyPerson(name: "Ada")

    @Test("The list of the lines here fits into one message, whoever wrote them")
    func longestList() throws {
        let limits = LobbyMesh<UUID>.Limits()
        let stamps = (0..<(limits.lines + limits.waitingLines)).map {
            LobbyStamp(time: 1, run: LobbyRun(author: Data(repeating: 0xFF, count: 32), number: .max - UInt64($0)), number: .max)
        }
        let message = P2PControlMessage.lobby(.have(LobbyHoldings(floor: .zero, stamps: stamps)))
        let data = try message.encoded()
        #expect(data.count + SecureRecord.overhead <= WebRTCDataChannelTransport.maxMessageBytes)
        #expect(try JSONDecoder().decode(P2PControlMessage.self, from: data) == message)
    }

    @Test("Friends of friends are in one Lobby, and turning it off leaves it")
    func friendsOfFriends() async throws {
        let (peers, ids) = (Peers(), try (0..<3).map { _ in try NodeIdentity() })
        let nodes = [
            peers.node("Anna", trusting: [ids[1]], as: ids[0]),
            peers.node("Ben", trusting: [ids[0], ids[2]], as: ids[1]),
            peers.node("Cleo", trusting: [ids[1]], as: ids[2]),
        ]
        for node in nodes { await node.start() }
        await nodes[0].lobby.setPeople([person])
        try await nodes[0].lobby.post("Hello", as: person)
        #expect(await eventually { await nodes[2].lobby.lines.map(\.text) == ["Hello"] })
        #expect(await eventually { await nodes[2].lobby.nodes.map(\.name) == ["Anna"] })
        // Cleo sees Anna's Lobby ID, not the peer ID.
        let seen = await nodes[2].lobby.nodes.first?.id
        #expect(seen != nil && seen != ids[0].keys.publicKeys.id)

        await nodes[0].updateConfig { $0.displayName = "Anna's Mac" }
        #expect(await eventually { await nodes[2].lobby.nodes.map(\.name) == ["Anna's Mac"] })
        await nodes[0].updateConfig { $0.lobbyEnabled = false }
        #expect(await eventually { await nodes[2].lobby.nodes.isEmpty })
        #expect(await nodes[0].lobby.isOn == false)
        // Ben's node is what links the others.
        await nodes[1].updateConfig { $0.lobbyEnabled = false }
        try await nodes[2].lobby.post("Anyone?", as: person)
        await nodes[0].updateConfig { $0.lobbyEnabled = true }
        await nodes[1].updateConfig { $0.lobbyEnabled = true }
        #expect(await eventually { await nodes[0].lobby.lines.map(\.text) == ["Hello", "Anyone?"] })
        for node in nodes { await node.stop() }
    }

    @Test("A Public Guest takes no part")
    func guest() async throws {
        let (peers, host, guest) = (Peers(), try NodeIdentity(), try NodeIdentity())
        let hosting = peers.node("Host", trusting: [], as: host, visibility: .publicOpen)
        let visiting = peers.node("Guest", trusting: [], as: guest)
        // The Directory card is announced at the start, and the visitor has to be there to see it.
        await visiting.start()
        await hosting.start()
        #expect(await eventually { await !visiting.snapshot().directoryPeers.isEmpty })
        try await visiting.connectPublicGuest(peerID: host.peerID)
        #expect(await eventually { await visiting.snapshot().connectionStates[host.peerID]?.isConnected == true })
        #expect(await eventually { await hosting.snapshot().connectionStates[guest.peerID]?.isConnected == true })
        try await hosting.lobby.post("Only for friends", as: person)
        try await Task.sleep(for: .seconds(2))
        #expect(await visiting.lobby.lines.isEmpty)
        #expect(await hosting.lobby.peerCount == 0)
        #expect(await visiting.lobby.peerCount == 0)
        await visiting.stop()
        await hosting.stop()
    }

    @Test("The history is kept next to the list of peers, readable only by the owner")
    func file() async throws {
        let folder = try makeTempDir("lobby")
        defer { try? FileManager.default.removeItem(at: folder) }
        let identity = try NodeIdentity()
        func makeNode() -> P2PManager {
            P2PManager(
                identity: identity, trustStore: TrustStore(storageURL: folder.appendingPathComponent("p2p_trust.json")),
                config: P2PNodeConfig(displayName: "Anna", autoLANBridge: P2PAutoLANBridgeConfig(enabled: false)),
                signaling: InMemorySignalingClient(hub: InMemorySignalingHub()),
                inMemoryPeerNetwork: InMemoryPeerNetwork(), enableSTUN: false
            )
        }
        let node = makeNode()
        await node.start()
        try await node.lobby.post("Note to self", as: person)
        await node.stop()
        let path = folder.appendingPathComponent("lobby.json").path
        let mode = try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
        let again = makeNode()
        await again.start()
        #expect(await again.lobby.lines.map(\.text) == ["Note to self"])
        await again.stop()
    }
}

#endif
