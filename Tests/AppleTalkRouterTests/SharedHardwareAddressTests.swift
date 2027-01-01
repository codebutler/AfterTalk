// SharedHardwareAddressTests.swift
// AppleTalkRouterTests
//
// The router beside other AppleTalk programs on the same computer, which have the same hardware address,
// and two routers that are joined by LocalTalk.

import Foundation
import Synchronization
import Testing
import TestSupport
@testable import AppleTalkCore
@testable import AppleTalkRouter

@Suite("Router and its neighbors", .timeLimit(.minutes(2)))
struct RouterNeighborTests {
    private static let computer: [UInt8] = [0x02, 0, 0, 0, 1, 1]

    private static func ethernet(
        _ id: String, _ range: ClosedRange<UInt16>, _ zones: [String], on cable: VirtualEthernet, mac: [UInt8]
    ) -> (config: RouterPortConfig, port: any RouterPort) {
        let config = RouterPortConfig(
            id: id, kind: .etherTalk, interface: id, seedMode: .seed,
            networkRange: AppleTalkNetworkRange(start: range.lowerBound, end: range.upperBound),
            zones: zones, defaultZone: zones[0], preferredNode: 1
        )
        // Without an address the cable treats the device like a raw socket: it gets every frame but its own.
        let port = EtherTalkRouterPort(
            config: config, device: cable.attach(), mac: mac, probeCount: 1, probeInterval: .milliseconds(5)
        )
        return (config, port)
    }

    /// Another program on the router's computer.
    private static func program(on cable: VirtualEthernet) -> AppleTalkNode {
        var limits = AppleTalkNode.Limits()
        limits.aarpProbeIntervalSeconds = 0.005
        return AppleTalkNode(device: cable.attach(), mac: computer, limits: limits)
    }

    @Test("A server on the router's computer is found and reached from both networks")
    func serverBesideRouter() async throws {
        let studio = VirtualEthernet(), workshop = VirtualEthernet()
        defer { studio.closeAll(); workshop.closeAll() }
        let ports = [
            Self.ethernet("studio", 100...105, ["Studio"], on: studio, mac: Self.computer),
            Self.ethernet("workshop", 200...205, ["Workshop"], on: workshop, mac: [0x02, 0, 0, 0, 1, 2]),
        ]
        let router = AppleTalkRouter(config: AppleTalkRouterConfig(ports: ports.map(\.config)), ports: ports.map(\.port))
        try await router.start()

        let server = Self.program(on: studio), near = studio.node(7), far = workshop.node(8)
        _ = try await server.start(networkRange: 100...105)
        #expect(try await server.discoverRouterAndZones(probeTimeout: .seconds(10)).myZone == "Studio")
        let socket = try await server.openSocket()
        try socket.registerNBPName(object: "SameHost", type: "Test", zone: "*")
        let serving = Task {
            while !Task.isCancelled {
                guard let request = try await socket.readDDP() else { continue }
                try await socket.sendDDP(
                    destination: AppleTalkAddress(network: request.sourceNet, node: request.sourceNode, socket: request.sourceSocket), sourceSocket: socket.number, protocolType: 200, payload: request.payload
                )
            }
        }
        defer { serving.cancel() }

        // What the cable carries for the server, by payload.
        let requests = Mutex<[Data: Int]>([:])
        studio.tap { frame in
            guard let parsed = EtherTalkFramer.parse(frame), parsed.isAppleTalk,
                  let ddp = DDPHelper.parse(parsed.payload, lapType: 2),
                  ddp.destination == socket.boundAddress, ddp.protocolType == 200 else { return }
            requests.withLock { $0[ddp.payload, default: 0] += 1 }
        }
        for (client, range, name) in [(near, UInt16(100)...105, "near"), (far, 200...205, "far")] {
            _ = try await client.start(networkRange: range)
            #expect(try await client.discoverRouterAndZones(probeTimeout: .seconds(10)).router != nil)
            let found = try await client.lookup(type: "Test", zone: "Studio", timeout: .seconds(2), interval: .milliseconds(500))
            #expect(found.map(\.object) == ["SameHost"], "\(name)")
            let own = try await client.openSocket()
            let request = Data(name.utf8)
            try await own.sendDDP(destination: socket.boundAddress, sourceSocket: own.number, protocolType: 200, payload: request)
            var answer: Data?
            let end = ContinuousClock.now + .seconds(20)
            while answer == nil, ContinuousClock.now < end { answer = try await own.readDDP()?.payload }
            #expect(answer == request, "\(name)")
            // The router must not send it once more, although it came to its hardware address.
            try await Task.sleep(for: .milliseconds(100))
            #expect(requests.withLock { $0[request] } == 1, "\(name)")
        }
        await router.stop()
        for node in [server, near, far] { node.close() }
    }

