// PeerPermissionTests.swift
// AppleTalkP2PTests
//
// What a peer may use here, seen from the wire (`docs/P2P_PROTOCOL.md` §7.3, Invariant 3), and approvals
// that have to wait for a relay.

#if !os(WASI)

import AppleTalkCore
import AppleTalkRouter
import Foundation
import HybridCrypto
import Synchronization
import Testing
@testable import AppleTalkP2P

/// A peer on network 300 whose traffic goes through a router port to the local network 200.
private final class PeerOnRouterPort: Sendable {
    let port: P2PRouterPort
    private let far: InMemoryPeerChannelLink
    private let arrived = Mutex<[DDPDatagram]>([])

    init(_ policy: PortForwardingPolicy) async throws {
        let (near, far) = InMemoryPeerChannelLink.makePair(peerA: "aa", peerB: "bb")
        self.far = far
        port = P2PRouterPort(
            peerID: "bb", displayName: "Bob", policy: policy, link: near, localPeerID: "aa",
            localDisplayName: "Us", localZoneName: "Us", localVirtualNetwork: 100
        )
        _ = try await port.open(
            onPacket: { [weak self] packet in self?.arrived.withLock { $0.append(packet.datagram) } },
            onExteriorEvent: { _ in }, exportRoutesAndZones: { ([], [:]) }
        )
        let routes = P2PControlMessage.routesSync(routes: [
            P2PRouteAdvertisement(networkStart: 300, networkEnd: 300, distance: 1, zones: ["Bob"]),
        ])
        try await far.sendControl(JSONEncoder().encode(routes))
        while await !port.ownsLocalNetwork(300) { try await Task.sleep(for: .milliseconds(5)) }
    }

    /// Sends datagrams from the peer and returns how many of them come out here.
    func deliver(_ payloads: [Data], protocolType: UInt8 = DDPConstants.protocolATP, to socket: UInt8) async throws -> Int {
        arrived.withLock { $0 = [] }
        for payload in payloads { try await send(payload, protocolType, to: socket) }
        // Always accepted (AEP), and links keep the order, so everything before it has been handled then.
        try await send(Data([1]), 4, to: 4)
        while arrived.withLock({ $0.last?.protocolType != 4 }) { try await Task.sleep(for: .milliseconds(5)) }
        return arrived.withLock { $0.count - 1 }
    }

    private func send(_ payload: Data, _ protocolType: UInt8, to socket: UInt8) async throws {
        try await far.sendDDP(DDPHelper.buildLongHeader(
            destination: AppleTalkAddress(network: 200, node: 9, socket: socket),
            source: AppleTalkAddress(network: 300, node: 5, socket: 0x81), protocolType: protocolType, payload: payload
        ))
    }

    /// Sends a datagram from the local computer 200.9 to the peer.
    func reply(_ payload: Data, protocolType: UInt8 = DDPConstants.protocolATP, from socket: UInt8) async throws {
        try await port.sendDDP(DDPDatagram(
            source: AppleTalkAddress(network: 200, node: 9, socket: socket),
            destination: AppleTalkAddress(network: 300, node: 5, socket: 0x81), protocolType: protocolType, payload: payload
        ), target: .unicast(AppleTalkAddress(network: 300, node: 5, socket: 0)))
    }
}

private func atp(_ control: UInt8, id: UInt8 = 7, user: [UInt8], data: [UInt8] = []) -> Data {
    Data([control, 1, 0, id] + user + data)
}

/// An ATP request (*Inside AppleTalk, 2nd Ed.*, Ch. 9).
private func request(id: UInt8 = 7, _ user: [UInt8], data: [UInt8] = []) -> Data {
    atp(0x60, id: id, user: user, data: data)
}

@Suite("P2P: what a peer may use", .timeLimit(.minutes(1)))
struct PeerPermissionTests {
    private let noPrinting = PortForwardingPolicy.trustedPeer(allowAppleShare: true, allowPrinting: false, allowLocalLANBridge: true)
    private let noFiles = PortForwardingPolicy.trustedPeer(allowAppleShare: false, allowPrinting: true, allowLocalLANBridge: true)

