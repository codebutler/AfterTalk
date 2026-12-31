import Foundation
import TestSupport
import Testing
@testable import AppleTalkCore

/// The rule for answering a name lookup, which every server on socket 2 shares.
@Suite("Answering NBP lookups")
struct NBPResponderTests {
    private static let server = AppleTalkAddress(network: 10, node: 20, socket: 0)
    private static let requester = AppleTalkAddress(network: 10, node: 30, socket: 200)
    private static let requesterMAC: [UInt8] = [2, 0, 0, 0, 0, 30]

    /// A lookup as it arrives on socket 2. `sender` is the last node that passed it on.
    private func lookup(
        object: String = "=", type: String = "=", zone: String = "*", forwarded: Bool = false,
        requester: AppleTalkAddress = Self.requester, sender: AppleTalkAddress = Self.requester
    ) -> AppleTalkDatagram {
        let build = forwarded ? NBPBuilder.forwardRequestPacket : NBPBuilder.lookupPacket
        return AppleTalkDatagram(
            sourceNet: sender.network, sourceNode: sender.node, sourceSocket: sender.socket,
            destinationNet: 0, destinationNode: 0xFF, destinationSocket: NBPConstants.nisSocket,
            protocolType: DDPConstants.protocolNBP,
            payload: build(object, type, zone, 7, requester),
            linkSource: Self.requesterMAC
        )
    }

    private func reply(
        to datagram: AppleTalkDatagram, localZone: String? = nil, isNonExtendedLink: Bool = false,
        names: [NBPRegisteredName] = [NBPRegisteredName(object: "Files", type: "AFPServer", zone: "*", socket: 250)]
    ) -> NBPReply? {
        NBPResponder.reply(
            to: datagram, at: Self.server, localZone: localZone, isNonExtendedLink: isNonExtendedLink, names: names
        )
    }

