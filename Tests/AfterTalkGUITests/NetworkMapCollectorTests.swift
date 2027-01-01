// NetworkMapCollectorTests.swift
// AfterTalkGUITests

import AfterTalkClient
import AppleTalkCore
import AppleTalkP2P
import AppleTalkRouter
import Foundation
import Testing
@testable import AfterTalkGUI
import PAPProtocol

@MainActor
@Suite("Network Map input")
struct NetworkMapCollectorTests {
    private let app = AppState(isInteractiveMockMode: true)

    private func collect() -> NetworkMapInput {
        var collector = NetworkMapCollector(app)
        return collector.collect()
    }

    private func entity(
        _ name: String, _ type: String, network: UInt16, node: UInt8, interface: String = "eth0"
    ) -> AfterTalkGUI.DiscoveredServer {
        .init(object: name, type: type, zone: "*", network: network, node: node, socket: 128, interface: interface)
    }

    @Test("AfterTalk's own printer is not shown as another computer")
    func ownServices() {
        app.printSharingService.isRunning = true
        app.printSharingService.printerName = "Office"
        app.printSharingService.networks = [
            AppleTalkServedNetwork(interface: "eth0", address: AppleTalkAddress(network: 100, node: 7, socket: 0)),
        ]
        app.discovery.nbp.allEntries = [
            entity("Office LaserWriter", "LaserWriter", network: 100, node: 7),
            entity("Office LaserWriter", "LaserWriter", network: 100, node: 8),
        ]
        #expect(collect().nbpEntities.map(\.node) == [8])
    }

    @Test("The chat icon opens the room that put it there")
    func chatRoom() throws {
        let type = "GlobalTalk Chat ATP 2"
        let rooms = [
            entity("Lounge", type, network: 100, node: 7, interface: "lt0"), entity("Lounge", type, network: 100, node: 7),
        ]
        app.discovery.nbp.allEntries = rooms
        let nodes = NetworkMapSnapshot.build(from: collect()).nodes.filter { $0.services.contains(.chat) }
        #expect(!nodes.isEmpty)
        for node in nodes { #expect(app.chatRoom(for: node)?.interface == node.interfaceName) }
    }

    @Test("The Lobby that this computer opens for its Macs is not another computer")
    func ownLobby() {
        let type = "GlobalTalk Chat ATP 2"
        app.discovery.nbp.allEntries = [
            entity("Lobby", type, network: 100, node: 7), entity("Lobby", type, network: 100, node: 8),
        ]
        #expect(collect().nbpEntities.count == 2)
        app.p2pService.lobbyPlaces = [
            AppleTalkServedNetwork(interface: "eth0", address: AppleTalkAddress(network: 100, node: 7, socket: 129)),
        ]
        #expect(collect().nbpEntities.map(\.node) == [8])
    }

    @Test("A server found by several browsers is listed once, as an AFP server")
    func duplicates() {
        let quadra = entity("Quadra", "AFPServer", network: 100, node: 42)
        app.discovery.nbp.afpServers = [quadra]
        app.discovery.nbp.allEntries = [quadra, entity("Quadra", "Workstation", network: 100, node: 42)]
        #expect(collect().nbpEntities.map(\.type) == ["AFPServer", "Workstation"])
    }

    @Test("A printer without a driver is shown as a printer, but takes no files")
    func printerWithoutDriver() throws {
        app.discovery.nbp.allEntries = [entity("Inkjet", "ColorStyleWriter2400", network: 100, node: 9)]
        let input = collect()
        #expect(input.nbpEntities.map(\.isPrinter) == [true])
        let node = try #require(NetworkMapSnapshot.build(from: input).nodes.first { $0.title == "Inkjet" })
        #expect(node.supportsPrinting)
        func action() -> NetworkMapDropAction? {
            NetworkMapDropResolver.resolveAction(for: node, payload: .init(filenames: ["Letter.txt"]))
        }
        #expect(PrinterDrivers.$registered.withValue([PAPPrinterDriver()], operation: action) == nil)
        #expect(action() != nil)
    }

    @Test("Only connected peers are shown, with their own services on them and routed zones")
    func peers() {
        app.discovery.nbp.allEntries = [
            entity("Desk", "AFPServer", network: 600, node: 1, interface: "p2p:desk"),
            entity("Mac Plus", "AFPServer", network: 600, node: 2, interface: "p2p:desk"),
        ]
        app.p2pService.snapshot = P2PSnapshot(
            isRunning: true,
            trustedPeers: ["desk", "away"].map {
                TrustedPeerRecord(
                    peerID: $0, displayName: $0.capitalized, zoneName: "Home"
                )
            },
            connectionStates: ["desk": .connectedRelayed(latencyMs: 9)],
            activeGuestPeerIDs: ["desk", "Guest"]
        )
        app.p2pService.autoBridgeRouterSnapshot = RouterSnapshot(
            isRunning: true, startedAt: nil, ports: [],
            routes: [RouteTableEntrySnapshot(
                networkRange: AppleTalkNetworkRange(start: 700, end: 700), portID: "p2p-guest", nextHop: nil,
                hops: 1, state: .good, isExtended: true, zones: ["Lab"]
            )],
            zones: [], stats: RouterStatsSnapshot()
        )
        let input = collect()
        #expect(input.nbpEntities.map(\.object) == ["Mac Plus"])
        #expect(input.p2pPeers.map(\.peerID) == ["desk", "Guest"])
        #expect(input.p2pPeers.first?.hostedServices == [.afp])
        #expect(input.p2pPeers.first?.isRelayed == true)
        #expect(input.p2pPeers.first?.zoneName == "Home")
        #expect(input.p2pPeers.last?.zoneName == "Lab")
    }
}