    @Test("A peer's own servers and printers are found whatever it may use here")
    func peersOwnServices() async throws {
        let neither = PortForwardingPolicy.trustedPeer(allowAppleShare: false, allowPrinting: false, allowLocalLANBridge: true)
        let peer = try await PeerOnRouterPort(neither)
        let replies = ["AFPServer", "LaserWriter"].map { type in
            NBPBuilder.lookupReplyPacket(id: 7, tuples: [
                NBPTuple(network: 300, node: 5, socket: 130, object: "Bob", type: type, zone: "Bob"),
            ])
        }
        #expect(try await peer.deliver(replies, protocolType: DDPConstants.protocolNBP, to: 2) == 2)
    }

    @Test("Without the printing permission no form of a request to a printer passes")
    func printing() async throws {
        let peer = try await PeerOnRouterPort(noPrinting)
        let contacts = [
            request([0x2A, 1, 0, 0], data: [0x82, 8, 0, 0]),
            request([0x2A, 1, 0, 0], data: [0x82, 8, 0, 0, 0]),
            request([0x2A, 1, 0, 0], data: [0x7F, 8, 0, 0]),
            request([0, 8, 0, 0]),
            request([1, 8, 0, 0]),
        ]
        #expect(try await peer.deliver(contacts, to: 0x90) == 0)
    }

    @Test("Without the printing permission file sharing works on every session")
    func fileSharingWithoutPrinting() async throws {
        let peer = try await PeerOnRouterPort(noPrinting)
        // OpenSess to the server's listening socket, whose answer names the session socket 0x91 and session 1.
        #expect(try await peer.deliver([request(id: 3, [4, 0x83, 1, 0])], to: 0xFA) == 1)
        try await peer.reply(atp(0x90, id: 3, user: [0x91, 1, 0, 0]), from: 0xFA)
        let session = [
            request([5, 1, 0, 0]), request([2, 1, 0, 0], data: [2, 0, 0, 1]),
            request([2, 8, 0, 0], data: [18, 0]), request([1, 1, 0, 0]),
        ]
        #expect(try await peer.deliver(session, to: 0x91) == session.count)
        // Another socket may be a printer.
        #expect(try await peer.deliver([request([2, 1, 0, 0], data: [2, 0, 0, 1])], to: 0x92) == 0)
    }

    @Test("Without the AppleShare permission no file server can be used, and printing works")
    func fileServers() async throws {
        let peer = try await PeerOnRouterPort(noFiles)
        #expect(try await peer.deliver([request([4, 0x83, 1, 0]), request([3, 0, 0, 0])], to: 0xFA) == 0)
        // Connection IDs 3 and 4 look like GetStatus and OpenSess.
        for id: UInt8 in [3, 4, 0x2A] {
            #expect(try await peer.deliver([request(id: id, [id, 1, 0, 0], data: [0x82, 8, 0, 0])], to: 0x80) == 1)
            try await peer.reply(atp(0x90, id: id, user: [id, 2, 0, 0], data: [0x95, 8, 0, 0]), from: 0x80)
            #expect(try await peer.deliver([request([id, 3, 0, 1]), request([id, 6, 0, 0])], to: 0x95) == 2)
        }
    }

    @Test("Without the AppleShare permission an OpenSess shaped like a PAP OpenConn opens no usable session")
    func openSessionShapedLikeOpenConnection() async throws {
        let peer = try await PeerOnRouterPort(noFiles)
        // `04 01 00 00` reads as PAP OpenConn with connection ID 4, and passes.
        #expect(try await peer.deliver([request(id: 5, [4, 1, 0, 0])], to: 0xFA) == 1)
        // Had the ASP server opened a session, its OpenSessReply (no body) names session socket 0x91.
        try await peer.reply(atp(0x90, id: 5, user: [0x91, 1, 0, 0]), from: 0xFA)
        let session = [request([2, 1, 0, 0], data: [2, 0, 0, 1]), request([5, 1, 0, 0])]
        #expect(try await peer.deliver(session, to: 0x91) == 0)
    }

    @Test("Taking a permission away also ends what is open")
    func permissionTakenAway() async throws {
        let peer = try await PeerOnRouterPort(noPrinting)
        try await peer.reply(NBPBuilder.lookupReplyPacket(id: 7, tuples: [
            NBPTuple(network: 200, node: 9, socket: 0xFA, object: "Us", type: "AFPServer", zone: "*"),
        ]), protocolType: DDPConstants.protocolNBP, from: 2)
        let tickle = request([5, 9, 0, 0])
        #expect(try await peer.deliver([tickle], to: 0xFA) == 1)
        await peer.port.updatePolicy(noFiles)
        #expect(try await peer.deliver([tickle], to: 0xFA) == 0)
    }

