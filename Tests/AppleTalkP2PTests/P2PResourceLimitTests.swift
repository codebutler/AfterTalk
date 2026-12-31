// P2PResourceLimitTests.swift
// What one peer may use up or reach at the expense of others (`docs/P2P_PROTOCOL.md` §7).

@testable import AppleTalkP2P
import AppleTalkCore
import AppleTalkRouter
import Foundation
import HybridCrypto
import Testing

private func poll(_ condition: @Sendable () async -> Bool) async -> Bool {
    for _ in 0..<400 {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return false
}

/// A link to a peer that cannot be reached: sending waits for `gate`, then fails.
private struct UnreachableLink: PeerChannelLink {
    let peerID = "dead"
    let isRelayed = false
    let gate: AsyncStream<Void>
    let started: AsyncStream<Void>.Continuation
    let incomingDDP = AsyncStream<Data> { _ in }
    let incomingControl = AsyncStream<Data> { _ in }
    func connectionState() async -> PeerConnectionState { .connecting }
    func sendDDP(_ payload: Data) async throws {
        started.yield()
        for await _ in gate { break }
        throw PeerTransportError.handshakeTimeout
    }
    func sendControl(_ payload: Data) async throws {}
    func restartICE() async {}
    func close() async {}
}

extension P2PManager {
    fileprivate func addGuestWithoutLink(_ guest: NodeIdentity) {
        publicGuests[guest.peerID] = PublicGuest(keys: guest.keys.publicKeys, displayName: "G", isInbound: true)
    }
    fileprivate var guestCount: Int { publicGuests.count }
}

@Suite("P2P limits per peer")
struct P2PResourceLimitTests {
    private let noPrinting = PortForwardingPolicy.trustedPeer(allowAppleShare: true, allowPrinting: false, allowLocalLANBridge: true)
    private let printing = PortForwardingPolicy.trustedPeer(allowAppleShare: true, allowPrinting: true, allowLocalLANBridge: true)

    private func request(userBytes: [UInt8], data: [UInt8] = []) -> DDPDatagram {
        DDPDatagram(
            source: AppleTalkAddress(network: 200, node: 10, socket: 0x81),
            destination: AppleTalkAddress(network: 300, node: 5, socket: 0x90),
            protocolType: DDPConstants.protocolATP,
            payload: Data([0x60, 0xFF, 0, 7] + userBytes + data)
        )
    }

    @Test("Without the printing permission a peer cannot contact a printer it knows the address of")
    func papContact() {
        let openConn = request(userBytes: [0x2A, 1, 0, 0], data: [0x82, 8, 0, 0])
        let sendStatus = request(userBytes: [0, 8, 0, 0])
        for packet in [openConn, sendStatus] {
            #expect(!P2PPacketPolicyFilter.shouldAcceptInbound(packet, policy: noPrinting))
            #expect(P2PPacketPolicyFilter.shouldAcceptInbound(packet, policy: printing))
        }
        // ASP on session 1 and 8, whose ID is where PAP has its function: OpenSess, CloseSess,
        // Tickle, and a four-byte command (FPCloseVol) with sequence number 0.
        let fileSharing = [
            request(userBytes: [4, 0x83, 1, 0]),
            request(userBytes: [1, 1, 0, 0]),
            request(userBytes: [5, 1, 0, 0]),
            request(userBytes: [2, 8, 0, 0], data: [18, 0]),
            request(userBytes: [2, 1, 0, 0], data: [2, 0, 0, 1]),
        ]
        for packet in fileSharing {
            #expect(P2PPacketPolicyFilter.shouldAcceptInbound(packet, policy: noPrinting))
        }
    }

    @Test("Services that a peer may not use are left out of the answers to a lookup for all types")
    func printersHiddenInReplies() throws {
        func tuple(_ type: String, _ node: UInt8) -> NBPTuple {
            NBPTuple(network: 300, node: node, socket: 0x90, enumerator: 1, object: "Büro", type: type, zone: "*")
        }
        let mixed = NBPBuilder.lookupReplyPacket(id: 9, tuples: [tuple("LaserWriter", 1), tuple("AFPServer", 2), tuple("LQ", 3)])
        let expected = NBPBuilder.lookupReplyPacket(id: 9, tuples: [tuple("AFPServer", 2)])
        #expect(P2PPacketPolicyFilter.hidingServices(inNBP: mixed, policy: noPrinting) == expected)
        #expect(P2PPacketPolicyFilter.hidingServices(inNBP: expected, policy: noPrinting) == expected)
        #expect(P2PPacketPolicyFilter.hidingServices(inNBP: mixed, policy: printing) == mixed)
        let printersOnly = NBPBuilder.lookupReplyPacket(id: 9, tuples: [tuple("LaserWriter", 1), tuple("LQ", 3)])
        let noFiles = PortForwardingPolicy.trustedPeer(allowAppleShare: false, allowPrinting: true)
        #expect(P2PPacketPolicyFilter.hidingServices(inNBP: mixed, policy: noFiles) == printersOnly)
        let printerOnly = NBPBuilder.lookupReplyPacket(id: 9, tuples: [tuple("DeskWriter", 1)])
        #expect(P2PPacketPolicyFilter.hidingServices(inNBP: printerOnly, policy: noPrinting) == nil)
        #expect(P2PPacketPolicyFilter.hidingServices(inNBP: mixed.dropLast(3), policy: noPrinting) == nil)
        let lookup = NBPBuilder.lookupPacket(
            object: "=", type: "LaserWriter", zone: "*", id: 1, address: AppleTalkAddress(network: 1, node: 2, socket: 3)
        )
        #expect(P2PPacketPolicyFilter.hidingServices(inNBP: lookup, policy: noPrinting) == lookup)
    }

    @Test("A peer that cannot be reached does not hold up datagrams for others")
    func unreachablePeer() async throws {
        let service = P2PAppleTalkService(virtualNetwork: 40000)
        let (gate, open) = AsyncStream.makeStream(of: Void.self)
        let (started, startedCont) = AsyncStream.makeStream(of: Void.self)
        let (near, far) = InMemoryPeerChannelLink.makePair(peerA: "aa", peerB: "bb")
        await service.attachPeer(
            peerID: "dead", displayName: "D", isPublicGuest: false, remoteVirtualNetwork: 50001,
            policy: PortForwardingPolicy(), link: UnreachableLink(gate: gate, started: startedCont)
        )
        await service.attachPeer(
            peerID: "bb", displayName: "B", isPublicGuest: false, remoteVirtualNetwork: 50002,
            policy: PortForwardingPolicy(), link: near
        )
        func send(to network: UInt16) async throws {
            try await service.sendDDP(
                destination: AppleTalkAddress(network: network, node: 1, socket: 200),
                sourceSocket: 201, protocolType: 3, payload: Data([1, 2, 3])
            )
        }
        let failing = Task { try await send(to: 50001) }
        for await _ in started { break }
        // Queued behind the datagram that is about to fail.
        try await send(to: 50002)
        open.yield()
        await #expect(throws: PeerTransportError.self) { try await failing.value }
        var received = far.incomingDDP.makeAsyncIterator()
        #expect(await received.next() != nil)
        await service.close()
    }

    @Test("A socket that this node used as a client does not let the peer open a session to it")
    func reusedClientSocket() async throws {
        let service = P2PAppleTalkService(virtualNetwork: 40000)
        let (near, far) = InMemoryPeerChannelLink.makePair(peerA: "aa", peerB: "bb")
        await service.attachPeer(
            peerID: "bb", displayName: "B", isPublicGuest: false, remoteVirtualNetwork: 50002,
            policy: .trustedPeer(allowAppleShare: false, allowPrinting: false), link: near
        )
        let (own, server) = (AppleTalkAddress(network: 40000, node: 1, socket: 0x90), AppleTalkAddress(network: 50002, node: 1, socket: 250))
        func request(_ userBytes: [UInt8], _ data: [UInt8] = []) -> Data { Data([0x40, 1, 0, 1] + userBytes + data) }
        try await service.sendDDP(
            destination: server, sourceSocket: own.socket, protocolType: DDPConstants.protocolATP, payload: request([3, 0, 0, 0])
        )
        func arrives(_ payload: Data) async throws -> Bool {
            try await far.sendDDP(DDPHelper.buildLongHeader(
                destination: own, source: server, protocolType: DDPConstants.protocolATP, payload: payload
            ))
            // A reply to a lookup always passes, and marks the end.
            let end = NBPBuilder.lookupReplyPacket(id: 1, tuples: [])
            try await far.sendDDP(DDPHelper.buildLongHeader(
                destination: own, source: server, protocolType: DDPConstants.protocolNBP, payload: end
            ))
            let first = try await service.readDDP()
            guard first?.protocolType == DDPConstants.protocolATP else { return false }
            _ = try await service.readDDP()
            return true
        }
        // A tickle and a PAP SendData on connection 3 are part of a session that this node opened.
        #expect(try await arrives(request([5, 1, 0, 0])))
        #expect(try await arrives(request([3, 3, 0, 1])))
        // PAP OpenConn and SendStatus, ASP GetStatus and OpenSess
        for contact in [
            request([0x2A, 1, 0, 0], [0x82, 8, 0, 0]), request([0, 8, 0, 0]), request([3, 0, 0, 0]), request([4, 0x83, 1, 0]),
        ] {
            #expect(try await !arrives(contact))
        }
        await service.close()
    }

    @Test("A peer that sends control messages faster than they are read is disconnected")
    func controlFlood() async throws {
        let (near, far) = InMemoryPeerChannelLink.makePair(peerA: "aa", peerB: "bb")
        let fanout = PeerChannelLinkFanout(upstream: near)
        let subscriber = fanout.makeSubscriber()
        let message = try JSONEncoder().encode(P2PControlMessage.keepalive)
        for _ in 0..<PeerChannelLinkFanout.maxUnreadControl { try await far.sendControl(message) }
        try await Task.sleep(for: .milliseconds(100))
        #expect(await fanout.connectionState().isConnected)
        for _ in 0..<2 { try? await far.sendControl(message) }
        #expect(await poll { await fanout.connectionState() == .offline })
        withExtendedLifetime(subscriber) {}
    }

    @Test("A guest without a link gives up its place")
    func guestWithoutLink() async throws {
        let node = P2PManager(
            identity: try NodeIdentity(), trustStore: TrustStore(storageURL: nil),
            config: P2PNodeConfig(displayName: "T", zoneName: "Z", visibility: .publicOpen, powDifficulty: 0),
            signaling: await InMemorySignalingHub().makeClient(), enableSTUN: false
        )
        await node.start()
        await node.addGuestWithoutLink(try NodeIdentity())
        await node.recoverLinks()
        #expect(await node.guestCount == 1)
        await node.recoverLinks(guestTimeout: .zero)
        #expect(await node.guestCount == 0)
        await node.stop()
    }

    @Test("A trust request cannot store long texts")
    func requestTextLimits() throws {
        let store = TrustStore(storageURL: nil)
        let peer = try NodeIdentity()
        let long = String(repeating: "x", count: 100_000)
        store.rememberKeys(peer.keys.publicKeys)
        let disposition = store.recordIncomingRequest(
            peerID: peer.peerID, displayName: long,
            zoneName: "e" + String(repeating: "\u{301}", count: 100_000), note: long, inviteToken: long,
            privacyPolicy: .directoryAndCodes
        )
        guard case .queued(let request) = disposition else {
            Issue.record("Not queued: \(disposition)")
            return
        }
        #expect(request.displayName.count == 48)
        #expect(request.zoneName.utf8.count <= 128)
        #expect(request.note.count == 140)
        #expect(request.inviteToken == nil)
    }
}
