// P2PHostilePeerTests.swift
// Regression tests for input from hostile peers and relays (`docs/P2P_PROTOCOL.md` §2.4, §3, §7).

import Synchronization
import Testing
import TestSupport
import Foundation
import HybridCrypto
import Crypto
import AFPServer
import AppleTalkCore
@testable import AppleTalkP2P
import AppleTalkRouter

private func identity(_ byte: UInt8) throws -> NodeIdentity {
    try NodeIdentity(seed: Data(repeating: byte, count: 32))
}

private func range(_ start: UInt16, _ end: UInt16) -> AppleTalkNetworkRange {
    AppleTalkNetworkRange(start: start, end: end)
}

private func datagram(from network: UInt16, node: UInt8 = 5, protocolType: UInt8 = 4, payload: Data = Data([1, 2, 3])) -> Data {
    DDPHelper.buildLongHeader(
        destination: AppleTalkAddress(network: 40000, node: 1, socket: 200),
        source: AppleTalkAddress(network: network, node: node, socket: 201),
        protocolType: protocolType,
        payload: payload
    )
}

/// Waits up to 30 seconds, as in the other P2P tests. Connecting takes over 4 on a busy machine.
private func poll(_ condition: @Sendable () async -> Bool) async -> Bool {
    for _ in 0..<3000 {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return false
}

/// What `P2PAppleTalkService` reported about a peer's networks.
private final class OwnRangeReports: @unchecked Sendable {
    private let lock = NSLock()
    private var reports: [(ranges: [AppleTalkNetworkRange], own: AppleTalkNetworkRange?)] = []
    func append(_ ranges: [AppleTalkNetworkRange], _ own: AppleTalkNetworkRange?) { lock.withLock { reports.append((ranges, own)) } }
    var last: (ranges: [AppleTalkNetworkRange], own: AppleTalkNetworkRange?)? { lock.withLock { reports.last } }
}

@Suite("P2P Hostile Peer: Network Ownership")
struct P2PNetworkOwnershipTests {
    private func makeService() async -> (P2PAppleTalkService, InMemoryPeerChannelLink) {
        let service = P2PAppleTalkService(virtualNetwork: 40000)
        let (near, far) = InMemoryPeerChannelLink.makePair(peerA: "aa", peerB: "bb")
        await service.attachPeer(
            peerID: "bb", displayName: "B", isPublicGuest: true, remoteVirtualNetwork: 50000,
            policy: PortForwardingPolicy(), link: near
        )
        return (service, far)
    }

    @Test("Texts in cards and messages are cut to the lengths our own nodes keep to")
    func receivedTextIsCut() throws {
        // One character with a million combining marks counts as one, so bytes are limited as well.
        let long = String(repeating: "x", count: 100_000), marks = "e" + String(repeating: "\u{301}", count: 100_000)
        for text in [long, marks] {
            let services = [String](repeating: text, count: 200)
            let card = try JSONDecoder().decode(DirectoryCard.self, from: JSONSerialization.data(withJSONObject: [
                "version": 1, "timestamp": 1, "displayName": text, "zoneName": text, "note": text,
                "accessMode": text, "services": services,
            ] as [String: Any]))
            #expect(card.services.count == 32)
            for field in [card.displayName, card.zoneName, card.note, card.accessMode] + card.services {
                #expect(!field.isEmpty && field.utf8.count <= 96 * 40)
            }
            let message = try JSONDecoder().decode(InboxMessage.self, from: JSONSerialization.data(withJSONObject: [
                "version": 1, "timestamp": 1, "kind": text, "displayName": text, "zoneName": text, "note": text,
                "inviteToken": text,
            ] as [String: Any]))
            #expect(message.inviteToken == nil)
            for field in [message.kind, message.displayName, message.zoneName, message.note] {
                #expect(!field.isEmpty && field.utf8.count <= 140 * 40)
            }
        }
        let family = String(repeating: "👨‍👩‍👧‍👦", count: 60)
        let own = DirectoryCard(displayName: family, zoneName: "Zone", note: "", accessMode: "public", services: ["afp"])
        #expect(own.displayName == String(family.prefix(48)))
        #expect(try JSONDecoder().decode(DirectoryCard.self, from: JSONEncoder().encode(own)) == own)
    }

    @Test("Only datagrams from networks the peer owns are accepted")
    func sourceFilter() async throws {
        let (service, far) = await makeService()
        // Net 0, unadvertised, and invalid nodes come first; only the last one is legitimate.
        for bad in [datagram(from: 0), datagram(from: 1234), datagram(from: 50000, node: 0), datagram(from: 50000, node: 255)] {
            try await far.sendDDP(bad)
        }
        try await far.sendDDP(datagram(from: 50000, node: 9))
        let received = try await service.readDDP()
        #expect(received?.sourceNet == 50000)
        #expect(received?.sourceNode == 9)
        await service.close()
    }

    @Test("A datagram for a network nobody owns goes to no peer")
    func unknownNetworkIsDropped() async throws {
        let (service, far) = await makeService()
        try await service.sendDDP(
            destination: AppleTalkAddress(network: 41_234, node: 5, socket: 200), sourceSocket: 200, protocolType: 4,
            payload: Data("private".utf8)
        )
        try await service.sendDDP(
            destination: AppleTalkAddress(network: 50000, node: 5, socket: 200), sourceSocket: 200, protocolType: 4,
            payload: Data("for B".utf8)
        )
        var received = far.incomingDDP.makeAsyncIterator()
        #expect(await received.next()?.suffix(5) == Data("for B".utf8))
        await service.close()
    }

    @Test("NBP tuples do not make a network the peer's")
    func nbpTupleIsNotAnAdvertisement() async throws {
        let (service, far) = await makeService()
        // LkUp-Reply naming 77.3 from a legitimate source.
        var nbp = Data([0x31, 0x01, 0x00, 77, 3, 200, 0])
        for field in ["X", "AFPServer", "*"] { nbp.append(UInt8(field.utf8.count)); nbp.append(contentsOf: field.utf8) }
        try await far.sendDDP(datagram(from: 50000, protocolType: 2, payload: nbp))
        _ = try await service.readDDP()
        #expect(await service.resolveOrigin(for: AppleTalkAddress(network: 77, node: 3, socket: 0)) == nil)
        await service.close()
    }

    @Test("An advertised local-looking network is aliased and attributed to the peer")
    func advertisedNetworkIsAliased() async throws {
        let (service, far) = await makeService()
        let advert = P2PControlMessage.routesSync(routes: [
            P2PRouteAdvertisement(networkStart: 1, networkEnd: 5, distance: 1, zones: ["Z"]),
            P2PRouteAdvertisement(networkStart: 40000, networkEnd: 40000, distance: 1, zones: ["Z"]),
        ])
        try await far.sendControl(JSONEncoder().encode(advert))
        // The peer's own network, 1-5, and the one that collides with this node's.
        #expect(await poll { await service.occupiedRanges(excludingPeer: "none").count == 4 })
        #expect(await service.resolveOrigin(for: AppleTalkAddress(network: 3, node: 1, socket: 0)) == nil)
        #expect(await service.resolveOrigin(for: AppleTalkAddress(network: 40000, node: 1, socket: 0)) == nil)
        try await far.sendDDP(datagram(from: 3))
        let net = try #require(try await service.readDDP()).sourceNet
        #expect(net > 5 && net != 40000)
        #expect(await service.resolveOrigin(for: AppleTalkAddress(network: net, node: 5, socket: 0))?.peerID == "bb")
        await service.close()
    }

    @Test("A peer's own network is reported while it is attached, whatever it advertises")
    func ownNetworkReport() async throws {
        let reports = OwnRangeReports()
        let service = P2PAppleTalkService(virtualNetwork: 40000)
        await service.setPeerRangesCallback { _, ranges, own in reports.append(ranges, own) }
        let (near, far) = InMemoryPeerChannelLink.makePair(peerA: "aa", peerB: "bb")
        await service.attachPeer(
            peerID: "bb", displayName: "B", isPublicGuest: true, remoteVirtualNetwork: 50000,
            policy: PortForwardingPolicy(), link: near
        )
        let own = AppleTalkNetworkRange(start: 50000, end: 50000)
        #expect(reports.last?.own == own)
        try await far.sendControl(JSONEncoder().encode(P2PControlMessage.routesSync(routes: [
            P2PRouteAdvertisement(networkStart: 20000, networkEnd: 20005, distance: 1, zones: ["Z"]),
        ])))
        #expect(await poll { reports.last?.ranges.count == 2 })
        #expect(reports.last?.own == own)
        await service.detachPeer(peerID: "bb")
        #expect(reports.last?.ranges.isEmpty == true)
        #expect(reports.last?.own == nil)
        await service.close()
    }

    @Test("A bridged peer's router may use its own network for NBP and ZIP only")
    func routerPortSourceFilter() async throws {
        let peer = try identity(9)
        let (near, far) = InMemoryPeerChannelLink.makePair(peerA: "aa", peerB: peer.peerID)
        let port = P2PRouterPort(
            peerID: peer.peerID, displayName: "B", policy: .trustedPeer(allowLocalLANBridge: true), link: near,
            localPeerID: "aa", localDisplayName: "A", localZoneName: "Z", localVirtualNetwork: 40000
        )
        let (packets, continuation) = AsyncStream.makeStream(of: IncomingRouterPacket.self)
        _ = try await port.open(
            onPacket: { continuation.yield($0) },
            onExteriorEvent: { _ in },
            exportRoutesAndZones: { ([], [:]) }
        )
        let advert = P2PControlMessage.routesSync(routes: [
            P2PRouteAdvertisement(networkStart: 200, networkEnd: 205, distance: 1, zones: ["Z"]),
        ])
        try await far.sendControl(JSONEncoder().encode(advert))
        #expect(await poll { await port.ownsLocalNetwork(200) })

        let own = peer.defaultVirtualNetwork
        // ATP (3) from the router's network, then a network nobody advertised, are dropped.
        for (network, type) in [(own, 3), (300, 2), (0, 2), (own, 2), (own, 6), (205, 3)] as [(UInt16, UInt8)] {
            try await far.sendDDP(datagram(from: network, protocolType: type))
        }
        var received: [[UInt16]] = []
        for await packet in packets {
            received.append([packet.datagram.source.network, UInt16(packet.datagram.protocolType)])
            if packet.datagram.source.network == 205 { break }
        }
        #expect(received == [[own, 2], [own, 6], [205, 3]])
        #expect(await !port.ownsLocalNetwork(own))
        await port.close()
    }

    @Test("Two peers with the same LAN numbers that connect together get different aliases")
    func simultaneousPeersNeverShareAnAlias() async throws {
        // The router's table still shows only the local cable when both ports choose.
        let registry = NetworkAliasRegistry()
        var ports: [P2PRouterPort] = []
        var remotes: [InMemoryPeerChannelLink] = []
        for seed in [11, 12] as [UInt8] {
            let peer = try identity(seed)
            let (near, far) = InMemoryPeerChannelLink.makePair(peerA: "aa", peerB: peer.peerID)
            let port = P2PRouterPort(
                peerID: peer.peerID, displayName: "P\(seed)", policy: .trustedPeer(allowLocalLANBridge: true), link: near,
                localPeerID: "aa", localDisplayName: "A", localZoneName: "Z", localVirtualNetwork: 40000,
                aliasRegistry: registry, occupiedRangesProvider: { [range(100, 100)] }
            )
            _ = try await port.open(onPacket: { _ in }, onExteriorEvent: { _ in }, exportRoutesAndZones: { ([], [:]) })
            ports.append(port)
            remotes.append(far)
        }
        let advert = try JSONEncoder().encode(P2PControlMessage.routesSync(routes: [
            P2PRouteAdvertisement(networkStart: 100, networkEnd: 100, distance: 1, zones: ["Z"]),
        ]))
        for remote in remotes { try await remote.sendControl(advert) }
        for port in ports { #expect(await poll { await !port.activeAliases().isEmpty }) }
        let first = await ports[0].activeAliases().map(\.localAliasRange)
        let second = await ports[1].activeAliases().map(\.localAliasRange)
        #expect(Set(first + second) == [range(40000, 40000), range(40001, 40001)])

        // The range of a closed port is kept for its peer, and a repeated advertisement keeps the alias.
        await ports[0].close()
        func claim(portID: String) -> [AppleTalkNetworkRange] {
            registry.updateMappings(
                of: NetworkNumberRemapper(), portID: portID, remoteRanges: [range(100, 100)], occupiedRanges: [range(100, 100)]
            ).map(\.localAliasRange)
        }
        #expect(claim(portID: "new") == [range(40002, 40002)])
        #expect(claim(portID: ports[0].id) == first)
        try await remotes[1].sendControl(advert)
        try await remotes[1].sendControl(JSONEncoder().encode(P2PControlMessage.keepalive))
        #expect(await ports[1].activeAliases().map(\.localAliasRange) == second)
        await ports[1].close()
    }

    @Test("Unread datagrams are bounded, oldest dropped first")
    func pendingQueueIsBounded() async throws {
        let (service, far) = await makeService()
        let total = P2PAppleTalkService.maxPendingDatagrams + 50
        for i in 0..<total {
            try await far.sendDDP(datagram(from: 50000, payload: Data([2, UInt8(i >> 8), UInt8(i & 0xFF)])))
            if i % 100 == 0 { try await Task.sleep(for: .milliseconds(5)) }
        }
        try await Task.sleep(for: .milliseconds(300))
        let first = try #require(try await service.readDDP())
        #expect(first.payload == Data([2, 0, 50]))
        await service.close()
    }

    @Test("A colliding range without a free alias is not mapped")
    func exhaustedRemapper() {
        let remapper = NetworkNumberRemapper()
        let aliases = remapper.updateMappings(remoteRanges: [range(100, 105)], occupiedRanges: [range(1, 65534)])
        #expect(aliases.isEmpty)
        #expect(!remapper.hasMapping(forRemoteNetwork: 100))
    }

    @Test("A departed peer's sessions do not become local LAN sessions")
    func originAfterDisconnect() {
        let table = PeerOriginTable()
        let address = AppleTalkAddress(network: 50000, node: 1, socket: 0)
        table.setServiceRanges([range(50000, 50000)], for: "bb")
        #expect(table.resolve(address) == .p2pPublicGuest(peerID: "bb", displayName: "Guest"))
        table.setOrigin(.p2pTrusted(peerID: "bb", displayName: "B"), for: "bb")
        #expect(table.resolve(address) == .p2pTrusted(peerID: "bb", displayName: "B"))
        #expect(table.connectedPeer(at: address) == "bb")
        table.remove(peerID: "bb")
        #expect(table.connectedPeer(at: address) == nil, "Nothing is sent to a peer that left")
        table.setServiceRanges([], for: "bb")
        #expect(table.resolve(address) == .p2pTrusted(peerID: "bb", displayName: "B"))
        #expect(table.resolve(AppleTalkAddress(network: 7, node: 1, socket: 0)) == .localLAN)
    }

    @Test("A session request that came over a peer's link counts once")
    func openingsCountOnce() {
        let table = PeerOriginTable()
        table.setServiceRanges([range(50000, 50000)], for: "bb")
        let source = AppleTalkAddress(network: 50000, node: 1, socket: 130)
        func request(_ id: UInt16) -> DDPDatagram {
            DDPDatagram(
                source: source, destination: AppleTalkAddress(network: 1, node: 1, socket: 250), protocolType: 3,
                payload: ATPPacketBuilder.requestPacket(
                    transactionID: id, userBytes: 0x0482_0100, payload: Data(), exactlyOnce: true, bitmap: 1
                )
            )
        }
        func take(_ id: UInt16) -> Bool {
            table.takeDelivery(of: AFPSessionOpening(source: source, transactionID: id, userBytes: 0x0482_0100))
        }
        #expect(!take(1))
        table.noteArrival(of: request(1), from: "bb")
        #expect(!take(2))
        #expect(take(1))
        #expect(!take(1))
        // The link repeats the request, because the server's reply got lost.
        table.noteArrival(of: request(1), from: "bb")
        #expect(take(1))
    }
}

@Suite("P2P Hostile Peer: Signaling")
struct P2PHostileSignalingTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test("Schnorr verification accepts own signatures and the BIP-340 vector, and rejects changes")
    func schnorrVerify() throws {
        // BIP-340 test vector 0 (secret key 3, message and aux all zero).
        let secret = Data(repeating: 0, count: 31) + Data([3])
        let message = Data(repeating: 0, count: 32)
        let pub = try #require(Data(p2pHexString: "F9308A019258C31049344F85F89D5229B531C845836F99B08601F113BCE036F9"))
        let expected = try #require(Data(p2pHexString:
            "E907831F80848D1069A5371B402410364BDF1C5F8307B0084C55F1CE2DCA8215"
            + "25F66A4A85EA8B71E482A74F382D2CE5EBEEE8FDB2172F477DF4900D310536C0"))
        #expect(Secp256k1Schnorr.xOnlyPublicKey(fromSecret: secret) == pub)
        #expect(Secp256k1Schnorr.sign(message32: message, secretKey: secret, auxRand: message) == expected)
        #expect(Secp256k1Schnorr.verify(signature: expected, message32: message, xOnlyPublicKey: pub))
        for index in [0, 40] {
            var bad = expected
            bad[index] ^= 1
            #expect(!Secp256k1Schnorr.verify(signature: bad, message32: message, xOnlyPublicKey: pub))
        }
        #expect(!Secp256k1Schnorr.verify(signature: expected, message32: Data(repeating: 1, count: 32), xOnlyPublicKey: pub))
        #expect(!Secp256k1Schnorr.verify(signature: expected, message32: message, xOnlyPublicKey: Data(repeating: 0xFF, count: 32)))
    }

    @Test("A Nostr event counts only with the id and signature of its content")
    func nostrEventVerification() throws {
        let secret = Data(repeating: 7, count: 32)
        let content = "quote \" slash / back \\ line\n control \u{1} \u{7F} \u{2028} é"
        let frame = try #require(NostrEventBuilder.makeSignedEventFrame(secretKey32: secret, kind: 30078, topicTag: "t", content: content)).frame
        let array = try #require(try JSONSerialization.jsonObject(with: Data(frame.utf8)) as? [Any])
        let event = try #require(array[1] as? [String: Any])
        func relayFrame(_ changes: [String: Any]) throws -> String {
            let changed = event.merging(changes) { $1 }
            return String(decoding: try JSONSerialization.data(withJSONObject: ["EVENT", "sub", changed]), as: UTF8.self)
        }
        #expect(NostrEventBuilder.verifyEventFrame(try relayFrame([:])))
        #expect(!NostrEventBuilder.verifyEventFrame(try relayFrame(["content": "forged"])))
        #expect(!NostrEventBuilder.verifyEventFrame(try relayFrame(["sig": String(repeating: "0", count: 128)])))
        #expect(!NostrEventBuilder.verifyEventFrame(try relayFrame(["id": String(repeating: "0", count: 64)])))
    }

    @Test("An inbox message counts only for its recipient, in its lifetime and with its proof of work")
    func inboxMessage() throws {
        let alice = try identity(1), bob = try identity(2), eve = try identity(3)
        let bobKeys = bob.keys.publicKeys
        func content(_ kind: TrustInboxKind, invite: String? = nil, pow: Int = 0) throws -> String {
            try InboxMessage(kind: kind.rawValue, displayName: "A", inviteToken: invite, now: now)
                .content(from: alice, to: bobKeys, powDifficulty: pow)
        }
        let accepted = try content(.trustAccepted)
        let opened = try #require(InboxMessage.open(accepted, recipient: bob, now: now))
        #expect(opened.sender == alice.keys.publicKeys)
        #expect(opened.message.displayName == "A")
        #expect(InboxMessage.open(accepted, recipient: eve, now: now) == nil)
        #expect(InboxMessage.open(accepted, recipient: bob, now: now + 8 * 24 * 3600) == nil)
        #expect(InboxMessage.open(accepted, recipient: bob, now: now - 301) == nil)
        #expect(InboxMessage.open(try content(.publicHello), recipient: bob, now: now + 301) == nil)
        for (kind, invite) in [(TrustInboxKind.publicHello, nil), (.trustRequest, "guess")] as [(TrustInboxKind, String?)] {
            #expect(InboxMessage.open(try content(kind, invite: invite, pow: 8), recipient: bob, minPowDifficulty: 8, now: now) != nil)
            #expect(InboxMessage.open(try content(kind, invite: invite), recipient: bob, minPowDifficulty: 30, now: now) == nil)
        }
    }

    @Test("A message passed on to somebody else, or made for another purpose, is refused")
    func misdirectedMessages() throws {
        let alice = try identity(1), bob = try identity(2), eve = try identity(3)
        let payload = try JSONEncoder().encode(InboxMessage(kind: TrustInboxKind.trustAccepted.rawValue, now: now))
        func sealed(label: String = P2PMessageLabel.inbox, signedFor: NodeIdentity? = nil, sealedAs: String = P2PMessageLabel.inbox) throws -> String {
            let frame = try SignedMessage.sign(
                payload, label: label, sender: alice.keys, recipientID: (signedFor ?? bob).keys.publicKeys.id, includesKeys: true
            ).frame
            return try SealedMessage.seal(frame, label: sealedAs, to: bob.keys.publicKeys).base64EncodedString()
        }
        #expect(InboxMessage.open(try sealed(), recipient: bob, now: now) != nil)
        // Eve got a message from Alice and seals it again, to Bob.
        #expect(InboxMessage.open(try sealed(signedFor: eve), recipient: bob, now: now) == nil)
        #expect(InboxMessage.open(try sealed(label: P2PMessageLabel.signal), recipient: bob, now: now) == nil)
        #expect(InboxMessage.open(try sealed(sealedAs: P2PMessageLabel.signal), recipient: bob, now: now) == nil)
        var damaged = try #require(Data(base64Encoded: try sealed()))
        damaged[damaged.count - 20] ^= 1
        #expect(InboxMessage.open(damaged.base64EncodedString(), recipient: bob, now: now) == nil)
        #expect(InboxMessage.open("", recipient: bob, now: now) == nil)
        #expect(InboxMessage.open("AQ==", recipient: bob, now: now) == nil)
    }

    @Test("A presence card needs its sender's keys, signature and proof of work, and expires")
    func directoryCard() throws {
        let alice = try identity(1), mallory = try identity(2)
        let card = DirectoryCard(
            displayName: "A", zoneName: "Z", note: "", accessMode: "public", services: ["AppleShare"], now: now
        )
        let content = try card.content(signedBy: alice, powDifficulty: 8)
        let opened = try #require(DirectoryCard.open(content, minPowDifficulty: 8, now: now))
        #expect(opened.card == card)
        #expect(opened.sender.peerID == alice.peerID)
        #expect(DirectoryCard.open(content, minPowDifficulty: 40, now: now) == nil)
        #expect(DirectoryCard.open(content, now: now + 301) == nil)
        #expect(DirectoryCard.open(content, now: now - 301) == nil)
        let frame = try #require(Data(base64Encoded: content))
        // Another payload, no signature, and somebody else's keys.
        var changed = frame
        changed[frame.count - 3] ^= 1
        var unsigned = frame
        unsigned.resetBytes(in: (1 + NodePublicKeys.byteCount + 8)..<(1 + NodePublicKeys.byteCount + 8 + HybridSignature.byteCount))
        var swapped = frame
        swapped.replaceSubrange(1..<(1 + NodePublicKeys.byteCount), with: mallory.keys.publicKeys.bundle)
        let withoutKeys = Data([0]) + frame.dropFirst(1 + NodePublicKeys.byteCount)
        for bad in [changed, unsigned, swapped, withoutKeys, frame.prefix(100)] {
            #expect(DirectoryCard.open(bad.base64EncodedString(), now: now) == nil)
        }
    }

    @Test("A key card counts only if its keys belong to the peer ID it was looked up for")
    func keyCard() throws {
        let alice = try identity(1).keys.publicKeys, mallory = try identity(2).keys.publicKeys
        let card = try KeyCard.seal(alice)
        #expect(KeyCard.open(card, id: alice.id) == alice)
        #expect(KeyCard.open(card, id: mallory.id) == nil)
        #expect(KeyCard.open(try KeyCard.seal(mallory), id: alice.id) == nil)
        #expect(KeyCard.open("", id: alice.id) == nil)
    }

    @Test("A pairwise signal counts only from the expected peer, to this one, and for five minutes")
    func pairwiseSignal() throws {
        let alice = try identity(1), bob = try identity(2), eve = try identity(3)
        let signal = PairwiseSignal(
            kind: .answer, sessionNonce: "n", sdp: "v=0", keyExchange: Data([1, 2]), offerHash: Data([3]), now: now
        )
        let signed = try signal.signed(by: alice, to: bob.keys.publicKeys)
        let content = try signed.content(to: bob.keys.publicKeys)
        let opened = try #require(PairwiseSignal.open(content, recipient: bob, sender: alice.keys.publicKeys, now: now))
        #expect(opened.signal == signal)
        #expect(opened.hash == signed.hash)
        #expect(PairwiseSignal.open(content, recipient: bob, sender: eve.keys.publicKeys, now: now) == nil)
        #expect(PairwiseSignal.open(content, recipient: eve, sender: alice.keys.publicKeys, now: now) == nil)
        #expect(PairwiseSignal.open(content, recipient: bob, sender: alice.keys.publicKeys, now: now + 301) == nil)
        #expect(PairwiseSignal.open(content, recipient: bob, sender: alice.keys.publicKeys, now: now - 301) == nil)
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(PairwiseSignal.self, from: Data(#"{"version":4,"kind":"bye","sessionNonce":"n"}"#.utf8))
        }
    }

    @Test("Hex decoding accepts digits only and a peer ID has one spelling")
    func hexDecoding() throws {
        #expect(Data(p2pHexString: "+a-b") == nil)
        #expect(Data(p2pHexString: "0Af9") == Data([0x0A, 0xF9]))
        let peerID = try identity(1).peerID
        #expect(Data(canonicalPeerID: peerID) != nil)
        #expect(Data(canonicalPeerID: peerID.uppercased()) == nil)
        #expect(Data(canonicalPeerID: " " + peerID) == nil)
    }

    @Test("TURN credentials with URL characters are encoded")
    func turnURL() {
        let turn = TURNServerConfig(host: "turn.example", port: 3478, username: "u:1", password: "p@/ü?")
        #expect(WebRTCDataChannelTransport.turnURL(for: turn) == "turn:u%3A1:p%40%2F%C3%BC%3F@turn.example:3478")
    }

    @Test("TURN addresses as people type them")
    func turnAddresses() throws {
        func parts(_ text: String) -> [String?]? {
            TURNServerConfig.parseAddress(text).map { [$0.host, $0.port.map { "\($0)" }, $0.username, $0.password] }
        }
        #expect(parts(" turn.example ") == ["turn.example", nil, nil, nil])
        #expect(parts("turn.example:5349") == ["turn.example", "5349", nil, nil])
        #expect(parts("turn:u%3A1:p%40@turn.example:80?transport=udp") == ["turn.example", "80", "u:1", "p@"])
        #expect(parts("[2001:db8::1]:3479") == ["[2001:db8::1]", "3479", nil, nil])
        for bad in ["", "turn:", "host:0", "host:70000", "host:x", "2001:db8::1", "a b", "http://host", "[::1", "[::1]x"] {
            #expect(parts(bad) == nil, "\(bad)")
        }

        var turn = TURNServerConfig(host: "old", port: 99, username: "u", password: "p", relayOnly: true)
        try turn.update(server: "new.example")
        #expect(turn == TURNServerConfig(host: "new.example", port: 3478, username: "u", password: "p", relayOnly: true))
        #expect(throws: (any Error).self) { try turn.update(server: "a b") }
        try turn.update(server: "")
        #expect(!turn.isConfigured)
        #expect(turn.forConnections != nil, "Relay Only never falls back to a direct connection")
        #expect(TURNServerConfig().forConnections == nil)
    }
}

