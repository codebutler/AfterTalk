// NetworkMapForeignNameTests.swift
// AfterTalkClientTests

import Testing
@testable import AfterTalkClient

@Suite("Network Map and names from other machines")
struct NetworkMapForeignNameTests {
    @Test("Zones that differ only in case are one zone")
    func zonesThatDifferInCase() {
        let zones = ["LAB", "Lab", "Shop", "\u{C1}", "\u{E1}"]
        let snapshot = NetworkMapSnapshot.build(from: NetworkMapInput(
            p2pPeers: [.init(peerID: "x", displayName: "X", isConnected: true, remoteZones: zones)],
            routerGateways: [.init(id: "r", label: "R", isAURP: false, portID: "p", zones: zones)]
        ))
        let ids = snapshot.nodes.map(\.id)
        #expect(Set(ids).count == ids.count)
        // AppleTalk tells "\u{C1}" and "\u{E1}" apart (Inside AppleTalk, 2nd Ed., Table D-2).
        #expect(ids.filter { $0.hasPrefix("remzone:") }.count == 4)
        #expect(ids.filter { $0.hasPrefix("zone:") }.count == 4)
        for orientation in NetworkMapOrientation.allCases {
            #expect(NetworkMapLayoutEngine.layout(snapshot: snapshot, orientation: orientation).nodes.count == ids.count)
        }
    }

    @Test("Two devices with one ID don't stop the layout")
    func duplicateDevices() {
        let snapshot = NetworkMapSnapshot.build(from: NetworkMapInput(
            routerGateways: [
                .init(id: "r", label: "R", isAURP: false, portID: "p", zones: ["A"]),
                .init(id: "r", label: "R", isAURP: false, portID: "p", zones: ["A"]),
            ]
        ))
        _ = NetworkMapLayoutEngine.layout(snapshot: snapshot)
    }
}
