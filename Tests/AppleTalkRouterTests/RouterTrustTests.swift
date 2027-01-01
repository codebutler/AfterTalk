// RouterTrustTests.swift
// AppleTalkRouterTests
//
// What the router must not accept or repeat: other stations' unicast frames, link broadcasts back
// onto their cable, routes and zones claimed by exterior peers, and ZIP Replies it did not ask for.

import Foundation
import Testing
@testable import AppleTalkCore
@testable import AppleTalkRouter

@Suite("Router trust and forwarding rules", .timeLimit(.minutes(1)))
struct RouterTrustTests {
    private static let routerMac: [UInt8] = [0x02, 0xAA, 0, 0, 0, 1]
    private static let macA: [UInt8] = [0x02, 0xAA, 0, 0, 0, 0x0A]
    private static let macB: [UInt8] = [0x02, 0xAA, 0, 0, 0, 0x0B]

    private final class Frames: @unchecked Sendable {
        private let lock = NSLock()
        private var frames: [Data] = []
        func append(_ frame: Data) { lock.withLock { frames.append(frame) } }

        /// Datagrams of the test protocol the router put on the cable.
        var datagrams: [(destination: [UInt8], ddp: DDPDatagram)] {
            lock.withLock { frames }.compactMap { frame -> (destination: [UInt8], ddp: DDPDatagram)? in
                guard let parsed = EtherTalkFramer.parse(frame), parsed.isAppleTalk,
                      let ddp = DDPHelper.parse(parsed.payload, lapType: 2),
                      ddp.protocolType == testProtocol else { return nil }
                return ([UInt8](frame.prefix(6)), ddp)
            }
        }
    }

    private static let testProtocol: UInt8 = 0x2A

    /// An exterior peer driven by the test.
    private actor ExteriorPort: RouterPort {
        nonisolated let id: String
        nonisolated let config: RouterPortConfig
        nonisolated var isExtended: Bool { true }
        nonisolated var supportsMulticast: Bool { false }
        private(set) var sent: [DDPDatagram] = []
        private var onExteriorEvent: (@Sendable (ExteriorPortRoutingEvent) async -> Void)?

        private var onPacket: (@Sendable (IncomingRouterPacket) -> Void)?

        init(id: String, kind: RouterPortKind = .aurp, policy: PortForwardingPolicy = .unrestricted) {
            self.id = id
            config = RouterPortConfig(
                id: id, kind: kind, interface: "\(kind.rawValue)://\(id)", seedMode: .nonSeed, forwardingPolicy: policy
            )
        }

        func open(
            onPacket: @escaping @Sendable (IncomingRouterPacket) -> Void,
            onExteriorEvent: @escaping @Sendable (ExteriorPortRoutingEvent) async -> Void,
            exportRoutesAndZones: @escaping @Sendable () async -> (routes: [AURPRouteTuple], zones: [UInt16: [String]])
        ) async throws -> AppleTalkAddress {
            self.onExteriorEvent = onExteriorEvent
            self.onPacket = onPacket
            return await currentAddress()
        }
        func updateAddress(network: UInt16, node: UInt8) async throws {}
        func currentAddress() async -> AppleTalkAddress { AppleTalkAddress(network: 0, node: 0, socket: 0) }
        func sendDDP(_ datagram: DDPDatagram, target: RouterPortDeliveryTarget) async throws { sent.append(datagram) }
        func pushExteriorUpdate(_ events: [AURPEventTuple]) async {}
        func close() async {}

        func receive(_ datagram: DDPDatagram) { onPacket?(IncomingRouterPacket(portID: id, datagram: datagram)) }

        func advertise(_ zones: [UInt16: [String]], distance: UInt8 = 1) async {
            let routes = zones.keys.sorted().map { AURPRouteTuple(rangeStart: $0, rangeEnd: $0, distance: distance) }
            await onExteriorEvent?(.routesSynced(portID: id, routes: routes, zonesByNetwork: zones))
        }

        /// The peer withdraws one network, as an AURP peer does with an `ND` event.
        func withdraw(_ network: UInt16) async {
            let route = AURPRouteTuple(rangeStart: network, rangeEnd: network)
            await onExteriorEvent?(.routeEvents(
                portID: id, events: [AURPEventTuple(eventCode: .netDeleted, route: route)], zonesByNetwork: [:]
            ))
        }

        func disconnect() async { await onExteriorEvent?(.peerDisconnected(portID: id)) }
    }

