// P2PConfigureTests.swift
// The order in which `p2p_configure` applies the settings of one call.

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
}

private extension StandaloneMCPBackend {
    /// Uses a node that runs already.
    func adopt(_ node: P2PManager) {
        p2pManager = node
        p2pStarted = true
    }
}