@Suite("P2P Hostile Peer: Trust Store and Files")
struct P2PTrustStoreHardeningTests {

    private func permissions(_ url: URL) throws -> Int? {
        try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
    }

    @discardableResult
    private func request(_ store: TrustStore, _ id: String, _ policy: RequestPrivacyPolicy = .directoryAndCodes, viaDirectory: Bool = false) -> IncomingRequestDisposition {
        store.recordIncomingRequest(
            peerID: id, displayName: id, zoneName: "", note: "",
            inviteToken: nil, privacyPolicy: policy, viaDirectory: viaDirectory
        )
    }

    @Test("Waiting requests are limited and the newest is kept")
    func pendingLimit() {
        let store = TrustStore(storageURL: nil)
        for i in 0...TrustStore.maxPendingIncomingRequests { request(store, "peer\(i)") }
        let ids = store.incomingRequests.map(\.peerID)
        #expect(ids.count == TrustStore.maxPendingIncomingRequests)
        #expect(ids.first == "peer\(TrustStore.maxPendingIncomingRequests)")
    }

    @Test("Codes and invites only ignores requests from the Directory")
    func codesAndInvitesOnly() {
        let store = TrustStore(storageURL: nil)
        request(store, "a", .codesAndInvitesOnly, viaDirectory: true)
        #expect(store.incomingRequests.isEmpty)
        request(store, "a", .codesAndInvitesOnly)
        #expect(store.incomingRequests.count == 1)
    }

