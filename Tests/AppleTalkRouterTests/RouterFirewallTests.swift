// RouterFirewallTests.swift
// The router checks what comes from other networks, and leaves the cables here alone.

@testable import AppleTalkCore
@testable import AppleTalkRouter
import Foundation
import Testing

@Suite("Router firewall")
struct RouterFirewallTests {
    private actor Port: RouterPort {
        nonisolated let id: String
        nonisolated let config: RouterPortConfig
        nonisolated var isExtended: Bool { config.isExtended }
        nonisolated var supportsMulticast: Bool { false }
        private(set) var sent: [DDPDatagram] = []
        private var onPacket: (@Sendable (IncomingRouterPacket) -> Void)?
        private var onExteriorEvent: (@Sendable (ExteriorPortRoutingEvent) async -> Void)?

        init(_ id: String, _ kind: RouterPortKind, network: UInt16? = nil) {
            self.id = id
            config = RouterPortConfig(
                id: id, kind: kind, interface: id, seedMode: network == nil ? .nonSeed : .seed,
                networkRange: network.map { AppleTalkNetworkRange(start: $0, end: $0) }, zones: network == nil ? [] : ["Home"]
            )
        }

        func open(
            onPacket: @escaping @Sendable (IncomingRouterPacket) -> Void,
            onExteriorEvent: @escaping @Sendable (ExteriorPortRoutingEvent) async -> Void,
            exportRoutesAndZones: @escaping @Sendable () async -> (routes: [AURPRouteTuple], zones: [UInt16: [String]])
        ) async throws -> AppleTalkAddress {
            self.onPacket = onPacket
            self.onExteriorEvent = onExteriorEvent
            return await currentAddress()
        }
        func updateAddress(network: UInt16, node: UInt8) async throws {}
        func currentAddress() async -> AppleTalkAddress {
            AppleTalkAddress(network: config.networkRange?.start ?? 0, node: config.networkRange == nil ? 0 : 1, socket: 0)
        }
        func sendDDP(_ datagram: DDPDatagram, target: RouterPortDeliveryTarget) async throws { sent.append(datagram) }
        func pushExteriorUpdate(_ events: [AURPEventTuple]) async {}
        func close() async {}

        func receive(_ datagram: DDPDatagram) { onPacket?(IncomingRouterPacket(portID: id, datagram: datagram)) }
        func sync(_ routes: [AURPRouteTuple], _ zones: [UInt16: [String]]) async {
            await onExteriorEvent?(.routesSynced(portID: id, routes: routes, zonesByNetwork: zones))
        }
        func advertise(_ network: UInt16) async {
            await onExteriorEvent?(.routesSynced(
                portID: id, routes: [AURPRouteTuple(rangeStart: network, rangeEnd: network, distance: 1)],
                zonesByNetwork: [network: ["Away"]]
            ))
        }
    }

    @Test("A large table that comes again and again is only worked through once")
    func largeTable() async throws {
        let cable = Port("cable", .etherTalk, network: 100), other = Port("other", .aurp)
        let router = AppleTalkRouter(
            config: AppleTalkRouterConfig(ports: [cable.config, other.config], rtmpBroadcastInterval: .seconds(600)),
            ports: [cable, other], firewallLog: PacketFirewallLog()
        )
        try await router.start()
        // In any order, the table stays sorted.
        let routes = (0..<8000).map { AURPRouteTuple(rangeStart: UInt16(9000 - $0), rangeEnd: UInt16(9000 - $0), distance: 1) }
        let zones = Dictionary(uniqueKeysWithValues: routes.map { ($0.rangeStart, ["Z\($0.rangeStart)"]) })
        await other.sync(routes, zones)
        let table = await router.snapshot().routes
        #expect(table.count == 8001)
        #expect(table.map(\.networkRange.start) == table.map(\.networkRange.start).sorted())
        let packets = await cable.sent.count
        #expect(packets > 0)
        let elapsed = await ContinuousClock().measure {
            for _ in 0..<20 { await other.sync(routes, zones) }
        }
        // Well under a second each, even in a debug build. Comparing every route with every other takes minutes.
        #expect(elapsed < .seconds(60))
        #expect(await cable.sent.count == packets)
        // A changed zone list is still taken over.
        await other.sync(routes, zones.merging([5000: ["New"]]) { $1 })
        #expect(await router.snapshot().zones.contains { $0.zoneName == "New" })
        await other.sync(Array(routes.prefix(10)), zones)
        #expect(await router.snapshot().routes.count == 11)
        await router.stop()
    }

    private static let mac = AppleTalkAddress(network: 100, node: 42, socket: 2)

    private func lookup(from source: AppleTalkAddress, asking: AppleTalkAddress? = nil, to: AppleTalkAddress = mac) -> DDPDatagram {
        DDPDatagram(
            source: source, destination: to, protocolType: DDPConstants.protocolNBP,
            payload: NBPBuilder.lookupPacket(object: "=", type: "AFPServer", zone: "*", id: 1, address: asking ?? source)
        )
    }

