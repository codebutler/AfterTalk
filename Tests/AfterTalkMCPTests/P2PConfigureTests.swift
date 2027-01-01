// P2PConfigureTests.swift
// The order in which `p2p_configure` applies the settings of one call.

import AfterTalkChat
import Foundation
import MCP
import Testing
@testable import AfterTalkMCP
import AppleTalkP2P
import AfterTalkDaemon

@Suite("P2P MCP configure")
struct P2PConfigureTests {
    @Test("In the daemon, settings change the node that serves the peers")
    func daemonService() async throws {
        let node = P2PManager(
            identity: try NodeIdentity(), trustStore: TrustStore(storageURL: nil),
            config: P2PNodeConfig(displayName: "N", visibility: .unlisted, powDifficulty: 0),
            signaling: await InMemorySignalingHub().makeClient(), enableSTUN: false
        )
        let supervisor = DaemonSupervisor(config: DaemonConfig(), p2pManager: node)
        _ = try await supervisor.startService(kind: "p2p", config: [:], serviceID: "p2p")
        let backend = StandaloneMCPBackend(
            configuration: MCPConfiguration(mode: .standalone), daemonSupervisor: supervisor
        )
        #expect(await node.currentConfig().lobbyEnabled)
        _ = try await backend.p2pConfigure(params: ["lobby": false])
        #expect(await !node.currentConfig().lobbyEnabled)
        // That would leave a service that only seems to run.
        await #expect(throws: AfterTalkMCPError.self) { try await backend.p2pConfigure(params: ["enabled": false]) }
        #expect(await node.snapshot().isRunning)
        await backend.shutdown()
        await supervisor.shutdown()
    }

    @Test("A recipient that is no text is refused, so that the message does not go to everybody")
    func wrongRecipient() async throws {
        let node = P2PManager(
            identity: try NodeIdentity(), trustStore: TrustStore(storageURL: nil),
            config: P2PNodeConfig(displayName: "N", visibility: .unlisted, powDifficulty: 0),
            signaling: await InMemorySignalingHub().makeClient(), enableSTUN: false
        )
        let supervisor = DaemonSupervisor(config: DaemonConfig(), p2pManager: node)
        _ = try await supervisor.startService(kind: "p2p", config: [:], serviceID: "p2p")
        for computer in [Value.int(42), .null, .array(["Anna"])] {
            await #expect(throws: DaemonError.self, "\(computer)") {
                _ = try await StandaloneMCPBackend.performInLobby(
                    "send_message", ["text": "Psst", "computer": computer], of: node, nickname: "Ada"
                )
            }
        }
        #expect(await node.lobby.lines.isEmpty)
        _ = try await StandaloneMCPBackend.performInLobby("send_message", ["text": "Hello"], of: node, nickname: "Ada")
        // The room hands it to the Lobby.
        for _ in 0..<1_000 where await node.lobby.lines.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        #expect(await node.lobby.lines.map(\.text) == ["Hello"])
        await supervisor.shutdown()
    }

    @Test("The daemon's service takes over from the node that p2p_configure started")
    func serviceTakesOver() async throws {
        func node() async throws -> P2PManager {
            P2PManager(
                identity: try NodeIdentity(), trustStore: TrustStore(storageURL: nil),
                config: P2PNodeConfig(displayName: "N", visibility: .unlisted, powDifficulty: 0),
                signaling: await InMemorySignalingHub().makeClient(), enableSTUN: false
            )
        }
        let (own, service) = (try await node(), try await node())
        let supervisor = DaemonSupervisor(config: DaemonConfig(), p2pManager: service)
        let backend = StandaloneMCPBackend(
            configuration: MCPConfiguration(mode: .standalone), daemonSupervisor: supervisor
        )
        await own.start()
        await backend.adopt(own)
        _ = try await backend.startService(kind: "p2p", config: nil, serviceID: "p2p")
        #expect(await !own.snapshot().isRunning)
        #expect(await service.snapshot().isRunning)
        await backend.shutdown()
        #expect(await !service.snapshot().isRunning)
    }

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