    @Test("The router and a program on its computer do not take each other's address")
    func addressesDiffer() async throws {
        let cable = VirtualEthernet()
        defer { cable.closeAll() }
        let first = Self.program(on: cable)
        let taken = try await first.start(networkRange: 100...100)
        let second = LocalAppleTalkService(device: cable.attach(), mac: Self.computer)
        await #expect(throws: AppleTalkIOError.self) {
            _ = try await AppleTalkAddressAcquirer.acquire(
                interface: "cable", io: second, probeCount: 3, probeIntervalSeconds: 0.05, maxCandidateAttempts: 2,
                networkRange: 100...100, isAddressAvailable: { _, node in node == taken.node }
            )
        }
        let config = RouterPortConfig(
            id: "port", kind: .etherTalk, interface: "port", seedMode: .seed,
            networkRange: AppleTalkNetworkRange(start: 100, end: 100), zones: ["Zone"], preferredNode: taken.node
        )
        let port = EtherTalkRouterPort(
            config: config, device: cable.attach(), mac: Self.computer, probeCount: 2, probeInterval: .milliseconds(50)
        )
        let router = AppleTalkRouter(config: AppleTalkRouterConfig(ports: [config]), ports: [port])
        try await router.start()
        #expect(await port.currentAddress().node != taken.node)
        await router.stop()
        first.close()
    }

    @Test("A router without a chosen node starts with a random one")
    func randomNode() async throws {
        // Two that start together on one computer would send the same probes, and not notice each other.
        var nodes: Set<UInt8> = []
        for _ in 0..<8 {
            let cable = VirtualEthernet()
            defer { cable.closeAll() }
            let port = EtherTalkRouterPort(
                config: RouterPortConfig(id: "port", kind: .etherTalk, interface: "port", seedMode: .softSeed),
                device: cable.attach(), mac: Self.computer, probeCount: 1, probeInterval: .milliseconds(1)
            )
            nodes.insert(try await port.open(
                onPacket: { _ in }, onExteriorEvent: { _ in }, exportRoutesAndZones: { ([], [:]) }
            ).node)
            await port.close()
        }
        #expect(nodes.count > 1)
        #expect(nodes.allSatisfy { (1...253).contains($0) })
    }

    @Test("Two routers joined by LocalTalk learn all of each other's networks and zones")
    func localTalkBetweenRouters() async throws {
        let bus = LToUDPPacketBus()
        func localTalk(_ sender: UInt32, node: UInt8) -> (config: RouterPortConfig, port: any RouterPort) {
            let config = RouterPortConfig(
                id: "localtalk", kind: .ltoUDP, interface: "localtalk", seedMode: .seed,
                networkRange: AppleTalkNetworkRange(start: 200, end: 200), zones: ["Workshop"], preferredNode: node
            )
            return (config, LToUDPRouterPort(config: config, bus: bus, senderID: sender))
        }
        func mac(_ last: UInt8) -> [UInt8] { [0x02, 0, 0, 0, 2, last] }
        func router(_ ports: [(config: RouterPortConfig, port: any RouterPort)]) -> AppleTalkRouter {
            AppleTalkRouter(config: AppleTalkRouterConfig(ports: ports.map(\.config)), ports: ports.map(\.port))
        }
        let a = router([
            localTalk(1, node: 130),
            Self.ethernet("a1", 100...105, ["Studio"], on: VirtualEthernet(), mac: mac(1)),
            Self.ethernet("a2", 400...400, ["Art", "Music"], on: VirtualEthernet(), mac: mac(2)),
        ])
        let b = router([
            localTalk(2, node: 140), Self.ethernet("b1", 110...115, ["Far"], on: VirtualEthernet(), mac: mac(3)),
        ])
        try await a.start()
        try await b.start()
        func ranges(_ router: AppleTalkRouter) async -> [AppleTalkNetworkRange] {
            await router.snapshot().routes.map(\.networkRange).sorted { $0.start < $1.start }
        }
        let all = [(100, 105), (110, 115), (200, 200), (400, 400)].map {
            AppleTalkNetworkRange(start: UInt16($0.0), end: UInt16($0.1))
        }
        let end = ContinuousClock.now + .seconds(30)
        var zones: [Set<String>] = []
        while ContinuousClock.now < end {
            await a.broadcastRTMPNow()
            await b.broadcastRTMPNow()
            try await Task.sleep(for: .milliseconds(200))
            zones = await [Set(a.snapshot().zones.map(\.zoneName)), Set(b.snapshot().zones.map(\.zoneName))]
            if await ranges(a) == all, await ranges(b) == all, zones.allSatisfy({ $0.count == 5 }) { break }
        }
        #expect(await ranges(a) == all)
        #expect(await ranges(b) == all)
        #expect(zones == [Set](repeating: ["Studio", "Art", "Music", "Far", "Workshop"], count: 2))
        await a.stop()
        await b.stop()
    }
}
