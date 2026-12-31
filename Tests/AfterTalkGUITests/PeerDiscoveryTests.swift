// PeerDiscoveryTests.swift
// AfterTalkGUITests
//
// The file servers of connected peers in the Chooser (docs/P2P_PROTOCOL.md §7.2).

import AppleTalkCore
import AppleTalkP2P
import Foundation
import Testing
@testable import AfterTalkGUI

@MainActor
@Suite("Peers in the Chooser", .serialized, .timeLimit(.minutes(1)))
struct PeerDiscoveryTests {
    private func manager(_ id: NodeIdentity, _ hub: InMemorySignalingHub, _ net: InMemoryPeerNetwork) async -> P2PManager {
        P2PManager(
            identity: id, trustStore: TrustStore(storageURL: nil),
            config: P2PNodeConfig(displayName: "Peer", zoneName: "Peer", visibility: .unlisted, powDifficulty: 1),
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

    @Test("A connected peer's server is listed, whatever zone is selected, and goes away with the peer")
    func listsServerOfPeer() async throws {
        let hub = InMemorySignalingHub()
        let net = InMemoryPeerNetwork()
        let (aliceID, bobID) = (try NodeIdentity(), try NodeIdentity())
        let alice = await manager(aliceID, hub, net)
        let bob = await manager(bobID, hub, net)
        await alice.start()
        await bob.start()
        PeerAppleTalkNode.host = try await alice.startAppleTalkNode()
        defer { PeerAppleTalkNode.host = nil }
        let server = try await bob.startAppleTalkNode().openSocket(P2PManager.afpSocket)
        try server.registerNBPName(object: "Bob's Mac", type: "AFPServer", zone: "*")

        let browser = NBPBrowseService()
        browser.selectedZone = "Far Away"
        browser.start(interfaces: [PeerAppleTalkNode.interface], accessMode: .direct, helperWorking: false)
        #expect(browser.isBrowsing(PeerAppleTalkNode.interface))

        // The peer connects while the Chooser is already open.
        _ = try await alice.sendTrustRequest(peerReference: bobID.peerCode, note: "")
        try await poll("Bob gets the request") { await bob.snapshot().pendingRequestCount == 1 }
        _ = try await bob.approveRequest(
            peerID: aliceID.peerID, permissions: PeerPermissions(allowAppleShare: true), shareOverrides: [:]
        )
        try await poll("the link is up") { await alice.snapshot().connectionStates[bobID.peerID]?.isConnected == true }
        browser.lookUpPeersAgain()
        try await poll("the server is listed") { !browser.afpServers.isEmpty }
        #expect(browser.afpServers.map(\.object) == ["Bob's Mac"])
        #expect(browser.afpServers.first?.interface == PeerAppleTalkNode.interface)
        #expect(browser.afpServers.first?.network == bobID.defaultVirtualNetwork)

        await bob.stop()
        browser.lookUpPeersAgain()
        try await Task.sleep(for: .milliseconds(400))
        #expect(browser.afpServers.isEmpty)
        browser.stop()
        await alice.stop()
    }

    @Test("The links to peers never go through the helper and have a readable name")
    func interfaceName() {
        #expect(!AppState(isInteractiveMockMode: true).shouldUseHelper(forInterface: PeerAppleTalkNode.interface))
        #expect(NetworkInterfaceDisplay.label(for: PeerAppleTalkNode.interface) == "Peers")
        #expect(NetworkInterfaceDisplay.shortLabel(for: PeerAppleTalkNode.interface) == "Peers")
    }
}
