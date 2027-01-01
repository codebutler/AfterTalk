// ChangingNetworkTests.swift
// AppleTalkCoreTests
//
// Links and servers that were started before the network was: a router that comes up later, a
// network number that changes, and interfaces that appear while a multicast socket is open.

import Foundation
import Synchronization
import Testing
import TestSupport
@testable import AppleTalkCore

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

@Suite("Networks that change while a server runs", .timeLimit(.minutes(1)))
struct ChangingNetworkTests {
    /// An Ethernet with one host on it. A router can be plugged in: it answers GetNetInfo and, for other
    /// cables, forwards name lookups.
    private final class Cable: Sendable {
        private let sent = Mutex<[Data]>([])
        private let router = Mutex<(zone: String, range: AppleTalkNetworkRange)?>(nil)
        private let device = Mutex<QueuedFrameDevice?>(nil)
        static let mac = MacAddress(bytes: [2, 0, 0, 0, 0, 9])

        func makeHost() -> AppleTalkSocketHost { AppleTalkSocketHost(io: makeTransport(), interface: "fake") }

        func makeTransport() -> LocalAppleTalkService {
            let device = QueuedFrameDevice { [self] frame in
                sent.withLock { $0.append(frame) }
                answerGetNetInfo(frame)
            }
            self.device.withLock { $0 = device }
            return LocalAppleTalkService(device: device, mac: [2, 0, 0, 0, 0, 1])
        }

        private static func ddp(_ frame: Data) -> DDPDatagram? {
            guard let parsed = EtherTalkFramer.parse(frame), parsed.isAppleTalk else { return nil }
            return DDPHelper.parse(parsed.payload, lapType: 2)
        }

        private func answerGetNetInfo(_ frame: Data) {
            guard let router = router.withLock({ $0 }), let request = Self.ddp(frame),
                  request.protocolType == ZIPConstants.ddpProtocolType, request.payload.first == 5 else { return }
            deliver(type: ZIPConstants.ddpProtocolType, to: request.source, ZIPBuilder.getNetInfoReply(
                flags: ZIPConstants.flagZoneInvalid | ZIPConstants.flagOnlyOneZone,
                networkRange: router.range, requestedZoneName: "",
                multicastAddress: [9, 0, 7, 0, 0, 1], defaultZoneName: router.zone
            ))
        }

        func deliver(type: UInt8, to destination: AppleTalkAddress, _ payload: Data) {
            let datagram = DDPHelper.buildLongHeader(
                destination: destination, source: AppleTalkAddress(network: routerNetwork, node: 1, socket: 6),
                protocolType: type, payload: payload
            )
            device.withLock { $0 }?.deliver(EtherTalkFramer.buildAppleTalkFrame(
                destination: MacAddress(bytes: [9, 0, 7, 0xFF, 0xFF, 0xFF]), source: Self.mac, payload: datagram
            ))
        }

        /// Takes the place of an earlier one.
        func plugInRouter(zone: String, networks: ClosedRange<UInt16> = 100...110) {
            router.withLock { $0 = (zone, AppleTalkNetworkRange(start: networks.lowerBound, end: networks.upperBound)) }
        }
        private var routerNetwork: UInt16 { router.withLock { $0?.range.start ?? 100 } }

        /// What the router sends every ten seconds.
        func routerSendsRTMP() {
            guard let range = router.withLock({ $0?.range }) else { return }
            deliver(
                type: RTMPConstants.dataProtocolType, to: AppleTalkAddress(network: 0, node: 0xFF, socket: 1),
                RTMPBuilder.extendedResponsePacket(routerNet: range.start, routerNode: 1, rangeStart: range.start, rangeEnd: range.end)
            )
        }

        /// The addresses that answered a lookup which the router passed on for a Mac's Chooser.
        func lookUp(zone: String) async throws -> [AppleTalkAddress] {
            let before = sent.withLock { $0.count }
            deliver(type: DDPConstants.protocolNBP, to: AppleTalkAddress(network: 0, node: 0xFF, socket: 2), NBPBuilder.lookupPacket(
                object: "=", type: "AFPServer", zone: zone, id: 7, address: AppleTalkAddress(network: routerNetwork, node: 1, socket: 130)
            ))
            try await Task.sleep(for: .milliseconds(50))
            return sent.withLock { $0.dropFirst(before) }.compactMap { Self.ddp($0) }
                .filter { $0.protocolType == DDPConstants.protocolNBP }
                .flatMap { NBPParser.parseLookupReply($0.payload) }.map { AppleTalkAddress(network: $0.network, node: $0.node, socket: $0.socket) }
        }
    }