    /// Sends the datagrams, then one that always passes, and returns what reached the cable and was blocked.
    private func run(
        _ datagrams: [DDPDatagram], on kind: RouterPortKind, network: UInt16? = nil
    ) async throws -> (arrived: [DDPDatagram], blocked: [PacketFirewallRule], stats: RouterStatsSnapshot) {
        let cable = Port("cable", .etherTalk, network: 100), other = Port("other", kind, network: network)
        let log = PacketFirewallLog()
        let router = AppleTalkRouter(
            config: AppleTalkRouterConfig(ports: [cable.config, other.config], rtmpBroadcastInterval: .seconds(600)),
            ports: [cable, other], firewallLog: log
        )
        try await router.start()
        if network == nil { await other.advertise(300) }
        for datagram in datagrams { await other.receive(datagram) }
        let last = DDPDatagram(
            source: AppleTalkAddress(network: network ?? 300, node: 200, socket: 0x80),
            destination: AppleTalkAddress(network: 100, node: 42, socket: 0x99), protocolType: 0x2A, payload: Data([1])
        )
        await other.receive(last)
        let deadline = ContinuousClock.now + .seconds(60)
        while ContinuousClock.now < deadline, await !cable.sent.contains(where: { $0.protocolType == 0x2A }) {
            try await Task.sleep(for: .milliseconds(5))
        }
        let arrived = await cable.sent.filter { $0.destination.node == 42 && $0.protocolType != 0x2A }
        let stats = await router.snapshot().stats
        await router.stop()
        return (arrived, log.snapshot().map(\.rule), stats)
    }

    private let outside = AppleTalkAddress(network: 300, node: 9, socket: 0x81)
    private let local = AppleTalkAddress(network: 100, node: 50, socket: 0x81)

    @Test("A broken lookup from a tunnel is blocked and counted, and a good one arrives unchanged", arguments: [RouterPortKind.aurp, .p2p])
    func brokenLookup(kind: RouterPortKind) async throws {
        let good = lookup(from: outside)
        let broken = DDPDatagram(
            source: outside, destination: Self.mac, protocolType: DDPConstants.protocolNBP, payload: good.payload.dropLast()
        )
        let result = try await run([broken, good, broken], on: kind)
        #expect(result.arrived.map(\.payload) == [good.payload])
        #expect(result.blocked == [.malformedNBP])
        #expect(result.stats.firewallDrops == 2)
        #expect(result.stats.totalDropped == 2)
    }

    @Test("A tunnel cannot send as a Mac here, or make the answers go to one")
    func forgedSender() async throws {
        let result = try await run([
            lookup(from: local), lookup(from: AppleTalkAddress(network: 0, node: 9, socket: 0x81)), lookup(from: outside, asking: local),
            lookup(from: AppleTalkAddress(network: 0xFF00, node: 9, socket: 0x81)),
            lookup(from: outside, asking: AppleTalkAddress(network: 0, node: 9, socket: 0x81)),
            // For the Mac that answers, network 0 is its own cable.
            lookup(from: outside, asking: AppleTalkAddress(network: 0, node: 50, socket: 0x90)),
        ], on: .aurp)
        #expect(result.arrived.isEmpty)
        #expect(Set(result.blocked) == [.forgedSender])
        #expect(result.stats.firewallDrops == 6)
    }

    @Test("A tunnel cannot change a Mac's router or zone")
    func cableManagement() async throws {
        func datagram(_ type: UInt8, socket: UInt8, _ payload: [UInt8]) -> DDPDatagram {
            DDPDatagram(
                source: outside, destination: AppleTalkAddress(network: 100, node: 42, socket: socket), protocolType: type,
                payload: Data(payload)
            )
        }
        let result = try await run([
            datagram(1, socket: 1, [1, 44, 8, 9, 1, 44, 0x80, 1, 44, 0x82]), datagram(6, socket: 6, [7, 0, 0, 1, 0, 1, 200]),
        ], on: .aurp)
        #expect(result.arrived.isEmpty)
        #expect(Set(result.blocked) == [.remoteRouting, .remoteZoneChange])
    }

    @Test("Traffic between two cables here is not checked, and dial-in callers are", arguments: [RouterPortKind.etherTalk, .arap])
    func localCables(kind: RouterPortKind) async throws {
        let sender = AppleTalkAddress(network: 200, node: 9, socket: 0x81)
        let broken = DDPDatagram(source: sender, destination: Self.mac, protocolType: DDPConstants.protocolNBP, payload: Data([0x21]))
        let result = try await run([broken], on: kind, network: 200)
        #expect(result.arrived.isEmpty == (kind == .arap))
        #expect(result.blocked == (kind == .arap ? [.malformedNBP] : []))
    }

    @Test("What another router on a cable passes on is checked")
    func otherRouterOnCable() async throws {
        func broken(_ network: UInt16, hops: UInt8) -> DDPDatagram {
            DDPDatagram(
                source: AppleTalkAddress(network: network, node: 9, socket: 0x81), destination: Self.mac,
                protocolType: DDPConstants.protocolNBP, payload: Data([0x21]), hopCount: hops
            )
        }
        let result = try await run([broken(200, hops: 1), broken(400, hops: 0), broken(400, hops: 2)], on: .etherTalk, network: 200)
        #expect(result.arrived.isEmpty)
        #expect(Set(result.blocked) == [.malformedNBP])
        #expect(result.stats.firewallDrops == 3)
    }
}
