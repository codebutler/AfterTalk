// NetworkMapModelTests.swift
// AfterTalkClientTests
//
// Comprehensive pure unit tests for AfterTalk's Network Map v2 model and
// strict 3-level orthogonal tree layout engine (Top-Down + Left-to-Right):
// - MainWindowViewMode & NetworkMapOrientation defaults and UserDefaults persistence
// - Strict orthogonal edge invariant (ZERO diagonals) in both Top-Down and Left-to-Right
// - Zero node overlaps across empty, single-fabric, multi-fabric, and 35+ node graphs
// - Center snap-align (±28pt Top-Down, ±24pt Left-to-Right) eliminating micro-jogs
// - Single-fabric 2-5 device centered horizontal bus row vs uniform 1-col left-rail tree
//   (multi-fabric or 6+ devices on one fabric, vertical rail at gwX + 10, zero bend)
// - Left-to-Right vertical splitter bar (`vcol`) with zero detour bends & zero chaining
// - Active-only filtering (strictly hides disconnected P2P peers & inactive/empty ports)
// - Wire styling (solid local LAN/router stubs, dashed Direct P2P/AURP/ARAP stubs,
//   dotted Relayed P2P stubs, and always-solid colored Level 2 -> Level 3 fabric spines)
// - Clean single-interface labels (`EtherTalk`, `LocalTalk`, `TCP/IP`, `ARAP Dial-In`),
//   appending interface suffix only when 2+ active ports share a fabric
// - OS-era Mac icon selection (ANA Gestalt('sysv') BCD, osVersion text, AFP version/machineType)
// - Dedicated printer service-icon suppression vs Macs sharing printers & Local Hub

import XCTest
@testable import AfterTalkClient

final class NetworkMapModelTests: XCTestCase {
    // MARK: - Invariant Helpers