    @Test("An inbox message is handled once and never after a newer one, also after a restart")
    func inboxReplay() throws {
        let url = try makeTempDir().appendingPathComponent("peers.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = TrustStore(storageURL: url)
        #expect(store.markInboxMessageHandled(peerID: "a", timestamp: 10, digest: Data("s1".utf8)))
        #expect(store.markInboxMessageHandled(peerID: "a", timestamp: 10, digest: Data("s2".utf8)))
        let reopened = TrustStore(storageURL: url)
        #expect(!reopened.markInboxMessageHandled(peerID: "a", timestamp: 10, digest: Data("s1".utf8)))
        #expect(!reopened.markInboxMessageHandled(peerID: "a", timestamp: 9, digest: Data("s3".utf8)))
        #expect(reopened.markInboxMessageHandled(peerID: "a", timestamp: 11, digest: Data("s3".utf8)))
        #expect(reopened.markInboxMessageHandled(peerID: "b", timestamp: 1, digest: Data("s1".utf8)))
        #expect(try permissions(url) == 0o600)
    }

    @Test("A damaged trust file is kept and reported")
    func damagedTrustFile() throws {
        let directory = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("peers.json")
        try Data("{ damaged".utf8).write(to: url)
        let store = TrustStore(storageURL: url)
        #expect(store.lastStorageError != nil)
        request(store, "a")
        #expect(store.lastStorageError != nil)
        #expect(try Data(contentsOf: url.appendingPathExtension("unreadable")) == Data("{ damaged".utf8))
    }

    @Test("Programs that start together get the same new identity")
    func newIdentityIsCreatedOnce() async throws {
        let folder = try makeTempDir("identity-race")
        defer { try? FileManager.default.removeItem(at: folder) }
        for round in 0..<10 {
            let url = folder.appendingPathComponent("new folder \(round)/identity.json")
            let peerIDs = try await withThrowingTaskGroup(of: String.self) { group in
                for _ in 0..<8 { group.addTask { try NodeIdentity.loadOrCreate(at: url).peerID } }
                return try await group.reduce(into: Set<String>()) { $0.insert($1) }
            }
            #expect(peerIDs == [try NodeIdentity.loadOrCreate(at: url).peerID])
            // Nothing else is left behind.
            #expect(try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path) == ["identity.json"])
        }
    }

    @Test("A damaged identity file is not replaced, and a new one is private")
    func identityFile() throws {
        let directory = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("identity.json")
        let created = try NodeIdentity.loadOrCreate(at: url)
        #expect(try permissions(url) == 0o600)
        #expect(try NodeIdentity.loadOrCreate(at: url).peerID == created.peerID)
        try Data("damaged".utf8).write(to: url)
        #expect(throws: P2PIdentityError.self) { try NodeIdentity.loadOrCreate(at: url) }
        #expect(try Data(contentsOf: url) == Data("damaged".utf8))
    }
}

@Suite("P2P Hostile Peer: Links and Guests", .serialized)
struct P2PLinkAndGuestTests {
    /// Records what a node publishes, and can keep it from the others.
    private final class RecordingSignaling: SignalingTransport, @unchecked Sendable {
        private let client: InMemorySignalingClient
        private let lock = NSLock()
        private var published: [(topic: String, content: String)] = []
        private var blocked = false
        private var relayCount: Int?
        private var onSetRelays: (@Sendable () async -> Void)?

