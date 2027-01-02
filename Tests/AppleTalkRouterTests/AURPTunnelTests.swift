// AURPTunnelTests.swift
// AppleTalkRouterTests
//
// AURP peers of one router beside each other, and peers that can't be reached at first or that move.

import Foundation
import Testing
import TestSupport
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif
@testable import AppleTalkCore
@testable import AppleTalkRouter

/// A cable with one Mac, 100.5, that answers echo requests.
private actor CableWithMac: RouterPort {
    nonisolated let id = "cable"
    nonisolated let config: RouterPortConfig
    nonisolated var isExtended: Bool { true }
    nonisolated var supportsMulticast: Bool { false }
    private var onPacket: (@Sendable (IncomingRouterPacket) -> Void)?

    init(networks: ClosedRange<UInt16> = 100...100) {
        config = RouterPortConfig(
            id: "cable", kind: .etherTalk, interface: "cable", seedMode: .seed,
            networkRange: AppleTalkNetworkRange(start: networks.lowerBound, end: networks.upperBound), zones: ["Lab"]
        )
    }

    func open(
        onPacket: @escaping @Sendable (IncomingRouterPacket) -> Void,
        onExteriorEvent: @escaping @Sendable (ExteriorPortRoutingEvent) async -> Void,
        exportRoutesAndZones: @escaping @Sendable () async -> (routes: [AURPRouteTuple], zones: [UInt16: [String]])
    ) async throws -> AppleTalkAddress {
        self.onPacket = onPacket
        return await currentAddress()
    }
    func updateAddress(network: UInt16, node: UInt8) async throws {}
    func currentAddress() async -> AppleTalkAddress {
        AppleTalkAddress(network: config.networkRange!.start, node: 1, socket: 0)
    }
    func sendDDP(_ datagram: DDPDatagram, target: RouterPortDeliveryTarget) async throws {
        guard datagram.protocolType == 4, datagram.destination.node == 5, datagram.payload.first == 1 else { return }
        onPacket?(IncomingRouterPacket(portID: id, datagram: DDPDatagram(
            source: datagram.destination, destination: datagram.source, protocolType: 4,
            payload: Data([2]) + datagram.payload.dropFirst()
        )))
    }
    func close() async {}
}

/// A link that can't be opened until ``repair()``, and whose peer can move to another loopback link.
private final class WeakLink: AURPWireLink, @unchecked Sendable {
    struct Unreachable: LocalizedError { var errorDescription: String? { "no such host" } }

    let looksUpPeer = true
    private let lock = NSLock()
    private var isBroken: Bool
    private var link: AURPLoopbackWireLink
    private var next: AURPLoopbackWireLink?
    private var onPacket: (@Sendable (Data) -> Void)?

    init(_ link: AURPLoopbackWireLink, thenAt next: AURPLoopbackWireLink? = nil, isBroken: Bool = false) {
        self.link = link
        self.next = next
        self.isBroken = isBroken
    }

    func repair() { lock.withLock { isBroken = false } }

    func open(
        onPacket: @escaping @Sendable (Data) -> Void
    ) async throws -> (localDI: AURPDomainIdentifier, peerDI: AURPDomainIdentifier) {
        let link = try lock.withLock {
            if isBroken { throw Unreachable() }
            self.onPacket = onPacket
            return self.link
        }
        return try await link.open(onPacket: onPacket)
    }
    func send(_ data: Data) async throws { try await lock.withLock { link }.send(data) }
    func close() async { await lock.withLock { link }.close() }
    func lookUpPeerAgain() async -> AURPDomainIdentifier? {
        guard let (link, onPacket) = lock.withLock({ () -> (AURPLoopbackWireLink, @Sendable (Data) -> Void)? in
            guard let next, let onPacket else { return nil }
            link = next
            self.next = nil
            return (next, onPacket)
        }) else { return nil }
        return try? await link.open(onPacket: onPacket).peerDI
    }
}

