// NetworkMapModelTests.swift
// AfterTalkClientTests
//
// Pure unit tests for AfterTalk's NetworkMapModel & Centered Orthogonal Bus
// layout engine:
// - MainWindowViewMode default (.map) & UserDefaults persistence
// - Multi-service AppleTalk node deduplication (AFP + ANA + PAP on same address)
// - MacIP IPv4 lease pill attachment onto matching AppleTalk device cards
// - P2P WebRTC peer, RTMP/AURP router, and ARAP Dial-In placement
// - Strict orthogonal edge invariant (ZERO diagonal segments)
// - Zero overlapping node bounding boxes across empty, single-port /demo/,
//   multi-fabric, and dense 30+ node topologies

import XCTest
@testable import AfterTalkClient

final class NetworkMapModelTests: XCTestCase {
    // MARK: - Invariant Helpers

    /// Verifies EVERY polyline segment in `layout.edges` is strictly horizontal or vertical
    /// (`abs(p1.x - p2.x) < 0.001 || abs(p1.y - p2.y) < 0.001`) — ZERO diagonals.
    private func assertStrictlyOrthogonalEdges(
        _ layout: NetworkMapLayout,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        for edgeLayout in layout.edges {
            XCTAssertGreaterThanOrEqual(
                edgeLayout.points.count,
                2,
                "Edge \(edgeLayout.id) must have at least 2 points",
                file: file,
                line: line
            )
            for i in 0..<(edgeLayout.points.count - 1) {
                let p1 = edgeLayout.points[i]
                let p2 = edgeLayout.points[i + 1]
                let isHorizontal = abs(p1.y - p2.y) < 0.001
                let isVertical = abs(p1.x - p2.x) < 0.001
                XCTAssertTrue(
                    isHorizontal || isVertical,
                    "Diagonal segment detected on edge \(edgeLayout.id) segment \(i): (\(p1.x), \(p1.y)) -> (\(p2.x), \(p2.y))",
                    file: file,
                    line: line
                )
            }
        }
    }

    /// Verifies no two node bounding boxes in `layout.nodes` overlap.
    private func assertZeroNodeOverlaps(
        _ layout: NetworkMapLayout,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        for i in 0..<layout.nodes.count {
            for j in (i + 1)..<layout.nodes.count {
                let a = layout.nodes[i]
                let b = layout.nodes[j]
                XCTAssertFalse(
                    a.rect.overlaps(b.rect),
                    "Nodes '\(a.id)' (\(a.rect)) and '\(b.id)' (\(b.rect)) overlap!",
                    file: file,
                    line: line
                )
            }
        }
    }

    /// Verifies the AfterTalk hub is always dead-center at (0, 0).
    private func assertHubCentered(
        _ layout: NetworkMapLayout,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard let hub = layout.nodes.first(where: { $0.node.kind == .hub }) else {
            XCTFail("Missing center hub node", file: file, line: line)
            return
        }
        XCTAssertEqual(hub.rect.midX, 0.0, accuracy: 0.001, file: file, line: line)
        XCTAssertEqual(hub.rect.midY, 0.0, accuracy: 0.001, file: file, line: line)
    }

    // MARK: - View Mode Persistence

    func testMainWindowViewModeDefaultsToMapAndPersists() {
        let suiteName = "AfterTalkTests.MainWindowViewMode.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Failed to create isolated UserDefaults suite")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertEqual(MainWindowViewMode.load(from: defaults), .map)

        MainWindowViewMode.save(.chooser, to: defaults)
        XCTAssertEqual(MainWindowViewMode.load(from: defaults), .chooser)