    /// Verifies EVERY polyline segment in `layout.edges` and `layout.pulsePathsByNodeID`
    /// is strictly horizontal or vertical — ZERO diagonal segments.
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
                    "Diagonal segment on edge \(edgeLayout.id) seg \(i): (\(p1.x), \(p1.y)) -> (\(p2.x), \(p2.y))",
                    file: file,
                    line: line
                )
            }
        }
        for (nodeID, path) in layout.pulsePathsByNodeID {
            for i in 0..<max(0, path.count - 1) {
                let p1 = path[i]
                let p2 = path[i + 1]
                let isHorizontal = abs(p1.y - p2.y) < 0.001
                let isVertical = abs(p1.x - p2.x) < 0.001
                XCTAssertTrue(
                    isHorizontal || isVertical,
                    "Diagonal pulse segment for \(nodeID) seg \(i): (\(p1.x), \(p1.y)) -> (\(p2.x), \(p2.y))",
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

    /// Verifies both `.topDown` and `.leftToRight` satisfy strict orthogonality and zero overlaps.
    private func assertBothOrientationsValid(
        _ snapshot: NetworkMapSnapshot,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        for orientation in NetworkMapOrientation.allCases {
            let layout = NetworkMapLayoutEngine.layout(snapshot: snapshot, orientation: orientation)
            assertStrictlyOrthogonalEdges(layout, file: file, line: line)
            assertZeroNodeOverlaps(layout, file: file, line: line)
        }
    }

    // MARK: - Persistence Tests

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

    func testNetworkMapOrientationDefaultsToTopDownAndPersists() {
        let suiteName = "AfterTalkTests.NetworkMapOrientation.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Failed to create isolated UserDefaults suite")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertEqual(NetworkMapOrientation.userDefaultsKey, "networkMapOrientation")
        XCTAssertEqual(NetworkMapOrientation.load(from: defaults), .topDown)

        NetworkMapOrientation.save(.leftToRight, to: defaults)
        XCTAssertEqual(NetworkMapOrientation.load(from: defaults), .leftToRight)
        XCTAssertEqual(defaults.string(forKey: "networkMapOrientation"), "leftToRight")

        NetworkMapOrientation.save(.topDown, to: defaults)
        XCTAssertEqual(NetworkMapOrientation.load(from: defaults), .topDown)
    }

    // MARK: - Clean Single-Interface vs Multi-Interface Labels

    func testCleanSingleInterfaceLabelsAndMultiEtherTalkDisambiguation() {
        // Single active EtherTalk + single LocalTalk + TCP/IP -> clean labels with ZERO suffix!
        let singleInput = NetworkMapInput(
            hubName: "Eric's MacBook Pro",
            localPorts: [
                NetworkMapPortInput(id: "port:etherTalk:en0", label: "EtherTalk (en0)", fabric: .etherTalk, interfaceName: "en0"),
                NetworkMapPortInput(id: "port:localTalk:tt0", label: "TashTalk USB", fabric: .localTalk, interfaceName: "tashtalk:/dev/cu.usbserial-1"),
            ],
            nbpEntities: [
                NetworkMapNBPEntityInput(id: "e1", object: "Mac9", type: "AFPServer", network: 100, node: 10, socket: 250, interfaceName: "en0", isAFP: true),
                NetworkMapNBPEntityInput(id: "e2", object: "Mac Plus", type: "AFPServer", network: 200, node: 20, socket: 254, interfaceName: "tashtalk:/dev/cu.usbserial-1", isAFP: true),
            ],
            tcpServers: [
                NetworkMapTCPServerInput(id: "t1", name: "Mac mini G4", host: "192.168.1.40", port: 548, transportKind: "bonjour"),
            ]
        )

        let singleSnap = NetworkMapSnapshot.build(from: singleInput)
        XCTAssertEqual(singleSnap.hub.title, "Eric's MacBook Pro")
        let singlePortTitles = Set(singleSnap.nodes.filter { $0.kind == .localPort }.map(\.title))
        XCTAssertEqual(singlePortTitles, ["EtherTalk", "LocalTalk", "TCP/IP"])

        // 2+ active EtherTalk interfaces simultaneously -> append `(en0)` and `(en1)`!
        let dualEthInput = NetworkMapInput(
            hubName: "Lab Router",
            localPorts: [
                NetworkMapPortInput(id: "port:etherTalk:en0", label: "EtherTalk (en0)", fabric: .etherTalk, interfaceName: "en0"),
                NetworkMapPortInput(id: "port:etherTalk:en1", label: "EtherTalk (en1)", fabric: .etherTalk, interfaceName: "en1"),
            ],
            nbpEntities: [
                NetworkMapNBPEntityInput(id: "e1", object: "Quadra 800", type: "AFPServer", network: 100, node: 10, socket: 250, interfaceName: "en0", isAFP: true),
                NetworkMapNBPEntityInput(id: "e2", object: "PowerMac G4", type: "AFPServer", network: 101, node: 11, socket: 250, interfaceName: "en1", isAFP: true),
            ]
        )
        let dualSnap = NetworkMapSnapshot.build(from: dualEthInput)
        let dualPortTitles = Set(dualSnap.nodes.filter { $0.kind == .localPort }.map(\.title))
        XCTAssertEqual(dualPortTitles, ["EtherTalk (en0)", "EtherTalk (en1)"])
        assertBothOrientationsValid(dualSnap)
    }

    // MARK: - Active-Only Filtering (Hide Disconnected Peers & Empty/Inactive Ports)

    func testActiveOnlyFilteringHidesDisconnectedP2PPeersAndEmptyPorts() {
        let input = NetworkMapInput(
            hubName: "AfterTalk",
            localPorts: [
                NetworkMapPortInput(id: "port:etherTalk:en0", label: "EtherTalk (en0)", fabric: .etherTalk, interfaceName: "en0", isActive: true),
                NetworkMapPortInput(id: "port:localTalk:ltoudp", label: "LocalTalk (LToUDP)", fabric: .localTalk, interfaceName: "ltoudp:239.192.76.84:1954", isActive: true),
                NetworkMapPortInput(id: "port:etherTalk:en2", label: "EtherTalk (en2)", fabric: .etherTalk, interfaceName: "en2", isActive: false),
            ],
            nbpEntities: [
                NetworkMapNBPEntityInput(id: "m1", object: "Quadra 650", type: "AFPServer", network: 65280, node: 42, socket: 250, interfaceName: "en0", isAFP: true),
                // Stale entity behind offline peer should be hidden too
                NetworkMapNBPEntityInput(id: "m2", object: "Ghost Mac", type: "AFPServer", network: 41099, node: 5, socket: 250, interfaceName: "p2p:offline-peer", isAFP: true),
            ],
            p2pPeers: [
                NetworkMapP2PPeerInput(peerID: "offline-peer", displayName: "Offline Bob", zoneName: "Bob", isConnected: false, virtualNetworks: [41099], remoteZones: ["Bob"]),
                NetworkMapP2PPeerInput(peerID: "online-peer", displayName: "Online Alice", zoneName: "Alice", isConnected: true, isRelayed: true, latencyMs: 58, remoteZones: ["Alice"]),
            ],
            arapClients: [
                NetworkMapARAPClientInput(id: "arap-off", label: "Disconnected PB", isConnected: false),
            ]
        )

        let snap = NetworkMapSnapshot.build(from: input)
        XCTAssertEqual(snap.activeFabrics, [.etherTalk, .p2p])
        XCTAssertNil(snap.nodes.first { $0.title == "Offline Bob" })
        XCTAssertNil(snap.nodes.first { $0.title == "Ghost Mac" })
        XCTAssertNil(snap.nodes.first { $0.title.contains("LocalTalk") })
        XCTAssertNil(snap.nodes.first { $0.title == "ARAP Dial-In" })
        XCTAssertNotNil(snap.nodes.first { $0.title == "Online Alice" && $0.isRelayed })
        assertBothOrientationsValid(snap)
    }

    // MARK: - OS-Era Computer Icon Selection

    func testOSEraComputerIconResolution() {
        // 1. Authoritative ANA Gestalt('sysv') BCD
        XCTAssertEqual(
            NetworkMapSnapshot.resolveDeviceIcon(capabilities: [.afp, .ana], fabric: .etherTalk, osVersionBCD: 0x0608),
            .macSystem6
        )
        XCTAssertEqual(
            NetworkMapSnapshot.resolveDeviceIcon(capabilities: [.afp, .ana], fabric: .etherTalk, osVersionBCD: 0x0755),
            .macSystem7
        )
        XCTAssertEqual(
            NetworkMapSnapshot.resolveDeviceIcon(capabilities: [.afp, .ana], fabric: .etherTalk, osVersionBCD: 0x0860),
            .macOS8
        )
        XCTAssertEqual(
            NetworkMapSnapshot.resolveDeviceIcon(capabilities: [.afp], fabric: .p2p, osVersion: "Mac OS 8.6"),
            .macOS8
        )
        XCTAssertEqual(
            NetworkMapSnapshot.resolveDeviceIcon(capabilities: [.afp, .ana], fabric: .etherTalk, osVersionBCD: 0x0922),
            .macOS9
        )
        XCTAssertEqual(
            NetworkMapSnapshot.resolveDeviceIcon(capabilities: [.afp, .ana], fabric: .etherTalk, osVersionBCD: 0x104B),
            .fileServer
        )

        // 2. AFP version & machineType fallbacks
        XCTAssertEqual(
            NetworkMapSnapshot.resolveDeviceIcon(capabilities: [.afp], fabric: .localTalk, afpVersions: ["AFPVersion 2.0"]),
            .macSystem6
        )
        XCTAssertEqual(
            NetworkMapSnapshot.resolveDeviceIcon(capabilities: [.afp], fabric: .etherTalk, afpVersions: ["AFPVersion 2.1"]),
            .macSystem7
        )
        XCTAssertEqual(
            NetworkMapSnapshot.resolveDeviceIcon(capabilities: [.afp], fabric: .etherTalk, afpVersions: ["AFP2.2"]),
            .macOS9
        )
        XCTAssertEqual(
            NetworkMapSnapshot.resolveDeviceIcon(capabilities: [.afp], fabric: .etherTalk, machineType: "Netatalk3.1.18"),
            .fileServer
        )
        XCTAssertEqual(
            NetworkMapSnapshot.resolveDeviceIcon(capabilities: [.afp], fabric: .tcpIP, afpVersions: ["AFPX03", "AFP3.4"]),
            .fileServer
        )

        // 3. Default Classic Mac -> System 7 Happy Mac; dedicated LaserWriter -> .printer; ImageWriter -> .imageWriter
        XCTAssertEqual(
            NetworkMapSnapshot.resolveDeviceIcon(capabilities: [.afp], fabric: .etherTalk),
            .macSystem7
        )
        XCTAssertEqual(
            NetworkMapSnapshot.resolveDeviceIcon(capabilities: [.pap], fabric: .etherTalk),
            .printer
        )
        XCTAssertEqual(
            NetworkMapSnapshot.resolveDeviceIcon(capabilities: [.pap], fabric: .etherTalk, rawServiceNames: ["LaserWriter"]),
            .printer
        )
        XCTAssertEqual(
            NetworkMapSnapshot.resolveDeviceIcon(capabilities: [.pap], fabric: .localTalk, rawServiceNames: ["ImageWriter"]),
            .imageWriter
        )
        XCTAssertEqual(
            NetworkMapSnapshot.resolveDeviceIcon(capabilities: [.pap], fabric: .localTalk, rawServiceNames: ["ImageWriter II"]),
            .imageWriter
        )
        XCTAssertEqual(
            NetworkMapSnapshot.resolveDeviceIcon(capabilities: [.pap], fabric: .localTalk, rawServiceNames: ["LQ"]),
            .imageWriter
        )
        XCTAssertEqual(
            NetworkMapSnapshot.resolveDeviceIcon(capabilities: [.pap], fabric: .etherTalk, rawServiceNames: ["DeskWriter"]),
            .styleWriter
        )
    }

    func testImageWriterVsLaserWriterIconResolutionInSnapshotBuild() {
        XCTAssertTrue(NetworkMapSnapshot.isImageWriterNBPType("ImageWriter"))
        XCTAssertTrue(NetworkMapSnapshot.isImageWriterNBPType("imagewriter"))
        XCTAssertTrue(NetworkMapSnapshot.isImageWriterNBPType("ImageWriter II"))
        XCTAssertTrue(NetworkMapSnapshot.isImageWriterNBPType("LQ"))
        XCTAssertTrue(NetworkMapSnapshot.isImageWriterNBPType("ImageWriter LQ"))
        XCTAssertFalse(NetworkMapSnapshot.isImageWriterNBPType("LaserWriter"))
        XCTAssertFalse(NetworkMapSnapshot.isImageWriterNBPType("DeskWriter"))
        XCTAssertFalse(NetworkMapSnapshot.isImageWriterNBPType("ColorStyleWriter2400"))

        let input = NetworkMapInput(
            hubName: "AfterTalk",
            localPorts: [
                NetworkMapPortInput(id: "port:etherTalk:en0", label: "EtherTalk", fabric: .etherTalk, interfaceName: "en0"),
                NetworkMapPortInput(id: "port:localTalk:tt0", label: "LocalTalk", fabric: .localTalk, interfaceName: "tashtalk:/dev/cu.usbserial-1"),
            ],
            nbpEntities: [
                NetworkMapNBPEntityInput(
                    id: "lw-1",
                    object: "LaserWriter 16/600 PS",
                    type: "LaserWriter",
                    zone: "Engineering",
                    network: 100,
                    node: 71,
                    socket: 129,
                    interfaceName: "en0",
                    isPrinter: true
                ),
                NetworkMapNBPEntityInput(
                    id: "iw-1",
                    object: "ImageWriter II",
                    type: "ImageWriter",
                    zone: "LocalTalk",
                    network: 200,
                    node: 44,
                    socket: 250,
                    interfaceName: "tashtalk:/dev/cu.usbserial-1",
                    isPrinter: true
                ),
                NetworkMapNBPEntityInput(
                    id: "iw-lq",
                    object: "Office LQ",
                    type: "LQ",
                    zone: "LocalTalk",
                    network: 200,
                    node: 45,
                    socket: 249,
                    interfaceName: "tashtalk:/dev/cu.usbserial-1",
                    isPrinter: true
                ),
            ]
        )

        let snap = NetworkMapSnapshot.build(from: input)

        let lw = snap.nodes.first { $0.title == "LaserWriter 16/600 PS" }
        XCTAssertNotNil(lw)
        XCTAssertEqual(lw?.icon, .printer)
        XCTAssertTrue(lw?.isDedicatedPrinter ?? false)
        XCTAssertTrue(lw?.visibleCardServices.isEmpty ?? false)

        let iw2 = snap.nodes.first { $0.title == "ImageWriter II" }
        XCTAssertNotNil(iw2)
        XCTAssertEqual(iw2?.icon, .imageWriter)
        XCTAssertTrue(iw2?.isDedicatedPrinter ?? false)
        XCTAssertTrue(iw2?.visibleCardServices.isEmpty ?? false)

        let iwlq = snap.nodes.first { $0.title == "Office LQ" }
        XCTAssertNotNil(iwlq)
        XCTAssertEqual(iwlq?.icon, .imageWriter)
        XCTAssertTrue(iwlq?.isDedicatedPrinter ?? false)
        XCTAssertTrue(iwlq?.visibleCardServices.isEmpty ?? false)

        assertBothOrientationsValid(snap)
    }

    // MARK: - Dedicated Printer Service-Icon Suppression & Multi-Service Deduplication

    func testDedicatedPrinterHidesMiniPrinterIconWhileMacSharingPrinterAndHubKeepIt() {
        let input = NetworkMapInput(
            hubName: "Mac Studio",
            activeHubServices: ["AFP", "PAP", "MacIP", "P2P"],
            localPorts: [
                NetworkMapPortInput(id: "port:etherTalk:en0", label: "EtherTalk (en0)", fabric: .etherTalk, interfaceName: "en0"),
            ],
            nbpEntities: [
                // Mac sharing both AFP and Color StyleWriter (GrayShare) on 65280.128
                NetworkMapNBPEntityInput(id: "a1", object: "Quadra 800", type: "AFPServer", network: 65280, node: 128, socket: 250, interfaceName: "en0", isAFP: true),
                NetworkMapNBPEntityInput(id: "a2", object: "Color StyleWriter", type: "GrayShare", network: 65280, node: 128, socket: 130, interfaceName: "en0", isPrinter: true),
                // Standalone dedicated LaserWriter on 65280.71
                NetworkMapNBPEntityInput(id: "p1", object: "LaserWriter IIg", type: "LaserWriter", network: 65280, node: 71, socket: 129, interfaceName: "en0", isPrinter: true),
            ],
            remoteControlHosts: [
                NetworkMapRemoteHostInput(id: "ana-q800", name: "Quadra 800", network: 65280, node: 128, interfaceName: "en0", hasANA: true, osVersionBCD: 0x0922),
            ]
        )

        let snap = NetworkMapSnapshot.build(from: input)

        // Hub keeps mini printer icon alongside AFP, MacIP, and P2P Peering
        XCTAssertTrue(snap.hub.visibleCardServices.contains(.afp))
        XCTAssertTrue(snap.hub.visibleCardServices.contains(.pap))
        XCTAssertTrue(snap.hub.visibleCardServices.contains(.macIP))
        XCTAssertTrue(snap.hub.visibleCardServices.contains(.p2p))

        // Mac sharing printer keeps mini printer icon alongside AFP and ANA + picks Mac OS 9 icon
        let q800 = snap.nodes.first { $0.title == "Quadra 800" }
        XCTAssertNotNil(q800)
        XCTAssertEqual(q800?.icon, .macBeigeTower)
        XCTAssertFalse(q800?.isDedicatedPrinter ?? true)
        XCTAssertTrue(q800?.visibleCardServices.contains(.afp) ?? false)
        XCTAssertTrue(q800?.visibleCardServices.contains(.pap) ?? false)
        XCTAssertTrue(q800?.visibleCardServices.contains(.ana) ?? false)

        // Dedicated LaserWriter suppresses redundant mini printer icon
        let lw = snap.nodes.first { $0.title == "LaserWriter IIg" }
        XCTAssertNotNil(lw)
        XCTAssertEqual(lw?.icon, .printer)
        XCTAssertTrue(lw?.isDedicatedPrinter ?? false)
        XCTAssertTrue(lw?.visibleCardServices.isEmpty ?? false)
    }

    // MARK: - Top-Down Horizontal Bus Row vs Uniform 1-Col Left-Rail & Center Snap-Align

    func testTopDownSingleFabricFourDevicesUsesCenteredHorizontalBusRowWithTapDots() {
        let nbp: [NetworkMapNBPEntityInput] = (1...4).map { i in
            NetworkMapNBPEntityInput(
                id: "eth-\(i)",
                object: "Mac #\(i)",
                type: "AFPServer",
                network: 100,
                node: UInt8(10 + i),
                socket: 250,
                interfaceName: "en0",
                isAFP: true
            )
        }
        let input = NetworkMapInput(
            hubName: "AfterTalk",
            localPorts: [NetworkMapPortInput(id: "port:etherTalk:en0", label: "EtherTalk", fabric: .etherTalk, interfaceName: "en0")],
            nbpEntities: nbp
        )
        let snap = NetworkMapSnapshot.build(from: input)
        let td = NetworkMapLayoutEngine.layout(snapshot: snap, orientation: .topDown)

        assertStrictlyOrthogonalEdges(td)
        assertZeroNodeOverlaps(td)

        // All 4 devices sit on the exact same horizontal row (identical Y)
        let devLayouts = td.nodes.filter { $0.node.kind == .localDevice }
        XCTAssertEqual(devLayouts.count, 4)
        let uniqueYs = Set(devLayouts.map { Int($0.rect.minY.rounded()) })
        XCTAssertEqual(uniqueYs.count, 1, "Single fabric with 2-5 devices must render as a centered horizontal bus row")

        // Every device tap gets a crisp 5x5 tap dot (4 devices -> 4 tap dots, ZERO on trunk)
        XCTAssertEqual(td.tapDots.count, 4)

        // Left-to-Right uses vertical splitter bar (`vcol`) -> all 4 devices share same X, distinct Y
        let lr = NetworkMapLayoutEngine.layout(snapshot: snap, orientation: .leftToRight)
        assertStrictlyOrthogonalEdges(lr)
        assertZeroNodeOverlaps(lr)
        let lrDevs = lr.nodes.filter { $0.node.kind == .localDevice }
        XCTAssertEqual(Set(lrDevs.map { Int($0.rect.minX.rounded()) }).count, 1)
        XCTAssertEqual(Set(lrDevs.map { Int($0.rect.minY.rounded()) }).count, 4)
        XCTAssertEqual(lr.tapDots.count, 4)
    }

    func testTopDownUniformLeftRailTreeAndCenterSnapAlign() {
        // Multi-fabric (3 branches: EtherTalk 3 devs, LocalTalk 2 devs, Direct P2P 2 devs)
        // forces uniform 1-col left-rail tree in Top-Down AND snaps middle gateway within ±28pt of x=0!
        let input = NetworkMapInput(
            hubName: "AfterTalk",
            localPorts: [
                NetworkMapPortInput(id: "port:etherTalk:en0", label: "EtherTalk", fabric: .etherTalk, interfaceName: "en0"),
                NetworkMapPortInput(id: "port:localTalk:tt0", label: "LocalTalk", fabric: .localTalk, interfaceName: "tashtalk:/dev/cu.usbserial-1"),
            ],
            nbpEntities: [
                NetworkMapNBPEntityInput(id: "e1", object: "Mac A", type: "AFPServer", network: 100, node: 10, socket: 250, interfaceName: "en0", isAFP: true),
                NetworkMapNBPEntityInput(id: "e2", object: "Mac B", type: "AFPServer", network: 100, node: 11, socket: 250, interfaceName: "en0", isAFP: true),
                NetworkMapNBPEntityInput(id: "e3", object: "Mac C", type: "AFPServer", network: 100, node: 12, socket: 250, interfaceName: "en0", isAFP: true),
                NetworkMapNBPEntityInput(id: "l1", object: "SE/30", type: "AFPServer", network: 200, node: 20, socket: 254, interfaceName: "tashtalk:/dev/cu.usbserial-1", isAFP: true),
                NetworkMapNBPEntityInput(id: "l2", object: "Mac Plus", type: "AFPServer", network: 200, node: 21, socket: 254, interfaceName: "tashtalk:/dev/cu.usbserial-1", isAFP: true),
                NetworkMapNBPEntityInput(id: "p1", object: "Mac IIci", type: "AFPServer", zone: "Studio", network: 41000, node: 10, socket: 254, interfaceName: "p2p:ruby", isAFP: true),
                NetworkMapNBPEntityInput(id: "p2", object: "Quadra 700", type: "AFPServer", zone: "Studio", network: 41000, node: 11, socket: 254, interfaceName: "p2p:ruby", isAFP: true),
            ],
            p2pPeers: [
                NetworkMapP2PPeerInput(peerID: "ruby", displayName: "Ruby PowerMac", zoneName: "Studio", isConnected: true, isRelayed: false, latencyMs: 18, virtualNetworks: [41000]),
            ]
        )

        let snap = NetworkMapSnapshot.build(from: input)
        let td = NetworkMapLayoutEngine.layout(snapshot: snap, orientation: .topDown)
        assertStrictlyOrthogonalEdges(td)
        assertZeroNodeOverlaps(td)

        // Verify flush-left vertical rail at `gwX + 10` (ZERO horizontal bend!) for every branch
        let ethGw = td.nodes.first { $0.node.title == "EtherTalk" }!
        let ethRailEdges = td.edges.filter { $0.id.hasPrefix("rail:\(ethGw.id):") }
        XCTAssertEqual(ethRailEdges.count, 3)
        for seg in ethRailEdges {
            XCTAssertEqual(seg.points[0].x, ethGw.rect.minX + NetworkMapLayoutEngine.spineOffsetX, accuracy: 0.5)
            XCTAssertEqual(seg.points[1].x, ethGw.rect.minX + NetworkMapLayoutEngine.spineOffsetX, accuracy: 0.5)
        }

        // Verify Center Snap-Align: LocalTalk gateway sits right near x=0, so both hub card center & drop X snap cleanly!
        let tdHub = td.nodes.first { $0.node.kind == .hub }!
        let ltGw = td.nodes.first { $0.node.title == "LocalTalk" }!
        let hubDropEdge = td.edges.first { $0.id == "trunk:td:hub-drop" }!
        XCTAssertLessThanOrEqual(abs(ltGw.rect.midX), NetworkMapLayoutEngine.topDownSnapThreshold)
        XCTAssertEqual(hubDropEdge.points[0].x, ltGw.rect.midX, accuracy: 0.5, "Hub drop must snap to nearby gateway center with ZERO micro-jog!")
        XCTAssertEqual(tdHub.rect.midX, hubDropEdge.points[0].x, accuracy: 0.5, "Hub card must shift to match hubDropX so the trunk exits dead-center!")
        // Exactly 1 schematic junction dot at the center hub split (outer 90° corners stay clean)
        let tdTrunkDots = td.tapDots.filter(\.isTrunk)
        XCTAssertEqual(tdTrunkDots.count, 1)
        XCTAssertEqual(tdTrunkDots[0].x, hubDropEdge.points[1].x, accuracy: 0.5)
        XCTAssertEqual(tdTrunkDots[0].y, hubDropEdge.points[1].y, accuracy: 0.5)

        // Verify Left-to-Right vertical center snap-align too
        let lr = NetworkMapLayoutEngine.layout(snapshot: snap, orientation: .leftToRight)
        assertStrictlyOrthogonalEdges(lr)
        assertZeroNodeOverlaps(lr)
        let lrHub = lr.nodes.first { $0.node.kind == .hub }!
        let lrHubExit = lr.edges.first { $0.id == "trunk:lr:hub-exit" }!
        let lrGateways = lr.nodes.filter { $0.node.kind.isGateway }
        if let near = lrGateways.first(where: { abs($0.rect.midY) <= NetworkMapLayoutEngine.leftRightSnapThreshold }) {
            XCTAssertEqual(lrHubExit.points[0].y, near.rect.midY, accuracy: 0.5)
            XCTAssertEqual(lrHub.rect.midY, lrHubExit.points[0].y, accuracy: 0.5, "Hub card must shift to match hubDropY so the trunk exits dead-center!")
        }
        let lrTrunkDots = lr.tapDots.filter(\.isTrunk)
        let lrMinY = lrGateways.map(\.rect.midY).min()!
        let lrMaxY = lrGateways.map(\.rect.midY).max()!
        let lrExpectedInteriorYs: [Double] = ([lrHubExit.points[1].y] + lrGateways.map(\.rect.midY))
            .filter { $0 > lrMinY + 0.5 && $0 < lrMaxY - 0.5 }
            .reduce(into: [Double]()) { acc, y in
                if !acc.contains(where: { abs($0 - y) <= 0.5 }) { acc.append(y) }
            }
        XCTAssertEqual(lrTrunkDots.count, lrExpectedInteriorYs.count, "Every interior L-R trunk T/cross split gets one dot; outer 90° elbows stay clean")
        for (dot, expectedY) in zip(lrTrunkDots, lrExpectedInteriorYs) {
            XCTAssertEqual(dot.x, lrHubExit.points[1].x, accuracy: 0.5)
            XCTAssertEqual(dot.y, expectedY, accuracy: 0.5)
        }
        XCTAssertFalse(lrTrunkDots.contains { abs($0.y - lrMinY) <= 0.5 || abs($0.y - lrMaxY) <= 0.5 }, "Outer L-R 90° elbows must never have trunk dots")

        // Verify 2-gateway T-split gets exactly 1 center trunk dot in both orientations
        let mixedInput = NetworkMapInput(
            hubName: "AfterTalk",
            localPorts: [
                NetworkMapPortInput(id: "port:etherTalk:en0", label: "EtherTalk", fabric: .etherTalk, interfaceName: "en0"),
                NetworkMapPortInput(id: "port:localTalk:tt0", label: "LocalTalk", fabric: .localTalk, interfaceName: "tashtalk:/dev/cu.usbserial-1"),
            ],
            nbpEntities: [
                NetworkMapNBPEntityInput(id: "e1", object: "LaserWriter", type: "LaserWriter", network: 100, node: 10, socket: 129, interfaceName: "en0", isPrinter: true),
                NetworkMapNBPEntityInput(id: "e2", object: "Quadra 800", type: "AFPServer", network: 100, node: 11, socket: 250, interfaceName: "en0", isAFP: true),
                NetworkMapNBPEntityInput(id: "l1", object: "Macintosh SE/30", type: "AFPServer", network: 200, node: 20, socket: 254, interfaceName: "tashtalk:/dev/cu.usbserial-1", isAFP: true),
            ]
        )
        let mixedSnap = NetworkMapSnapshot.build(from: mixedInput)
        let mixedTD = NetworkMapLayoutEngine.layout(snapshot: mixedSnap, orientation: .topDown)
        XCTAssertEqual(mixedTD.tapDots.filter(\.isTrunk).count, 1, "2-gateway T-junction must emit 1 center trunk split dot")
        let tdFirstDevYs = Dictionary(grouping: mixedTD.nodes.filter { $0.node.kind.isDevice }, by: { $0.node.parentID ?? "" })
            .values
            .compactMap { group in group.map(\.rect.minY).min() }
        XCTAssertEqual(Set(tdFirstDevYs.map { Int($0.rounded()) }).count, 1, "Top-Down first Level-3 device cards must share exact same Y across single and stacked branches")

        let mixedLR = NetworkMapLayoutEngine.layout(snapshot: mixedSnap, orientation: .leftToRight)
        XCTAssertEqual(mixedLR.tapDots.filter(\.isTrunk).count, 1, "2-gateway L-R T-junction must emit 1 center trunk split dot")
        let lrDevXs = mixedLR.nodes.filter { $0.node.kind.isDevice }.map { Int($0.rect.minX.rounded()) }
        XCTAssertEqual(Set(lrDevXs).count, 1, "Left-to-Right ALL Level-3 device cards must share exact same X across single and multi-device branches")

        // Verify 6+ devices on a single fabric ALSO switches to uniform 1-col left-rail in Top-Down
        let sevenEth = NetworkMapInput(
            hubName: "AfterTalk",
            localPorts: [NetworkMapPortInput(id: "port:etherTalk:en0", label: "EtherTalk", fabric: .etherTalk, interfaceName: "en0")],
            nbpEntities: (1...7).map { i in
                NetworkMapNBPEntityInput(id: "e\(i)", object: "Mac \(i)", type: "AFPServer", network: 100, node: UInt8(10 + i), socket: 250, interfaceName: "en0", isAFP: true)
            }
        )
        let sevenSnap = NetworkMapSnapshot.build(from: sevenEth)
        let sevenTD = NetworkMapLayoutEngine.layout(snapshot: sevenSnap, orientation: .topDown)
        assertStrictlyOrthogonalEdges(sevenTD)
        assertZeroNodeOverlaps(sevenTD)
        let sevenDevs = sevenTD.nodes.filter { $0.node.kind == .localDevice }
        XCTAssertEqual(Set(sevenDevs.map { Int($0.rect.minX.rounded()) }).count, 1, "6+ devices on one fabric must use uniform 1-col left-rail")
        XCTAssertEqual(sevenTD.tapDots.count, 7)
        XCTAssertTrue(sevenTD.tapDots.filter(\.isTrunk).isEmpty, "Single-gateway Top-Down straight trunk must remain dot-free")
        let sevenLR = NetworkMapLayoutEngine.layout(snapshot: sevenSnap, orientation: .leftToRight)
        XCTAssertTrue(sevenLR.tapDots.filter(\.isTrunk).isEmpty, "Single-gateway Left-to-Right straight trunk must remain dot-free")
    }

    // MARK: - Wire Styling (Solid Local Stubs, Dashed Remote Stubs, Dotted Relayed P2P Stub, Always-Solid Fabric Spines)

    func testWireStylingForDirectVsRelayedP2PAndAllFabrics() {
        let input = NetworkMapInput(
            hubName: "Studio Mac",
            localPorts: [
                NetworkMapPortInput(id: "port:etherTalk:en0", label: "EtherTalk", fabric: .etherTalk, interfaceName: "en0"),
                NetworkMapPortInput(id: "port:localTalk:tt0", label: "LocalTalk", fabric: .localTalk, interfaceName: "tashtalk:/dev/cu.usbserial-1"),
            ],
            nbpEntities: [
                NetworkMapNBPEntityInput(id: "e1", object: "Mac9", type: "AFPServer", network: 100, node: 42, socket: 250, interfaceName: "en0", isAFP: true),
                NetworkMapNBPEntityInput(id: "l1", object: "SE/30", type: "AFPServer", network: 200, node: 42, socket: 254, interfaceName: "tashtalk:/dev/cu.usbserial-1", isAFP: true),
                NetworkMapNBPEntityInput(id: "p1", object: "Direct Mac", type: "AFPServer", zone: "DirectZone", network: 41001, node: 10, socket: 254, interfaceName: "p2p:direct", isAFP: true),
                NetworkMapNBPEntityInput(id: "p2", object: "Relayed Mac", type: "AFPServer", zone: "RelayZone", network: 41002, node: 10, socket: 254, interfaceName: "p2p:relayed", isAFP: true),
                NetworkMapNBPEntityInput(id: "r1", object: "Museum Server", type: "AFPServer", zone: "Museum", network: 301, node: 9, socket: 254, interfaceName: "aurp:gw1", isAFP: true),
                NetworkMapNBPEntityInput(id: "r2", object: "Lab Annex", type: "AFPServer", zone: "Annex", network: 401, node: 9, socket: 254, interfaceName: "en0", isAFP: true),
            ],
            tcpServers: [
                NetworkMapTCPServerInput(id: "t1", name: "Mac mini G4", host: "192.168.1.40", port: 548),
            ],
            p2pPeers: [
                NetworkMapP2PPeerInput(peerID: "direct", displayName: "Ruby PowerMac", zoneName: "DirectZone", isConnected: true, isRelayed: false, latencyMs: 18, virtualNetworks: [41001]),
                NetworkMapP2PPeerInput(peerID: "relayed", displayName: "Amber Quadra", zoneName: "RelayZone", isConnected: true, isRelayed: true, latencyMs: 64, virtualNetworks: [41002]),
            ],
            routerGateways: [
                NetworkMapRouterGatewayInput(id: "gw1", label: "AURP Tunnel", isAURP: true, portID: "aurp:gw1", hopCount: 2, networkRanges: [(300, 310)], zones: ["Museum"]),
                NetworkMapRouterGatewayInput(id: "gw2", label: "Local RTMP Router", isAURP: false, portID: "en0", hopCount: 1, networkRanges: [(400, 410)], zones: ["Annex"]),
            ],
            arapClients: [
                NetworkMapARAPClientInput(id: "arap-1", label: "PowerBook 1400", protocolLabel: "ARAP 2.0", addressDisplay: "500.2", zone: "Dial-In", network: 500, node: 2),
            ]
        )

        let snap = NetworkMapSnapshot.build(from: input)
        XCTAssertEqual(snap.activeFabrics, NetworkMapFabric.allCases)
        assertBothOrientationsValid(snap)

        // Verify exact snapshot-level edge styles before layout
        XCTAssertEqual(snap.edges.first { $0.isTrunk && $0.toNodeID == "port:etherTalk:en0" }?.style, .solid)
        XCTAssertEqual(snap.edges.first { $0.isTrunk && $0.toNodeID == "port:localTalk:tt0" }?.style, .solid)
        XCTAssertEqual(snap.edges.first { $0.isTrunk && $0.toNodeID == "port:tcpIP:tcp" }?.style, .solid)
        // Local RTMP router learned on `en0` now attaches beneath `port:etherTalk:en0` with a solid link!
        let localRouterEdge = snap.edges.first { $0.toNodeID == "router:gw2" }
        XCTAssertEqual(localRouterEdge?.fromNodeID, "port:etherTalk:en0")
        XCTAssertEqual(localRouterEdge?.isTrunk, false)
        XCTAssertEqual(localRouterEdge?.style, .solid)
        XCTAssertEqual(snap.edges.first { $0.isTrunk && $0.toNodeID == "p2p:direct" }?.style, .dashed)
        XCTAssertEqual(snap.edges.first { $0.isTrunk && $0.toNodeID == "router:gw1" }?.style, .dashed)
        XCTAssertEqual(snap.edges.first { $0.isTrunk && $0.toNodeID == NetworkMapSnapshot.arapGatewayNodeID }?.style, .dashed)
        XCTAssertEqual(snap.edges.first { $0.isTrunk && $0.toNodeID == "p2p:relayed" }?.style, .dotted)
        XCTAssertTrue(
            snap.edges.filter { !$0.isTrunk }.allSatisfy { $0.style == .solid },
            "All non-trunk fabric & downstream router edges must be solid"
        )

        // Verify routed edge styles in BOTH Top-Down and Left-to-Right orientations
        for orientation in NetworkMapOrientation.allCases {
            let layout = NetworkMapLayoutEngine.layout(snapshot: snap, orientation: orientation)

            // Hub -> local interfaces stubs are SOLID; downstream RTMP router sits under EtherTalk with a SOLID link
            XCTAssertEqual(layout.edges.first { $0.edge.isTrunk && $0.edge.toNodeID == "port:etherTalk:en0" }?.edge.style, .solid, "EtherTalk stub in \(orientation)")
            XCTAssertEqual(layout.edges.first { $0.edge.isTrunk && $0.edge.toNodeID == "port:localTalk:tt0" }?.edge.style, .solid, "LocalTalk stub in \(orientation)")
            XCTAssertEqual(layout.edges.first { $0.edge.isTrunk && $0.edge.toNodeID == "port:tcpIP:tcp" }?.edge.style, .solid, "TCP/IP stub in \(orientation)")
            XCTAssertEqual(layout.edges.first { !$0.edge.isTrunk && $0.edge.toNodeID == "router:gw2" }?.edge.style, .solid, "Downstream RTMP router edge in \(orientation)")

            // Hub -> Direct P2P / AURP Router / ARAP Dial-In stubs are DASHED
            XCTAssertEqual(layout.edges.first { $0.edge.isTrunk && $0.edge.toNodeID == "p2p:direct" }?.edge.style, .dashed, "Direct P2P stub in \(orientation)")
            XCTAssertEqual(layout.edges.first { $0.edge.isTrunk && $0.edge.toNodeID == "router:gw1" }?.edge.style, .dashed, "AURP router stub in \(orientation)")
            XCTAssertEqual(layout.edges.first { $0.edge.isTrunk && $0.edge.toNodeID == NetworkMapSnapshot.arapGatewayNodeID }?.edge.style, .dashed, "ARAP stub in \(orientation)")

            // Hub -> Relayed P2P stub is DOTTED
            XCTAssertEqual(layout.edges.first { $0.edge.isTrunk && $0.edge.toNodeID == "p2p:relayed" }?.edge.style, .dotted, "Relayed P2P stub in \(orientation)")

            // ALL Level 2 -> Level 3 Gateway/Peer -> Device edges (including under P2P, Router, ARAP) are SOLID
            let fabricEdges = layout.edges.filter { !$0.edge.isTrunk }
            XCTAssertFalse(fabricEdges.isEmpty)
            for fabric in NetworkMapFabric.allCases {
                let edgesForFabric = fabricEdges.filter { $0.edge.fabric == fabric }
                XCTAssertFalse(edgesForFabric.isEmpty, "Expected fabric edges for \(fabric) in \(orientation)")
                XCTAssertTrue(
                    edgesForFabric.allSatisfy { $0.edge.style == .solid },
                    "All Level 2 -> Level 3 edges for \(fabric) must be solid in \(orientation)"
                )
            }
        }

        // Single-gateway remote P2P map (solo Direct P2P and solo Relayed P2P) keeps a single uniform dashed/dotted hub->peer link
        for isRelayed in [false, true] {
            let soloSnap = NetworkMapSnapshot.build(from: NetworkMapInput(
                hubName: "Studio Mac",
                nbpEntities: [
                    NetworkMapNBPEntityInput(id: "solo-1", object: "PowerBook G3", type: "AFPServer", zone: "Alice", network: 41001, node: 10, socket: 254, interfaceName: "p2p:solo", isAFP: true),
                ],
                p2pPeers: [
                    NetworkMapP2PPeerInput(peerID: "solo", displayName: "Alice", zoneName: "Alice", isConnected: true, isRelayed: isRelayed, virtualNetworks: [41001]),
                ]
            ))
            let expectedStubStyle: NetworkMapEdgeStyle = isRelayed ? .dotted : .dashed
            for orientation in NetworkMapOrientation.allCases {
                let layout = NetworkMapLayoutEngine.layout(snapshot: soloSnap, orientation: orientation)
                assertStrictlyOrthogonalEdges(layout)
                assertZeroNodeOverlaps(layout)
                let trunkEdges = layout.edges.filter { $0.edge.isTrunk }
                XCTAssertEqual(trunkEdges.count, 1, "Single remote gateway should emit one uniform trunk edge in \(orientation)")
                XCTAssertEqual(trunkEdges.first?.edge.style, expectedStubStyle)
                XCTAssertTrue(layout.edges.filter { !$0.edge.isTrunk }.allSatisfy { $0.edge.style == .solid })
            }
        }

        // ARAP Dial-In has a proper Level-2 gateway (`gw:arap`) with Level-3 `PowerBook 1400` hanging beneath it
        let arapGw = snap.nodes.first { $0.kind == .arapGateway }
        XCTAssertEqual(arapGw?.title, "ARAP Dial-In")
        let arapClient = snap.nodes.first { $0.kind == .arapClient }
        XCTAssertEqual(arapClient?.parentID, NetworkMapSnapshot.arapGatewayNodeID)
    }

    // MARK: - Dense 35+ Node Multi-Fabric Stress Test (Both Orientations)

    func testDense35NodeMultiFabricTopologyZeroOverlapsBothOrientations() {
        var nbpEntities: [NetworkMapNBPEntityInput] = []
        var macIPLeases: [NetworkMapMacIPLeaseInput] = []
        var tcpServers: [NetworkMapTCPServerInput] = []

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
        for i in 1...4 {
            tcpServers.append(NetworkMapTCPServerInput(
                id: "tcp-\(i)",
                name: "AppleShare IP #\(i)",
                host: "192.168.1.\(50 + i)",
                port: 548,
                transportKind: i % 2 == 0 ? "slp" : "bonjour"
            ))
        }
        for i in 1...3 {
            nbpEntities.append(NetworkMapNBPEntityInput(
                id: "p2p-a-\(i)", object: "Alice Mac \(i)", type: "AFPServer", zone: "Alice",
                network: 41001, node: UInt8(10 + i), socket: 254, interfaceName: "p2p:peer-a", isAFP: true
            ))
            nbpEntities.append(NetworkMapNBPEntityInput(
                id: "p2p-b-\(i)", object: "Bob Mac \(i)", type: "AFPServer", zone: "Bob",
                network: 41002, node: UInt8(10 + i), socket: 254, interfaceName: "p2p:peer-b", isAFP: true
            ))
        }
        for i in 1...4 {
            nbpEntities.append(NetworkMapNBPEntityInput(
                id: "rt-\(i)", object: "Lab Server \(i)", type: "AFPServer",
                zone: i <= 2 ? "Campus North" : "Campus South",
                network: i <= 2 ? 301 : 401, node: UInt8(40 + i), socket: 254,
                interfaceName: i <= 2 ? "aurp:gw1" : "en0", isAFP: true
            ))
        }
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
            activeHubServices: ["AFP", "PAP", "MacIP", "Time", "Router"],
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
        XCTAssertEqual(snap.deviceCount, 35)
        XCTAssertEqual(snap.activeFabrics, NetworkMapFabric.allCases)
        assertBothOrientationsValid(snap)

        // Verify pulse path interpolation reaches exact endpoints for every device in both orientations
        for orientation in NetworkMapOrientation.allCases {
            let layout = NetworkMapLayoutEngine.layout(snapshot: snap, orientation: orientation)
            for dev in snap.nodes where dev.kind.isDevice {
                guard let path = layout.wirePath(fromHubTo: dev.id) else {
                    XCTFail("Missing hub->device pulse path for \(dev.id) in \(orientation)")
                    continue
                }
                XCTAssertEqual(NetworkMapLayout.interpolate(path: path, at: 0.0), path.first)
                XCTAssertEqual(NetworkMapLayout.interpolate(path: path, at: 1.0), path.last)
            }
        }
    }

    // MARK: - #348 Clipboard Sync & Typing Capability Matrix

    func testNodeClipboardCapabilitiesMatchProtocols() {
        let ppcOnly = NetworkMapNode(
            id: "dev:ppc", kind: .localDevice, fabric: .etherTalk, icon: .macOS9,
            title: "PowerMac G4", subtitle: "", services: [.afp, .ppc]
        )
        XCTAssertTrue(ppcOnly.supportsClipboardSync)
        XCTAssertFalse(ppcOnly.supportsClipboardTyping)

        let anaOnly = NetworkMapNode(
            id: "dev:ana", kind: .localDevice, fabric: .etherTalk, icon: .macSystem7,
            title: "Quadra 700", subtitle: "", services: [.afp, .ana]
        )
        XCTAssertFalse(anaOnly.supportsClipboardSync)
        XCTAssertTrue(anaOnly.supportsClipboardTyping)

        let anaAndPPC = NetworkMapNode(
            id: "dev:anappc", kind: .localDevice, fabric: .etherTalk, icon: .macOS9,
            title: "Quadra 800", subtitle: "", services: [.afp, .ana, .ppc]
        )
        XCTAssertTrue(anaAndPPC.supportsClipboardSync)
        XCTAssertTrue(anaAndPPC.supportsClipboardTyping)

        let timbuktu = NetworkMapNode(
            id: "dev:tb", kind: .localDevice, fabric: .etherTalk, icon: .macSystem7,
            title: "SE/30", subtitle: "", services: [.timbuktu]
        )
        XCTAssertTrue(timbuktu.supportsClipboardSync)
        XCTAssertTrue(timbuktu.supportsClipboardTyping)

        let afpOnly = NetworkMapNode(
            id: "dev:afp", kind: .localDevice, fabric: .tcpIP, icon: .fileServer,
            title: "Netatalk", subtitle: "", services: [.afp]
        )
        XCTAssertFalse(afpOnly.supportsClipboardSync)
        XCTAssertFalse(afpOnly.supportsClipboardTyping)

        let printer = NetworkMapNode(
            id: "dev:prn", kind: .localDevice, fabric: .etherTalk, icon: .printer,
            title: "LaserWriter 16/600 PS", subtitle: "", services: [.pap]
        )
        XCTAssertFalse(printer.supportsClipboardSync)
        XCTAssertFalse(printer.supportsClipboardTyping)

        let hub = NetworkMapNode(
            id: NetworkMapSnapshot.hubNodeID, kind: .hub, fabric: .etherTalk, icon: .aftertalk,
            title: "AfterTalk", subtitle: "", services: [.afp, .ppc, .ana, .timbuktu]
        )
        XCTAssertFalse(hub.supportsClipboardSync)
        XCTAssertFalse(hub.supportsClipboardTyping)
    }

    // MARK: - Live Per-Node & Per-Interface Packet Counter Propagation

    func testNBPEntityAndPortPacketCountersPropagateWithoutMultiplication() {
        // System 7.5.5 registers 3 NBP entities on the same (65280, 142) address over wasm0;
        // merging them into one device card must preserve the exact per-node RX/TX counters
        // rather than multiplying by 3, while still adding any MacIP lease counter cleanly.
        let input = NetworkMapInput(
            hubName: "AfterTalk",
            localPorts: [
                NetworkMapPortInput(
                    id: "port:etherTalk:wasm0",
                    label: "EtherTalk (wasm0)",
                    fabric: .etherTalk,
                    interfaceName: "wasm0",
                    isActive: true,
                    rxPacketCounter: 18,
                    txPacketCounter: 24
                ),
            ],
            nbpEntities: [
                NetworkMapNBPEntityInput(
                    id: "s7-afp", object: "System 7.5.5", type: "AFPServer",
                    network: 65280, node: 142, socket: 250, interfaceName: "wasm0",
                    isAFP: true, rxPacketCounter: 10, txPacketCounter: 12
                ),
                NetworkMapNBPEntityInput(
                    id: "s7-ws", object: "System 7.5.5", type: "Workstation",
                    network: 65280, node: 142, socket: 4, interfaceName: "wasm0",
                    rxPacketCounter: 10, txPacketCounter: 12
                ),
                NetworkMapNBPEntityInput(
                    id: "s7-ppc", object: "System 7.5.5", type: "PPCToolBox",
                    network: 65280, node: 142, socket: 70, interfaceName: "wasm0",
                    rxPacketCounter: 10, txPacketCounter: 12
                ),
                NetworkMapNBPEntityInput(
                    id: "s6-ws", object: "System 6.0.8", type: "Workstation",
                    network: 65280, node: 88, socket: 4, interfaceName: "wasm0",
                    rxPacketCounter: 5, txPacketCounter: 4
                ),
            ],
            remoteControlHosts: [
                NetworkMapRemoteHostInput(
                    id: "rc-s7", name: "System 7.5.5", zone: "*",
                    network: 65280, node: 142, interfaceName: "wasm0",
                    hasANA: true, rxPacketCounter: 10, txPacketCounter: 12
                ),
            ],
            macIPLeases: [
                NetworkMapMacIPLeaseInput(
                    ipAddress: "10.0.2.201", network: 65280, node: 88,
                    interfaceName: "wasm0", packetCounter: 7
                ),
            ]
        )

        let snap = NetworkMapSnapshot.build(from: input)

        let portNode = snap.nodes.first { $0.id == "port:etherTalk:wasm0" }
        XCTAssertNotNil(portNode)
        XCTAssertEqual(portNode?.rxPacketCounter, 18)
        XCTAssertEqual(portNode?.txPacketCounter, 24)
        XCTAssertEqual(portNode?.packetCounter, 42)

        let sys7 = snap.nodes.first { $0.title == "System 7.5.5" }
        XCTAssertNotNil(sys7)
        XCTAssertEqual(sys7?.rxPacketCounter, 10)
        XCTAssertEqual(sys7?.txPacketCounter, 12)
        XCTAssertEqual(sys7?.packetCounter, 22)

        let sys6 = snap.nodes.first { $0.title == "System 6.0.8" }
        XCTAssertNotNil(sys6)
        XCTAssertEqual(sys6?.rxPacketCounter, 5)
        XCTAssertEqual(sys6?.txPacketCounter, 4)
        // 5 RX + 4 TX = 9 DDP peer packets + 7 MacIP lease packets = 16 total
        XCTAssertEqual(sys6?.packetCounter, 16)

        assertBothOrientationsValid(snap)
        for orientation in NetworkMapOrientation.allCases {
            let layout = NetworkMapLayoutEngine.layout(snapshot: snap, orientation: orientation)
            XCTAssertNotNil(layout.wirePath(fromHubTo: sys7!.id))
            XCTAssertNotNil(layout.wirePath(fromHubTo: sys6!.id))
            XCTAssertNotNil(layout.wirePath(fromHubTo: portNode!.id))
        }
    }

    // MARK: - #350 AppleTalk LAN Game Lobbies & Live AEP Latency / Jitter

    func testGameLobbyEntityClassificationMergingAndGatewayLatencyPropagation() {
        let lowLatency = NetworkMapGameLatencyMetrics(
            rttMs: 18.0,
            jitterMs: 2.0,
            minRttMs: 16.0,
            maxRttMs: 21.0,
            packetLossPercent: 0.0,
            sampleCount: 4
        )
        let highJitterLatency = NetworkMapGameLatencyMetrics(
            rttMs: 74.0,
            jitterMs: 21.0,
            minRttMs: 52.0,
            maxRttMs: 96.0,
            packetLossPercent: 0.0,
            sampleCount: 4
        )

        let input = NetworkMapInput(
            hubName: "My AfterTalk",
            localPorts: [
                NetworkMapPortInput(id: "port:etherTalk:en0", label: "EtherTalk (en0)", fabric: .etherTalk, interfaceName: "en0"),
            ],
            nbpEntities: [
                // Local Mac hosting AFP + Bolo -> keeps Mac hostname "Quadra 800" and surfaces .game capability
                NetworkMapNBPEntityInput(id: "q-afp", object: "Quadra 800", type: "AFPServer", zone: "Studio", network: 100, node: 42, socket: 250, interfaceName: "en0", isAFP: true),
                NetworkMapNBPEntityInput(id: "q-bolo", object: "Quadra 800", type: "Bolo", zone: "Studio", network: 100, node: 42, socket: 144, interfaceName: "en0"),
                // Remote Mac behind P2P peer hosting Marathon 2 + Spectre Supreme
                NetworkMapNBPEntityInput(id: "pb-afp", object: "PowerBook G3", type: "AFPServer", zone: "Alice Lab", network: 41000, node: 12, socket: 254, interfaceName: "p2p:alice-peer-01", isAFP: true),
                NetworkMapNBPEntityInput(id: "pb-m2", object: "Alice's Match", type: "Marathon 2", zone: "Alice Lab", network: 41000, node: 12, socket: 150, interfaceName: "p2p:alice-peer-01"),
                NetworkMapNBPEntityInput(id: "pb-sp", object: "Spectre Arena", type: "Spectre Supreme", zone: "Alice Lab", network: 41000, node: 12, socket: 151, interfaceName: "p2p:alice-peer-01"),
            ],
            p2pPeers: [
                NetworkMapP2PPeerInput(
                    peerID: "alice-peer-01",
                    displayName: "Alice's MacBook Pro",
                    zoneName: "Alice Lab",
                    isConnected: true,
                    isRelayed: false,
                    latencyMs: 18,
                    virtualNetworks: [41000],
                    remoteZones: ["Alice Lab"]
                ),
            ],
            gameLatencyByNodeKey: [
                "100.42": lowLatency,
                "41000.12": highJitterLatency,
            ]
        )

        let snap = NetworkMapSnapshot.build(from: input)
        XCTAssertEqual(snap.activeGameLobbies.count, 3)

        let q800 = snap.nodes.first { $0.title == "Quadra 800" }
        XCTAssertNotNil(q800)
        XCTAssertTrue(q800?.hasActiveGameLobby == true)
        XCTAssertTrue(q800?.visibleCardServices.contains(.game) == true)
        XCTAssertEqual(q800?.gameLobbies.map(\.gameTitle), ["Bolo"])
        XCTAssertEqual(q800?.gameLatency, lowLatency)
        XCTAssertFalse(q800?.gameLatency?.isLockstepStallRisk ?? true)

        let pb = snap.nodes.first { $0.title == "PowerBook G3" }
        XCTAssertNotNil(pb)
        XCTAssertEqual(pb?.gameLobbies.map(\.gameTitle), ["Marathon 2", "Spectre Supreme"])
        XCTAssertTrue(pb?.gameLatency?.isLockstepStallRisk == true)

        // Gateway link latency propagates worst-case child game latency
        let peerNode = snap.nodes.first { $0.kind == .p2pPeer }
        XCTAssertNotNil(peerNode)
        let gwLatency = peerNode.flatMap { snap.activeGameLobbyLatency(forGatewayID: $0.id) }
        XCTAssertEqual(gwLatency, highJitterLatency)
        XCTAssertTrue(gwLatency?.isLockstepStallRisk == true)

        assertBothOrientationsValid(snap)
    }

    func testGameLatencyMetricsComputationAndLockstepThresholds() {
        // Low-latency LAN link: mean 12 ms, consecutive deltas |14-10|=4, |12-14|=2, |12-12|=0 -> jitter 2 ms
        let clean = NetworkMapGameLatencyMetrics.compute(fromSamplesMs: [10.0, 14.0, 12.0, 12.0])
        XCTAssertNotNil(clean)
        XCTAssertEqual(clean?.rttMs ?? -1, 12.0, accuracy: 0.001)
        XCTAssertEqual(clean?.jitterMs ?? -1, 2.0, accuracy: 0.001)
        XCTAssertEqual(clean?.minRttMs ?? -1, 10.0, accuracy: 0.001)
        XCTAssertEqual(clean?.maxRttMs ?? -1, 14.0, accuracy: 0.001)
        XCTAssertEqual(clean?.packetLossPercent ?? -1, 0.0, accuracy: 0.001)
        XCTAssertEqual(clean?.compactSummary, "12 ms (±2 ms)")
        XCTAssertEqual(clean?.compactLinkLabel, "12 ms ±2")
        XCTAssertFalse(clean?.isLockstepStallRisk ?? true)

        // High RTT (> 60 ms) triggers lockstep stall risk even with low jitter
        let highRTT = NetworkMapGameLatencyMetrics.compute(fromSamplesMs: [64.0, 66.0, 65.0])
        XCTAssertTrue(highRTT?.isLockstepStallRisk == true)

        // High jitter (> 15 ms) triggers lockstep stall risk even with moderate RTT
        let highJitter = NetworkMapGameLatencyMetrics.compute(fromSamplesMs: [20.0, 50.0, 22.0, 48.0])
        XCTAssertTrue((highJitter?.rttMs ?? 0) < 60.0)
        XCTAssertTrue((highJitter?.jitterMs ?? 0) > 15.0)
        XCTAssertTrue(highJitter?.isLockstepStallRisk == true)

        // Packet loss >= 5% triggers lockstep stall risk
        let lossy = NetworkMapGameLatencyMetrics.compute(fromSamplesMs: [12.0, 13.0, 12.0], timeouts: 1)
        XCTAssertEqual(lossy?.packetLossPercent ?? 0, 25.0, accuracy: 0.01)
        XCTAssertTrue(lossy?.isLockstepStallRisk == true)

        // Empty samples returns nil
        XCTAssertNil(NetworkMapGameLatencyMetrics.compute(fromSamplesMs: [], timeouts: 2))
    }

    func testGameLatencyMonitorZeroIdleCPUAndActiveProbing() async {
        actor ProbeCounter {
            var count = 0
            private let scripted: [Double] = [14.0, 18.0, 16.0]
            func next() -> Double {
                let val = scripted[count % scripted.count]
                count += 1
                return val
            }
        }
        let counter = ProbeCounter()

        let monitor = NetworkMapGameLatencyMonitor(
            pollInterval: .milliseconds(30),
            maxWindowSize: 4,
            probe: { _ in await counter.next() }
        )

        // Idle at startup: zero polling task, zero probes
        let initiallyMonitoring = await monitor.isMonitoring
        XCTAssertFalse(initiallyMonitoring)
        let initialProbes = await counter.count
        XCTAssertEqual(initialProbes, 0)

        // Adding a game lobby target starts non-blocking periodic AEP probing
        let target = NetworkMapGameLatencyMonitor.Target(network: 41000, node: 12, interfaceName: "p2p:alice")
        await monitor.updateTargets([target])
        let activeMonitoring = await monitor.isMonitoring
        XCTAssertTrue(activeMonitoring)

        // Wait until at least 2 samples arrive so jitter is computed
        for _ in 0..<40 {
            if let m = await monitor.metrics(forNetwork: 41000, node: 12), m.sampleCount >= 2 {
                break
            }
            try? await Task.sleep(for: .milliseconds(15))
        }
        let measured = await monitor.metrics(forNetwork: 41000, node: 12)
        XCTAssertNotNil(measured)
        XCTAssertGreaterThanOrEqual(measured?.sampleCount ?? 0, 2)
        XCTAssertFalse(measured?.isLockstepStallRisk ?? true)

        // Clearing targets immediately cancels polling task & resets metrics (0% idle CPU)
        await monitor.updateTargets([])
        let monitoringAfterClear = await monitor.isMonitoring
        XCTAssertFalse(monitoringAfterClear)
        let metricsAfterClear = await monitor.allMetrics()
        XCTAssertTrue(metricsAfterClear.isEmpty)
    }

    // MARK: - Direct Peer-to-Peer `Node A -> Node B` Wire Path Splicing & Flow Resolution

    /// Verifies every segment of `path` is strictly orthogonal (90°), has zero duplicate
    /// points, zero collinear intermediate points, and zero 180° backtracking spikes.
    private func assertCleanOrthogonalPolyline(
        _ path: [NetworkMapPoint],
        label: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertGreaterThanOrEqual(path.count, 2, "\(label) must have >= 2 points", file: file, line: line)
        let eps = 0.001
        for i in 0..<(path.count - 1) {
            let p1 = path[i]
            let p2 = path[i + 1]
            let dx = abs(p2.x - p1.x)
            let dy = abs(p2.y - p1.y)
            XCTAssertTrue(dx >= eps || dy >= eps, "\(label) has duplicate points at \(i)", file: file, line: line)
            XCTAssertTrue(dx < eps || dy < eps, "\(label) has diagonal segment at \(i): \(p1) -> \(p2)", file: file, line: line)
        }
        // Adjacent segments must strictly alternate horizontal <-> vertical (no collinear duplicates or 180° reversals)
        for i in 0..<max(0, path.count - 2) {
            let a = path[i], b = path[i + 1], c = path[i + 2]
            let sameX = abs(a.x - b.x) < eps && abs(b.x - c.x) < eps
            let sameY = abs(a.y - b.y) < eps && abs(b.y - c.y) < eps
            XCTAssertFalse(sameX || sameY, "\(label) has collinear/backtracking triple at \(i): \(a) -> \(b) -> \(c)", file: file, line: line)
        }
    }

    func testWirePathBetweenSameFabricDevicesStaysOnSharedSpineAndNeverVisitsGatewayOrHub() {
        // Case A: Multi-fabric topology (Top-Down uses vertical left-rail `.spine`; Left-to-Right uses `.vcol`)
        let multiInput = NetworkMapInput(
            hubName: "AfterTalk",
            localPorts: [
                NetworkMapPortInput(id: "port:etherTalk:en0", label: "EtherTalk (en0)", fabric: .etherTalk, interfaceName: "en0"),
                NetworkMapPortInput(id: "port:localTalk:tt0", label: "LocalTalk", fabric: .localTalk, interfaceName: "tashtalk:/dev/cu.usbserial-1"),
            ],
            nbpEntities: [
                NetworkMapNBPEntityInput(id: "e1", object: "Mac SE/30 (Sys 6)", type: "AFPServer", zone: "Studio", network: 100, node: 55, socket: 254, interfaceName: "en0", isAFP: true),
                NetworkMapNBPEntityInput(id: "e2", object: "Quadra 650", type: "AFPServer", zone: "Studio", network: 100, node: 42, socket: 250, interfaceName: "en0", isAFP: true),
                NetworkMapNBPEntityInput(id: "e3", object: "LaserWriter IIg", type: "LaserWriter", zone: "Studio", network: 100, node: 71, socket: 129, interfaceName: "en0", isPrinter: true),
                NetworkMapNBPEntityInput(id: "l1", object: "Mac Plus", type: "Workstation", zone: "LocalTalk", network: 200, node: 88, socket: 4, interfaceName: "tashtalk:/dev/cu.usbserial-1"),
            ]
        )
        let multiSnap = NetworkMapSnapshot.build(from: multiInput)
        let se30 = multiSnap.nodes.first { $0.title == "Mac SE/30 (Sys 6)" }!
        let quadra = multiSnap.nodes.first { $0.title == "Quadra 650" }!
        let lw = multiSnap.nodes.first { $0.title == "LaserWriter IIg" }!
        let ethGw = multiSnap.nodes.first { $0.id == se30.parentID }!

        for orientation in NetworkMapOrientation.allCases {
            let layout = NetworkMapLayoutEngine.layout(snapshot: multiSnap, orientation: orientation)
            let gwRect = layout.nodes.first { $0.id == ethGw.id }!.rect
            let hubRect = layout.nodes.first { $0.id == NetworkMapSnapshot.hubNodeID }!.rect

            for (src, dst) in [(se30, quadra), (quadra, se30), (se30, lw)] {
                guard let path = layout.wirePath(fromNodeID: src.id, toNodeID: dst.id) else {
                    XCTFail("Expected wirePath from \(src.title) to \(dst.title) in \(orientation)")
                    continue
                }
                assertCleanOrthogonalPolyline(path, label: "\(src.title)->\(dst.title) (\(orientation))")

                // Endpoint alignment: starts at src's tap entry, ends at dst's tap entry
                XCTAssertEqual(path.first, layout.wirePath(fromHubTo: src.id)?.last)
                XCTAssertEqual(path.last, layout.wirePath(fromHubTo: dst.id)?.last)

                // Must NEVER climb up/left to the EtherTalk gateway card or AfterTalk Hub!
                for pt in path {
                    if orientation == .topDown {
                        XCTAssertGreaterThan(pt.y, gwRect.maxY, "Top-Down spine path must stay strictly below gateway card")
                        XCTAssertGreaterThan(pt.y, hubRect.maxY, "Top-Down spine path must never visit Hub")
                    } else {
                        XCTAssertGreaterThan(pt.x, gwRect.maxX, "Left-to-Right vcol path must stay strictly right of gateway card")
                        XCTAssertGreaterThan(pt.x, hubRect.maxX, "Left-to-Right vcol path must never visit Hub")
                    }
                }
            }
        }

        // Case B: Single-fabric 4-device topology (Top-Down uses centered horizontal bus `.hrow`;
        // verify two devices on the SAME side of center AND opposite sides NEVER visit gateway/Hub!)
        let singleInput = NetworkMapInput(
            hubName: "AfterTalk",
            localPorts: [
                NetworkMapPortInput(id: "port:etherTalk:wasm0", label: "EtherTalk (wasm0)", fabric: .etherTalk, interfaceName: "wasm0"),
            ],
            nbpEntities: [
                NetworkMapNBPEntityInput(id: "m1", object: "Alpha Mac", type: "AFPServer", network: 65280, node: 10, socket: 250, interfaceName: "wasm0", isAFP: true),
                NetworkMapNBPEntityInput(id: "m2", object: "Beta Mac", type: "AFPServer", network: 65280, node: 20, socket: 250, interfaceName: "wasm0", isAFP: true),
                NetworkMapNBPEntityInput(id: "m3", object: "Gamma Mac", type: "AFPServer", network: 65280, node: 30, socket: 250, interfaceName: "wasm0", isAFP: true),
                NetworkMapNBPEntityInput(id: "m4", object: "Delta Mac", type: "AFPServer", network: 65280, node: 40, socket: 250, interfaceName: "wasm0", isAFP: true),
            ]
        )
        let singleSnap = NetworkMapSnapshot.build(from: singleInput)
        let alpha = singleSnap.nodes.first { $0.title == "Alpha Mac" }!
        let beta = singleSnap.nodes.first { $0.title == "Beta Mac" }!
        let delta = singleSnap.nodes.first { $0.title == "Delta Mac" }!
        let singleGw = singleSnap.nodes.first { $0.id == alpha.parentID }!

        for orientation in NetworkMapOrientation.allCases {
            let layout = NetworkMapLayoutEngine.layout(snapshot: singleSnap, orientation: orientation)
            let gwRect = layout.nodes.first { $0.id == singleGw.id }!.rect

            // Same side of center (Alpha -> Beta) AND opposite sides (Alpha -> Delta)
            for (src, dst) in [(alpha, beta), (alpha, delta)] {
                guard let path = layout.wirePath(fromNodeID: src.id, toNodeID: dst.id) else {
                    XCTFail("Expected single-fabric wirePath \(src.title)->\(dst.title) in \(orientation)")
                    continue
                }
                assertCleanOrthogonalPolyline(path, label: "SingleFabric \(src.title)->\(dst.title) (\(orientation))")
                // Exact 4-point U-shape: tapA -> busA -> busB -> tapB (zero backtracking to center stem!)
                XCTAssertEqual(path.count, 4, "Expected clean 4-point spine U-path for \(src.title)->\(dst.title) in \(orientation)")
                for pt in path {
                    if orientation == .topDown {
                        XCTAssertGreaterThan(pt.y, gwRect.maxY)
                    } else {
                        XCTAssertGreaterThan(pt.x, gwRect.maxX)
                    }
                }
            }
        }
    }

    func testWirePathAcrossFabricsSplicesCleanlyThroughHubTrunkInBothOrientations() {
        let input = NetworkMapInput(
            hubName: "AfterTalk",
            localPorts: [
                NetworkMapPortInput(id: "port:etherTalk:en0", label: "EtherTalk (en0)", fabric: .etherTalk, interfaceName: "en0"),
                NetworkMapPortInput(id: "port:localTalk:tt0", label: "LocalTalk", fabric: .localTalk, interfaceName: "tashtalk:/dev/cu.usbserial-1"),
            ],
            nbpEntities: [
                NetworkMapNBPEntityInput(id: "q800", object: "Quadra 800", type: "AFPServer", zone: "Studio", network: 100, node: 42, socket: 250, interfaceName: "en0", isAFP: true),
                NetworkMapNBPEntityInput(id: "plus", object: "Mac Plus", type: "Workstation", zone: "LocalTalk", network: 200, node: 88, socket: 4, interfaceName: "tashtalk:/dev/cu.usbserial-1"),
                NetworkMapNBPEntityInput(id: "imac", object: "Alice's iMac", type: "AFPServer", zone: "Alice Lab", network: 41000, node: 14, socket: 254, interfaceName: "p2p:alice-peer-01", isAFP: true),
            ],
            p2pPeers: [
                NetworkMapP2PPeerInput(
                    peerID: "alice-peer-01",
                    displayName: "Alice's MacBook Pro",
                    zoneName: "Alice Lab",
                    isConnected: true,
                    isRelayed: false,
                    latencyMs: 18,
                    virtualNetworks: [41000],
                    remoteZones: ["Alice Lab"]
                ),
            ]
        )

        let snap = NetworkMapSnapshot.build(from: input)
        let q800 = snap.nodes.first { $0.title == "Quadra 800" }!
        let macPlus = snap.nodes.first { $0.title == "Mac Plus" }!
        let aliceIMac = snap.nodes.first { $0.title == "Alice's iMac" }!

        for orientation in NetworkMapOrientation.allCases {
            let layout = NetworkMapLayoutEngine.layout(snapshot: snap, orientation: orientation)
            let hubRect = layout.nodes.first { $0.id == NetworkMapSnapshot.hubNodeID }!.rect

            // 1. LocalTalk <-> EtherTalk
            // 2. EtherTalk <-> P2P Peer device
            for (src, dst) in [(macPlus, q800), (q800, aliceIMac), (aliceIMac, q800)] {
                guard let path = layout.wirePath(fromNodeID: src.id, toNodeID: dst.id) else {
                    XCTFail("Expected cross-fabric wirePath \(src.title)->\(dst.title) in \(orientation)")
                    continue
                }
                assertCleanOrthogonalPolyline(path, label: "CrossFabric \(src.title)->\(dst.title) (\(orientation))")
                XCTAssertEqual(path.first, layout.wirePath(fromHubTo: src.id)?.last)
                XCTAssertEqual(path.last, layout.wirePath(fromHubTo: dst.id)?.last)

                // Must transit the Hub distribution trunk between Hub and Level-2 gateways!
                if orientation == .topDown {
                    let topBusY = (hubRect.maxY + 25.0).rounded()
                    XCTAssertTrue(
                        path.contains { abs($0.y - topBusY) < 0.5 },
                        "Top-Down cross-fabric path must traverse Hub trunk at y=\(topBusY)"
                    )
                } else {
                    let trunkX = (hubRect.maxX + 32.0).rounded()
                    XCTAssertTrue(
                        path.contains { abs($0.x - trunkX) < 0.5 },
                        "Left-to-Right cross-fabric path must traverse Hub trunk at x=\(trunkX)"
                    )
                }
            }

            // Self-path returns nil; Hub shortcuts match wirePath(fromHubTo:)
            XCTAssertNil(layout.wirePath(fromNodeID: q800.id, toNodeID: q800.id))
            XCTAssertEqual(
                layout.wirePath(fromNodeID: NetworkMapSnapshot.hubNodeID, toNodeID: q800.id),
                layout.wirePath(fromHubTo: q800.id)
            )
            XCTAssertEqual(
                layout.wirePath(fromNodeID: q800.id, toNodeID: NetworkMapSnapshot.hubNodeID),
                layout.wirePath(fromHubTo: q800.id).map { Array($0.reversed()) }
            )
        }
    }

    func testSnapshotResolvesPeerFlowsWithExactAndWildcardNetworkMatching() {
        let ltoIface = "ltoudp://239.192.76.84:1954"
        let input = NetworkMapInput(
            hubName: "AfterTalk",
            localPorts: [
                NetworkMapPortInput(id: "port:etherTalk:en0", label: "EtherTalk (en0)", fabric: .etherTalk, interfaceName: "en0"),
                NetworkMapPortInput(id: "port:localTalk:ltoudp", label: "LocalTalk (LToUDP)", fabric: .localTalk, interfaceName: ltoIface),
            ],
            nbpEntities: [
                NetworkMapNBPEntityInput(id: "se30", object: "Macintosh SE/30", type: "AFPServer", network: 100, node: 55, socket: 254, interfaceName: "en0", isAFP: true),
                NetworkMapNBPEntityInput(id: "q800", object: "Quadra 800", type: "AFPServer", network: 100, node: 42, socket: 250, interfaceName: "en0", isAFP: true),
                NetworkMapNBPEntityInput(id: "plus", object: "Mac Plus", type: "Workstation", network: 200, node: 11, socket: 4, interfaceName: ltoIface),
                NetworkMapNBPEntityInput(id: "iw", object: "ImageWriter II", type: "ImageWriter", network: 200, node: 22, socket: 130, interfaceName: ltoIface, isPrinter: true),
            ],
            peerFlows: [
                // Same-fabric EtherTalk flow (exact network 100)
                NetworkMapPeerFlowInput(sourceNetwork: 100, sourceNode: 55, destinationNetwork: 100, destinationNode: 42, interfaceName: "en0", packetCounter: 7),
                // Non-extended LocalTalk wildcard network 0 fallback scoped by interfaceName
                NetworkMapPeerFlowInput(sourceNetwork: 0, sourceNode: 11, destinationNetwork: 0, destinationNode: 22, interfaceName: ltoIface, packetCounter: 3),
                // Cross-fabric routed flow (interfaceName == nil)
                NetworkMapPeerFlowInput(sourceNetwork: 200, sourceNode: 11, destinationNetwork: 100, destinationNode: 42, interfaceName: nil, packetCounter: 4),
                // Self-loop and broadcast must be ignored
                NetworkMapPeerFlowInput(sourceNetwork: 100, sourceNode: 55, destinationNetwork: 100, destinationNode: 55, interfaceName: "en0", packetCounter: 9),
                NetworkMapPeerFlowInput(sourceNetwork: 100, sourceNode: 55, destinationNetwork: 100, destinationNode: 0xFF, interfaceName: "en0", packetCounter: 9),
            ]
        )

        let snap = NetworkMapSnapshot.build(from: input)
        let se30 = snap.nodes.first { $0.title == "Macintosh SE/30" }!
        let q800 = snap.nodes.first { $0.title == "Quadra 800" }!
        let plus = snap.nodes.first { $0.title == "Mac Plus" }!
        let iw = snap.nodes.first { $0.title == "ImageWriter II" }!

        XCTAssertEqual(snap.peerFlows.count, 3)
        XCTAssertTrue(snap.peerFlows.contains(NetworkMapResolvedPeerFlow(
            sourceNodeID: se30.id,
            destinationNodeID: q800.id,
            fabric: .etherTalk,
            packetCounter: 7
        )))
        XCTAssertTrue(snap.peerFlows.contains(NetworkMapResolvedPeerFlow(
            sourceNodeID: plus.id,
            destinationNodeID: iw.id,
            fabric: .localTalk,
            packetCounter: 3
        )))
        XCTAssertTrue(snap.peerFlows.contains(NetworkMapResolvedPeerFlow(
            sourceNodeID: plus.id,
            destinationNodeID: q800.id,
            fabric: .localTalk,
            packetCounter: 4
        )))
    }

    // MARK: - #396 Recursive N-Level Topology, Downstream Routers, Bridges & Collapsible Zones

    func testDownstreamRTMPRouterAndHardwareBridgeNestUnderLocalFabricPort() {
        let input = NetworkMapInput(
            hubName: "My AfterTalk",
            localPorts: [
                NetworkMapPortInput(id: "port:etherTalk:en0", label: "EtherTalk (en0)", fabric: .etherTalk, interfaceName: "en0"),
            ],
            nbpEntities: [
                NetworkMapNBPEntityInput(id: "q800", object: "Quadra 800", type: "AFPServer", zone: "Studio", network: 100, node: 42, socket: 250, interfaceName: "en0", isAFP: true),
                // NBP entity advertising the hardware bridge at the exact RTMP nextHop address (100.2) -> absorbed cleanly!
                NetworkMapNBPEntityInput(id: "gb-nbp", object: "GatorBox CS", type: "GatorBox", zone: "Studio", network: 100, node: 2, socket: 4, interfaceName: "en0"),
                // LocalTalk Macs sitting behind the GatorBox on network 200
                NetworkMapNBPEntityInput(id: "plus", object: "Mac Plus", type: "AFPServer", zone: "LocalTalk", network: 200, node: 11, socket: 254, interfaceName: "en0", isAFP: true),
                NetworkMapNBPEntityInput(id: "iw2", object: "ImageWriter II", type: "ImageWriter", zone: "LocalTalk", network: 200, node: 22, socket: 130, interfaceName: "en0", isPrinter: true),
            ],
            routerGateways: [
                NetworkMapRouterGatewayInput(
                    id: "rtmp-100.2",
                    label: "Router 100.2",
                    isAURP: false,
                    portID: "en0",
                    parentInterfaceName: "en0",
                    nextHopAddress: "100.2",
                    hopCount: 1,
                    networkRanges: [(200, 200)],
                    zones: ["LocalTalk"]
                ),
            ]
        )

        let snap = NetworkMapSnapshot.build(from: input)
        XCTAssertEqual(snap.maxDepth, 3, "Hub(0) -> EtherTalk(1) -> GatorBox CS(2) -> Mac Plus/IW2(3)")

        let ethPort = snap.nodes.first { $0.id == "port:etherTalk:en0" }
        let bridge = snap.nodes.first { $0.id == "router:rtmp-100.2" }
        let macPlus = snap.nodes.first { $0.title == "Mac Plus" }
        let iw2 = snap.nodes.first { $0.title == "ImageWriter II" }

        XCTAssertEqual(ethPort?.depth, 1)
        XCTAssertEqual(bridge?.title, "GatorBox CS", "Absorbed NBP bridge name replaces generic 'Router 100.2'")
        XCTAssertEqual(bridge?.parentID, "port:etherTalk:en0", "Downstream RTMP bridge MUST attach to EtherTalk, never Hub!")
        XCTAssertEqual(bridge?.depth, 2)
        XCTAssertEqual(bridge?.isHardwareBridge, true)
        XCTAssertEqual(bridge?.downstreamFabric, .localTalk)
        XCTAssertEqual(bridge?.isCollapsible, true)
        XCTAssertEqual(bridge?.defaultCollapsed, false)
        XCTAssertEqual(bridge?.descendantDeviceCount, 2)
        XCTAssertEqual(bridge?.collapsedSummary, "2 hosts")
        XCTAssertEqual(macPlus?.parentID, "router:rtmp-100.2")
        XCTAssertEqual(macPlus?.depth, 3)
        XCTAssertEqual(iw2?.parentID, "router:rtmp-100.2")
        // Verify GatorBox was deduplicated (no duplicate localDevice card for 100.2)
        XCTAssertEqual(snap.nodes.filter { $0.title == "GatorBox CS" }.count, 1)

        assertBothOrientationsValid(snap)
        // Collapsing GatorBox hides Mac Plus & ImageWriter II and redirects pulses cleanly to GatorBox!
        for orientation in NetworkMapOrientation.allCases {
            let collapsed = NetworkMapLayoutEngine.layout(
                snapshot: snap,
                orientation: orientation,
                collapsedNodeIDs: ["router:rtmp-100.2"]
            )
            assertStrictlyOrthogonalEdges(collapsed)
            assertZeroNodeOverlaps(collapsed)
            XCTAssertNil(collapsed.nodes.first { $0.id == macPlus!.id })
            XCTAssertEqual(collapsed.visibleNodeID(for: macPlus!.id), "router:rtmp-100.2")
            XCTAssertEqual(collapsed.wirePath(fromHubTo: macPlus!.id), collapsed.wirePath(fromHubTo: "router:rtmp-100.2"))
        }
    }

    func testFiveLevelMultiHopCampusRouterChainAndOrthogonalPulseRouting() {
        let input = NetworkMapInput(
            hubName: "Campus Hub",
            localPorts: [
                NetworkMapPortInput(id: "port:etherTalk:en0", label: "EtherTalk", fabric: .etherTalk, interfaceName: "en0"),
                NetworkMapPortInput(id: "port:localTalk:tt0", label: "LocalTalk", fabric: .localTalk, interfaceName: "tashtalk:/dev/cu.usbserial-1"),
            ],
            nbpEntities: [
                NetworkMapNBPEntityInput(id: "local-q800", object: "Quadra 800", type: "AFPServer", zone: "Core", network: 100, node: 10, socket: 250, interfaceName: "en0", isAFP: true),
                NetworkMapNBPEntityInput(id: "lt-se30", object: "SE/30", type: "AFPServer", zone: "Bench", network: 150, node: 12, socket: 254, interfaceName: "tashtalk:/dev/cu.usbserial-1", isAFP: true),
                NetworkMapNBPEntityInput(id: "hop1-mac", object: "PowerMac 8500", type: "AFPServer", zone: "Engineering", network: 200, node: 20, socket: 250, interfaceName: "en0", isAFP: true),
                NetworkMapNBPEntityInput(id: "hop2-mac", object: "Mac IIci", type: "AFPServer", zone: "Print Shop", network: 300, node: 30, socket: 250, interfaceName: "en0", isAFP: true),
                NetworkMapNBPEntityInput(id: "hop2-lw", object: "LaserWriter 16/600", type: "LaserWriter", zone: "Print Shop", network: 300, node: 31, socket: 129, interfaceName: "en0", isPrinter: true),
            ],
            routerGateways: [
                NetworkMapRouterGatewayInput(
                    id: "core-air",
                    label: "Apple Internet Router",
                    isAURP: false,
                    portID: "en0",
                    parentInterfaceName: "en0",
                    nextHopAddress: "100.2",
                    hopCount: 1,
                    networkRanges: [(200, 200)],
                    zones: ["Engineering"]
                ),
                // Automatically chains beneath `core-air` because nextHopAddress `200.2` falls inside `core-air`'s range `200...200`!
                NetworkMapRouterGatewayInput(
                    id: "dept-rtr",
                    label: "Print Shop Router",
                    isAURP: false,
                    portID: "en0",
                    parentInterfaceName: "en0",
                    nextHopAddress: "200.2",
                    hopCount: 2,
                    networkRanges: [(300, 300)],
                    zones: ["Print Shop"]
                ),
            ]
        )

        let snap = NetworkMapSnapshot.build(from: input)
        XCTAssertEqual(snap.maxDepth, 4, "5 levels: Hub(0) -> EtherTalk(1) -> Core AIR(2) -> Dept Router(3) -> Mac IIci/LW(4)")

        let coreRtr = snap.node(withID: "router:core-air")!
        let deptRtr = snap.node(withID: "router:dept-rtr")!
        let iici = snap.nodes.first { $0.title == "Mac IIci" }!
        let lw = snap.nodes.first { $0.title == "LaserWriter 16/600" }!
        let se30 = snap.nodes.first { $0.title == "SE/30" }!

        XCTAssertEqual(coreRtr.parentID, "port:etherTalk:en0")
        XCTAssertEqual(coreRtr.depth, 2)
        XCTAssertEqual(coreRtr.descendantRouterCount, 1)
        XCTAssertEqual(coreRtr.descendantDeviceCount, 3)
        XCTAssertEqual(coreRtr.collapsedSummary, "1 router, 3 hosts")
        XCTAssertEqual(deptRtr.parentID, "router:core-air")
        XCTAssertEqual(deptRtr.depth, 3)
        XCTAssertEqual(iici.parentID, "router:dept-rtr")
        XCTAssertEqual(iici.depth, 4)

        for orientation in NetworkMapOrientation.allCases {
            let layout = NetworkMapLayoutEngine.layout(snapshot: snap, orientation: orientation)
            assertStrictlyOrthogonalEdges(layout)
            assertZeroNodeOverlaps(layout)

            // Same-subtree depth-4 sibling flow (Mac IIci -> LaserWriter) stays strictly orthogonal
            let siblingPath = layout.wirePath(fromNodeID: iici.id, toNodeID: lw.id)
            XCTAssertNotNil(siblingPath)
            assertCleanOrthogonalPolyline(siblingPath!, label: "5-level sibling \(orientation)")

            // Deep cross-fabric flow (depth-4 Mac IIci -> depth-2 LocalTalk SE/30) crosses all hops cleanly
            let crossPath = layout.wirePath(fromNodeID: iici.id, toNodeID: se30.id)
            XCTAssertNotNil(crossPath)
            assertCleanOrthogonalPolyline(crossPath!, label: "5-level cross-fabric \(orientation)")
        }
    }

    func testGlobalTalkMultiZoneAURPSmartCollapseAndPulseRedirection() {
        let zoneNames = ["68kMLA", "Apple IIgs", "Kinkos", "RetroLab", "Studio West", "VintageNet"]
        var nbp: [NetworkMapNBPEntityInput] = [
            NetworkMapNBPEntityInput(id: "local-q800", object: "Quadra 800", type: "AFPServer", zone: "Home", network: 100, node: 42, socket: 250, interfaceName: "en0", isAFP: true),
        ]
        var ranges: [(UInt16, UInt16)] = []
        var routes: [NetworkMapRouterRouteInput] = []
        for (zi, zName) in zoneNames.enumerated() {
            let net = UInt16(3000 + zi * 10)
            ranges.append((net, net))
            routes.append(NetworkMapRouterRouteInput(rangeStart: net, rangeEnd: net, hops: 1 + (zi % 2), zones: [zName]))
            for h in 1...3 {
                nbp.append(NetworkMapNBPEntityInput(
                    id: "gt-\(zi)-\(h)",
                    object: "\(zName) Mac \(h)",
                    type: h == 3 ? "LaserWriter" : "AFPServer",
                    zone: zName,
                    network: net,
                    node: UInt8(10 + h),
                    socket: 250,
                    interfaceName: "aurp:globaltalk",
                    isAFP: h != 3,
                    isPrinter: h == 3
                ))
            }
        }

        let input = NetworkMapInput(
            hubName: "My AfterTalk",
            localPorts: [NetworkMapPortInput(id: "port:etherTalk:en0", label: "EtherTalk", fabric: .etherTalk, interfaceName: "en0")],
            nbpEntities: nbp,
            routerGateways: [
                NetworkMapRouterGatewayInput(
                    id: "globaltalk",
                    label: "GlobalTalk AURP",
                    isAURP: true,
                    portID: "aurp:globaltalk",
                    hopCount: 1,
                    networkRanges: ranges,
                    zones: zoneNames,
                    routeEntries: routes
                ),
            ]
        )

        let snap = NetworkMapSnapshot.build(from: input)
        let gtNode = snap.node(withID: "router:globaltalk")!
        XCTAssertEqual(gtNode.depth, 1)
        XCTAssertTrue(gtNode.isCollapsible)
        XCTAssertTrue(gtNode.defaultCollapsed, "6-zone / 18-host GlobalTalk AURP gateway must default to collapsed")
        XCTAssertEqual(gtNode.descendantZoneCount, 6)
        XCTAssertEqual(gtNode.descendantDeviceCount, 18)
        XCTAssertEqual(gtNode.collapsedSummary, "6 zones, 18 hosts")

        let zoneGroups = snap.nodes.filter { $0.kind == .zoneGroup }
        XCTAssertEqual(zoneGroups.count, 6)
        XCTAssertTrue(zoneGroups.allSatisfy { $0.isCollapsible && $0.defaultCollapsed && $0.collapsedSummary == "3 hosts" })

        let localMac = snap.nodes.first { $0.title == "Quadra 800" }!
        let kinkosMac1 = snap.nodes.first { $0.title == "Kinkos Mac 1" }!
        let kinkosMac2 = snap.nodes.first { $0.title == "Kinkos Mac 2" }!
        let retroMac1 = snap.nodes.first { $0.title == "RetroLab Mac 1" }!

        for orientation in NetworkMapOrientation.allCases {
            // 1. Smart default: GlobalTalk collapsed -> tidy 4-node canvas (Hub, EtherTalk, Quadra 800, GlobalTalk)
            let defaultLayout = NetworkMapLayoutEngine.layout(snapshot: snap, orientation: orientation)
            assertStrictlyOrthogonalEdges(defaultLayout)
            assertZeroNodeOverlaps(defaultLayout)
            XCTAssertEqual(defaultLayout.nodes.count, 4)
            XCTAssertEqual(defaultLayout.visibleNodeID(for: kinkosMac1.id), "router:globaltalk")
            // Flow between local Mac and hidden GlobalTalk host routes cleanly to GlobalTalk card!
            let toCollapsedGT = defaultLayout.wirePath(fromNodeID: localMac.id, toNodeID: kinkosMac1.id)
            XCTAssertNotNil(toCollapsedGT)
            assertCleanOrthogonalPolyline(toCollapsedGT!, label: "To collapsed GlobalTalk \(orientation)")
            // Flow between two hosts inside the same collapsed gateway returns nil
            XCTAssertNil(defaultLayout.wirePath(fromNodeID: kinkosMac1.id, toNodeID: retroMac1.id))

            // 2. Partially expanded: GlobalTalk expanded, `68kMLA` and `RetroLab` expanded, 4 sibling zones collapsed
            let partialCollapsed = snap.resolvedCollapsedNodeIDs(overrides: [
                "router:globaltalk": false,
                "zone:router:globaltalk:68kmla": false,
                "zone:router:globaltalk:retrolab": false,
            ])
            let partialLayout = NetworkMapLayoutEngine.layout(
                snapshot: snap,
                orientation: orientation,
                collapsedNodeIDs: partialCollapsed
            )
            assertStrictlyOrthogonalEdges(partialLayout)
            assertZeroNodeOverlaps(partialLayout)
            XCTAssertEqual(partialLayout.visibleNodeID(for: retroMac1.id), retroMac1.id)
            XCTAssertEqual(partialLayout.visibleNodeID(for: kinkosMac1.id), "zone:router:globaltalk:kinkos")
            XCTAssertNil(partialLayout.wirePath(fromNodeID: kinkosMac1.id, toNodeID: kinkosMac2.id))
            let crossZonePath = partialLayout.wirePath(fromNodeID: retroMac1.id, toNodeID: kinkosMac1.id)
            XCTAssertNotNil(crossZonePath)
            assertCleanOrthogonalPolyline(crossZonePath!, label: "Expanded RetroLab -> collapsed Kinkos \(orientation)")
        }
    }

    func testMultiFabricP2PPeerDefaultCollapsedThreeLevelVsExpandedFourLevel() {
        let input = NetworkMapInput(
            hubName: "My AfterTalk",
            nbpEntities: [
                // Single-fabric peer (Bob): 1 zone -> stays flat 3-level, NOT collapsible
                NetworkMapNBPEntityInput(id: "b1", object: "Power Mac G4", type: "AFPServer", zone: "Bob Lab", network: 41001, node: 10, socket: 250, interfaceName: "p2p:bob", isAFP: true),
                // Multi-fabric peer (Alice): 2 distinct zones/fabrics -> collapsible .zoneGroup children
                NetworkMapNBPEntityInput(id: "a1", object: "Quadra 840AV", type: "AFPServer", zone: "Studio", network: 41010, node: 10, socket: 250, interfaceName: "p2p:alice", isAFP: true),
                NetworkMapNBPEntityInput(id: "a2", object: "LaserWriter IIg", type: "LaserWriter", zone: "Studio", network: 41010, node: 11, socket: 129, interfaceName: "p2p:alice", isPrinter: true),
                NetworkMapNBPEntityInput(id: "a3", object: "Mac Plus", type: "AFPServer", zone: "Workshop", network: 41011, node: 20, socket: 254, interfaceName: "p2p:alice", isAFP: true),
                NetworkMapNBPEntityInput(id: "a4", object: "ImageWriter II", type: "ImageWriter", zone: "Workshop", network: 41011, node: 21, socket: 130, interfaceName: "p2p:alice", isPrinter: true),
            ],
            p2pPeers: [
                NetworkMapP2PPeerInput(peerID: "bob", displayName: "Bob's iMac", zoneName: "Bob Lab", isConnected: true, latencyMs: 24, virtualNetworks: [41001], remoteZones: ["Bob Lab"]),
                NetworkMapP2PPeerInput(
                    peerID: "alice",
                    displayName: "Alice's Mac Studio",
                    zoneName: "Studio",
                    isConnected: true,
                    latencyMs: 16,
                    virtualNetworks: [41010, 41011],
                    remoteZones: ["Studio", "Workshop"],
                    remoteFabricByZone: ["Studio": .etherTalk, "Workshop": .localTalk]
                ),
            ]
        )

        let snap = NetworkMapSnapshot.build(from: input)
        let bob = snap.node(withID: "p2p:bob")!
        let alice = snap.node(withID: "p2p:alice")!
        XCTAssertFalse(bob.isCollapsible, "Single-fabric P2P peer stays clean 3-level with zero disclosure toggle")
        XCTAssertTrue(alice.isCollapsible)
        XCTAssertFalse(alice.defaultCollapsed)
        XCTAssertEqual(alice.collapsedSummary, "2 fabrics, 4 hosts")

        let aliceFabrics = snap.children(of: "p2p:alice")
        XCTAssertEqual(aliceFabrics.count, 2)
        XCTAssertTrue(aliceFabrics.allSatisfy { $0.kind == .zoneGroup && $0.isCollapsible && $0.defaultCollapsed })

        // Default layout: tidy 3-level (max visible depth 2: Hub -> Alice -> 2 collapsed fabric cards)
        for orientation in NetworkMapOrientation.allCases {
            let defaultLayout = NetworkMapLayoutEngine.layout(snapshot: snap, orientation: orientation)
            assertStrictlyOrthogonalEdges(defaultLayout)
            assertZeroNodeOverlaps(defaultLayout)
            XCTAssertEqual(defaultLayout.nodes.map(\.node.depth).max(), 2)

            // Expanded layout: expands both Alice fabrics to depth 3 (4 levels)
            let expandedLayout = NetworkMapLayoutEngine.layout(
                snapshot: snap,
                orientation: orientation,
                collapsedNodeIDs: []
            )
            assertStrictlyOrthogonalEdges(expandedLayout)
            assertZeroNodeOverlaps(expandedLayout)
            XCTAssertEqual(expandedLayout.nodes.map(\.node.depth).max(), 3)
        }
    }
}
