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

        init(id: String) {
            self.id = id
            config = RouterPortConfig(id: id, kind: .aurp, interface: "aurp://\(id)", seedMode: .nonSeed)
        }

        func open(
            onPacket: @escaping @Sendable (IncomingRouterPacket) -> Void,
            onExteriorEvent: @escaping @Sendable (ExteriorPortRoutingEvent) async -> Void,
            exportRoutesAndZones: @escaping @Sendable () async -> (routes: [AURPRouteTuple], zones: [UInt16: [String]])
        ) async throws -> AppleTalkAddress {
            self.onExteriorEvent = onExteriorEvent
            return await currentAddress()
        }
        func updateAddress(network: UInt16, node: UInt8) async throws {}
        func currentAddress() async -> AppleTalkAddress { AppleTalkAddress(network: 100, node: 1, socket: 0) }
        func sendDDP(_ datagram: DDPDatagram, target: RouterPortDeliveryTarget) async throws { sent.append(datagram) }
        func pushExteriorUpdate(_ events: [AURPEventTuple]) async {}
        func close() async {}

        func advertise(_ zones: [UInt16: [String]]) async {
            let routes = zones.keys.sorted().map { AURPRouteTuple(rangeStart: $0, rangeEnd: $0) }
            await onExteriorEvent?(.routesSynced(portID: id, routes: routes, zonesByNetwork: zones))
        }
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
        aarpTimeout: Duration = .milliseconds(150)
    ) async throws -> (router: AppleTalkRouter, device: QueuedFrameDevice, frames: Frames) {
        let frames = Frames()
        let device = QueuedFrameDevice { frames.append($0) }
        let config = RouterPortConfig(
            id: "en0", kind: .etherTalk, interface: "en0", seedMode: .seed,
            networkRange: AppleTalkNetworkRange(start: 100, end: 100), zones: ["Home"], preferredNode: 1
        )
        let router = AppleTalkRouter(
            config: AppleTalkRouterConfig(ports: [config]),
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
}