private func tunnel(_ id: String, to interface: String = "10.0.0.9:387", localPort: UInt16 = 387) -> RouterPortConfig {
    RouterPortConfig(id: id, kind: .aurp, interface: interface, seedMode: .nonSeed, localPort: localPort)
}

private func running(_ ports: [any RouterPort]) async throws -> AppleTalkRouter {
    let router = AppleTalkRouter(config: AppleTalkRouterConfig(ports: ports.map(\.config)), ports: ports)
    try await router.start()
    return router
}

private func problem(of id: String, in router: AppleTalkRouter) async -> String? {
    await router.snapshot().ports.first { $0.id == id }?.problem
}

@Suite("AURP tunnels", .timeLimit(.minutes(3)))
struct AURPTunnelTests {
    /// Asks the Mac on the cable until its answer comes. Returns everything that came.
    private func echo(_ service: AURPTunnelService, tag: UInt8) async throws -> [UInt8] {
        for _ in 0..<60 {
            try await service.sendDDP(
                destination: AppleTalkAddress(network: 100, node: 5, socket: 4), sourceSocket: 0x40,
                protocolType: 4, payload: Data([1, tag])
            )
            let end = ContinuousClock.now + .seconds(1)
            while ContinuousClock.now < end {
                if let answer = try await service.readDDP(), answer.protocolType == 4 { return [UInt8](answer.payload) }
            }
        }
        return []
    }

    @Test("Two programs behind one router each get their own answers")
    func twoClients() async throws {
        let (routerA, a) = AURPLoopbackWireLink.makePair()
        let (routerB, b) = AURPLoopbackWireLink.makePair()
        let router = try await running([
            CableWithMac(), AURPRouterPort(config: tunnel("a"), link: routerA),
            AURPRouterPort(config: tunnel("b"), link: routerB),
        ])
        let first = AURPTunnelService(peerHost: "10.0.0.9", handshakeTimeout: .seconds(60), link: a)
        let second = AURPTunnelService(peerHost: "10.0.0.9", handshakeTimeout: .seconds(60), link: b)
        try await first.open(interface: "aurp://10.0.0.9", promiscuous: true)
        try await second.open(interface: "aurp://10.0.0.9", promiscuous: true)
        #expect(await first.acquiredLocalAddress() != second.acquiredLocalAddress())
        #expect(try await echo(first, tag: 0xA1) == [2, 0xA1])
        #expect(try await echo(second, tag: 0xB1) == [2, 0xB1])
        #expect(try await echo(first, tag: 0xA2) == [2, 0xA2])
        await first.close()
        await second.close()
        await router.stop()
    }