    @Test("A server of the peer can answer and call back a program here")
    func ownSessionAtPeer() async throws {
        let peer = try await PeerOnRouterPort(noPrinting)
        // A computer here opens a session and names its socket 0x85.
        try await peer.reply(request([4, 0x85, 1, 0]), from: 0x86)
        // Session 1: Tickle and WriteContinue.
        #expect(try await peer.deliver([request([5, 1, 0, 0]), request([7, 1, 0, 1], data: [2, 0])], to: 0x85) == 2)
    }
}

/// Without a relay, publishing succeeds and sends nothing, as `NostrRelayPool` does.
private final class SwitchableRelay: SignalingTransport, Sendable {
    private let client: InMemorySignalingClient
    private let isUp = Mutex(true)
    private let refuses = Mutex(false)

    init(_ hub: InMemorySignalingHub) { client = InMemorySignalingClient(hub: hub) }

    func set(refuses new: Bool) { refuses.withLock { $0 = new } }
    func publishConfirmed(topicTag: String, content: String) async throws -> Bool {
        guard isUp.withLock({ $0 }), !refuses.withLock({ $0 }) else { return false }
        try await client.publish(topicTag: topicTag, content: content, ephemeral: false)
        return true
    }
    func set(up: Bool) { isUp.withLock { $0 = up } }
    var events: AsyncStream<SignalingEvent> { client.events }
    func start() async { await client.start() }
    func stop() async { await client.stop() }
    func subscribe(topicTag: String, since: Int64?) async { await client.subscribe(topicTag: topicTag, since: since) }
    func unsubscribe(topicTag: String) async { await client.unsubscribe(topicTag: topicTag) }
    func publish(topicTag: String, content: String, ephemeral: Bool) async throws {
        guard isUp.withLock({ $0 }) else { return }
        try await client.publish(topicTag: topicTag, content: content, ephemeral: ephemeral)
    }
    func publishReplacing(topicTag: String, content: String, nostrSecret: Data) async throws {
        guard isUp.withLock({ $0 }) else { return }
        try await client.publishReplacing(topicTag: topicTag, content: content, nostrSecret: nostrSecret)
    }
    func connectedRelayCount() async -> Int { isUp.withLock { $0 } ? 1 : 0 }
}