    private func datagram(to destination: AppleTalkAddress, from source: AppleTalkAddress, _ payload: String = "x") -> DDPDatagram {
        DDPDatagram(source: source, destination: destination, protocolType: Self.testProtocol, payload: Data(payload.utf8))
    }

    private func frame(_ datagram: DDPDatagram, to mac: [UInt8]) -> Data {
        EtherTalkFramer.buildAppleTalkFrame(
            destination: MacAddress(bytes: mac),
            source: MacAddress(bytes: Self.macA),
            payload: DDPHelper.buildLongHeader(
                destination: datagram.destination, source: datagram.source,
                protocolType: datagram.protocolType, payload: datagram.payload
            )
        )
    }

    /// A router at 100.1 seeding network 100 (zone "Home") on one Ethernet.
    private func makeRouter(
        aarpTimeout: Duration = .milliseconds(150), validityInterval: Duration = .seconds(20)
    ) async throws -> (router: AppleTalkRouter, device: QueuedFrameDevice, frames: Frames) {
        let frames = Frames()
        let device = QueuedFrameDevice { frames.append($0) }
        let config = RouterPortConfig(
            id: "en0", kind: .etherTalk, interface: "en0", seedMode: .seed,
            networkRange: AppleTalkNetworkRange(start: 100, end: 100), zones: ["Home"], preferredNode: 1
        )
        let router = AppleTalkRouter(
            config: AppleTalkRouterConfig(ports: [config], rtmpValidityInterval: validityInterval),
            ports: [EtherTalkRouterPort(
                config: config, device: device, mac: Self.routerMac,
                probeCount: 1, probeInterval: .milliseconds(1), aarpTimeout: aarpTimeout
            )]
        )
        try await router.start()
        return (router, device, frames)
    }

