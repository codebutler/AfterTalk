// P2PRestartAndTrustTests.swift
// AppleTalkP2PTests
//
// A node that is stopped and started again, and trust changes made by several programs.

#if !os(WASI)

import AppleTalkRouter
import Foundation
import HybridCrypto
import TestSupport
import Testing
@testable import AppleTalkCore
@testable import AppleTalkP2P

/// Longest wait for something that normally takes milliseconds.
private let patience = Duration.seconds(30)

private func eventually(_ condition: () async -> Bool) async -> Bool {
    let end = ContinuousClock.now + patience
    while ContinuousClock.now < end {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return await condition()
}

private func trust(_ identity: NodeIdentity, in store: TrustStore, bridge: Bool = false) {
    store.rememberKeys(identity.keys.publicKeys)
    _ = store.recordIncomingRequest(
        peerID: identity.peerID, displayName: "Peer", zoneName: "", note: "", inviteToken: nil,
        privacyPolicy: .directoryAndCodes
    )
    _ = store.approveIncoming(
        peerID: identity.peerID,
        permissions: PeerPermissions(allowAppleShare: true, allowPrinting: false, allowRouterBridge: bridge)
    )
}

/// Nodes that reach each other in memory.
private struct Neighbourhood {
    let hub = InMemorySignalingHub()
    /// Without it the nodes connect with WebRTC.
    var network: InMemoryPeerNetwork? = InMemoryPeerNetwork()

    func node(_ identity: NodeIdentity, _ store: TrustStore, _ name: String) -> P2PManager {
        P2PManager(
            identity: identity, trustStore: store,
            config: P2PNodeConfig(
                displayName: name, zoneName: name, visibility: .unlisted, powDifficulty: 4,
                autoLANBridge: P2PAutoLANBridgeConfig(enabled: false)
            ),
            signaling: InMemorySignalingClient(hub: hub), inMemoryPeerNetwork: network, enableSTUN: false
        )
    }
}

@Suite("P2P: restart and trust", .timeLimit(.minutes(2)))
struct P2PRestartAndTrustTests {
    @Test("A node that was stopped and started again still receives requests")
    func restart() async throws {
        let neighbourhood = Neighbourhood()
        let anna = try NodeIdentity(), ben = try NodeIdentity()
        let annasStore = TrustStore(storageURL: nil)
        let annasNode = neighbourhood.node(anna, annasStore, "Anna")
        let bensNode = neighbourhood.node(ben, TrustStore(storageURL: nil), "Ben")
        await annasNode.start()
        await bensNode.start()
        await annasNode.stop()
        await annasNode.start()

        _ = try await bensNode.sendTrustRequest(peerReference: anna.peerCode, note: "hi")
        #expect(await eventually { !annasStore.incomingRequests.isEmpty })
        await annasNode.stop()
        await bensNode.stop()
    }

    @Test("A peer that the user disconnected stays so until the user connects it or starts again")
    func disconnectLasts() async throws {
        let neighbourhood = Neighbourhood(network: nil)
        let anna = try NodeIdentity(), ben = try NodeIdentity()
        let annasStore = TrustStore(storageURL: nil), bensStore = TrustStore(storageURL: nil)
        trust(ben, in: annasStore)
        trust(anna, in: bensStore)
        let annasNode = neighbourhood.node(anna, annasStore, "Anna")
        let bensNode = neighbourhood.node(ben, bensStore, "Ben")
        await annasNode.start()
        await bensNode.start()
        func connected() async -> [Bool] {
            await [
                annasNode.snapshot().connectionStates[ben.peerID]?.isConnected == true,
                bensNode.snapshot().connectionStates[anna.peerID]?.isConnected == true,
            ]
        }
        #expect(await eventually { await connected() == [true, true] })

        await annasNode.disconnectPeer(peerID: ben.peerID)
        #expect(await eventually { await connected() == [false, false] })
        // What both nodes do when they see the other's card in the directory.
        await annasNode.openTrustedLink(to: try #require(annasStore.trustedPeer(for: ben.peerID)))
        #expect(await connected()[0] == false)
        await bensNode.openTrustedLink(to: try #require(bensStore.trustedPeer(for: anna.peerID)))
        #expect(await eventually { await connected() == [false, false] })
        try await Task.sleep(for: .milliseconds(100))
        #expect(await connected() == [false, false])
        #expect(annasStore.isTrusted(ben.peerID))

        await annasNode.connectPeer(peerID: ben.peerID)
        #expect(await eventually { await connected() == [true, true] })

        await annasNode.disconnectPeer(peerID: ben.peerID)
        #expect(await eventually { await connected() == [false, false] })
        await annasNode.stop()
        await annasNode.start()
        #expect(await eventually { await connected() == [true, true] })
        await annasNode.stop()
        await bensNode.stop()
    }

    @Test("Two people who ask each other are trusted once")
    func mutualRequests() throws {
        let store = TrustStore(storageURL: nil)
        let peer = try NodeIdentity()
        _ = store.recordIncomingRequest(
            peerID: peer.peerID, displayName: "Peer", zoneName: "", note: "", inviteToken: nil,
            privacyPolicy: .directoryAndCodes
        )
        _ = store.recordOutgoingRequest(peerID: peer.peerID, displayName: "Peer")
        _ = store.markOutgoingAccepted(peerID: peer.peerID, displayName: "Peer", zoneName: "")
        #expect(store.incomingRequests.isEmpty)
        _ = store.approveIncoming(peerID: peer.peerID)
        #expect(store.trustedPeers.count == 1)
    }

    @Test("Programs that share a trust file keep each other's changes")
    func sharedTrustFile() throws {
        let folder = try makeTempDir("shared-trust")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("p2p_trust.json")
        let peer = String(repeating: "ab", count: 32), other = String(repeating: "cd", count: 32)

        let runningNode = TrustStore(storageURL: file)
        TrustStore(storageURL: file).blockPeer(peerID: peer)
        // Any message that the node handles makes it save.
        _ = runningNode.markInboxMessageHandled(peerID: other, timestamp: 1, digest: Data([1]))
        #expect(runningNode.isBlocked(peer))
        #expect(TrustStore(storageURL: file).isBlocked(peer))
    }

    @Test("Many programs that write at once lose nothing")
    func concurrentWriters() async throws {
        let folder = try makeTempDir("busy-trust")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("p2p_trust.json")
        await withTaskGroup(of: Void.self) { group in
            for index in 0..<16 {
                group.addTask {
                    TrustStore(storageURL: file).blockPeer(peerID: String(format: "%064x", index + 1))
                }
            }
        }
        #expect(TrustStore(storageURL: file).blockedPeers.count == 16)
    }

    @Test("A block by another program disconnects the peer from the running node")
    func blockFromOutside() async throws {
        let folder = try makeTempDir("outside-block")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("p2p_trust.json")
        let neighbourhood = Neighbourhood()
        let anna = try NodeIdentity(), ben = try NodeIdentity()
        let annasStore = TrustStore(storageURL: file), bensStore = TrustStore(storageURL: nil)
        trust(ben, in: annasStore)
        trust(anna, in: bensStore)
        let annasNode = neighbourhood.node(anna, annasStore, "Anna"), bensNode = neighbourhood.node(ben, bensStore, "Ben")
        await annasNode.start()
        await bensNode.start()
        func isConnected() async -> Bool {
            await annasNode.snapshot().connectionStates[ben.peerID]?.isConnected == true
        }
        #expect(await eventually(isConnected))

        // What `aft p2p block` does.
        TrustStore(storageURL: file).blockPeer(peerID: ben.peerID)
        #expect(await eventually { await !isConnected() })
        #expect(annasStore.trustedPeers.isEmpty)
        await annasNode.stop()
        await bensNode.stop()
    }

    @Test("An approval by another program connects the running node")
    func approvalFromOutside() async throws {
        let folder = try makeTempDir("outside-approval")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("p2p_trust.json")
        let neighbourhood = Neighbourhood()
        let anna = try NodeIdentity(), ben = try NodeIdentity()
        let annasStore = TrustStore(storageURL: file), bensStore = TrustStore(storageURL: nil)
        let annasNode = neighbourhood.node(anna, annasStore, "Anna"), bensNode = neighbourhood.node(ben, bensStore, "Ben")
        await annasNode.start()
        await bensNode.start()
        _ = try await bensNode.sendTrustRequest(peerReference: anna.peerCode, note: "")
        #expect(await eventually { !annasStore.incomingRequests.isEmpty })

        // What `aft p2p approve` does when it cannot reach the relays that the two nodes use.
        _ = TrustStore(storageURL: file).approveIncoming(peerID: ben.peerID)
        #expect(await eventually { bensStore.trustedPeer(for: anna.peerID) != nil })
        #expect(await eventually { await annasNode.snapshot().connectionStates[ben.peerID]?.isConnected == true })
        await annasNode.stop()
        await bensNode.stop()
    }

    @Test("A request that another program could not send is sent by the running node")
    func requestFromOutside() async throws {
        let folder = try makeTempDir("outside-request")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("p2p_trust.json")
        let neighbourhood = Neighbourhood()
        let anna = try NodeIdentity(), ben = try NodeIdentity()
        let bensStore = TrustStore(storageURL: nil)
        let annasNode = neighbourhood.node(anna, TrustStore(storageURL: file), "Anna")
        let bensNode = neighbourhood.node(ben, bensStore, "Ben")
        await annasNode.start()

        // What `aft p2p trust` leaves behind when the peer is offline: its keys are not known yet.
        _ = TrustStore(storageURL: file).recordOutgoingRequest(peerID: ben.peerID, displayName: "Ben")
        try await Task.sleep(for: .seconds(2))
        await bensNode.start()
        #expect(await eventually { !bensStore.incomingRequests.isEmpty })
        await annasNode.stop()
        await bensNode.stop()
    }

    @Test("A command that only sends a message does not take over the running node's links")
    func nodeWithoutLinks() async throws {
        let neighbourhood = Neighbourhood()
        let anna = try NodeIdentity(), ben = try NodeIdentity()
        let annasStore = TrustStore(storageURL: nil), bensStore = TrustStore(storageURL: nil)
        trust(ben, in: annasStore)
        trust(anna, in: bensStore)
        let command = neighbourhood.node(anna, annasStore, "Anna"), bensNode = neighbourhood.node(ben, bensStore, "Ben")
        await bensNode.start()
        await command.start(linksToPeers: false)
        try await Task.sleep(for: .seconds(1))
        #expect(await command.snapshot().connectionStates[ben.peerID]?.isConnected != true)
        await command.stop()
        await bensNode.stop()
    }

    @Test("The automatic bridge comes back when a router of the user's could not start")
    func automaticBridgeReturns() async throws {
        let ben = try NodeIdentity()
        let store = TrustStore(storageURL: nil)
        trust(ben, in: store, bridge: true)
        let wire = VirtualEthernet()
        let node = P2PManager(
            identity: try NodeIdentity(), trustStore: store,
            config: P2PNodeConfig(displayName: "A", zoneName: "A", visibility: .unlisted, powDifficulty: 4),
            signaling: InMemorySignalingClient(hub: InMemorySignalingHub()), inMemoryPeerNetwork: InMemoryPeerNetwork(),
            enableSTUN: false,
            localInterfacesProvider: { ["en0"] },
            autoLANBridgeRouterFactory: { config in
                let ports = config.ports.filter { $0.kind == .etherTalk }.map { port in
                    let mac: [UInt8] = [2, 0xCC, 0x11, 0, 0, UInt8.random(in: 1...250)]
                    return EtherTalkRouterPort(
                        config: port, device: wire.attach(mac: mac), mac: mac, probeCount: 2,
                        probeInterval: .milliseconds(5)
                    ) as any RouterPort
                }
                return AppleTalkRouter(config: config, ports: ports)
            }
        )
        await node.start()
        #expect(await eventually { await node.isAutoManagedBridgeActive() })
        await node.prepareForUserRouterStart()
        // The app reports that its router failed.
        await node.attachRouter(nil)
        #expect(await eventually { await node.isAutoManagedBridgeActive() })
        await node.stop()
    }

    @Test("Taking the bridge permission away withdraws the networks behind it")
    func routesWithdrawn() async throws {
        let neighbourhood = Neighbourhood()
        let anna = try NodeIdentity(), ben = try NodeIdentity()
        let annasStore = TrustStore(storageURL: nil), bensStore = TrustStore(storageURL: nil)
        trust(ben, in: annasStore, bridge: true)
        trust(anna, in: bensStore, bridge: true)
        func router(network: UInt16, zone: String, last: UInt8) -> AppleTalkRouter {
            let mac: [UInt8] = [2, 0xCC, 0x12, 0, 0, last]
            let port = RouterPortConfig(
                id: "lan\(last)", kind: .etherTalk, interface: "en0", seedMode: .seed,
                networkRange: AppleTalkNetworkRange(start: network, end: network + 5), zones: [zone], preferredNode: 1
            )
            return AppleTalkRouter(config: AppleTalkRouterConfig(ports: [port]), ports: [EtherTalkRouterPort(
                config: port, device: VirtualEthernet().attach(mac: mac), mac: mac, probeCount: 2,
                probeInterval: .milliseconds(5)
            )])
        }
        let annasRouter = router(network: 250, zone: "Annas LAN", last: 1)
        let bensRouter = router(network: 400, zone: "Bens LAN", last: 2)
        try await annasRouter.start()
        try await bensRouter.start()
        let annasNode = neighbourhood.node(anna, annasStore, "Anna"), bensNode = neighbourhood.node(ben, bensStore, "Ben")
        await annasNode.attachRouter(annasRouter)
        await bensNode.attachRouter(bensRouter)
        await annasNode.start()
        await bensNode.start()
        func bensZones() async -> [String] { await bensRouter.snapshot().zones.map(\.zoneName) }
        #expect(await eventually { await bensZones().contains("Annas LAN") })

        await annasNode.updatePeerPermissions(peerID: ben.peerID) { $0.allowRouterBridge = false }
        #expect(await eventually { await !bensZones().contains("Annas LAN") })
        await annasNode.stop()
        await bensNode.stop()
        await annasRouter.stop()
        await bensRouter.stop()
    }
}
#endif
