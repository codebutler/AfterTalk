// P2PResourceLimitTests.swift
// What one peer may use up or reach at the expense of others (`docs/P2P_PROTOCOL.md` §7).

@testable import AppleTalkP2P
@testable import AppleTalkCore
import AppleTalkRouter
import AFPServer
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

    @Test("An answer to everybody names to each peer only what it may use")
    func broadcastReplies() async throws {
        let service = P2PAppleTalkService(virtualNetwork: 40000)
        var links: [InMemoryPeerChannelLink] = []
        for (id, network, policy) in [("bb", UInt16(50000), noPrinting), ("cc", 50001, printing)] {
            let (near, far) = InMemoryPeerChannelLink.makePair(peerA: "aa", peerB: id)
            await service.attachPeer(
                peerID: id, displayName: id, isPublicGuest: false, remoteVirtualNetwork: network, policy: policy, link: near
            )
            links.append(far)
        }
        let tuples = ["LaserWriter", "AFPServer"].map {
            NBPTuple(network: 40000, node: 1, socket: 0x90, enumerator: 1, object: "Mac", type: $0, zone: "*")
        }
        try await service.sendDDP(
            destination: AppleTalkAddress(network: 0, node: 0xFF, socket: 2), sourceSocket: 2,
            protocolType: DDPConstants.protocolNBP, payload: NBPBuilder.lookupReplyPacket(id: 9, tuples: tuples)
        )
        for (link, types) in zip(links, [["AFPServer"], ["LaserWriter", "AFPServer"]]) {
            var received = link.incomingDDP.makeAsyncIterator()
            let wire = try #require(await received.next())
            let datagram = try #require(DDPHelper.parse(wire, lapType: 2))
            #expect(NBPParser.parseLookupReply(datagram.payload).map(\.type) == types)
        }
        await service.close()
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

    @Test("Of the zones that a peer announces, only a limited number of valid ones is kept")
    func zoneLimits() {
        func advert(_ network: UInt16, _ zones: [String]) -> P2PRouteAdvertisement {
            P2PRouteAdvertisement(networkStart: network, networkEnd: network, distance: 0, zones: zones)
        }
        let names = (0..<1000).map { "Zone \($0)" }
        let kept = P2PNetworkOwnership.usableAdvertisements(
            [advert(1, ["", String(repeating: "z", count: 129), "Büro"])] + (2..<20).map { advert($0, names) }
        )
        #expect(kept.count == 19, "The networks themselves stay")
        #expect(kept[0].zones == ["Büro"])
        #expect(kept[1].zones == Array(names.prefix(P2PNetworkOwnership.maxZonesPerRange)))
        #expect(kept.map(\.zones.count).reduce(0, +) == P2PNetworkOwnership.maxZonesPerPeer)
    }

    @Test("The networks of a peer that is gone are kept for it for a while, and only so many guests are remembered")
    func departedNetworks() {
        let start = ContinuousClock.now
        func range(_ network: Int) -> AppleTalkNetworkRange { AppleTalkNetworkRange(start: UInt16(network), end: UInt16(network)) }
        func alias(_ network: Int) -> [NetworkRangeAlias] {
            [NetworkRangeAlias(remoteRange: range(1), localAliasRange: range(network))]
        }
        var departed = DepartedNetworks()
        departed.reserve(alias(7), ofPeer: "friend", isGuest: false, now: start)
        #expect(departed.ranges(excludingPeer: "other", now: start + .seconds(599)) == [range(7)])
        #expect(departed.ranges(excludingPeer: "friend", now: start).isEmpty)
        #expect(departed.ranges(excludingPeer: "other", now: start + .seconds(600)).isEmpty)

        for i in 0...DepartedNetworks.maxGuests {
            departed.reserve(alias(1000 + i), ofPeer: "g\(i)", isGuest: true, now: start + .milliseconds(i))
        }
        let kept = Set(departed.ranges(excludingPeer: "other", now: start + .seconds(1)))
        #expect(kept.count == DepartedNetworks.maxGuests + 1)
        #expect(kept.contains(range(7)) && !kept.contains(range(1000)))
        #expect(departed.aliases(ofPeer: "friend", now: start + .seconds(599)) == alias(7))
        #expect(departed.aliases(ofPeer: "friend", now: start + .seconds(600)).isEmpty)
    }

    @Test("Nobody gets the networks of a peer whose link has ended, until it is back")
    func departedPeer() async throws {
        let service = P2PAppleTalkService(virtualNetwork: 40000)
        func attach(_ id: String, _ network: UInt16, guest: Bool) async -> InMemoryPeerChannelLink {
            let (near, far) = InMemoryPeerChannelLink.makePair(peerA: "aa", peerB: id)
            await service.attachPeer(
                peerID: id, displayName: id, isPublicGuest: guest, remoteVirtualNetwork: network,
                policy: PortForwardingPolicy(), link: near
            )
            return far
        }
        let friendsAddress = AppleTalkAddress(network: 50000, node: 7, socket: 200)
        _ = await attach("friend", 50000, guest: false)
        #expect(await service.resolveOrigin(for: friendsAddress)?.peerID == "friend")
        await service.detachPeer(peerID: "friend")

        let other = await attach("other", 30000, guest: true)
        try await other.sendControl(JSONEncoder().encode(P2PControlMessage.routesSync(routes: [50000, 33333].map {
            P2PRouteAdvertisement(networkStart: $0, networkEnd: $0, distance: 0, zones: [])
        })))
        // Once the second network has come through, the first was handled as well.
        #expect(await poll { await service.resolveOrigin(for: AppleTalkAddress(network: 33333, node: 1, socket: 1)) != nil })
        #expect(await service.resolveOrigin(for: friendsAddress) == nil)

        _ = await attach("friend", 50000, guest: false)
        #expect(await service.resolveOrigin(for: friendsAddress)?.peerID == "friend")
        await service.close()
    }

    @Test("The networks of a peer stay its own while it is offered new links, until it is back")
    func peerThatIsOfferedLinks() async throws {
        let table = PeerOriginTable()
        let service = P2PAppleTalkService(virtualNetwork: 30000)
        await service.setPeerRangesCallback { peer, ranges, _ in table.setServiceRanges(ranges, for: peer) }
        func attach(_ id: String, _ network: UInt16) async -> InMemoryPeerChannelLink {
            let (near, far) = InMemoryPeerChannelLink.makePair(peerA: "me", peerB: id)
            await service.attachPeer(
                peerID: id, displayName: id, isPublicGuest: false, remoteVirtualNetwork: network,
                policy: PortForwardingPolicy(), link: near
            )
            table.setOrigin(.p2pTrusted(peerID: id, displayName: id), for: id)
            return far
        }
        func detach(_ id: String) async {
            table.remove(peerID: id)
            await service.detachPeer(peerID: id)
        }
        func sendNetworks(_ starts: [UInt16], over link: InMemoryPeerChannelLink) async throws {
            try await link.sendControl(P2PControlMessage.routesSync(routes: starts.map {
                P2PRouteAdvertisement(networkStart: $0, networkEnd: $0 + 5, distance: 1, zones: ["Z"])
            }).encoded())
        }
        let mac = AppleTalkAddress(network: 40000, node: 5, socket: 130)
        try await sendNetworks([100], over: await attach("aa", 50001))
        #expect(await poll { table.connectedPeer(at: mac) == "aa" })

        // The link fails, and the peer stays offline for two more offers.
        for _ in 0..<2 {
            await detach("aa")
            _ = await attach("aa", 50001)
            #expect(table.resolve(mac).peerID == "aa")
            #expect(table.connectedPeer(at: mac) == nil)
        }
        try await sendNetworks([100], over: await attach("bb", 50002))
        #expect(await poll { table.connectedPeer(at: AppleTalkAddress(network: 40006, node: 5, socket: 130)) == "bb" })
        #expect(table.resolve(mac).peerID == "aa")

        // It is back, with one network more. The old one has its number again.
        await detach("aa")
        try await sendNetworks([20, 100], over: await attach("aa", 50001))
        #expect(await poll { table.connectedPeer(at: mac) == "aa" })
        #expect(table.connectedPeer(at: AppleTalkAddress(network: 40012, node: 5, socket: 130)) == "aa")
        await service.close()
    }

    @Test("IP traffic is for peers bridged to the local network, and never for the node itself")
    func macIP() async throws {
        let own = AppleTalkAddress(network: 40000, node: 1, socket: 72)
        let source = AppleTalkAddress(network: 50000, node: 1, socket: 72)
        func packet(_ type: UInt8, to socket: UInt8) -> Data {
            DDPHelper.buildLongHeader(
                destination: AppleTalkAddress(network: own.network, node: own.node, socket: socket), source: source,
                protocolType: type, payload: Data([0x40, 1, 0, 1, 0, 0, 0, 1])
            )
        }
        let ip = packet(DDPConstants.protocolIP, to: 72)
        let datagram = try #require(DDPHelper.parse(ip, lapType: 2))
        #expect(P2PPacketPolicyFilter.shouldAcceptInbound(datagram, policy: printing))
        #expect(!P2PPacketPolicyFilter.shouldAcceptInbound(
            datagram, policy: .trustedPeer(allowAppleShare: true, allowPrinting: true, allowLocalLANBridge: false)
        ))

        let service = P2PAppleTalkService(virtualNetwork: 40000)
        let (near, far) = InMemoryPeerChannelLink.makePair(peerA: "aa", peerB: "bb")
        await service.attachPeer(
            peerID: "bb", displayName: "B", isPublicGuest: false, remoteVirtualNetwork: 50000, policy: printing, link: near
        )
        // IP, a request for an address, and then something that is let through.
        for wire in [ip, packet(DDPConstants.protocolATP, to: 72), packet(DDPConstants.protocolATP, to: 200)] {
            try await far.sendDDP(wire)
        }
        let first = try await service.readDDP()
        #expect(first?.destinationSocket == 200)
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

    @Test("A broken datagram from a peer does not get past the firewall")
    func firewall() async throws {
        let service = P2PAppleTalkService(virtualNetwork: 40000), log = PacketFirewallLog()
        await service.setFirewallLog(log)
        let (near, far) = InMemoryPeerChannelLink.makePair(peerA: "aa", peerB: "bb")
        await service.attachPeer(
            peerID: "bb", displayName: "B", isPublicGuest: false, remoteVirtualNetwork: 50002, policy: PortForwardingPolicy(), link: near
        )
        let (own, peer) = (AppleTalkAddress(network: 40000, node: 1, socket: 2), AppleTalkAddress(network: 50002, node: 1, socket: 0x90))
        let good = NBPBuilder.lookupPacket(object: "=", type: "AFPServer", zone: "*", id: 1, address: peer)
        for payload in [Data(good.dropLast()), good] {
            try await far.sendDDP(DDPHelper.buildLongHeader(
                destination: own, source: peer, protocolType: DDPConstants.protocolNBP, payload: payload
            ))
        }
        #expect(try await service.readDDP()?.payload == good)
        #expect(log.snapshot().map(\.rule) == [.malformedNBP])
        await service.close()
    }
}