    @Test("A match is answered with the name, the node's address and zone *")
    func simpleReply() throws {
        let answer = try #require(reply(to: lookup(object: "files", type: "AFP≈"), names: [
            NBPRegisteredName(object: "Files", type: "AFPServer", zone: "Lab", socket: 250, enumerator: 3),
            NBPRegisteredName(object: "Printer", type: "LaserWriter", zone: "Lab", socket: 251),
        ]))
        #expect(answer.destination == Self.requester)
        #expect(answer.linkDestination == Self.requesterMAC)
        #expect(answer.packets.count == 1)
        #expect(answer.packets[0].prefix(2) == Data([NBPConstants.lookupReply << 4 | 1, 7]))
        #expect(NBPParser.parseLookupReply(answer.packets[0]) == [
            NBPTuple(network: 10, node: 20, socket: 250, enumerator: 3, object: "Files", type: "AFPServer", zone: "*"),
        ])
    }

    /// Which zone names find an entity, by how the lookup arrived.
    @Test("Zone rules", arguments: [
        // asked for, entity's zone, own zone, forwarded, LocalTalk, found
        ("*", "*", nil, false, false, true),
        ("", "Lab", nil, false, false, true),
        ("Lab", "*", nil, false, false, false),
        ("LAB", "*", "Lab", false, false, true),
        ("Shop", "*", "Lab", false, false, false),
        ("Shop", "Shop", "Lab", false, false, true),
        ("Lab", "Shop", "Lab", false, false, false),
        // A router has picked the zone, and "this zone" may not know its name yet.
        ("Lab", "*", nil, true, false, true),
        ("Lab", "", nil, true, false, true),
        ("Lab", "Shop", "Lab", true, false, false),
        ("Shop", "Shop", "Lab", true, false, true),
        // LocalTalk has one zone at most, so the System 6 Chooser's placeholder must work.
        ("Reserved for use by the Chooser.", "*", nil, false, true, true),
        ("Shop", "Lab", "Lab", false, true, true),
    ] as [(String, String, String?, Bool, Bool, Bool)])
    func zones(asked: String, registered: String, own: String?, forwarded: Bool, localTalk: Bool, found: Bool) {
        let answer = reply(
            to: lookup(zone: asked, forwarded: forwarded), localZone: own, isNonExtendedLink: localTalk,
            names: [NBPRegisteredName(object: "Files", type: "AFPServer", zone: registered, socket: 250)]
        )
        #expect((answer != nil) == found)
    }

    @Test("A lookup that came through a router is answered to its originator, not over the link")
    func routedRequester() throws {
        let far = AppleTalkAddress(network: 99, node: 30, socket: 201)
        let router = AppleTalkAddress(network: 10, node: 30, socket: 2)
        let answer = try #require(reply(to: lookup(requester: far, sender: router)))
        #expect(answer.destination == far)
        #expect(answer.linkDestination == nil)
    }

    @Test("A requester that has no network number yet is still on this link")
    func requesterOnNetworkZero() throws {
        let starting = AppleTalkAddress(network: 0, node: 30, socket: 200)
        #expect(try #require(reply(to: lookup(requester: starting))).linkDestination == Self.requesterMAC)
    }

    @Test("Without a usable address in the lookup the sender is answered, and nobody if it has none")
    func unusableRequester() throws {
        let nowhere = AppleTalkAddress(network: 10, node: 0, socket: 0)
        let answer = try #require(reply(to: lookup(requester: nowhere)))
        #expect(answer.destination == Self.requester)
        let broadcast = AppleTalkAddress(network: 10, node: 0xFF, socket: 2)
        #expect(reply(to: lookup(requester: nowhere, sender: broadcast)) == nil)
    }

    @Test("Many names are split into packets of 15 names and 586 bytes")
    func splitting() throws {
        let short = (0..<20).map { NBPRegisteredName(object: "P\($0)", type: "T", zone: "*", socket: 100, enumerator: UInt8($0)) }
        let byCount = try #require(reply(to: lookup(), names: short))
        #expect(byCount.packets.map { NBPParser.parseLookupReply($0).count } == [15, 5])

        let long = (10..<30).map {
            NBPRegisteredName(object: "\($0)" + String(repeating: "x", count: 30), type: String(repeating: "y", count: 32), zone: "*", socket: 100)
        }
        let bySize = try #require(reply(to: lookup(), names: long))
        #expect(bySize.packets.allSatisfy { $0.count <= DDPConstants.maxPayloadSize })
        #expect(bySize.packets.flatMap { NBPParser.parseLookupReply($0) }.map(\.object) == long.map(\.object))
    }

    @Test("Other packets are not answered")
    func otherPackets() {
        func datagram(_ payload: Data) -> AppleTalkDatagram {
            AppleTalkDatagram(
                sourceNet: 10, sourceNode: 30, sourceSocket: 200, destinationNet: 0, destinationNode: 0xFF,
                destinationSocket: 2, protocolType: 2, payload: payload
            )
        }
        let request = NBPBuilder.broadcastRequestPacket(object: "=", type: "=", zone: "*", id: 1, address: Self.requester)
        #expect(reply(to: datagram(request)) == nil)
        #expect(reply(to: datagram(NBPBuilder.lookupReplyPacket(id: 1, tuples: []))) == nil)
        let valid = lookup().payload
        for length in 0..<valid.count {
            #expect(reply(to: datagram(valid.prefix(length))) == nil)
        }
    }

    @Test("A LocalTalk server answers with the network number and zone learned after it started")
    func learnedLater() async throws {
        let link = LateNetworkLink()
        let started = AppleTalkAddress(network: 0, node: 20, socket: 250)
        let names = [NBPRegisteredName(object: "Files", type: "AFPServer", zone: "*", socket: 250)]
        await link.answerNBPLookup(lookup(zone: "Lab"), at: started, localZone: nil, names: names)
        await link.learn(network: 10, zone: "Lab")
        await link.answerNBPLookup(lookup(zone: "Lab"), at: started, localZone: nil, names: names)
        let sent = await link.sent
        #expect(sent.map(\.destination) == [Self.requester])
        #expect(sent.first.map { NBPParser.parseLookupReply($0.payload) }?.first?.network == 10)
        #expect(sent.first?.socket == NBPConstants.nisSocket)
    }

    @Test("A node answers a forwarded lookup for a name in its own zone, whatever the zone is called")
    func nodeAnswers() async throws {
        let wire = VirtualEthernet()
        let node = wire.node(1)
        defer { node.close() }
        let address = try await node.start()
        let socket = try await node.openSocket()
        try node.register(object: "Files", type: "AFPServer", zone: "*", socket: socket)
        #expect(node.localMatches(object: "Files", type: "AFPServer", zone: "Lab").isEmpty)

        let mac: [UInt8] = [2, 0, 0, 0, 0, 9]
        let port = wire.attach(mac: mac)
        let asker = AppleTalkAddress(network: address.network, node: address.node == 1 ? 2 : 1, socket: 200)
        for (forwarded, zone) in [(false, "Lab"), (true, "Lab")] {
            let datagram = lookup(zone: zone, forwarded: forwarded, requester: asker, sender: asker)
            let ddp = DDPHelper.buildLongHeader(
                destination: AppleTalkAddress(network: address.network, node: address.node, socket: 2),
                source: asker, protocolType: DDPConstants.protocolNBP, payload: datagram.payload
            )
            wire.forward(EtherTalkFramer.buildAppleTalkFrame(
                destination: MacAddress(bytes: [2, 0, 0, 0, 0, 1]), source: MacAddress(bytes: mac), payload: ddp
            ), from: mac)
        }
        // Only the forwarded one is answered.
        var replies: [NBPTuple] = []
        let deadline = ContinuousClock.now + .seconds(10)
        while replies.isEmpty, ContinuousClock.now < deadline {
            for frame in try port.readFrames() {
                if let parsed = EtherTalkFramer.parse(frame), parsed.isAppleTalk,
                   let ddp = DDPHelper.parse(parsed.payload), ddp.protocolType == DDPConstants.protocolNBP {
                    replies += NBPParser.parseLookupReply(ddp.payload)
                }
            }
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(replies.map(\.object) == ["Files"])
        #expect(replies.first?.socket == socket.address.socket)
    }
}

/// A LocalTalk-like transport that starts on network 0 and hears from a router later.
private actor LateNetworkLink: AppleTalkSelfAddressingIO {
    private var network: UInt16 = 0
    private var zone: String?
    private(set) var sent: [(destination: AppleTalkAddress, socket: UInt8, payload: Data)] = []

    func learn(network: UInt16, zone: String) {
        self.network = network
        self.zone = zone
    }

    func acquiredLocalAddress() -> AppleTalkAddress? { AppleTalkAddress(network: network, node: 20, socket: 0) }
    func localZoneName() -> String? { zone }
    func open(interface: String, promiscuous: Bool) {}
    func close() {}
    func setLocalAddress(network: UInt16, node: UInt8) {}
    func sendDDP(destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payload: Data) {
        sent.append((destination, sourceSocket, payload))
    }
    func sendDDPBatch(destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payloads: [Data]) {
        for payload in payloads { sent.append((destination, sourceSocket, payload)) }
    }
    func readDDP() -> AppleTalkDatagram? { nil }
}