    @Test("A server that started before the router answers lookups for the router's zone")
    func zoneOfLaterRouter() async throws {
        let cable = Cable()
        let host = cable.makeHost()
        try await host.start()
        try host.openSocket(200).registerNBPName(object: "Files", type: "AFPServer", zone: "*")
        #expect(try await cable.lookUp(zone: "Ether").isEmpty)

        cable.plugInRouter(zone: "Ether")
        var answers: [AppleTalkAddress] = []
        for _ in 0..<40 where answers.isEmpty {
            cable.routerSendsRTMP()
            answers = try await cable.lookUp(zone: "Ether")
        }
        #expect(!answers.isEmpty)
        #expect(try await cable.lookUp(zone: "Elsewhere").isEmpty)
        await host.stop()
    }

    @Test("A server moves into the network range of a later router, but not while it is in use")
    func addressForLaterRouter() async throws {
        let cable = Cable()
        let host = cable.makeHost()
        host.moveProbeInterval = 0.001
        host.quietTimeBeforeMove = .seconds(3600)
        try await host.start()
        let socket = try host.openSocket(200)
        try socket.registerNBPName(object: "Files", type: "AFPServer", zone: "*")
        let first = try #require(host.address)
        #expect(first.network >= 0xFF00)

        cable.deliver(type: 3, to: AppleTalkAddress(network: first.network, node: first.node, socket: 200), Data([1]))
        #expect(try await socket.readDDP()?.payload == Data([1]))
        cable.plugInRouter(zone: "Ether")
        for _ in 0..<10 {
            cable.routerSendsRTMP()
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(host.address?.network == first.network)

        host.quietTimeBeforeMove = .zero
        #expect(await eventually {
            cable.routerSendsRTMP()
            return (100...110).contains(host.address?.network ?? 0)
        })
        #expect(socket.boundAddress.network == host.address?.network)
        #expect(try await cable.lookUp(zone: "Ether").map(\.network) == [host.address?.network])
        await host.stop()
    }

    @Test("A server that nobody used yet moves as soon as the router is there")
    func idleServerMoves() async throws {
        let cable = Cable()
        let host = cable.makeHost()
        host.moveProbeInterval = 0.001
        try await host.start()
        cable.plugInRouter(zone: "Ether")
        #expect(await eventually {
            cable.routerSendsRTMP()
            return (100...110).contains(host.address?.network ?? 0)
        })
        await host.stop()
    }

    @Test("A server follows a router that takes the place of another one", arguments: [200...210, 100...110] as [ClosedRange<UInt16>])
    func replacedRouter(networks: ClosedRange<UInt16>) async throws {
        let cable = Cable()
        cable.plugInRouter(zone: "Old")
        let host = cable.makeHost()
        host.moveProbeInterval = 0.001
        host.quietTimeBeforeMove = .zero
        host.routerLifetime = .milliseconds(200)
        try await host.start()
        let socket = try host.openSocket(200)
        try socket.registerNBPName(object: "Files", type: "AFPServer", zone: "*")
        #expect((100...110).contains(host.address?.network ?? 0))
        #expect(await eventually { (try? await cable.lookUp(zone: "Old"))?.isEmpty == false })

        // The old one has to be silent for a while.
        try await Task.sleep(for: .milliseconds(400))
        cable.plugInRouter(zone: "New", networks: networks)
        #expect(await eventually(within: .seconds(40)) {
            cable.routerSendsRTMP()
            let answers = try? await cable.lookUp(zone: "New")
            return networks.contains(host.address?.network ?? 0) && answers?.isEmpty == false
        })
        #expect(socket.boundAddress.network == host.address?.network)
        #expect(try await cable.lookUp(zone: "Old").isEmpty)
        await host.stop()
    }

    @Test("A router that disagrees with the one on the cable is ignored")
    func disagreeingRouter() async throws {
        let cable = Cable()
        cable.plugInRouter(zone: "Ether")
        let host = cable.makeHost()
        host.moveProbeInterval = 0.001
        host.quietTimeBeforeMove = .zero
        try await host.start()
        try host.openSocket(200).registerNBPName(object: "Files", type: "AFPServer", zone: "*")
        let address = host.address
        cable.plugInRouter(zone: "Wrong", networks: 200...210)
        for _ in 0..<10 {
            cable.routerSendsRTMP()
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(host.address == address)
        #expect(try await cable.lookUp(zone: "Wrong").isEmpty)
        await host.stop()
    }

    @Test("Looking for other ways to the same network does not keep a server from moving")
    func comparedNetworkMoves() async throws {
        let cable = Cable()
        let network = AppleTalkNetwork(interface: "fake0", io: cable.makeTransport())
        let host = try #require(network.sharedHost)
        host.moveProbeInterval = 0.001
        try await network.start(mark: NBPName(object: "1", type: "Mark", zone: "*"))
        cable.plugInRouter(zone: "Ether")
        // The router answers this one.
        _ = await network.networksInReach()
        #expect(await eventually {
            cable.routerSendsRTMP()
            return (100...110).contains(network.address?.network ?? 0)
        })
        await network.stop()
    }

    @Test("A LocalTalk station follows a router that gives the network another number")
    func renumberedLocalTalk() {
        var station = LocalTalkStation()
        station.claim(node: 33)
        for number: UInt16 in [100, 0, 200] {
            _ = station.receive(LLAPFrame.fromDDP(
                destination: AppleTalkAddress(network: 0, node: 0xFF, socket: RTMPConstants.socket),
                source: AppleTalkAddress(network: number, node: 254, socket: RTMPConstants.socket),
                nextHopNode: 0xFF, protocolType: RTMPConstants.dataProtocolType,
                payload: Data([UInt8(number >> 8), UInt8(number & 0xFF), 8, 254, 0, 0, RTMPConstants.version])
            ))
            #expect(station.address?.network == (number == 0 ? 100 : number))
        }
    }

    // MARK: - Multicast sockets

    /// The interfaces that a socket is told of, starting with none.
    private final class Interfaces: Sendable {
        private let up = Mutex<Set<UInt32>>([])
        func now() -> Set<UInt32> { up.withLock { $0 } }
        func plugInLoopback() {
            let loopback = MulticastInterfaces.active().filter(\.isLoopback).map(\.index)
            up.withLock { $0 = Set(loopback) }
        }
        func unplug() { up.withLock { $0 = [] } }
    }

    private final class Received: Sendable {
        private let packets = Mutex<[Data]>([])
        func append(_ packet: Data) { packets.withLock { $0.append(packet) } }
        func contains(_ packet: Data) -> Bool { packets.withLock { $0.contains(packet) } }
    }

    @Test("LToUDP hears a network that comes up after it was opened, and leaves one that goes down")
    func lateInterfaceLToUDP() async throws {
        let interfaces = Interfaces(), received = Received()
        let socket = LToUDPMulticastSocket(wantedInterfaces: { _ in interfaces.now() })
        try socket.open(group: "239.192.76.99", port: 19_541) { received.append($0) }
        let sender = LToUDPMulticastSocket(wantedInterfaces: { _ in [] })
        try sender.open(group: "239.192.76.99", port: 19_541) { _ in }
        defer { socket.close(); sender.close() }

        try? sender.send(Data([1]))
        try await Task.sleep(for: .milliseconds(100))
        #expect(!received.contains(Data([1])))

        interfaces.plugInLoopback()
        socket.refreshInterfaces()
        #expect(await eventually {
            try? sender.send(Data([2]))
            return received.contains(Data([2]))
        })

        interfaces.unplug()
        socket.refreshInterfaces()
        try await Task.sleep(for: .milliseconds(50))
        try? sender.send(Data([3]))
        try await Task.sleep(for: .milliseconds(100))
        #expect(!received.contains(Data([3])))
    }

    @Test("SLP joins its groups on a network that comes up later")
    func lateInterfaceSLP() async throws {
        let interfaces = Interfaces(), received = Received()
        let socket = SLPServiceAgentSocket(wantedInterfaces: { interfaces.now() })
        try socket.open(port: 19_542, multicastGroups: ["239.192.76.98"]) { received.append($0.data) }
        let sender = LToUDPMulticastSocket(wantedInterfaces: { _ in [] })
        try sender.open(group: "239.192.76.98", port: 19_542) { _ in }
        defer { socket.closeSocket(); sender.close() }

        interfaces.plugInLoopback()
        socket.refreshInterfaces()
        #expect(await eventually {
            try? sender.send(Data([2]))
            return received.contains(Data([2]))
        })
        // A group that a new service needs is joined on the same interfaces.
        try socket.syncMulticastGroups(["239.192.76.97"])
        try? sender.send(Data([3]))
        try await Task.sleep(for: .milliseconds(100))
        #expect(!received.contains(Data([3])))
    }

    @Test("A service on every address is offered at the address that suits the asker")
    func serviceOnEveryAddress() async throws {
        let bus = SLPPacketBus()
        let agent = SLPServiceAgent(localAddresses: ["10.0.0.9", "10.0.1.9"], bus: bus)
        await agent.registerOnEveryAddress { .afpOverTCP(name: "Files", host: $0, port: 548) }
        try await agent.start()
        let servers = try await SLPUserAgent(targetPort: SLPConstants.port, bus: bus)
            .discoverAFPServers(versions: [.v2], timeout: .milliseconds(300), retries: 1)
        #expect(!servers.isEmpty)
        #expect(servers.allSatisfy { ["10.0.0.9", "10.0.1.9"].contains($0.host) && $0.name == "Files" })
        await agent.stop()
    }
}