    @Test("A tunnel takes another network number if the peer has the first one")
    func takenNumber() async throws {
        let (far, near) = AURPLoopbackWireLink.makePair()
        let taken: ClosedRange<UInt16> = 0x8000...0xF000
        let router = try await running([CableWithMac(networks: taken), AURPRouterPort(config: tunnel("t"), link: far)])
        let service = AURPTunnelService(peerHost: "10.0.0.9", handshakeTimeout: .seconds(60), link: near)
        try await service.open(interface: "aurp://10.0.0.9", promiscuous: true)
        let network = try #require(await service.acquiredLocalAddress()).network
        #expect(!taken.contains(network))
        #expect(await eventually(within: .seconds(60)) {
            await router.snapshot().routes.map(\.networkRange.start).sorted() == [0x8000, network]
        })
        await service.close()
        await router.stop()
    }

    @Test("The same network from another peer replaces a route only if it is nearer")
    func equalRoutes() {
        var table = RoutingTable()
        let range = AppleTalkNetworkRange(start: 5, end: 5)
        _ = table.upsertExteriorRoute(range: range, distance: 2, portID: "a", isExtended: true)
        _ = table.upsertExteriorRoute(range: range, distance: 2, portID: "b", isExtended: true)
        #expect(table.entry(forExactRange: range)?.portID == "a")
        _ = table.upsertExteriorRoute(range: range, distance: 1, portID: "b", isExtended: true)
        #expect(table.entry(forExactRange: range)?.portID == "b")
    }

    @Test("A tunnel that can't be opened doesn't stop the router, and connects later")
    func unreachablePeer() async throws {
        let (far, near) = AURPLoopbackWireLink.makePair()
        let link = WeakLink(near, isBroken: true)
        let router = try await running([
            CableWithMac(), AURPRouterPort(config: tunnel("t"), link: link, retryInterval: .milliseconds(50)),
        ])
        #expect(await router.snapshot().routes.map(\.portID) == ["cable"])
        #expect(await eventually(within: .seconds(60)) { await problem(of: "t", in: router) == "no such host" })

        link.repair()
        let service = AURPTunnelService(peerHost: "10.0.0.1", handshakeTimeout: .seconds(60), link: far)
        try await service.open(interface: "aurp://10.0.0.1", promiscuous: true)
        // The port answers its peer as soon as its link is open, which can be before the router hears about that.
        #expect(await eventually(within: .seconds(60)) { await problem(of: "t", in: router) == nil })
        #expect(try await echo(service, tag: 1) == [2, 1])
        await service.close()
        await router.stop()
    }

    @Test("A router port follows its peer to another address")
    func movedPeer() async throws {
        let (_, old) = AURPLoopbackWireLink.makePair()
        let (far, new) = AURPLoopbackWireLink.makePair()
        let router = try await running([
            CableWithMac(),
            AURPRouterPort(
                config: tunnel("t"), link: WeakLink(old, thenAt: new), handshakeTimeout: .milliseconds(200),
                retryInterval: .milliseconds(300)
            ),
        ])
        let service = AURPTunnelService(peerHost: "10.0.0.1", handshakeTimeout: .seconds(60), link: far)
        try await service.open(interface: "aurp://10.0.0.1", promiscuous: true)
        #expect(await eventually(within: .seconds(60)) { await router.snapshot().routes.count == 2 })
        await service.close()
        await router.stop()
    }

    @Test("A program's tunnel follows its router to another address")
    func movedRouter() async throws {
        let (oldFar, old) = AURPLoopbackWireLink.makePair()
        let (newFar, new) = AURPLoopbackWireLink.makePair()
        let oldPort = AURPRouterPort(config: tunnel("t"), link: oldFar)
        let before = try await running([CableWithMac(), oldPort])
        let service = AURPTunnelService(
            peerHost: "10.0.0.1", handshakeTimeout: .seconds(60), peerLookupInterval: .milliseconds(100),
            link: WeakLink(old, thenAt: new)
        )
        try await service.open(interface: "aurp://10.0.0.1", promiscuous: true)
        // A router that stops says goodbye, which ends the connection at once.
        await before.stop()
        let after = try await running([CableWithMac(), AURPRouterPort(config: tunnel("t"), link: newFar)])
        #expect(try await echo(service, tag: 7) == [2, 7])
        await service.close()
        await after.stop()
    }

    @Test("A port that only listens says when another program has its UDP port, and opens when it is free")
    func takenUDPPort() async throws {
        #if canImport(Glibc)
        let other = socket(AF_INET, Int32(SOCK_DGRAM.rawValue), 0)
        #else
        let other = socket(AF_INET, SOCK_DGRAM, 0)
        #endif
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let isBound = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(other, $0, length) == 0 && getsockname(other, $0, &length) == 0
            }
        }
        try #require(isBound)
        let config = tunnel("t", to: "listen", localPort: UInt16(bigEndian: address.sin_port))
        let router = try await running([CableWithMac(), AURPRouterPort(config: config, retryInterval: .milliseconds(50))])
        #expect(await problem(of: "t", in: router)?.contains("in use") == true)
        close(other)
        #expect(await eventually(within: .seconds(60)) { await problem(of: "t", in: router) == nil })
        await router.stop()
    }
}