        MainWindowViewMode.save(.map, to: defaults)
        XCTAssertEqual(MainWindowViewMode.load(from: defaults), .map)
    }

    // MARK: - Multi-Service Node Deduplication

    func testMultiServiceNodeDeduplicationMergesAFPANAPAPIntoOneCard() {
        var input = NetworkMapInput(
            hubName: "AfterTalk",
            activeHubServices: ["AFP", "PAP"],
            localPorts: [
                NetworkMapPortInput(
                    id: "port:etherTalk:en0",
                    label: "EtherTalk (en0)",
                    fabric: .etherTalk,
                    interfaceName: "en0"
                ),
            ],
            nbpEntities: [
                NetworkMapNBPEntityInput(
                    id: "en0|Quadra 800:AFPServer:*@65280.128.250",
                    object: "Quadra 800",
                    type: "AFPServer",
                    zone: "*",
                    network: 65280,
                    node: 128,
                    socket: 250,
                    interfaceName: "en0",
                    isAFP: true
                ),
                NetworkMapNBPEntityInput(
                    id: "en0|Quadra 800:Workstation:*@65280.128.4",
                    object: "Quadra 800",
                    type: "Workstation",
                    zone: "*",
                    network: 65280,
                    node: 128,
                    socket: 4,
                    interfaceName: "en0"
                ),
                NetworkMapNBPEntityInput(
                    id: "en0|Color StyleWriter:GrayShare:*@65280.128.130",
                    object: "Color StyleWriter",
                    type: "GrayShare",
                    zone: "*",
                    network: 65280,
                    node: 128,
                    socket: 130,
                    interfaceName: "en0",
                    isPrinter: true
                ),
            ],
            remoteControlHosts: [
                NetworkMapRemoteHostInput(
                    id: "ana-q800",
                    name: "Quadra 800",
                    zone: "*",
                    network: 65280,
                    node: 128,
                    interfaceName: "en0",
                    hasANA: true
                ),
            ]
        )

        let snap = NetworkMapSnapshot.build(from: input)
        let localDevices = snap.nodes.filter { $0.kind == .localDevice }
        XCTAssertEqual(localDevices.count, 1, "AFP + Workstation + PAP + ANA on 65280.128 must merge into one card")

        let q800 = localDevices[0]
        XCTAssertEqual(q800.title, "Quadra 800")
        XCTAssertEqual(q800.appleTalkAddress, "65280.128")
        XCTAssertTrue(q800.services.contains(.afp))
        XCTAssertTrue(q800.services.contains(.pap))
        XCTAssertTrue(q800.services.contains(.ana))
        XCTAssertEqual(q800.subtitle, "65280.128 · AFP, PAP, ANA")
        XCTAssertNotNil(q800.afpServerID)
        XCTAssertNotNil(q800.printerID)
        XCTAssertNotNil(q800.remoteControlHostID)

        // Ensure standalone printer on a distinct address stays its own card
        input.nbpEntities.append(
            NetworkMapNBPEntityInput(
                id: "en0|LaserWriter 16/600 PS:LaserWriter:*@65280.71.129",
                object: "LaserWriter 16/600 PS",
                type: "LaserWriter",
                zone: "*",
                network: 65280,
                node: 71,
                socket: 129,
                interfaceName: "en0",
                isPrinter: true
            )
        )
        let snap2 = NetworkMapSnapshot.build(from: input)
        let devices2 = snap2.nodes.filter { $0.kind == .localDevice }
        XCTAssertEqual(devices2.count, 2)
        XCTAssertTrue(devices2.contains { $0.title == "LaserWriter 16/600 PS" && $0.icon == .printer })
    }

    // MARK: - MacIP IPv4 Lease Pill Attachment

    func testMacIPLeaseAttachesIPv4PillToMatchingLocalTalkDevice() {
        let input = NetworkMapInput(
            hubName: "AfterTalk",
            activeHubServices: ["MacIP", "AFP"],
            localPorts: [
                NetworkMapPortInput(
                    id: "port:localTalk:tashtalk:/dev/cu.usbserial-01",
                    label: "TashTalk USB",
                    fabric: .localTalk,
                    interfaceName: "tashtalk:/dev/cu.usbserial-01"
                ),
            ],
            nbpEntities: [
                NetworkMapNBPEntityInput(
                    id: "tt|Macintosh SE/30:AFPServer:LocalTalk@200.42.254",
                    object: "Macintosh SE/30",
                    type: "AFPServer",
                    zone: "LocalTalk",
                    network: 200,
                    node: 42,
                    socket: 254,
                    interfaceName: "tashtalk:/dev/cu.usbserial-01",
                    isAFP: true
                ),
            ],
            macIPLeases: [
                NetworkMapMacIPLeaseInput(
                    ipAddress: "10.42.0.5",
                    network: 200,
                    node: 42,
                    interfaceName: "tashtalk:/dev/cu.usbserial-01",
                    packetCounter: 142
                ),
            ]
        )

        let snap = NetworkMapSnapshot.build(from: input)
        let se30 = snap.nodes.first { $0.title == "Macintosh SE/30" }
        XCTAssertNotNil(se30)
        XCTAssertEqual(se30?.fabric, .localTalk)
        XCTAssertEqual(se30?.macIPAddress, "10.42.0.5")
        XCTAssertEqual(se30?.packetCounter, 142)

        let layout = NetworkMapLayoutEngine.layout(snapshot: snap)
        let se30Layout = layout.nodes.first { $0.node.id == se30?.id }
        XCTAssertEqual(se30Layout?.rect.height, NetworkMapLayoutEngine.deviceWithPillHeight)
        assertHubCentered(layout)
        assertStrictlyOrthogonalEdges(layout)
        assertZeroNodeOverlaps(layout)
    }

    // MARK: - Multi-Fabric Spatial Placement (Left Local, Right P2P & Router, Bottom ARAP)

    func testMultiFabricPlacementAndStrictOrthogonalInvariants() {
        let input = NetworkMapInput(
            hubName: "AfterTalk",
            hubAddress: "100.1",
            activeHubServices: ["AFP", "PAP", "Proxy", "MacIP", "Time", "NetBoot", "MCP"],
            localPorts: [
                NetworkMapPortInput(id: "port:etherTalk:en0", label: "EtherTalk (en0)", fabric: .etherTalk, interfaceName: "en0"),
                NetworkMapPortInput(id: "port:localTalk:tt0", label: "TashTalk USB", fabric: .localTalk, interfaceName: "tashtalk:/dev/cu.usbserial-1"),
            ],
            nbpEntities: [
                // Local EtherTalk devices
                NetworkMapNBPEntityInput(id: "e1", object: "Quadra 800", type: "AFPServer", zone: "Engineering", network: 100, node: 42, socket: 250, interfaceName: "en0", isAFP: true),
                NetworkMapNBPEntityInput(id: "e2", object: "LaserWriter 16/600 PS", type: "LaserWriter", zone: "Engineering", network: 100, node: 71, socket: 129, interfaceName: "en0", isPrinter: true),
                // Local TashTalk device
                NetworkMapNBPEntityInput(id: "e3", object: "Macintosh Plus", type: "AFPServer", zone: "LocalTalk", network: 200, node: 25, socket: 254, interfaceName: "tashtalk:/dev/cu.usbserial-1", isAFP: true),
                // Remote device reachable through P2P peer's virtual network 41000
                NetworkMapNBPEntityInput(id: "e4", object: "PowerMac G4", type: "AFPServer", zone: "Alice Lab", network: 41000, node: 12, socket: 254, interfaceName: "p2p:alice", isAFP: true),
                // Remote device reachable through RTMP/AURP router range 300-305
                NetworkMapNBPEntityInput(id: "e5", object: "AppleShare IP 6.3", type: "AFPServer", zone: "Media Lab", network: 302, node: 9, socket: 254, interfaceName: "aurp:203.0.113.10", isAFP: true),
            ],
            macIPLeases: [
                NetworkMapMacIPLeaseInput(ipAddress: "10.42.0.5", network: 200, node: 25, interfaceName: "tashtalk:/dev/cu.usbserial-1"),
            ],
            p2pPeers: [
                NetworkMapP2PPeerInput(
                    peerID: "alice",
                    displayName: "Alice's PowerBook",
                    zoneName: "Alice Lab",
                    isConnected: true,
                    isRelayed: false,
                    latencyMs: 18,
                    virtualNetworks: [41000],
                    remoteZones: ["Alice Lab"]
                ),
            ],
            routerGateways: [
                NetworkMapRouterGatewayInput(
                    id: "aurp-media",
                    label: "AURP 203.0.113.10",
                    isAURP: true,
                    portID: "aurp:203.0.113.10",
                    hopCount: 2,
                    networkRanges: [(300, 305)],
                    zones: ["Media Lab"]
                ),
            ],
            arapClients: [
                NetworkMapARAPClientInput(
                    id: "arap-1",
                    label: "PowerBook 1400",
                    protocolLabel: "ARAP 2.0",
                    addressDisplay: "500.2",
                    zone: "Dial-In",
                    network: 500,
                    node: 2
                ),
            ],
            zones: ["Engineering", "LocalTalk", "Alice Lab", "Media Lab", "Dial-In"]
        )

        let snap = NetworkMapSnapshot.build(from: input)
        let layout = NetworkMapLayoutEngine.layout(snapshot: snap)

        assertHubCentered(layout)
        assertStrictlyOrthogonalEdges(layout)
        assertZeroNodeOverlaps(layout)

        // Spatial checks:
        // Left side: local ports & local devices have midX < 0
        for item in layout.nodes where item.node.kind == .localPort || item.node.kind == .localDevice {
            XCTAssertLessThan(item.rect.midX, 0, "Local node \(item.node.title) must be placed on the left side")
        }
        // Right side: P2P peer, Router gateway, and remote devices have midX > 0
        for item in layout.nodes where item.node.kind == .p2pPeer || item.node.kind == .routerGateway || item.node.kind == .remoteDevice {
            XCTAssertGreaterThan(item.rect.midX, 0, "Remote node \(item.node.title) must be placed on the right side")
        }
        // Bottom center: ARAP dial-in hangs straight down from center hub
        let arapItem = layout.nodes.first { $0.node.kind == .arapClient }
        XCTAssertNotNil(arapItem)
        XCTAssertEqual(arapItem!.rect.midX, 0.0, accuracy: 0.001)
        XCTAssertGreaterThan(arapItem!.rect.minY, 0.0)

        // P2P and ARAP edges must be dashed; EtherTalk / LocalTalk / Router solid
        XCTAssertTrue(layout.edges.filter { $0.edge.fabric == .p2p }.allSatisfy(\.edge.isDashed))
        XCTAssertTrue(layout.edges.filter { $0.edge.fabric == .arap }.allSatisfy(\.edge.isDashed))
        XCTAssertTrue(layout.edges.filter { $0.edge.fabric == .etherTalk }.allSatisfy { !$0.edge.isDashed })
        XCTAssertTrue(layout.edges.filter { $0.edge.fabric == .localTalk }.allSatisfy { !$0.edge.isDashed })
        XCTAssertTrue(layout.edges.filter { $0.edge.fabric == .router }.allSatisfy { !$0.edge.isDashed })

        // Legend fabrics should only list active fabrics in canonical order
        XCTAssertEqual(snap.activeFabrics, [.etherTalk, .localTalk, .p2p, .router, .arap])
    }

    // MARK: - Empty, Single-Port /demo/, and Dense 30+ Node Topologies

    func testEmptyTopologyHasOnlyHubAndOptionalPrimaryPortWithZeroOverlaps() {
        let bareSnap = NetworkMapSnapshot.build(from: NetworkMapInput(hubName: "AfterTalk"))
        XCTAssertEqual(bareSnap.nodes.count, 1)
        XCTAssertTrue(bareSnap.edges.isEmpty)
        let bareLayout = NetworkMapLayoutEngine.layout(snapshot: bareSnap)
        assertHubCentered(bareLayout)
        assertZeroNodeOverlaps(bareLayout)

        // Single-port /demo/ topology (EtherTalk + 2 Macs, P2P running with 0 peers -> no empty ghost branch!)
        let demoInput = NetworkMapInput(
            hubName: "AfterTalk",
            hubAddress: "65280.1",
            activeHubServices: ["AFP", "PAP", "MCP"],
            localPorts: [
                NetworkMapPortInput(id: "port:etherTalk:vmenet0", label: "EtherTalk (vmenet0)", fabric: .etherTalk, interfaceName: "vmenet0"),
                NetworkMapPortInput(id: "port:localTalk:ltoudp", label: "LocalTalk (LToUDP)", fabric: .localTalk, interfaceName: "ltoudp:239.192.76.84:1954"),
            ],
            nbpEntities: [
                NetworkMapNBPEntityInput(id: "m1", object: "Quadra 650", type: "AFPServer", zone: "*", network: 65280, node: 144, socket: 250, interfaceName: "vmenet0", isAFP: true),
                NetworkMapNBPEntityInput(id: "m2", object: "Macintosh IIci", type: "AFPServer", zone: "*", network: 65280, node: 155, socket: 250, interfaceName: "vmenet0", isAFP: true),
            ]
        )
        let demoSnap = NetworkMapSnapshot.build(from: demoInput)
        // Unused LToUDP port must NOT appear as an empty ghost branch!
        XCTAssertEqual(demoSnap.activeFabrics, [.etherTalk])
        XCTAssertEqual(demoSnap.nodes.filter { $0.kind == .localPort }.count, 1)
        XCTAssertEqual(demoSnap.deviceCount, 2)

        let demoLayout = NetworkMapLayoutEngine.layout(snapshot: demoSnap)
        assertHubCentered(demoLayout)
        assertStrictlyOrthogonalEdges(demoLayout)
        assertZeroNodeOverlaps(demoLayout)
    }

    func testDense35NodeMultiFabricTopologyHasZeroOverlapsAndStrictOrthogonalEdges() {
        var nbpEntities: [NetworkMapNBPEntityInput] = []
        var macIPLeases: [NetworkMapMacIPLeaseInput] = []
        var tcpServers: [NetworkMapTCPServerInput] = []

        // 12 EtherTalk Macs
        for i in 1...12 {
            nbpEntities.append(NetworkMapNBPEntityInput(
                id: "eth-\(i)",
                object: "Mac Eth \(i)",
                type: i % 4 == 0 ? "LaserWriter" : "AFPServer",
                zone: "Engineering",
                network: 100,
                node: UInt8(10 + i),
                socket: 250,
                interfaceName: "en0",
                isAFP: i % 4 != 0,
                isPrinter: i % 4 == 0
            ))
        }
        // 6 LocalTalk Macs (3 with MacIP pills)
        for i in 1...6 {
            nbpEntities.append(NetworkMapNBPEntityInput(
                id: "lt-\(i)",
                object: "SE/30 #\(i)",
                type: "AFPServer",
                zone: "LocalTalk",
                network: 200,
                node: UInt8(20 + i),
                socket: 254,
                interfaceName: "tashtalk:/dev/cu.usbserial-0",
                isAFP: true
            ))
            if i <= 3 {
                macIPLeases.append(NetworkMapMacIPLeaseInput(
                    ipAddress: "10.42.0.\(10 + i)",
                    network: 200,
                    node: UInt8(20 + i),
                    interfaceName: "tashtalk:/dev/cu.usbserial-0"
                ))
            }
        }
        // 4 TCP/IP Bonjour/SLP servers
        for i in 1...4 {
            tcpServers.append(NetworkMapTCPServerInput(
                id: "tcp-\(i)",
                name: "AppleShare IP #\(i)",
                host: "192.168.1.\(50 + i)",
                port: 548,
                transportKind: i % 2 == 0 ? "slp" : "bonjour"
            ))
        }
        // 6 Remote P2P devices across 2 peers
        for i in 1...3 {
            nbpEntities.append(NetworkMapNBPEntityInput(
                id: "p2p-a-\(i)",
                object: "Alice Mac \(i)",
                type: "AFPServer",
                zone: "Alice",
                network: 41001,
                node: UInt8(10 + i),
                socket: 254,
                interfaceName: "p2p:peer-a",
                isAFP: true
            ))
            nbpEntities.append(NetworkMapNBPEntityInput(
                id: "p2p-b-\(i)",
                object: "Bob Mac \(i)",
                type: "AFPServer",
                zone: "Bob",
                network: 41002,
                node: UInt8(10 + i),
                socket: 254,
                interfaceName: "p2p:peer-b",
                isAFP: true
            ))
        }
        // 4 Remote Router/AURP devices across 2 routers (2 over AURP gw1, 2 over RTMP multi-hop gw2)
        for i in 1...4 {
            nbpEntities.append(NetworkMapNBPEntityInput(
                id: "rt-\(i)",
                object: "Lab Server \(i)",
                type: "AFPServer",
                zone: i <= 2 ? "Campus North" : "Campus South",
                network: i <= 2 ? 301 : 401,
                node: UInt8(40 + i),
                socket: 254,
                interfaceName: i <= 2 ? "aurp:gw1" : "en0",
                isAFP: true
            ))
        }

        // 3 ARAP Dial-In clients at bottom center
        let arapClients: [NetworkMapARAPClientInput] = (1...3).map { (i: Int) in
            let isPPP = (i == 3)
            let addrStr = isPPP ? "192.168.200.\(10 + i)" : "500.\(10 + i)"
            let net: UInt16? = isPPP ? nil : 500
            let node: UInt8? = isPPP ? nil : UInt8(10 + i)
            return NetworkMapARAPClientInput(
                id: "arap-\(i)",
                label: "PowerBook \(1400 + i * 10)",
                protocolLabel: isPPP ? "PPP" : "ARAP 2.0",
                addressDisplay: addrStr,
                zone: "Dial-In",
                network: net,
                node: node
            )
        }

        let input = NetworkMapInput(
            hubName: "AfterTalk",
            activeHubServices: ["AFP", "PAP", "Proxy", "MacIP", "Time", "NetBoot", "MCP"],
            localPorts: [
                NetworkMapPortInput(id: "port:etherTalk:en0", label: "EtherTalk (en0)", fabric: .etherTalk, interfaceName: "en0"),
                NetworkMapPortInput(id: "port:localTalk:tt0", label: "TashTalk USB", fabric: .localTalk, interfaceName: "tashtalk:/dev/cu.usbserial-0"),
            ],
            nbpEntities: nbpEntities,
            tcpServers: tcpServers,
            macIPLeases: macIPLeases,
            p2pPeers: [
                NetworkMapP2PPeerInput(peerID: "peer-a", displayName: "Alice", zoneName: "Alice", isConnected: true, latencyMs: 14, virtualNetworks: [41001]),
                NetworkMapP2PPeerInput(peerID: "peer-b", displayName: "Bob", zoneName: "Bob", isConnected: true, isRelayed: true, latencyMs: 62, virtualNetworks: [41002]),
            ],
            routerGateways: [
                NetworkMapRouterGatewayInput(id: "gw1", label: "AURP North", isAURP: true, portID: "aurp:gw1", hopCount: 1, networkRanges: [(300, 310)], zones: ["Campus North"]),
                NetworkMapRouterGatewayInput(id: "gw2", label: "Router South", isAURP: false, portID: "en0", hopCount: 3, networkRanges: [(400, 410)], zones: ["Campus South"]),
            ],
            arapClients: arapClients,
            zones: ["Engineering", "LocalTalk", "Alice", "Bob", "Campus North", "Campus South", "Dial-In"]
        )

        let snap = NetworkMapSnapshot.build(from: input)
        XCTAssertGreaterThanOrEqual(snap.nodes.count, 38)
        XCTAssertEqual(snap.deviceCount, 35)
        XCTAssertEqual(snap.activeFabrics, NetworkMapFabric.allCases)

        let layout = NetworkMapLayoutEngine.layout(snapshot: snap)
        assertHubCentered(layout)
        assertStrictlyOrthogonalEdges(layout)
        assertZeroNodeOverlaps(layout)

        // Verify normalized polyline interpolation works smoothly along orthogonal edges
        for edge in layout.edges {
            let start = edge.point(atNormalized: 0.0)
            let end = edge.point(atNormalized: 1.0)
            XCTAssertEqual(start, edge.points.first)
            XCTAssertEqual(end, edge.points.last)
        }
    }
}