    private func eventually(_ condition: () async -> Bool) async throws -> Bool {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try await Task.sleep(for: .milliseconds(5))
        }
        return false
    }

    private let nodeA = AppleTalkAddress(network: 100, node: 10, socket: 0x40)
    private let nodeB = AppleTalkAddress(network: 100, node: 11, socket: 0x40)

    @Test("Traffic between two stations on one cable is left alone")
    func samePortTraffic() async throws {
        let (router, device, frames) = try await makeRouter()

        // Seen only because the interface is promiscuous.
        device.deliver(frame(datagram(to: nodeB, from: nodeA, "overheard"), to: Self.macB))
        // A link broadcast every station already has.
        device.deliver(frame(datagram(to: nodeB, from: nodeA, "broadcast"), to: EtherTalkConstants.broadcastMac.bytes))
        // Really sent to the router: helped once, and the hop counts.
        device.deliver(frame(datagram(to: nodeB, from: nodeA, "via-router"), to: Self.routerMac))

        #expect(try await eventually { !frames.datagrams.isEmpty })
        try await Task.sleep(for: .milliseconds(50))
        #expect(frames.datagrams.map(\.ddp.payload) == [Data("via-router".utf8)])
        #expect(frames.datagrams.first?.ddp.hopCount == 1)
        await router.stop()
    }

    /// The port that packets for `network` leave on, and the zones there.
    private func route(to network: UInt16, in router: AppleTalkRouter) async -> String? {
        await router.snapshot().routes.first { $0.networkRange.start == network }
            .map { "\($0.portID): \($0.zones.joined(separator: ", "))" }
    }

    @Test("When the best route to a network goes away, another peer's route is used")
    func secondRoute() async throws {
        let (router, _, _) = try await makeRouter()
        let near = ExteriorPort(id: "near"), far = ExteriorPort(id: "far")
        try await router.attachPort(near)
        try await router.attachPort(far)
        await near.advertise([300: ["Near"], 400: ["Near"]])
        await far.advertise([300: ["Far"], 400: ["Far"], 500: ["Far"]], distance: 2)
        #expect(await route(to: 300, in: router) == "near: Near")

        await near.withdraw(400)
        #expect(await route(to: 400, in: router) == "far: Far")
        #expect(await route(to: 300, in: router) == "near: Near")
        await near.disconnect()
        #expect(await route(to: 300, in: router) == "far: Far")

        // What a peer withdrew itself is not brought back.
        await far.withdraw(500)
        #expect(await route(to: 500, in: router) == nil)
        await near.advertise([300: ["Near"]])
        await router.detachPort(id: "near")
        #expect(await route(to: 300, in: router) == "far: Far")
        await far.disconnect()
        #expect(await route(to: 300, in: router) == nil)
        await router.stop()
    }

    @Test("A tunnel's route is used again when a router on the cable is switched off or loses its route", arguments: [false, true])
    func routeAfterLocalRouter(isWithdrawn: Bool) async throws {
        let (router, device, _) = try await makeRouter(validityInterval: isWithdrawn ? .seconds(20) : .milliseconds(100))
        let tunnel = ExteriorPort(id: "tunnel")
        try await router.attachPort(tunnel)
        await tunnel.advertise([300: ["Remote"]], distance: 2)
        #expect(await route(to: 300, in: router) == "tunnel: Remote")

        // RTMP Data (Inside AppleTalk, 2nd Ed., Ch. 5, Fig. 5-5): router 100.9, its cable, and network 300.
        func localRouterSays(distance: UInt8) {
            let table = Data([0, 100, 8, 9, 0, 100, 0x80, 0, 100, 0x82, 1, 44, 0x80 | distance, 1, 44, 0x82])
            device.deliver(EtherTalkFramer.buildAppleTalkFrame(
                destination: MacAddress(bytes: EtherTalkConstants.broadcastMac.bytes), source: MacAddress(bytes: Self.macB),
                payload: DDPHelper.buildLongHeader(
                    destination: AppleTalkAddress(network: 0, node: 0xFF, socket: 1),
                    source: AppleTalkAddress(network: 100, node: 9, socket: 1), protocolType: 1, payload: table
                )
            ))
        }
        localRouterSays(distance: 0)
        #expect(try await eventually { await route(to: 300, in: router)?.hasPrefix("en0") == true })
        if isWithdrawn { localRouterSays(distance: RTMPConstants.badDistance) }
        #expect(try await eventually { await route(to: 300, in: router) == "tunnel: Remote" })
        await router.stop()
    }

    @Test("Zone names from other routers keep their spaces, and names from settings do not")
    func zoneSpaces() async throws {
        var table = ZoneInformationTable()
        let range = AppleTalkNetworkRange(start: 300, end: 300)
        for isExtended in [false, true] {
            table.removeNetwork(range)
            table.ensureNetwork(range)
            table.ingestZIPReply(isExtended: isExtended, countField: 1, entries: [(network: 300, zone: " Server Room")])
            #expect(table.entry(for: range)?.zones == [" Server Room"])
            #expect(table.entry(for: range)?.isComplete == true)
        }

        let config = RouterPortConfig(
            id: "en0", kind: .etherTalk, interface: "en0", seedMode: .seed,
            networkRange: AppleTalkNetworkRange(start: 100, end: 100), zones: [" Home ", " "], preferredNode: 1
        )
        let router = AppleTalkRouter(config: AppleTalkRouterConfig(ports: [config]), ports: [EtherTalkRouterPort(
            config: config, device: QueuedFrameDevice { _ in }, mac: Self.routerMac,
            probeCount: 1, probeInterval: .milliseconds(1)
        )])
        try await router.start()
        let peer = ExteriorPort(id: "peer")
        try await router.attachPort(peer)
        await peer.advertise([300: [" Lab"]])
        #expect(await route(to: 100, in: router) == "en0: Home")
        #expect(await route(to: 300, in: router) == "peer:  Lab")
        await router.stop()
    }

    @Test("An exterior peer cannot claim a local network or its zones")
    func exteriorPeerCannotClaimLocalNetwork() async throws {
        let (router, _, _) = try await makeRouter()
        let honest = ExteriorPort(id: "honest")
        let hostile = ExteriorPort(id: "hostile")
        try await router.attachPort(honest)
        try await router.attachPort(hostile)
        await honest.advertise([300: ["Remote"]])

        func zones(_ network: UInt16) async -> [String]? {
            await router.snapshot().routes.first { $0.networkRange.start == network }?.zones
        }
        await hostile.advertise([100: ["Hijacked"], 400: ["Extra"]])
        #expect(await zones(100) == ["Home"])
        #expect(await zones(400) == ["Extra"])

        // Withdrawing it all must not take the zones of networks it never owned.
        await hostile.advertise([:])
        #expect(await zones(100) == ["Home"])
        #expect(await zones(300) == ["Remote"])
        #expect(await zones(400) == nil)
        await router.stop()
    }

    @Test("An exterior route does not displace a working RTMP route")
    func exteriorRouteDoesNotDisplaceInterior() {
        var table = RoutingTable()
        let local = AppleTalkNetworkRange(start: 100, end: 100)
        let remote = AppleTalkNetworkRange(start: 5000, end: 5000)
        table.addDirectlyConnected(range: local, portID: "en0", isExtended: true)
        _ = table.processRTMPData(
            tuples: [RTMPRouteTuple(networkRange: remote, distance: 4, isExtended: true)],
            fromPort: "en0",
            sender: AppleTalkAddress(network: 100, node: 42, socket: 1)
        )
        #expect(table.entry(forExactRange: remote)?.portID == "en0")
        table.upsertExteriorRoute(range: remote, distance: 1, portID: "peer", isExtended: true)
        #expect(table.entry(forExactRange: remote)?.portID == "en0")
        #expect(table.removeExteriorRoute(range: remote, portID: "peer").removed.isEmpty)
    }

    @Test("Two cables cannot have the same network numbers")
    func overlappingCables() {
        var table = RoutingTable()
        table.addDirectlyConnected(range: AppleTalkNetworkRange(start: 100, end: 110), portID: "en0", isExtended: true)
        table.addDirectlyConnected(range: AppleTalkNetworkRange(start: 105, end: 105), portID: "ltoudp", isExtended: false)
        #expect(table.entries.map(\.portID) == ["en0"])
        // The same port may change its own range.
        table.addDirectlyConnected(range: AppleTalkNetworkRange(start: 100, end: 105), portID: "en0", isExtended: true)
        #expect(table.entries.map(\.networkRange) == [AppleTalkNetworkRange(start: 100, end: 105)])
    }

    @Test("ZIP Replies nobody asked for do not change zones")
    func unsolicitedZIPReply() async throws {
        let (router, device, frames) = try await makeRouter()
        for payload in ZIPBuilder.replyPackets(networkZones: [(network: 100, zones: ["Hijacked"])]) {
            device.deliver(frame(DDPDatagram(
                source: AppleTalkAddress(network: 100, node: 10, socket: ZIPConstants.socket),
                destination: AppleTalkAddress(network: 100, node: 1, socket: ZIPConstants.socket),
                protocolType: ZIPConstants.ddpProtocolType,
                payload: payload
            ), to: Self.routerMac))
        }
        // The router handles packets in order, so this one marks the end.
        device.deliver(frame(datagram(to: nodeB, from: nodeA), to: Self.routerMac))
        #expect(try await eventually { !frames.datagrams.isEmpty })
        #expect(await router.snapshot().routes.first?.zones == ["Home"])
        await router.stop()
    }

    @Test("Datagrams are forwarded in the order they arrived")
    func forwardingOrder() async throws {
        let (router, device, _) = try await makeRouter()
        let to = ExteriorPort(id: "to")
        try await router.attachPort(to)
        await to.advertise([300: ["To"]])

        let payloads = (0..<200).map { "packet \($0)" }
        for payload in payloads {
            let remote = AppleTalkAddress(network: 300, node: 5, socket: 9)
            device.deliver(frame(datagram(to: remote, from: nodeA, payload), to: Self.routerMac))
        }
        #expect(try await eventually { await to.sent.count == payloads.count })
        #expect(await to.sent.map(\.payload) == payloads.map { Data($0.utf8) })
        await router.stop()
    }

    @Test("A station that does not answer AARP does not hold up others")
    func silentStationDoesNotStallPort() async throws {
        let (router, device, frames) = try await makeRouter(aarpTimeout: .seconds(20))
        // The router learns node 11's hardware address from its own traffic.
        device.deliver(EtherTalkFramer.buildAppleTalkFrame(
            destination: MacAddress(bytes: Self.routerMac),
            source: MacAddress(bytes: Self.macB),
            payload: DDPHelper.buildLongHeader(
                destination: AppleTalkAddress(network: 100, node: 1, socket: 9), source: nodeB,
                protocolType: Self.testProtocol, payload: Data()
            )
        ))
        let silent = AppleTalkAddress(network: 100, node: 77, socket: 9)
        device.deliver(frame(datagram(to: silent, from: nodeA, "silent"), to: Self.routerMac))
        device.deliver(frame(datagram(to: nodeB, from: nodeA, "known"), to: Self.routerMac))
        #expect(try await eventually { !frames.datagrams.isEmpty })
        #expect(frames.datagrams.map(\.ddp.payload) == [Data("known".utf8)])
        #expect(frames.datagrams.first?.destination == Self.macB)
        await router.stop()
    }

    @Test("An outside peer that asks the router hears only of networks open to it", arguments: [true, false])
    func exteriorRequests(isLANOpen: Bool) async throws {
        let (router, _, _) = try await makeRouter()
        let asking = ExteriorPort(id: "asking", policy: isLANOpen ? .unrestricted : .trustedPeer())
        let friend = ExteriorPort(id: "friend", kind: .p2p, policy: .trustedPeer())
        try await router.attachPort(asking)
        try await router.attachPort(friend)
        await asking.advertise([400: ["Asking"]])
        await friend.advertise([300: ["Friend"]])

        let source = AppleTalkAddress(network: 400, node: 5, socket: 0x50)
        func ask(_ socket: UInt8, _ protocolType: UInt8, _ payload: Data) async {
            await asking.receive(DDPDatagram(
                source: source, destination: AppleTalkAddress(network: 100, node: 1, socket: socket),
                protocolType: protocolType, payload: payload
            ))
        }
        await ask(6, 3, ZIPBuilder.atpQueryPacket(function: ZIPConstants.atpGetZoneList, transactionID: 1, startIndex: 1))
        await ask(6, 6, ZIPBuilder.queryPacket(networks: [100, 300, 400]))
        await ask(1, 5, Data([RTMPConstants.routeDataRequestNoSplitHorizon]))
        let expectedReplies = isLANOpen ? 3 : 2
        #expect(try await eventually { await asking.sent.count >= expectedReplies })
        try await Task.sleep(for: .milliseconds(50))
        let replies = await asking.sent
        #expect(replies.count == expectedReplies, "\(replies)")

        func contains(_ text: String) -> Bool { replies.contains { $0.payload.range(of: Data(text.utf8)) != nil } }
        #expect(!contains("Friend"))
        #expect(contains("Home") == isLANOpen)
        #expect(contains("Asking"))
        for reply in replies where reply.protocolType == RTMPConstants.dataProtocolType {
            let networks = try #require(RTMPParser.parseDataPacket(reply.payload)).tuples.map(\.networkRange.start)
            #expect(Set(networks).isSubset(of: [100, 400]))
        }
        await router.stop()
    }

    /// A router at 100.1 with a cable and two tunnels.
    private func makeTunnels() async throws -> (router: AppleTalkRouter, first: ExteriorPort, second: ExteriorPort) {
        let (router, _, _) = try await makeRouter()
        let first = ExteriorPort(id: "first"), second = ExteriorPort(id: "second")
        try await router.attachPort(first)
        try await router.attachPort(second)
        return (router, first, second)
    }

    private func toRouter(socket: UInt8) -> AppleTalkAddress { AppleTalkAddress(network: 100, node: 1, socket: socket) }

    private func echo(from source: AppleTalkAddress) -> DDPDatagram {
        DDPDatagram(source: source, destination: toRouter(socket: 4), protocolType: 4, payload: Data([1, 2]))
    }

    @Test("What one tunnel's peer asks the router is never answered into another tunnel")
    func tunnelsStaySeparate() async throws {
        let (router, first, second) = try await makeTunnels()
        await first.advertise([300: ["A"], 500: ["Both"]], distance: 2)
        await second.advertise([400: ["B"], 500: ["Both"]])

        let other = AppleTalkAddress(network: 400, node: 9, socket: 0x81)
        await first.receive(echo(from: other))
        await first.receive(DDPDatagram(
            source: other, destination: toRouter(socket: 6), protocolType: 6, payload: ZIPBuilder.queryPacket(networks: [100, 300])
        ))
        // A lookup whose answers would go to the other peer
        await first.receive(DDPDatagram(
            source: AppleTalkAddress(network: 300, node: 9, socket: 2), destination: toRouter(socket: 2), protocolType: 2,
            payload: NBPBuilder.broadcastRequestPacket(object: "=", type: "=", zone: "Home", id: 1, address: other)
        ))
        // Both lead to this network, and the other one is nearer. The answer goes back where the question came from.
        await first.receive(echo(from: AppleTalkAddress(network: 500, node: 9, socket: 0x81)))

        #expect(try await eventually { await first.sent.count == 1 })
        #expect(await first.sent.first?.destination.network == 500)
        #expect(await second.sent.isEmpty)
        #expect(await router.snapshot().stats.firewallDrops == 3)
        await router.stop()
    }

    @Test("A peer's requests get only so much traffic in answer, and others are still served")
    func limitedAnswers() async throws {
        let (router, first, second) = try await makeTunnels()
        let names = (0..<60).map { "\($0) " + String(repeating: "x", count: 28) }
        await first.advertise(Dictionary(uniqueKeysWithValues: (1000..<1128).map { ($0, names) }))
        await second.advertise([400: ["B"]])

        let source = AppleTalkAddress(network: 1000, node: 9, socket: 0x81)
        let query = DDPDatagram(
            source: source, destination: toRouter(socket: 6), protocolType: 6,
            payload: ZIPBuilder.queryPacket(networks: Array(1000..<1128))
        )
        for _ in 0..<6 { await first.receive(query) }
        await second.receive(echo(from: AppleTalkAddress(network: 400, node: 9, socket: 0x81)))
        #expect(try await eventually { await second.sent.count == 1 })
        // Each of the six would be about 250 KB.
        #expect(try await eventually { await first.sent.count > 100 })
        #expect(await first.sent.reduce(0) { $0 + $1.payload.count } < 900_000)
        await router.stop()
    }

    @Test("A zone with very many networks gets a limited number of lookups, and the cable is always among them")
    func lookupInLargeZone() async throws {
        let (router, first, second) = try await makeTunnels()
        await first.advertise(Dictionary(uniqueKeysWithValues: (1000..<2000).map { ($0, ["Home"]) }))
        await first.receive(DDPDatagram(
            source: AppleTalkAddress(network: 1000, node: 9, socket: 2), destination: toRouter(socket: 2), protocolType: 2,
            payload: NBPBuilder.broadcastRequestPacket(
                object: "=", type: "=", zone: "home", id: 1, address: AppleTalkAddress(network: 1000, node: 9, socket: 2)
            )
        ))
        await first.receive(echo(from: AppleTalkAddress(network: 1000, node: 9, socket: 0x81)))
        #expect(try await eventually { await first.sent.last?.protocolType == 4 })
        #expect(await first.sent.count == AppleTalkRouter.maxForwardedLookups + 1)
        #expect(await second.sent.isEmpty)
        await router.stop()
    }

    @Test("The zone table finds the same zones as a search through all networks, after any changes")
    func zoneIndex() {
        var table = ZoneInformationTable()
        var generator = SystemRandomNumberGenerator()
        let names = ["Alpha", "ALPHA", "beta", "Beta", "gamma", "Delta", "delta ", "Émile", "émile"]
        for step in 0..<2000 {
            let network = UInt16.random(in: 1...12, using: &generator)
            let range = AppleTalkNetworkRange(start: network, end: network)
            switch step % 4 {
            case 0: table.removeNetwork(range)
            case 1: table.ensureNetwork(range)
            default: table.setCompleteZones(for: range, zones: Array(names.shuffled(using: &generator).prefix(3)))
            }
            let visible = Set((1...12).filter { _ in Bool.random(using: &generator) }.map { UInt16($0) })
            for table in [table, table.restricted(to: visible)] {
                var expected: [[UInt8]: [UInt16]] = [:]
                for entry in table.allEntries where entry.isComplete {
                    for zone in entry.zones { expected[AppleTalkNameCodec.normalizedBytes(zone), default: []].append(entry.networkRange.start) }
                }
                let zones = table.allZones().map { AppleTalkNameCodec.normalizedBytes($0) }
                #expect(zones.count == expected.count && Set(zones) == Set(expected.keys))
                #expect(zones.sorted { $0.lexicographicallyPrecedes($1) } == zones)
                for zone in names {
                    #expect(table.networks(inZone: zone).map(\.start) == expected[AppleTalkNameCodec.normalizedBytes(zone)] ?? [])
                }
            }
        }
    }

    @Test("A network's zones are only sent when all packets for them fit in what is left")
    func wholeZoneLists() {
        var table = ZoneInformationTable()
        let zones = (100..<341).map { "\($0)" + String(repeating: "z", count: 29) }
        table.setCompleteZones(for: AppleTalkNetworkRange(start: 5, end: 5), zones: zones, defaultZone: zones[0])
        let packets = ZIPBuilder.replyPackets(networkZones: table.answerZIPQuery(for: [5]))
        let cost = packets.reduce(0) { $0 + $1.count + Int(AppleTalkRouter.AnswerAllowance.packetBytes) }
        #expect(packets.count > 10)
        #expect(table.answerZIPQuery(for: [5], maxBytes: cost - 1).isEmpty)
        #expect(table.answerZIPQuery(for: [5], maxBytes: cost + 200).count == 1)
    }

    @Test("A cable whose port comes after a tunnel is announced to the tunnel's peer")
    func tunnelBeforeCable() async throws {
        func cable(_ id: String, _ network: UInt16, _ zone: String, mac: UInt8) -> (RouterPortConfig, EtherTalkRouterPort) {
            let config = RouterPortConfig(
                id: id, kind: .etherTalk, interface: id, seedMode: .seed,
                networkRange: AppleTalkNetworkRange(start: network, end: network), zones: [zone], preferredNode: 1
            )
            return (config, EtherTalkRouterPort(
                config: config, device: QueuedFrameDevice { _ in }, mac: [2, 0xAA, 0, 0, 0, mac],
                probeCount: 1, probeInterval: .milliseconds(1)
            ))
        }
        let (eastLink, westLink) = AURPLoopbackWireLink.makePair()
        let (eastConfig, eastCable) = cable("east", 300, "East", mac: 1)
        let (westConfig, westCable) = cable("west", 100, "West", mac: 2)
        let toWest = RouterPortConfig(id: "to-west", kind: .aurp, interface: "10.0.0.1:387", seedMode: .nonSeed)
        let toEast = RouterPortConfig(id: "to-east", kind: .aurp, interface: "10.0.0.2:387", seedMode: .nonSeed)
        let east = AppleTalkRouter(
            config: AppleTalkRouterConfig(ports: [eastConfig, toWest]),
            ports: [eastCable, AURPRouterPort(config: toWest, link: eastLink)]
        )
        let west = AppleTalkRouter(
            config: AppleTalkRouterConfig(ports: [toEast, westConfig]),
            ports: [AURPRouterPort(config: toEast, link: westLink), westCable]
        )
        try await east.start()
        try await west.start()
        #expect(try await eventually {
            await east.snapshot().routes.contains { $0.networkRange.start == 100 && $0.zones == ["West"] }
        })
        await west.stop()
        await east.stop()
    }
}