@Suite("P2P: decisions made without a relay", .timeLimit(.minutes(1)))
struct OfflineDecisionTests {
    private func eventually(_ condition: () async -> Bool) async -> Bool {
        for _ in 0..<500 {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return false
    }

    private func node(_ identity: NodeIdentity, _ store: TrustStore, _ relay: SwitchableRelay, _ network: InMemoryPeerNetwork) -> P2PManager {
        P2PManager(
            identity: identity, trustStore: store,
            config: P2PNodeConfig(
                displayName: "Node", zoneName: "Zone", visibility: .unlisted, powDifficulty: 4,
                autoLANBridge: P2PAutoLANBridgeConfig(enabled: false)
            ),
            signaling: relay, inMemoryPeerNetwork: network, enableSTUN: false
        )
    }

    @Test("An approval made without a relay reaches the peer later, also after a restart", arguments: [false, true])
    func approval(restart: Bool) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("offline-approval-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("p2p_trust.json")

        let hub = InMemorySignalingHub(), network = InMemoryPeerNetwork()
        let anna = try NodeIdentity(), ben = try NodeIdentity()
        let annasStore = TrustStore(storageURL: file), bensStore = TrustStore(storageURL: nil)
        annasStore.rememberKeys(ben.keys.publicKeys)
        bensStore.rememberKeys(anna.keys.publicKeys)
        let annasRelay = SwitchableRelay(hub)
        var annasNode = node(anna, annasStore, annasRelay, network)
        let bensNode = node(ben, bensStore, SwitchableRelay(hub), network)
        await annasNode.start()
        await bensNode.start()
        _ = try await bensNode.sendTrustRequest(peerID: anna.peerID, displayName: "Anna", viaDirectory: false)
        #expect(await eventually { !annasStore.incomingRequests.isEmpty })

        annasRelay.set(up: false)
        _ = try await annasNode.approveRequest(peerID: ben.peerID)
        if restart {
            await annasNode.stop()
            annasNode = node(anna, TrustStore(storageURL: file), SwitchableRelay(hub), network)
            await annasNode.start()
        } else {
            annasRelay.set(up: true)
        }
        await annasNode.periodicMaintenance(publishPresence: false)
        #expect(await eventually { bensStore.isTrusted(anna.peerID) })
        #expect(bensStore.outgoingRequests.isEmpty)
        await annasNode.stop()
        await bensNode.stop()
    }

    @Test("A revocation that the relay refuses is kept and sent again")
    func refusedNotice() async throws {
        let hub = InMemorySignalingHub(), network = InMemoryPeerNetwork()
        let anna = try NodeIdentity(), ben = try NodeIdentity()
        let annasStore = TrustStore(storageURL: nil), bensStore = TrustStore(storageURL: nil)
        for (store, other) in [(annasStore, ben), (bensStore, anna)] {
            store.rememberKeys(other.keys.publicKeys)
            _ = store.recordOutgoingRequest(peerID: other.peerID, displayName: "Peer")
            _ = store.markOutgoingAccepted(peerID: other.peerID, displayName: "Peer", zoneName: "")
        }
        let relay = SwitchableRelay(hub)
        let annasNode = node(anna, annasStore, relay, network), bensNode = node(ben, bensStore, SwitchableRelay(hub), network)
        await annasNode.start()
        await bensNode.start()
        relay.set(refuses: true)
        await annasNode.revokePeer(peerID: ben.peerID)
        #expect(annasStore.unsentNotices == [ben.peerID: .trustRevoked])
        relay.set(refuses: false)
        await annasNode.sendAgainAtOnce()
        #expect(annasStore.unsentNotices.isEmpty)
        await annasNode.stop()
        await bensNode.stop()
    }

    @Test("A decision and the notice of it are saved together")
    func decisionAndNotice() {
        let store = TrustStore(storageURL: nil)
        let peers = (1...3).map { String(format: "%064x", $0) }
        for peer in peers {
            _ = store.recordIncomingRequest(
                peerID: peer, displayName: "Peer", zoneName: "", note: "", inviteToken: nil, privacyPolicy: .directoryAndCodes
            )
            store.approveIncoming(peerID: peer)
        }
        store.removeTrustedPeer(peerID: peers[1])
        store.blockPeer(peerID: peers[2])
        store.blockPeer(peerID: String(format: "%064x", 4))
        // What is left of an earlier decision does not replace a later one.
        #expect(!store.addUnsentNotice(.trustAccepted, peerID: peers[1]))
        #expect(!store.addUnsentNotice(.trustRevoked, peerID: peers[0]))
        #expect(store.unsentNotices == [peers[0]: .trustAccepted, peers[1]: .trustRevoked, peers[2]: .trustRevoked])
    }

    @Test("A new request to a peer that is still in the list of friends ends when the peer accepts it")
    func renewedRequest() throws {
        let store = TrustStore(storageURL: nil)
        let peer = String(repeating: "ab", count: 32)
        for _ in 0..<2 {
            _ = store.recordOutgoingRequest(peerID: peer, displayName: "Peer")
            #expect(store.markOutgoingAccepted(peerID: peer, displayName: "Peer", zoneName: "") != nil)
            #expect(store.outgoingRequests.isEmpty)
        }
        #expect(store.trustedPeers.count == 1)
    }

    @Test("Many requests at once do not push out one that waited before")
    func crowdedInbox() {
        let store = TrustStore(storageURL: nil)
        let start = Date()
        func ask(_ number: Int, at seconds: TimeInterval) -> String {
            let peerID = String(repeating: "0", count: 60) + String(10_000 + number).suffix(4)
            _ = store.recordIncomingRequest(
                peerID: peerID, displayName: "Peer", zoneName: "", note: "", inviteToken: nil,
                privacyPolicy: .directoryAndCodes, now: start.addingTimeInterval(seconds)
            )
            return peerID
        }
        let earlier = [ask(0, at: 0), ask(1, at: 600)]
        for number in 2..<300 { _ = ask(number, at: 1_200 + Double(number) / 10) }
        let later = ask(300, at: 5_000)
        let waiting = Set(store.incomingRequests.map(\.peerID))
        #expect(waiting.count == TrustStore.maxPendingIncomingRequests)
        #expect(waiting.isSuperset(of: earlier + [later]))
    }
}

private extension P2PManager {
    func sendAgainAtOnce() async {
        noticeRetries = [:]
        await sendWaitingNotices()
    }
}
#endif
