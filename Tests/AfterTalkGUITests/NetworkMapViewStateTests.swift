// NetworkMapViewStateTests.swift
// AfterTalkGUITests

import AfterTalkClient
import SwiftImGui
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
        let zone = "zone:\(tunnels):ZONE1"
        let device = "dev:router:1:101.5"
        #expect(try destination(open: [:]) == tunnels)
        #expect(try destination(open: [zone: true]) == tunnels)
        #expect(try destination(open: [tunnels: true]) == zone)
        #expect(try destination(open: [tunnels: true, zone: true]) == device)
    }

    @Test("The map fits itself again after a branch closes, unless the user has zoomed")
    func zoomAfterToggle() {
        let small = NetworkMapRect(x: 0, y: 0, width: 400, height: 300)
        let large = NetworkMapRect(x: 0, y: 0, width: 400, height: 9_000)
        for userZooms in [false, true] {
            let state = NetworkMapViewState()
            state.lastViewportSize = ImVec2(800, 600)
            state.settle(afterTogglingNodeAt: small, to: small, bounds: large)
            #expect(state.hasManualCamera) // Too small to read, so it stays as it was.
            if userZooms { state.hasManualCamera = true }
            state.settle(afterTogglingNodeAt: small, to: small, bounds: small)
            #expect(state.hasManualCamera == userZooms)
        }
    }
}
