// P2PLinkRecoveryTests.swift
// Router ports that are attached at the same time, TURN servers with an IPv6 address, and links after a failed offer.

#if !os(WASI)
import AppleTalkRouter
import Foundation
import HybridCrypto
import TestSupport
import Testing
@testable import AppleTalkCore
@testable import AppleTalkP2P

private func poll(_ condition: @Sendable () async -> Bool) async -> Bool {
    for _ in 0..<1500 {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return false
}

@Suite("P2P links: router ports, TURN servers and failed offers")
struct P2PLinkRecoveryTests {
    private func trust(_ peer: NodeIdentity) -> TrustStore {
        let store = TrustStore(storageURL: nil)
        store.rememberKeys(peer.keys.publicKeys)
        _ = store.recordIncomingRequest(
            peerID: peer.peerID, displayName: "Peer", zoneName: "", note: "", inviteToken: nil, privacyPolicy: .directoryAndCodes
        )
        _ = store.approveIncoming(
            peerID: peer.peerID, permissions: PeerPermissions(allowAppleShare: true, allowPrinting: false, allowRouterBridge: true)
        )
        return store
    }

    private func node(
        _ identity: NodeIdentity, trusting peer: NodeIdentity, hub: InMemorySignalingHub, network: InMemoryPeerNetwork?,
        turnServer: TURNServerConfig = TURNServerConfig()
    ) -> P2PManager {
        P2PManager(
            identity: identity, trustStore: trust(peer),
            config: P2PNodeConfig(
                displayName: "N", zoneName: "N", visibility: .unlisted, turnServer: turnServer, powDifficulty: 4,
                autoLANBridge: P2PAutoLANBridgeConfig(enabled: false)
            ),
            signaling: InMemorySignalingClient(hub: hub), inMemoryPeerNetwork: network, enableSTUN: false
        )
    }

    private func startRouter() async throws -> AppleTalkRouter {
        let mac: [UInt8] = [2, 0xCC, 0x12, 0, 0, 1]
        let port = RouterPortConfig(
            id: "lan1", kind: .etherTalk, interface: "en0", seedMode: .seed,
            networkRange: AppleTalkNetworkRange(start: 250, end: 255), zones: ["LAN"], preferredNode: 1
        )
        let router = AppleTalkRouter(config: AppleTalkRouterConfig(ports: [port]), ports: [EtherTalkRouterPort(
            config: port, device: VirtualEthernet().attach(mac: mac), mac: mac, probeCount: 2, probeInterval: .milliseconds(5)
        )])
        try await router.start()
        return router
    }

    private func peerPorts(of router: AppleTalkRouter) async -> Int {
        await router.snapshot().ports.count { $0.kind == .p2p }
    }

    @Test("A peer has its router port when a permission changes while the router starts", arguments: [true, false])
    func attachingTogether(staysBridged: Bool) async throws {
        let hub = InMemorySignalingHub(), network = InMemoryPeerNetwork()
        let anna = try NodeIdentity(), ben = try NodeIdentity()
        let router = try await startRouter()
        let here = node(anna, trusting: ben, hub: hub, network: network)
        let there = node(ben, trusting: anna, hub: hub, network: network)
        await here.start()
        await there.start()
        #expect(await poll { await here.snapshot().connectionStates[ben.peerID]?.isConnected == true })

        async let attached: Void = here.attachRouter(router)
        async let changed: Void = here.updatePeerPermissions(peerID: ben.peerID) {
            $0.allowPrinting = true
            $0.allowRouterBridge = staysBridged
        }
        _ = await (attached, changed)
        #expect(await peerPorts(of: router) == (staysBridged ? 1 : 0))
        #expect(await (here.activeSessions[ben.peerID]?.routerPort != nil) == staysBridged)

        // The bridge can still be turned off and on.
        for isOn in [false, true] {
            await here.updatePeerPermissions(peerID: ben.peerID) { $0.allowRouterBridge = isOn }
            #expect(await peerPorts(of: router) == (isOn ? 1 : 0))
        }
        await here.stop()
        await there.stop()
        await router.stop()
    }

    @Test("A TURN server can have an IPv6 address", arguments: ["[2001:db8::7]:3478", "turn:me:secret@[2001:db8::7]:3478", "[fe80::1%25eth0]", "[fe80::1%eth0]"])
    func ipv6TURNServer(server: String) async throws {
        var turn = TURNServerConfig()
        try turn.update(server: server)
        #expect(!WebRTCDataChannelTransport.turnURL(for: turn).contains("%2525"))
        let transport = WebRTCDataChannelTransport(
            localPeerID: "aa", remotePeerID: "bb", sessionNonce: "n", turnConfig: turn, enableSTUN: false
        )
        #expect(try await !transport.createOfferSDP(gatherTimeoutMs: 300).isEmpty)
        await transport.close()
    }

    @Test("A trusted peer for which no offer could be made gets one after the TURN server is corrected")
    func retryAfterFailedOffer() async throws {
        let anna = try NodeIdentity(), ben = try NodeIdentity()
        // Not an address that the settings accept.
        let wrong = TURNServerConfig(host: "turn.example:x", port: 3478)
        let here = node(anna, trusting: ben, hub: InMemorySignalingHub(), network: nil, turnServer: wrong)
        await here.start()
        #expect(await poll { await here.linkFailures[ben.peerID] != nil })
        #expect(await here.snapshot().connectionStates[ben.peerID] == nil)
        await here.updateConfig { $0.turnServer = TURNServerConfig() }
        #expect(await poll { await here.activeSessions[ben.peerID] != nil })
        await here.stop()
    }

    /// A link whose path goes through a TURN server although another one was allowed.
    private struct RelayedLink: PeerChannelLink {
        let peerID: String
        var isRelayed: Bool { false }
        func connectionState() async -> PeerConnectionState { .connectedRelayed(latencyMs: nil) }
        func sendDDP(_: Data) async throws {}
        func sendControl(_: Data) async throws {}
        var incomingDDP: AsyncStream<Data> { AsyncStream { _ in } }
        var incomingControl: AsyncStream<Data> { AsyncStream { _ in } }
        func restartICE() async {}
        func close() async {}
    }

    @Test("The notice of a new connection says which path was found")
    func noticeNamesThePath() async throws {
        let anna = try NodeIdentity(), ben = try NodeIdentity()
        let here = node(anna, trusting: ben, hub: InMemorySignalingHub(), network: InMemoryPeerNetwork())
        let notices = here.notifications
        await here.start()
        await here.endSession(peerID: ben.peerID)
        await here.activateSession(
            peerID: ben.peerID, displayName: "Ben", isPublicGuest: false, sessionNonce: "relayed",
            link: RelayedLink(peerID: ben.peerID)
        )
        await here.stop()
        var paths: [Bool] = []
        for await notice in notices {
            if case .peerConnected(_, _, let relayed) = notice {
                paths.append(relayed)
                if relayed { break }
            }
        }
        #expect(paths.last == true)
    }
}
#endif