        init(_ client: InMemorySignalingClient) { self.client = client }

        var events: AsyncStream<SignalingEvent> { client.events }
        func block(_ on: Bool = true) { lock.withLock { blocked = on } }
        func setRelayCount(_ count: Int) { lock.withLock { relayCount = count } }
        func contents(_ topic: String) -> [String] {
            lock.withLock { published.filter { $0.topic == topic }.map(\.content) }
        }

        func whenRelaysChange(_ action: @escaping @Sendable () async -> Void) { lock.withLock { onSetRelays = action } }
        func setRelays(_: [String]) async { await lock.withLock { onSetRelays }?() }

        func start() async { await client.start() }
        func stop() async { await client.stop() }
        func subscribe(topicTag: String, since: Int64?) async { await client.subscribe(topicTag: topicTag, since: since) }
        func unsubscribe(topicTag: String) async { await client.unsubscribe(topicTag: topicTag) }
        func connectedRelayCount() async -> Int {
            if let relayCount = lock.withLock({ relayCount }) { return relayCount }
            return await client.connectedRelayCount()
        }
        func publish(topicTag: String, content: String, ephemeral: Bool) async throws {
            let pass = lock.withLock {
                published.append((topicTag, content))
                return !blocked
            }
            if pass { try await client.publish(topicTag: topicTag, content: content, ephemeral: ephemeral) }
        }
        func publishReplacing(topicTag: String, content: String, nostrSecret: Data) async throws {
            lock.withLock { published.append((topicTag, content)) }
            try await client.publishReplacing(topicTag: topicTag, content: content, nostrSecret: nostrSecret)
        }
    }

