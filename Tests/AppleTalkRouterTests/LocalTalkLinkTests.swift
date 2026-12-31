// LocalTalkLinkTests.swift
// AppleTalkRouterTests
//
// What a service and a router port on a LocalTalk link must have in common, over LToUDP and TashTalk.

import AppleTalkCore
import Foundation
import Testing
import TestSupport
@testable import AppleTalkRouter

/// The four kinds of station.
enum LocalTalkStationKind: String, CaseIterable, Sendable {
    case ltoudpService, ltoudpPort, tashTalkService, tashTalkPort

    var usesTashTalk: Bool { self == .tashTalkService || self == .tashTalkPort }
}

@Suite("Services and router ports on a LocalTalk link")
struct LocalTalkLinkTests {
    /// One link of each medium.
    private struct Link {
        let udp = LToUDPPacketBus()
        let serial = VirtualTashTalkBus()

        /// Put a data frame on the link, as another station would.
        func inject(_ frame: LLAPFrame, tashTalk: Bool) async throws {
            if tashTalk {
                try await serial.injectExternalFrame(frame)
            } else {
                await udp.broadcast(LToUDPPacket(
                    senderID: 0xABCD, destinationNode: frame.destinationNode, sourceNode: frame.sourceNode,
                    lapType: frame.lapType, payload: frame.payload
                ).encode())
            }
        }
    }

    private struct Station {
        let node: UInt8
        let close: @Sendable () async -> Void
    }

    private func open(
        _ kind: LocalTalkStationKind, on link: Link, preferring node: UInt8, interface: String? = nil
    ) async throws -> Station {
        let interval: Duration = .milliseconds(30)
        switch kind {
        case .ltoudpService:
            let service = LToUDPService(
                isServerNode: true, preferredNode: node, probeCount: 2, probeInterval: interval, bus: link.udp
            )
            try await service.open(interface: interface ?? "ltoudp", promiscuous: true)
            return Station(node: await service.acquiredLocalAddress()?.node ?? 0, close: { await service.close() })
        case .tashTalkService:
            let service = TashTalkService(
                isServerNode: true, preferredNode: node, probeCount: 2, probeInterval: interval,
                serialStream: link.serial.attachPort(name: UUID().uuidString)
            )
            try await service.open(interface: interface ?? "tashtalk:///virtual", promiscuous: true)
            return Station(node: await service.acquiredLocalAddress()?.node ?? 0, close: { await service.close() })
        case .ltoudpPort, .tashTalkPort:
            let config = RouterPortConfig(
                id: UUID().uuidString, kind: kind == .ltoudpPort ? .ltoUDP : .tashTalk,
                interface: interface ?? (kind == .ltoudpPort ? "ltoudp" : "tashtalk:///virtual"),
                seedMode: .seed, networkRange: AppleTalkNetworkRange(start: 300, end: 300), zones: ["Z"],
                preferredNode: node
            )
            let port: any RouterPort = kind == .ltoudpPort
                ? LToUDPRouterPort(config: config, bus: link.udp, probeCount: 2, probeInterval: interval)
                : TashTalkRouterPort(
                    config: config, serialStream: link.serial.attachPort(name: UUID().uuidString),
                    probeCount: 2, probeInterval: interval
                )
            let address = try await port.open(
                onPacket: { _ in }, onExteriorEvent: { _ in }, exportRoutesAndZones: { ([], [:]) }
            )
            return Station(node: address.node, close: { await port.close() })
        }
    }

    @Test("A station keeps its node ID when another one wants it", arguments: LocalTalkStationKind.allCases)
    func defendsNode(_ kind: LocalTalkStationKind) async throws {
        for newcomerKind in LocalTalkStationKind.allCases where newcomerKind.usesTashTalk == kind.usesTashTalk {
            let link = Link()
            let owner = try await open(kind, on: link, preferring: 150)
            let newcomer = try await open(newcomerKind, on: link, preferring: 150)
            #expect(owner.node == 150)
            #expect(newcomer.node != 150 && (128...254).contains(newcomer.node))
            await newcomer.close()
            await owner.close()
        }
    }

    @Test("A node ID seen sending is not taken", arguments: LocalTalkStationKind.allCases)
    func avoidsBusyNode(_ kind: LocalTalkStationKind) async throws {
        let link = Link()
        let traffic = dataFrame(from: 150, to: 20)
        // A station that does not answer probes, such as one that is busy, but that talks.
        let talker = Task {
            while !Task.isCancelled {
                try await link.inject(traffic, tashTalk: kind.usesTashTalk)
                try await Task.sleep(for: .milliseconds(2))
            }
        }
        defer { talker.cancel() }
        let station = try await open(kind, on: link, preferring: 150)
        #expect(station.node != 150)
        await station.close()
    }

    @Test("Traffic between two other stations is noted for the Network Map", arguments: LocalTalkStationKind.allCases)
    func notesOtherTraffic(_ kind: LocalTalkStationKind) async throws {
        let link = Link()
        // The registry is shared by the whole process, so use an interface name of our own.
        let interface = kind.usesTashTalk ? "tashtalk:///virtual/\(kind)" : "ltoudp://239.192.76.84:\(kind == .ltoudpPort ? 19881 : 19882)"
        let station = try await open(kind, on: link, preferring: 150, interface: interface)
        try await link.inject(dataFrame(from: 41, to: 52, network: 300), tashTalk: kind.usesTashTalk)
        let flow = AppleTalkFlowKey(
            source: AppleTalkPeerKey(network: 300, node: 41), destination: AppleTalkPeerKey(network: 300, node: 52)
        )
        #expect(await eventually {
            AppleTalkInterfaceTrafficRegistry.shared.snapshot(forInterface: interface).peerFlows[flow] == 1
        })
        #expect(AppleTalkInterfaceTrafficRegistry.shared.snapshot(forInterface: interface).rxPackets == 0)
        await station.close()
    }

    private func dataFrame(from source: UInt8, to destination: UInt8, network: UInt16 = 0) -> LLAPFrame {
        LLAPFrame.fromDDP(
            destination: AppleTalkAddress(network: network, node: destination, socket: 9),
            source: AppleTalkAddress(network: network, node: source, socket: 9),
            nextHopNode: destination, protocolType: 3, payload: Data([1, 2]), preferShortDDP: network == 0
        )
    }
}
