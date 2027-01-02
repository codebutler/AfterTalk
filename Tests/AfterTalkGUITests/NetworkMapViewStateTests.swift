// NetworkMapViewStateTests.swift
// AfterTalkGUITests

import AfterTalkClient
import Testing
@testable import AfterTalkGUI

@MainActor
@Suite("Traffic on the Network Map")
struct NetworkMapViewStateTests {
    private func map(packets: UInt64, open: [String: Bool]) -> NetworkMapSnapshot {
        NetworkMapSnapshot.build(from: NetworkMapInput(
            nbpEntities: [NetworkMapNBPEntityInput(
                id: "a", object: "Server", type: "AFPServer", zone: "Zone1", network: 101, node: 5, socket: 250,
                interfaceName: "aurp:host1.example.org:387", isAFP: true, packetCounter: packets
            )],
            routerGateways: (1...3).map {
                .init(
                    id: "\($0)", label: "Tunnel \($0)", isAURP: true, portID: "aurp:host\($0).example.org:387",
                    networkRanges: [(100 + UInt16($0), 100 + UInt16($0))], zones: ["Zone\($0)"]
                )
            },
            openNodes: open
        ))
    }

    /// Where the packet of a device in a zone in the tunnels' item is shown.
    private func destination(open: [String: Bool]) throws -> String {
        let state = NetworkMapViewState()
        for packets in [UInt64(2), 4] {
            let snapshot = map(packets: packets, open: open)
            state.updateTrafficPulses(
                snapshot: snapshot, layout: NetworkMapLayoutEngine.layout(snapshot: snapshot), deltaTime: 0.01
            )
        }
        return try #require(state.activePulses.first).destinationNodeID
    }

    @Test("Traffic of a device inside a closed item goes to that item")
    func closedItem() throws {
        let tunnels = NetworkMapSnapshot.tunnelGroupNodeID
        let zone = "zone:\(tunnels):zone1"
        let device = "dev:router:1:101.5"
        #expect(try destination(open: [:]) == tunnels)
        #expect(try destination(open: [zone: true]) == tunnels)
        #expect(try destination(open: [tunnels: true]) == zone)
        #expect(try destination(open: [tunnels: true, zone: true]) == device)
    }
}
