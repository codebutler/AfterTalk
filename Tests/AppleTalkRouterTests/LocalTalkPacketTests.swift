// LocalTalkPacketTests.swift
// AppleTalkRouterTests
//
// The same packets through LToUDP and TashTalk: what a station puts on the link, and what it makes
// of what it hears there (*Inside AppleTalk, 2nd Ed.*, Ch. 1 and Ch. 4).

import AppleTalkCore
import Foundation
import Testing
import TestSupport
@testable import AppleTalkRouter

private typealias LocalTalkService = AppleTalkSelfAddressingIO & AppleTalkRouterConfigurable

@Suite("LocalTalk packets over LToUDP and TashTalk")
struct LocalTalkPacketTests {
    enum Medium: String, CaseIterable, Sendable {
        case ltoudp, tashTalk
    }

    /// Collects what a station delivers or sends.
    private final class Log<Entry: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [Entry] = []
        func append(_ entry: Entry) { lock.withLock { stored.append(entry) } }
        var entries: [Entry] { lock.withLock { stored } }
    }

    /// A link with another station on it, which hears everything and can send anything.
    private final class Link: Sendable {
        let medium: Medium
        let udp = LToUDPPacketBus()
        let serial = VirtualTashTalkBus()
        /// The frames other stations sent, in order.
        let heard = Log<LLAPFrame>()
        private let tap: TashTalkSerialLink

        init(_ medium: Medium) async throws {
            self.medium = medium
            tap = TashTalkSerialLink(
                name: "tap", configuration: .tashTalk, hotplugPolicy: .disabled,
                serialStream: serial.attachPort(name: "tap"), streamFactory: nil
            )
            let heard = self.heard
            switch medium {
            case .ltoudp:
                let stream = await udp.subscribe().stream
                Task {
                    for await raw in stream {
                        guard let packet = LToUDPPacket.decode(raw), packet.senderID != 0xABCD else { continue }
                        heard.append(LLAPFrame(
                            destinationNode: packet.destinationNode, sourceNode: packet.sourceNode,
                            lapType: packet.lapType, payload: packet.payload
                        ))
                    }
                }
            case .tashTalk:
                try await tap.open(device: "/virtual") { heard.append($0) }
            }
        }

        func close() async { await tap.close() }

        func inject(_ frame: LLAPFrame) async throws {
            switch medium {
            case .ltoudp:
                await udp.broadcast(LToUDPPacket(
                    senderID: 0xABCD, destinationNode: frame.destinationNode, sourceNode: frame.sourceNode,
                    lapType: frame.lapType, payload: frame.payload
                ).encode())
            case .tashTalk:
                try await tap.transmit(frame)
            }
        }

        /// A service on node 33.
        func openService(
            preferShortDDP: Bool = true, interface: String? = nil, router: AppleTalkRouterInfo? = nil
        ) async throws -> any LocalTalkService {
            let service: any LocalTalkService
            switch medium {
            case .ltoudp:
                service = LToUDPService(
                    preferredNode: 33, probeCount: 2, probeInterval: .milliseconds(5),
                    preferShortDDP: preferShortDDP, bus: udp
                )
            case .tashTalk:
                service = TashTalkService(
                    preferredNode: 33, probeCount: 2, probeInterval: .milliseconds(5),
                    preferShortDDP: preferShortDDP, serialStream: serial.attachPort()
                )
            }
            if let router { await service.setRouter(router) }
            try await service.open(interface: interface ?? (medium == .ltoudp ? "ltoudp" : "tashtalk:///virtual"), promiscuous: true)
            #expect(await service.acquiredLocalAddress()?.node == 33)
            return service
        }

        /// A router port on node 150 of network 300.
        func openPort(onPacket: @escaping @Sendable (IncomingRouterPacket) -> Void = { _ in }) async throws -> any RouterPort {
            let config = RouterPortConfig(
                id: UUID().uuidString, kind: medium == .ltoudp ? .ltoUDP : .tashTalk,
                interface: medium == .ltoudp ? "ltoudp" : "tashtalk:///virtual",
                seedMode: .seed, networkRange: AppleTalkNetworkRange(start: 300, end: 300), zones: ["Z"],
                preferredNode: 150
            )
            let port: any RouterPort = medium == .ltoudp
                ? LToUDPRouterPort(config: config, bus: udp, probeCount: 2, probeInterval: .milliseconds(5))
                : TashTalkRouterPort(
                    config: config, serialStream: serial.attachPort(), probeCount: 2, probeInterval: .milliseconds(5)
                )
            _ = try await port.open(onPacket: onPacket, onExteriorEvent: { _ in }, exportRoutesAndZones: { ([], [:]) })
            return port
        }

        /// The data frames sent so far whose DDP payload is one of `payloads`.
        func frames(carrying payloads: [Data]) -> [LLAPFrame] {
            heard.entries.filter { frame in
                frame.toDDPDatagram().map { payloads.contains($0.payload) } ?? false
            }
        }
    }

    /// RTMP Data from a router on node 254 of network 100 (*Inside AppleTalk, 2nd Ed.*, Ch. 5 p. 5-20).
    private static let routerData = LLAPFrame.fromDDP(
        destination: AppleTalkAddress(network: 0, node: 0xFF, socket: RTMPConstants.socket),
        source: AppleTalkAddress(network: 100, node: 254, socket: RTMPConstants.socket),
        nextHopNode: 0xFF, protocolType: RTMPConstants.dataProtocolType,
        payload: Data([0, 100, 8, 254, 0, 0, RTMPConstants.version])
    )

    // MARK: - Sending

    struct Sent: Sendable, CustomTestStringConvertible {
        let what: String
        /// Whether the station has heard a router, on network 100.
        var router = false
        let network: UInt16
        let node: UInt8
        var type = DDPConstants.protocolATP
        var prefersShort = true
        let hop: UInt8
        let isShort: Bool
        var testDescription: String { what }
    }

    static let sent: [Sent] = [
        Sent(what: "unicast without a router", network: 0, node: 55, hop: 55, isShort: true),
        Sent(what: "broadcast without a router", network: 0, node: 255, hop: 255, isShort: true),
        Sent(what: "unicast, short headers not wanted", network: 0, node: 55, prefersShort: false, hop: 55, isShort: false),
        // ImageWriter cards answer short NBP lookups wrongly (tashrouter PR #2).
        Sent(what: "name lookup", network: 0, node: 255, type: DDPConstants.protocolNBP, hop: 255, isShort: false),
        Sent(what: "other network, no router to send it to", network: 200, node: 55, hop: 55, isShort: false),
        Sent(what: "this network by number", router: true, network: 100, node: 55, hop: 55, isShort: false),
        Sent(what: "this network by zero", router: true, network: 0, node: 55, hop: 55, isShort: false),
        Sent(what: "startup range", router: true, network: 0xFF01, node: 55, hop: 55, isShort: false),
        Sent(what: "broadcast on this network", router: true, network: 100, node: 255, hop: 255, isShort: false),
        Sent(what: "other network", router: true, network: 200, node: 55, hop: 254, isShort: false),
        Sent(what: "broadcast on another network", router: true, network: 200, node: 255, hop: 254, isShort: false),
    ]

    @Test("What a service sends", arguments: Medium.allCases, sent)
    func sends(_ medium: Medium, _ packet: Sent) async throws {
        let link = try await Link(medium)
        let service = try await link.openService(preferShortDDP: packet.prefersShort)
        if packet.router {
            try await link.inject(Self.routerData)
            #expect(await eventually { await service.acquiredLocalAddress()?.network == 100 })
        }
        let payloads = [Data([0x40, 1, 0, 1, 7]), Data([0x40, 1, 0, 2, 7, 8]), Data([0x40, 1, 0, 3])]
        let destination = AppleTalkAddress(network: packet.network, node: packet.node, socket: 9)
        try await service.sendDDP(destination: destination, sourceSocket: 130, protocolType: packet.type, payload: payloads[0])
        try await service.sendDDPBatch(
            destination: destination, sourceSocket: 130, protocolType: packet.type, payloads: Array(payloads[1...])
        )

        #expect(await eventually { link.frames(carrying: payloads).count == 3 })
        let own: UInt16 = packet.router ? 100 : 0
        for (frame, payload) in zip(link.frames(carrying: payloads), payloads) {
            #expect(frame.destinationNode == packet.hop)
            #expect(frame.sourceNode == 33)
            #expect(frame.lapType == (packet.isShort ? LToUDPConstants.lapDDPShort : LToUDPConstants.lapDDPLong))
            #expect(frame.toDDPDatagram() == DDPDatagram(
                source: AppleTalkAddress(network: own, node: 33, socket: 130), destination: destination,
                protocolType: packet.type, payload: payload, isShortHeader: packet.isShort
            ))
        }
        await service.close()
        await link.close()
    }

    @Test("The largest DDP packet fits; TashTalk refuses a larger one", arguments: Medium.allCases)
    func largest(_ medium: Medium) async throws {
        let link = try await Link(medium)
        let service = try await link.openService(preferShortDDP: false)
        // 586 bytes of data (*Inside AppleTalk, 2nd Ed.*, Ch. 4 p. 4-14).
        let largest = Data(repeating: 1, count: 586)
        let destination = AppleTalkAddress(network: 0, node: 55, socket: 9)
        try await service.sendDDP(destination: destination, sourceSocket: 130, protocolType: 3, payload: largest)
        #expect(await eventually { link.frames(carrying: [largest]).count == 1 })
        if medium == .tashTalk {
            await #expect(throws: TashTalkWireError.self) {
                try await service.sendDDP(
                    destination: destination, sourceSocket: 130, protocolType: 3, payload: Data(repeating: 1, count: 588)
                )
            }
        }
        await service.close()
        await link.close()
    }

    // MARK: - Receiving

    struct Received: Sendable, CustomTestStringConvertible {
        let what: String
        var isShort = false
        /// Nodes in the LLAP header.
        var lapDestination: UInt8 = 33
        var lapSource: UInt8 = 41
        var lapType: UInt8?
        /// Nodes in a long DDP header.
        var destination: UInt8 = 33
        var source: UInt8 = 41
        let isDelivered: Bool
        var testDescription: String { what }

        func frame(_ payload: Data) -> LLAPFrame {
            let from = AppleTalkAddress(network: 300, node: source, socket: 130)
            let to = AppleTalkAddress(network: 300, node: destination, socket: 9)
            let ddp = isShort
                ? DDPHelper.buildShortHeader(destination: to, source: from, protocolType: 3, payload: payload)
                : DDPHelper.buildLongHeader(destination: to, source: from, protocolType: 3, payload: payload)
            return LLAPFrame(
                destinationNode: lapDestination, sourceNode: lapSource,
                lapType: lapType ?? (isShort ? LToUDPConstants.lapDDPShort : LToUDPConstants.lapDDPLong), payload: ddp
            )
        }
    }

    static let received: [Received] = [
        Received(what: "short, to us", isShort: true, isDelivered: true),
        Received(what: "short, broadcast", isShort: true, lapDestination: 255, isDelivered: true),
        Received(what: "short, to another node", isShort: true, lapDestination: 52, isDelivered: false),
        Received(what: "short, from node 0", isShort: true, lapSource: 0, isDelivered: false),
        Received(what: "short, from node 255", isShort: true, lapSource: 255, isDelivered: false),
        Received(what: "long, to us", isDelivered: true),
        // A router passes on a packet of another station, so the two headers name different sources.
        Received(what: "long, through a router", lapSource: 254, isDelivered: true),
        Received(what: "long, broadcast", lapDestination: 255, destination: 255, isDelivered: true),
        Received(what: "long, to any router", destination: 0, isDelivered: true),
        Received(what: "long, to another node", lapDestination: 52, destination: 52, isDelivered: false),
        Received(what: "long, broadcast frame to another node", lapDestination: 255, destination: 52, isDelivered: false),
        Received(what: "long, from node 0", source: 0, isDelivered: false),
        Received(what: "long, from node 255", source: 255, isDelivered: false),
        Received(what: "not DDP", lapType: 3, isDelivered: false),
    ]

    @Test("What a service hears", arguments: Medium.allCases, received)
    func receives(_ medium: Medium, _ packet: Received) async throws {
        let link = try await Link(medium)
        let service = try await link.openService()
        try await service.setLocalAddress(network: 100, node: 33)
        let payload = Data([0x40, 1, 0, 1]), last = Data([0x40, 1, 0, 2])
        try await link.inject(packet.frame(payload))
        // Frames arrive in order, so nothing is still to come once this one is here.
        try await link.inject(Received(what: "last", isDelivered: true).frame(last))

        var datagrams: [AppleTalkDatagram] = []
        for _ in 0..<200 where datagrams.last?.payload != last {
            if let datagram = try await service.readDDP() { datagrams.append(datagram) }
        }
        #expect(datagrams.last?.payload == last)
        #expect(datagrams.count == (packet.isDelivered ? 2 : 1))
        if packet.isDelivered, let first = datagrams.first {
            // Short DDP has no network numbers, and its nodes are those of the LLAP header
            // (Ch. 4 pp. 4-18–4-19).
            #expect(first.sourceNet == (packet.isShort ? 100 : 300))
            #expect(first.destinationNet == (packet.isShort ? 100 : 300))
            #expect(first.sourceNode == (packet.isShort ? packet.lapSource : packet.source))
            #expect(first.destinationNode == (packet.isShort ? packet.lapDestination : packet.destination))
            #expect(first.sourceSocket == 130 && first.destinationSocket == 9 && first.protocolType == 3)
            #expect(first.payload == payload)
        }
        await service.close()
        await link.close()
    }

    /// How a station with network number 0 comes to know its router.
    enum RouterSource: String, CaseIterable, Sendable {
        case heard, setByCaller, setBeforeOpening
    }

    @Test("Once the router is known, so is the network number", arguments: Medium.allCases, RouterSource.allCases)
    func networkNumber(_ medium: Medium, _ source: RouterSource) async throws {
        let link = try await Link(medium)
        // The traffic registry is shared by the whole process, so use a name of our own.
        let interface = medium == .ltoudp
            ? "ltoudp://239.192.76.84:\(["heard": 19883, "setByCaller": 19884][source.rawValue] ?? 19885)" : "tashtalk:///virtual/\(source)"
        let router = AppleTalkRouterInfo(
            address: AppleTalkAddress(network: 100, node: 254, socket: 0),
            networkRange: AppleTalkNetworkRange(start: 100, end: 100), isExtended: false
        )
        let service = try await link.openService(
            interface: interface, router: source == .setBeforeOpening ? router : nil
        )
        switch source {
        case .heard:
            try await link.inject(Self.routerData)
            #expect(await eventually { await service.acquiredLocalAddress()?.network == 100 })
        case .setByCaller:
            #expect(await service.acquiredLocalAddress()?.network == 0)
            await service.setRouter(router)
        case .setBeforeOpening:
            break
        }
        #expect(await service.acquiredLocalAddress() == AppleTalkAddress(network: 100, node: 33, socket: 0))

        // A short packet between two others has no network number of its own.
        try await link.inject(Received(what: "", isShort: true, lapDestination: 52, isDelivered: false).frame(Data([1])))
        let nodes = await eventually(within: .seconds(5)) {
            !AppleTalkInterfaceTrafficRegistry.shared.snapshot(forInterface: interface).peerFlows.isEmpty
        }
        #expect(nodes)
        let flow = AppleTalkFlowKey(
            source: AppleTalkPeerKey(network: 100, node: 41), destination: AppleTalkPeerKey(network: 100, node: 52)
        )
        #expect(AppleTalkInterfaceTrafficRegistry.shared.snapshot(forInterface: interface).peerFlows == [flow: 1])
        await service.close()
        await link.close()
    }

    @Test("A new station asks for a router, and can use it at once", arguments: Medium.allCases)
    func asksForRouter(_ medium: Medium) async throws {
        let link = try await Link(medium)
        let router = Task {
            #expect(await eventually {
                link.heard.entries.contains { frame in
                    guard frame.destinationNode == 0xFF, let ddp = frame.toDDPDatagram() else { return false }
                    return ddp.protocolType == RTMPConstants.requestProtocolType
                        && ddp.destination.socket == RTMPConstants.socket
                        && ddp.payload == Data([RTMPConstants.requestFunction])
                }
            })
            try await link.inject(Self.routerData)
        }
        let service = try await link.openService()
        #expect(await service.acquiredLocalAddress()?.network == 100)

        let payload = Data([0x40, 1, 0, 1])
        try await service.sendDDP(
            destination: AppleTalkAddress(network: 200, node: 55, socket: 9), sourceSocket: 130, protocolType: 3, payload: payload
        )
        #expect(await eventually { link.frames(carrying: [payload]).count == 1 })
        #expect(link.frames(carrying: [payload]).first?.destinationNode == 254)
        try await router.value
        await service.close()
        await link.close()
    }

    // MARK: - Router ports

    @Test("What a router port sends", arguments: Medium.allCases)
    func portSends(_ medium: Medium) async throws {
        let link = try await Link(medium)
        let port = try await link.openPort()
        let targets: [(RouterPortDeliveryTarget, UInt8)] = [
            (.unicast(AppleTalkAddress(network: 300, node: 41, socket: 9)), 41),
            (.unicast(AppleTalkAddress(network: 300, node: 0, socket: 9)), 255),
            (.broadcast, 255), (.phase1Broadcast, 255), (.zoneMulticast("Z"), 255),
            (.directLink([52]), 52), (.directLink([]), 255), (.phase1DirectLink(mac: [], node: 53), 53),
        ]
        for (index, (target, node)) in targets.enumerated() {
            let payload = Data([0x40, 1, 0, UInt8(index)])
            // The hop count and checksum of a forwarded packet stay.
            let datagram = DDPDatagram(
                source: AppleTalkAddress(network: 5, node: 6, socket: 130),
                destination: AppleTalkAddress(network: 300, node: 41, socket: 9),
                protocolType: 3, payload: payload, hopCount: 4, checksum: 0x1234
            )
            try await port.sendDDP(datagram, target: target)
            #expect(await eventually { link.frames(carrying: [payload]).count == 1 })
            let frame = link.frames(carrying: [payload]).first
            #expect(frame?.destinationNode == node)
            #expect(frame?.sourceNode == 150)
            #expect(frame?.toDDPDatagram() == datagram)
        }
        await port.close()
        await link.close()
    }

    @Test("What a router port hears", arguments: Medium.allCases)
    func portReceives(_ medium: Medium) async throws {
        let link = try await Link(medium)
        let incoming = Log<IncomingRouterPacket>()
        let port = try await link.openPort { incoming.append($0) }
        let payload = Data([0x40, 1, 0, 1])
        func address(_ network: UInt16, _ node: UInt8, _ socket: UInt8) -> AppleTalkAddress {
            AppleTalkAddress(network: network, node: node, socket: socket)
        }
        // To another node, then short to us, short to all, and long for another network.
        try await link.inject(Received(what: "", isShort: true, lapDestination: 52, isDelivered: false).frame(payload))
        try await link.inject(Received(what: "", isShort: true, lapDestination: 150, isDelivered: true).frame(payload))
        try await link.inject(Received(what: "", isShort: true, lapDestination: 255, isDelivered: true).frame(payload))
        let long = DDPDatagram(
            source: address(7, 8, 130), destination: address(200, 9, 9), protocolType: 3, payload: payload,
            hopCount: 2, checksum: 0x1234
        )
        try await link.inject(LLAPFrame.fromDDP(
            destination: long.destination, source: long.source, nextHopNode: 150, protocolType: 3, payload: payload,
            hopCount: 2, checksum: 0x1234
        ))
        #expect(await eventually { incoming.entries.count == 3 })
        #expect(incoming.entries.map(\.datagram) == [
            DDPDatagram(
                source: address(300, 41, 130), destination: address(300, 150, 9), protocolType: 3, payload: payload,
                isShortHeader: true
            ),
            DDPDatagram(
                source: address(300, 41, 130), destination: address(300, 255, 9), protocolType: 3, payload: payload,
                isShortHeader: true
            ),
            long,
        ])
        #expect(incoming.entries.map(\.wasBroadcastOrMulticast) == [false, true, false])
        #expect(incoming.entries.map(\.sourceLinkAddress) == [[41], [41], [8]])
        await port.close()
        await link.close()
    }
}
