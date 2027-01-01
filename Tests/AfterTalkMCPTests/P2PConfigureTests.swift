// P2PConfigureTests.swift
// The order in which `p2p_configure` applies the settings of one call.

import Foundation
import MCP
import Testing
@testable import AfterTalkMCP
import AppleTalkP2P

@Suite("P2P MCP configure")
struct P2PConfigureTests {
    /// `docs/P2P_PROTOCOL.md` §3.3: only a listed node publishes a Directory card.
    @Test("A new visibility is announced, but not if the same call turns Peer Sharing off", arguments: [true, false])
    func disableAndList(staysEnabled: Bool) async throws {
        let hub = InMemorySignalingHub()
        let listener = await hub.makeClient()
        await listener.start()
        await listener.subscribe(topicTag: TrysteroTopics.directoryTopicHash, since: nil)
        let node = P2PManager(
            identity: try NodeIdentity(), trustStore: TrustStore(storageURL: nil),
            config: P2PNodeConfig(displayName: "N", visibility: .unlisted, powDifficulty: 0),
            signaling: await hub.makeClient(), enableSTUN: false
        )
        await node.start()
        let backend = StandaloneMCPBackend(configuration: MCPConfiguration(mode: .standalone))
        await backend.adopt(node)

        _ = try await backend.p2pConfigure(params: ["enabled": .bool(staysEnabled), "visibility": "public"])
        #expect(await node.snapshot().isRunning == staysEnabled)
        #expect(await node.currentConfig().visibility == .publicOpen)
        await node.stop()
        try await listener.publish(topicTag: TrysteroTopics.directoryTopicHash, content: "end", ephemeral: true)
        var cards = 0
        for await event in listener.events {
            if event.content == "end" { break }
            cards += 1
        }
        #expect((cards > 0) == staysEnabled)
    }

    @Test("Peer actions take a peer ID or the start of a fingerprint, and refuse a peer they don't apply to")
    func peerReferences() async throws {
        let store = TrustStore(storageURL: nil)
        let friend = try NodeIdentity().peerID, stranger = try NodeIdentity().peerID
        _ = store.recordIncomingRequest(
            peerID: friend, displayName: "Friend", zoneName: "", note: "", inviteToken: nil,
            privacyPolicy: .directoryAndCodes
        )
        let node = P2PManager(
            identity: try NodeIdentity(), trustStore: store, config: P2PNodeConfig(displayName: "N", powDifficulty: 0),
            signaling: await InMemorySignalingHub().makeClient(), enableSTUN: false
        )
        func act(_ action: String, _ peer: String) async throws -> String? {
            try await StandaloneMCPBackend.executeP2PPeerAction(
                on: node, action: action, peerID: peer, greeting: nil, expiresHours: nil, permissions: nil,
                shareOverrides: nil
            ).objectValue?["peer_id"]?.stringValue
        }
        // These answered "ok".
        await #expect(throws: (any Error).self) { try await act("approve", "Friend") }
        await #expect(throws: (any Error).self) { try await act("approve", stranger) }
        await #expect(throws: (any Error).self) { try await act("block", "p") }
        #expect(store.trustedPeers.isEmpty && store.blockedPeers.isEmpty)

        let fingerprint = NodeIdentity.fingerprint(forPeerID: friend)
        #expect(try await act("approve", fingerprint) == friend)
        #expect(store.trustedPeers.map(\.peerID) == [friend])
        #expect(try await act("block", stranger) == stranger)
        #expect(store.blockedPeers.map(\.peerID) == [stranger])
        // The fingerprint is resolved, so what fails is that this peer's keys are not known.
        let error = await #expect(throws: P2PIdentityError.self) {
            try await act("request", NodeIdentity.fingerprint(forPeerID: stranger))
        }
        #expect(error?.localizedDescription.contains("not in the Directory") == true)
    }
}

private extension StandaloneMCPBackend {
    /// Uses a node that runs already.
    func adopt(_ node: P2PManager) {
        p2pManager = node
        p2pStarted = true
    }
}