    private func manager(
        _ identity: NodeIdentity, store: TrustStore = TrustStore(storageURL: nil), signaling: any SignalingTransport,
        visibility: PeerVisibility = .unlisted, privacyPolicy: RequestPrivacyPolicy = .directoryAndCodes
    ) -> P2PManager {
        P2PManager(
            identity: identity, trustStore: store,
            config: P2PNodeConfig(
                displayName: "T", zoneName: "Z", visibility: visibility, privacyPolicy: privacyPolicy, powDifficulty: 0
            ),
            signaling: signaling, enableSTUN: false
        )
    }

    private func store(trusting peer: NodeIdentity) -> TrustStore {
        let store = TrustStore(storageURL: nil)
        store.rememberKeys(peer.keys.publicKeys)
        _ = store.recordIncomingRequest(
            peerID: peer.peerID, displayName: "P",
            zoneName: "Z", note: "", inviteToken: nil, privacyPolicy: .directoryAndCodes
        )
        store.approveIncoming(peerID: peer.peerID)
        return store
    }

    @Test("Going Unlisted with new relays does not announce the node on them")
    func unlistedWithNewRelays() async throws {
        let signaling = RecordingSignaling(await InMemorySignalingHub().makeClient())
        let node = manager(try NodeIdentity(), signaling: signaling, visibility: .discoverable)
        await node.start()
        #expect(signaling.contents(TrysteroTopics.directoryTopicHash).count == 1)

        await node.updateConfig(announce: true) {
            $0.relays = ["ws://127.0.0.1:1/"]
            $0.visibility = .unlisted
        }
        #expect(signaling.contents(TrysteroTopics.directoryTopicHash).count == 1)

        await node.updateConfig {
            $0.relays = ["ws://127.0.0.1:2/"]
            $0.visibility = .discoverable
        }
        #expect(signaling.contents(TrysteroTopics.directoryTopicHash).count == 2)
        await node.stop()
    }

    @Test("Codes and invites only keeps the node out of the Directory, whose card shows the peer ID")
    func codesAndInvitesOnlyIsUnlisted() async throws {
        let signaling = RecordingSignaling(await InMemorySignalingHub().makeClient())
        let node = manager(
            try NodeIdentity(), signaling: signaling, visibility: .discoverable, privacyPolicy: .codesAndInvitesOnly
        )
        await node.start()
        await node.periodicMaintenance(publishPresence: true)
        #expect(signaling.contents(TrysteroTopics.directoryTopicHash).isEmpty)

        await node.updateConfig { $0.privacyPolicy = .directoryAndCodes }
        #expect(signaling.contents(TrysteroTopics.directoryTopicHash).count == 1)

        await node.updateConfig(announce: true) { $0.privacyPolicy = .codesAndInvitesOnly }
        await node.setVisibility(.publicOpen)
        await node.periodicMaintenance(publishPresence: true)
        #expect(signaling.contents(TrysteroTopics.directoryTopicHash).count == 1)
        await node.stop()
    }

    @Test("Codes and invites only ends guest access in Public mode")
    func codesAndInvitesOnlyEndsGuests() async throws {
        let signaling = RecordingSignaling(await InMemorySignalingHub().makeClient())
        let node = manager(try NodeIdentity(), signaling: signaling, visibility: .publicOpen)
        await node.start()
        await node.admitTestGuest(try NodeIdentity())
        #expect(await node.publicGuests.count == 1)
        #expect(node.peerOriginTable.acceptsGuests)

        await node.updateConfig { $0.privacyPolicy = .codesAndInvitesOnly }
        #expect(await node.publicGuests.isEmpty)
        #expect(!node.peerOriginTable.acceptsGuests)
        await node.stop()
    }

    @Test("Leaving Public mode ends guest access before the new relays are connected")
    func guestsWithNewRelays() async throws {
        let signaling = RecordingSignaling(await InMemorySignalingHub().makeClient())
        let node = manager(try NodeIdentity(), signaling: signaling, visibility: .publicOpen)
        await node.start()
        await node.admitTestGuest(try NodeIdentity())
        #expect(await node.publicGuests.count == 1)

        await confirmation { relaysChanged in
            signaling.whenRelaysChange {
                #expect(await node.publicGuests.isEmpty)
                relaysChanged()
            }
            await node.updateConfig {
                $0.relays = ["ws://127.0.0.1:1/"]
                $0.visibility = .unlisted
            }
        }
        await node.stop()
    }

    private func isConnected(_ manager: P2PManager, to peer: NodeIdentity) async -> Bool {
        await manager.snapshot().connectionStates[peer.peerID]?.isConnected == true
    }

    private func sendInbox(
        _ kind: TrustInboxKind, from sender: NodeIdentity, to host: NodeIdentity, via client: InMemorySignalingClient
    ) async throws {
        let content = try InboxMessage(kind: kind.rawValue, displayName: "G", zoneName: "Z")
            .content(from: sender, to: host.keys.publicKeys, powDifficulty: 0)
        try await client.publish(topicTag: TrysteroTopics.inboxTag(for: host.peerID), content: content, ephemeral: true)
    }

    /// The offers and answers in `contents` that `peer` can read from `host`.
    private static func signals(
        _ kind: PairwiseSignal.Kind, in contents: [String], from host: NodeIdentity, to peer: NodeIdentity
    ) -> [(signal: PairwiseSignal, hash: Data)] {
        contents.compactMap { PairwiseSignal.open($0, recipient: peer, sender: host.keys.publicKeys) }
            .filter { $0.signal.kind == kind }
    }

    @Test("Replayed and expired signals, and a bye for another session, do not touch the link")
    func signalReplay() async throws {
        // The peer is the one whose offers win, so the node answers each of them.
        let pair = [try identity(105), try identity(106)]
        let peer = TrysteroTopics.isInitiator(localPeerID: pair[0].peerID, remotePeerID: pair[1].peerID) ? pair[0] : pair[1]
        let host = peer.peerID == pair[0].peerID ? pair[1] : pair[0]
        let topic = TrysteroTopics.pairwiseTopicHash(host.peerID, peer.peerID)
        let hub = InMemorySignalingHub()
        let signaling = RecordingSignaling(await hub.makeClient())
        let node = manager(host, store: store(trusting: peer), signaling: signaling)
        await node.start()
        let sender = await hub.makeClient()
        await sender.start()
        let transport = WebRTCDataChannelTransport(
            localPeerID: peer.peerID, remotePeerID: host.peerID, sessionNonce: "x", enableSTUN: false, bindAddress: "127.0.0.1"
        )
        let sdp = try await transport.createOfferSDP(gatherTimeoutMs: 1200)

        let oneTimeKey = try XWingPrivateKey().publicKey
        func signal(_ kind: PairwiseSignal.Kind, _ nonce: String, age: TimeInterval = 0) throws -> String {
            try PairwiseSignal(
                kind: kind, sessionNonce: nonce, sdp: kind == .offer ? sdp : nil,
                keyExchange: kind == .offer ? oneTimeKey : nil, now: Date(timeIntervalSinceNow: -age)
            ).signed(by: peer, to: host.keys.publicKeys).content(to: host.keys.publicKeys)
        }
        func send(_ content: String) async throws { try await sender.publish(topicTag: topic, content: content, ephemeral: true) }
        /// Sends a trust request and waits for it: everything sent before has then been handled.
        var requests = 0
        func handled() async throws -> Bool {
            requests += 1
            let expected = requests
            try await sendInbox(.trustRequest, from: identity(UInt8(110 + expected)), to: host, via: sender)
            return await poll { await node.snapshot().incomingRequests.count == expected }
        }
        @Sendable func answers() -> [String] {
            Self.signals(.answer, in: signaling.contents(topic), from: host, to: peer).map(\.signal.sessionNonce)
        }
        @Sendable func hasLink() async -> Bool { await node.snapshot().connectionStates[peer.peerID] != nil }

        try await send(signal(.offer, "expired", age: 360))
        let first = try signal(.offer, "one")
        try await send(first)
        #expect(await poll { answers() == ["one"] })
        try await send(signal(.offer, "two"))
        #expect(await poll { answers() == ["one", "two"] })
        try await send(first)
        #expect(try await handled())
        try await Task.sleep(for: .seconds(1))
        #expect(answers() == ["one", "two"], "a replayed offer was answered")

        try await send(signal(.bye, "one"))
        try await send(signal(.bye, "two", age: 360))
        #expect(try await handled())
        #expect(await hasLink())
        try await send(signal(.bye, "two"))
        #expect(await poll { await !hasLink() })
        await node.stop()
        await sender.stop()
        await transport.close()
    }

    @Test("An offer that arrives after the peer's answer does not end the link")
    func lateOffer() async throws {
        let pair = [try identity(105), try identity(106)]
        let nodeIsFirst = TrysteroTopics.isInitiator(localPeerID: pair[0].peerID, remotePeerID: pair[1].peerID)
        let host = pair[nodeIsFirst ? 0 : 1], peer = pair[nodeIsFirst ? 1 : 0]
        let topic = TrysteroTopics.pairwiseTopicHash(host.peerID, peer.peerID)
        let hub = InMemorySignalingHub()
        let signaling = RecordingSignaling(await hub.makeClient())
        let node = manager(host, store: store(trusting: peer), signaling: signaling)
        await node.start()
        let sender = await hub.makeClient()
        await sender.start()
        @Sendable func sent(_ kind: PairwiseSignal.Kind) -> [(signal: PairwiseSignal, hash: Data)] {
            Self.signals(kind, in: signaling.contents(topic), from: host, to: peer)
        }
        @discardableResult
        func send(_ signal: PairwiseSignal) async throws -> Data {
            let signed = try signal.signed(by: peer, to: host.keys.publicKeys)
            try await sender.publish(topicTag: topic, content: signed.content(to: host.keys.publicKeys), ephemeral: true)
            return signed.hash
        }

        #expect(await poll { !sent(.offer).isEmpty })
        let (offer, offerHash) = try #require(sent(.offer).first)
        let link = WebRTCDataChannelTransport(
            localPeerID: peer.peerID, remotePeerID: host.peerID, sessionNonce: offer.sessionNonce,
            enableSTUN: false, bindAddress: "127.0.0.1"
        )
        let other = WebRTCDataChannelTransport(
            localPeerID: peer.peerID, remotePeerID: host.peerID, sessionNonce: "other",
            enableSTUN: false, bindAddress: "127.0.0.1"
        )
        let answered = Date()
        let answer = try await link.acceptOfferAndCreateAnswerSDP(#require(offer.sdp), gatherTimeoutMs: 1200)
        let otherOffer = try await other.createOfferSDP(gatherTimeoutMs: 1200)
        let (ciphertext, secret) = try XWing.encapsulate(to: #require(offer.keyExchange))
        // An answer to some other offer must not count.
        try await send(PairwiseSignal(
            kind: .answer, sessionNonce: offer.sessionNonce, sdp: answer, keyExchange: ciphertext,
            offerHash: Data(count: 32), now: answered
        ))
        let signedAnswer = try PairwiseSignal(
            kind: .answer, sessionNonce: offer.sessionNonce, sdp: answer, keyExchange: ciphertext, offerHash: offerHash,
            now: answered
        ).signed(by: peer, to: host.keys.publicKeys)
        // Before the answer is out: the node may send as soon as it has it.
        await link.secure(
            with: P2PKeyAgreement.secrets(sharedSecret: secret, offerHash: offerHash, answerHash: signedAnswer.hash),
            as: .responder
        )
        try await sender.publish(topicTag: topic, content: signedAnswer.content(to: host.keys.publicKeys), ephemeral: true)
        let oneTimeKey = try XWingPrivateKey().publicKey
        try await send(PairwiseSignal(
            kind: .offer, sessionNonce: "late", sdp: otherOffer, keyExchange: oneTimeKey, now: answered
        ))
        #expect(await poll { await node.snapshot().connectionStates[peer.peerID]?.isConnected == true })
        // Signals are handled in order, so the late one is done with once this one is answered.
        try await send(PairwiseSignal(
            kind: .offer, sessionNonce: "newer", sdp: otherOffer, keyExchange: oneTimeKey, now: answered.addingTimeInterval(2)
        ))
        #expect(await poll { !sent(.answer).isEmpty })
        #expect(sent(.answer).map(\.signal.sessionNonce) == ["newer"])
        await node.stop()
        await sender.stop()
        await link.close()
        await other.close()
    }

    @Test("A request to a peer code waits for the peer's keys, and goes out once they are published")
    func requestWaitsForKeys() async throws {
        let hub = InMemorySignalingHub()
        let alice = try identity(130), bob = try identity(131)
        let aliceStore = TrustStore(storageURL: nil)
        let aliceNode = manager(alice, store: aliceStore, signaling: await hub.makeClient())
        await aliceNode.start()
        let request = try await aliceNode.sendTrustRequest(peerReference: bob.peerCode, note: "hi")
        #expect(request.sentAt == nil)
        // Anybody can post to Bob's topic, but only his own keys count.
        let mallory = await hub.makeClient()
        await mallory.start()
        try await mallory.publishReplacing(
            topicTag: TrysteroTopics.keyCardTag(for: bob.peerID), content: KeyCard.seal(identity(132).keys.publicKeys),
            nostrSecret: Data(repeating: 1, count: 32)
        )
        try await Task.sleep(for: .milliseconds(200))
        #expect(aliceStore.outgoingRequests.first?.sentAt == nil)

        let bobNode = manager(bob, signaling: await hub.makeClient())
        await bobNode.start()
        #expect(await poll { await bobNode.snapshot().incomingRequests.first?.peerID == alice.peerID })
        // The request can reach Bob before Alice hears that the relay took it.
        #expect(await poll { aliceStore.outgoingRequests.first?.sentAt != nil })
        // A bare ID is accepted only from the Directory.
        await #expect(throws: P2PIdentityError.self) { try await aliceNode.sendTrustRequest(peerReference: identity(133).peerID) }
        await aliceNode.stop()
        await bobNode.stop()
        await mallory.stop()
    }

    @Test("Guests are limited, expire without a connection, and leave when Public ends")
    func guestLimit() async throws {
        let hub = InMemorySignalingHub()
        let host = try identity(100)
        let node = manager(host, signaling: await hub.makeClient(), visibility: .publicOpen)
        await node.start()
        let sender = await hub.makeClient()
        await sender.start()
        func send(_ kind: TrustInboxKind, from number: UInt8) async throws {
            try await sendInbox(kind, from: identity(number), to: host, via: sender)
        }
        for number in 1...UInt8(P2PManager.maxInboundGuests + 4) { try await send(.publicHello, from: number) }
        // Messages are handled in order, so all guests were considered once this one shows up.
        try await send(.trustRequest, from: 90)
        #expect(await poll { await node.snapshot().incomingRequests.count == 1 })
        #expect(await poll { await node.snapshot().activeGuestPeerIDs.count == P2PManager.maxInboundGuests })

        await node.recoverLinks(guestTimeout: .seconds(3600))
        #expect(await node.snapshot().activeGuestPeerIDs.count == P2PManager.maxInboundGuests)
        await node.recoverLinks(guestTimeout: .zero)
        #expect(await node.snapshot().connectionStates.isEmpty)

        try await send(.publicHello, from: 50)
        #expect(await poll { await node.snapshot().activeGuestPeerIDs.count == 1 })
        await node.setVisibility(.unlisted)
        #expect(await node.snapshot().connectionStates.isEmpty)
        await node.stop()
        await sender.stop()
    }

    @Test("A guest's offer is not answered once it is no longer a guest")
    func offerAfterPublicEnded() async throws {
        let signaling = RecordingSignaling(await InMemorySignalingHub().makeClient())
        let node = manager(try identity(107), signaling: signaling, visibility: .publicOpen)
        await node.start()
        let guest = try identity(108)
        let topic = TrysteroTopics.pairwiseTopicHash(try identity(107).peerID, guest.peerID)
        let guestSide = WebRTCDataChannelTransport(
            localPeerID: guest.peerID, remotePeerID: try identity(107).peerID, sessionNonce: "x", enableSTUN: false,
            bindAddress: "127.0.0.1"
        )
        let sdp = try await guestSide.createOfferSDP(gatherTimeoutMs: 1200)
        let key = try XWingPrivateKey().publicKey
        /// Lets the node answer an offer that arrived in `generation`.
        func answer(in generation: P2PManager.SessionGeneration) async {
            await node.answerTestOffer(sdp, key: key, from: guest.peerID, in: generation)
        }
        await node.admitTestGuest(guest)
        let before = await node.currentGeneration(of: guest.peerID)
        // The offer waits while the user leaves Public.
        await node.setVisibility(.unlisted)
        await answer(in: before)
        #expect(signaling.contents(topic).isEmpty)
        // The same when the guest went and came back meanwhile.
        await node.admitTestGuest(guest)
        await answer(in: before)
        #expect(signaling.contents(topic).isEmpty)
        #expect(await !node.hasSession(with: guest.peerID))

        await answer(in: await node.currentGeneration(of: guest.peerID))
        #expect(signaling.contents(topic).count == 1)
        await node.stop()
        await guestSide.close()
    }

    @Test("Answers that nobody waits for do not write the trust file")
    func unaskedAnswers() async throws {
        let file = try makeTempDir().appendingPathComponent("peers.json")
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let trust = TrustStore(storageURL: file)
        let hub = InMemorySignalingHub()
        let host = try identity(109), friend = try identity(110)
        let node = manager(host, store: trust, signaling: await hub.makeClient())
        trust.rememberKeys(friend.keys.publicKeys)
        _ = trust.recordOutgoingRequest(peerID: friend.peerID, displayName: "F")
        // Else the node sends it as it starts, which writes the file too, now or after `before` below.
        trust.markRequestSent(peerID: friend.peerID)
        #expect(trust.outgoingRequests.first?.sentAt != nil)
        await node.start()
        let sender = await hub.makeClient()
        await sender.start()

        let before = try Data(contentsOf: file), last = try identity(10).peerID
        for number in UInt8(1)...10 {
            for kind in [TrustInboxKind.trustAccepted, .trustRevoked] {
                try await sendInbox(kind, from: identity(number), to: host, via: sender)
            }
        }
        // Messages are handled in order.
        #expect(await poll { !trust.isNewInboxMessage(peerID: last, timestamp: 0, digest: Data()) })
        #expect(try Data(contentsOf: file) == before)
        try await sendInbox(.trustAccepted, from: friend, to: host, via: sender)
        #expect(await poll { trust.isTrusted(friend.peerID) })
        #expect(trust.trustedPeers.count == 1)
        await node.stop()
        await sender.stop()
    }

    @Test("A trusted link that failed is offered again and comes back")
    func linkRecovery() async throws {
        let hub = InMemorySignalingHub()
        let alice = try identity(101), bob = try identity(102)
        let pairTopic = TrysteroTopics.pairwiseTopicHash(alice.peerID, bob.peerID)
        let aliceSignaling = RecordingSignaling(await hub.makeClient())
        let bobSignaling = RecordingSignaling(await hub.makeClient())
        let aliceNode = manager(alice, store: store(trusting: bob), signaling: aliceSignaling)
        let bobNode = manager(bob, store: store(trusting: alice), signaling: bobSignaling)
        await aliceNode.start()
        await bobNode.start()
        #expect(await poll {
            let a = await isConnected(aliceNode, to: bob), b = await isConnected(bobNode, to: alice)
            return a && b
        })

        // Bob disappears without a `bye`.
        bobSignaling.block()
        await bobNode.stop()
        #expect(await poll { await !isConnected(aliceNode, to: bob) })
        let sent = aliceSignaling.contents(pairTopic).count
        await aliceNode.recoverLinks(grace: .seconds(3600))
        #expect(await aliceNode.snapshot().connectionStates[bob.peerID] == .offline)
        await aliceNode.restartAllTransports()
        #expect(await poll { aliceSignaling.contents(pairTopic).count > sent })

        let bobAgain = manager(bob, store: store(trusting: alice), signaling: await hub.makeClient())
        await bobAgain.start()
        #expect(await poll {
            let a = await isConnected(aliceNode, to: bob), b = await isConnected(bobAgain, to: alice)
            return a && b
        })
        await aliceNode.stop()
        await bobAgain.stop()
    }

    @Test("An offer nobody answered is replaced, so two online peers find each other")
    func lostOffer() async throws {
        let hub = InMemorySignalingHub()
        let alice = try identity(105), bob = try identity(106)
        let pairTopic = TrysteroTopics.pairwiseTopicHash(alice.peerID, bob.peerID)
        let aliceSignaling = RecordingSignaling(await hub.makeClient())
        let bobSignaling = RecordingSignaling(await hub.makeClient())
        let aliceNode = manager(alice, store: store(trusting: bob), signaling: aliceSignaling)
        let bobNode = manager(bob, store: store(trusting: alice), signaling: bobSignaling)
        // Both offers are lost on the way.
        aliceSignaling.block()
        bobSignaling.block()
        await aliceNode.start()
        await bobNode.start()
        #expect(await poll {
            let a = await aliceNode.snapshot().connectionStates[bob.peerID], b = await bobNode.snapshot().connectionStates[alice.peerID]
            return a == .connecting && b == .connecting
                && !aliceSignaling.contents(pairTopic).isEmpty && !bobSignaling.contents(pairTopic).isEmpty
        })
        aliceSignaling.block(false)
        bobSignaling.block(false)

        // A recent offer may still be answered.
        let sent = aliceSignaling.contents(pairTopic).count
        await aliceNode.recoverLinks()
        #expect(aliceSignaling.contents(pairTopic).count == sent)
        // Repeated as the timer does: the offer is published shortly before its session is set up.
        #expect(await poll {
            await aliceNode.recoverLinks(offerLifetime: .zero)
            return aliceSignaling.contents(pairTopic).count > sent
        })
        #expect(await poll {
            let a = await isConnected(aliceNode, to: bob), b = await isConnected(bobNode, to: alice)
            return a && b
        })
        await aliceNode.stop()
        await bobNode.stop()
    }

    @Test("An offer made while no relay was connected is sent again once one is")
    func offerWithoutRelay() async throws {
        let alice = try identity(107), bob = try identity(108)
        let pairTopic = TrysteroTopics.pairwiseTopicHash(alice.peerID, bob.peerID)
        let signaling = RecordingSignaling(await InMemorySignalingHub().makeClient())
        signaling.setRelayCount(0)
        let node = manager(alice, store: store(trusting: bob), signaling: signaling)
        await node.start()
        #expect(await poll { signaling.contents(pairTopic).count == 1 })
        // The link shows as connecting shortly before its session is set up.
        #expect(await poll { await node.hasSession(with: bob.peerID) })
        #expect(await node.snapshot().connectionStates[bob.peerID] == .connecting)
        await node.recoverLinks()
        #expect(await node.snapshot().connectionStates[bob.peerID] == .connecting)
        signaling.setRelayCount(1)
        await node.recoverLinks()
        #expect(await poll { signaling.contents(pairTopic).count == 2 })
        await node.stop()
    }

    /// An announcement can come due at any time, also while the relays are being changed.
    @Test("New Directory details go only to the new relays")
    func directoryCardDuringRelayChange() async throws {
        let signaling = RecordingSignaling(await InMemorySignalingHub().makeClient())
        let node = manager(try identity(112), signaling: signaling, visibility: .discoverable)
        await node.start()
        let topic = TrysteroTopics.directoryTopicHash
        let before = signaling.contents(topic).count
        let during = Mutex<Int?>(nil)
        signaling.whenRelaysChange {
            await node.periodicMaintenance(publishPresence: true)
            during.withLock { $0 = signaling.contents(topic).count }
        }
        await node.updateConfig {
            $0.note = "new"
            $0.relays = ["ws://127.0.0.1:9/"]
        }
        #expect(during.withLock { $0 } == before)
        #expect(signaling.contents(topic).count == before + 1)
        await node.periodicMaintenance(publishPresence: true)
        #expect(signaling.contents(topic).count == before + 2)
        await node.stop()
    }

    @Test("A node still announces itself after its relays were changed and changed back at once")
    func directoryCardAfterRevertedRelayChange() async throws {
        let signaling = RecordingSignaling(await InMemorySignalingHub().makeClient())
        let node = manager(try identity(113), signaling: signaling, visibility: .discoverable)
        await node.start()
        let relays = await node.currentConfig().relays
        // The change back arrives while the first one still waits for the relays or the guests.
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<50 {
                group.addTask { await node.updateConfig { $0.relays = ["ws://127.0.0.1:9/"]; $0.zoneName = "Z" } }
                group.addTask { await node.updateConfig { $0.relays = relays; $0.zoneName = "Y" } }
            }
        }
        #expect(await node.relayChangesInProgress == 0)
        let before = signaling.contents(TrysteroTopics.directoryTopicHash).count
        await node.periodicMaintenance(publishPresence: true)
        #expect(signaling.contents(TrysteroTopics.directoryTopicHash).count == before + 1)
        await node.stop()
    }

    /// `docs/P2P_PROTOCOL.md` §3.2.1: the number of relays stays the same, so only the settings tell.
    @Test("An unlisted node gives its key card to a relay that replaces another")
    func keyCardAfterRelaySwap() async throws {
        let alice = try identity(109)
        let topic = TrysteroTopics.keyCardTag(for: alice.peerID)
        let signaling = RecordingSignaling(await InMemorySignalingHub().makeClient())
        let node = manager(alice, signaling: signaling)
        await node.start()
        #expect(await poll { signaling.contents(topic).count == 1 })
        await node.updateConfig { $0.displayName = "Other" }
        #expect(signaling.contents(topic).count == 1)
        await node.updateConfig { $0.relays = ["ws://127.0.0.1:9/"] }
        #expect(signaling.contents(topic).count == 2)
        #expect(signaling.contents(TrysteroTopics.directoryTopicHash).isEmpty)
        await node.stop()
    }

    private func transportPair() async throws -> (WebRTCDataChannelTransport, WebRTCDataChannelTransport) {
        let alice = try identity(103).peerID, bob = try identity(104).peerID
        func make(_ local: String, _ remote: String) -> WebRTCDataChannelTransport {
            WebRTCDataChannelTransport(
                localPeerID: local, remotePeerID: remote, sessionNonce: "n", enableSTUN: false, bindAddress: "127.0.0.1"
            )
        }
        let pair = (make(alice, bob), make(bob, alice))
        let secrets = SessionSecrets(sharedSecret: SymmetricKey(size: .bits256), transcriptHash: Data())
        await pair.0.secure(with: secrets, as: .initiator)
        await pair.1.secure(with: secrets, as: .responder)
        return pair
    }

    @Test("Messages on an ordered channel arrive in order", .timeLimit(.minutes(1)))
    func messageOrder() async throws {
        let (alice, bob) = try await transportPair()
        let answer = try await bob.acceptOfferAndCreateAnswerSDP(alice.createOfferSDP(gatherTimeoutMs: 1200), gatherTimeoutMs: 1200)
        try await alice.applyAnswerSDP(answer)
        #expect(await poll {
            let a = await alice.connectionState().isConnected, b = await bob.connectionState().isConnected
            return a && b
        })
        let expected = (0..<3000).map { "message \($0)" }
        let receiver = Task {
            var received: [String] = []
            for await message in bob.incomingControl {
                received.append(String(decoding: message, as: UTF8.self))
                if received.count == expected.count { break }
            }
            return received
        }
        for message in expected { try await alice.sendControl(Data(message.utf8)) }
        let received = await receiver.value
        #expect(received == expected)
        await alice.close()
        await bob.close()
    }

    @Test("A message that is too long is refused, and the channel goes on", .timeLimit(.minutes(1)))
    func longMessage() async throws {
        let (alice, bob) = try await transportPair()
        let answer = try await bob.acceptOfferAndCreateAnswerSDP(alice.createOfferSDP(gatherTimeoutMs: 1200), gatherTimeoutMs: 1200)
        try await alice.applyAnswerSDP(answer)
        #expect(await poll {
            let a = await alice.connectionState().isConnected, b = await bob.connectionState().isConnected
            return a && b
        })
        let longest = Data(repeating: 1, count: WebRTCDataChannelTransport.maxMessageBytes - SecureRecord.overhead)
        await #expect(throws: PeerTransportError.self) { try await alice.sendControl(longest + [1]) }
        try await alice.sendControl(longest)
        try await alice.sendControl(Data([2]))
        var messages = bob.incomingControl.makeAsyncIterator()
        #expect(await messages.next() == longest)
        #expect(await messages.next() == Data([2]))
        await alice.close()
        await bob.close()
    }

    @Test("Channels stay closed without keys, and end when the two sides have different ones", .timeLimit(.minutes(1)))
    func channelKeys() async throws {
        let alice = try identity(103).peerID, bob = try identity(104).peerID
        func link(_ secrets: (SessionSecrets, SessionSecrets)?) async throws -> (WebRTCDataChannelTransport, WebRTCDataChannelTransport) {
            func make(_ local: String, _ remote: String) -> WebRTCDataChannelTransport {
                WebRTCDataChannelTransport(
                    localPeerID: local, remotePeerID: remote, sessionNonce: "n", enableSTUN: false, bindAddress: "127.0.0.1"
                )
            }
            let pair = (make(alice, bob), make(bob, alice))
            if let secrets {
                await pair.0.secure(with: secrets.0, as: .initiator)
                await pair.1.secure(with: secrets.1, as: .responder)
            }
            let offer = try await pair.0.createOfferSDP(gatherTimeoutMs: 1200)
            try await pair.0.applyAnswerSDP(pair.1.acceptOfferAndCreateAnswerSDP(offer, gatherTimeoutMs: 1200))
            #expect(await poll { await pair.0.connectionState().isConnected })
            return pair
        }
        let open = try await link(nil)
        await #expect(throws: (any Error).self) { try await open.0.sendControl(Data("plain".utf8)) }
        await #expect(throws: (any Error).self) { try await open.0.sendDDP(Data("plain".utf8)) }
        await open.0.close()
        await open.1.close()

        let shared = SymmetricKey(size: .bits256)
        let mismatched = try await link((
            SessionSecrets(sharedSecret: shared, transcriptHash: Data([1])), SessionSecrets(sharedSecret: shared, transcriptHash: Data([2]))
        ))
        try await mismatched.0.sendControl(Data("hello".utf8))
        #expect(await poll { await mismatched.1.connectionState() == .offline })
        await mismatched.0.close()
        await mismatched.1.close()
    }

    @Test("Unread admin data is limited and closes the connection, read data is not limited", .timeLimit(.minutes(1)))
    func inboundLimit() async throws {
        let (alice, bob) = try await transportPair()
        let answer = try await bob.acceptOfferAndCreateAnswerSDP(alice.createOfferSDP(gatherTimeoutMs: 1200), gatherTimeoutMs: 1200)
        try await alice.applyAnswerSDP(answer)
        #expect(await poll { await bob.connectionState().isConnected })
        // 12 MB, more than may wait unread, passes a reader.
        let chunk = Data(count: 100_000)
        let reader = Task {
            var count = 0
            for await message in bob.incomingAdmin {
                count += message.count
                if count == 120 * chunk.count { break }
            }
            return count
        }
        for _ in 0..<120 { try await alice.sendAdmin(chunk) }
        #expect(await reader.value == 120 * chunk.count)
        #expect(await bob.connectionState().isConnected)
        // The same amount without a reader does not.
        for _ in 0..<120 { try? await alice.sendAdmin(chunk) }
        #expect(await poll { await bob.connectionState() == .offline })
        await bob.close()
        var kept = 0
        for await message in bob.incomingAdmin { kept += message.count }
        #expect(kept <= 8 * 1024 * 1024)
        await alice.close()
    }

    @Test("An offer with very many rid attributes is parsed in reasonable time")
    func ridAttributes() async throws {
        let (alice, bob) = try await transportPair()
        let attributes = (0..<60_000).map { "k\($0)=1" }.joined(separator: ";")
        let offer = try await alice.createOfferSDP(gatherTimeoutMs: 1200) + "a=rid:x send \(attributes)\r\n"
        let start = ContinuousClock.now
        _ = try await bob.acceptOfferAndCreateAnswerSDP(offer, gatherTimeoutMs: 1200)
        #expect(ContinuousClock.now - start < .seconds(10))
        await alice.close()
        await bob.close()
    }
}

private extension P2PManager {
    func admitTestGuest(_ guest: NodeIdentity) {
        publicGuests[guest.peerID] = PublicGuest(keys: guest.keys.publicKeys, displayName: "G", isInbound: true)
    }

    func answerTestOffer(_ sdp: String, key: Data, from peerID: String, in generation: SessionGeneration) async {
        let transport = WebRTCDataChannelTransport(
            localPeerID: identity.peerID, remotePeerID: peerID, sessionNonce: "x", enableSTUN: false,
            bindAddress: "127.0.0.1"
        )
        pendingWebRTCTransports[peerID] = PendingWebRTC(
            nonce: "x", transport: transport, isOfferer: false, answered: true
        )
        await answerOffer(
            sdp, remoteKey: key, offerHash: Data(count: 32), sessionNonce: "x", transport: transport,
            peerID: peerID, displayName: "G", isPublicGuest: true, generation: generation
        )
    }

    func hasSession(with peerID: String) -> Bool { activeSessions[peerID] != nil }
}
