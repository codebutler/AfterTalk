// NetworkMapDropActionTests.swift
// AfterTalkClientTests
//
// Thorough unit tests for Network Map drag-and-drop capability classification,
// file-extension classification, action resolution across all node types,
// and viewport coordinate hit-testing.

import XCTest
@testable import AfterTalkClient

final class NetworkMapDropActionTests: XCTestCase {
    // MARK: - Sample Nodes

    private func makeHubNode() -> NetworkMapNode {
        NetworkMapNode(
            id: NetworkMapSnapshot.hubNodeID,
            kind: .hub,
            fabric: .etherTalk,
            icon: .aftertalk,
            title: "My AfterTalk",
            subtitle: "AFP, PAP",
            services: [.afp, .pap]
        )
    }

    private func makePrinterNode(name: String = "LaserWriter IIg") -> NetworkMapNode {
        NetworkMapNode(
            id: "dev:eth:100.71",
            kind: .localDevice,
            fabric: .etherTalk,
            icon: .printer,
            title: name,
            subtitle: "100.71 · PAP",
            appleTalkAddress: "100.71",
            appleTalkNetwork: 100,
            appleTalkNode: 71,
            services: [.pap],
            rawServiceNames: ["LaserWriter"],
            parentID: "port:eth:en0",
            printerID: "prn-lw-iig"
        )
    }

    private func makeAFPMacNode(name: String = "Quadra 800") -> NetworkMapNode {
        NetworkMapNode(
            id: "dev:eth:100.42",
            kind: .localDevice,
            fabric: .etherTalk,
            icon: .macSystem7,
            title: name,
            subtitle: "100.42 · AFP, ANA",
            appleTalkAddress: "100.42",
            appleTalkNetwork: 100,
            appleTalkNode: 42,
            services: [.afp, .ana, .workstation],
            rawServiceNames: ["AFPServer", "Workstation"],
            parentID: "port:eth:en0",
            afpServerID: "afp-q800",
            remoteControlHostID: "rc-q800"
        )
    }

    private func makeANAOnlyMacNode(name: String = "PowerMac 7100") -> NetworkMapNode {
        NetworkMapNode(
            id: "dev:eth:100.60",
            kind: .localDevice,
            fabric: .etherTalk,
            icon: .macOS8,
            title: name,
            subtitle: "100.60 · ANA",
            appleTalkAddress: "100.60",
            appleTalkNetwork: 100,
            appleTalkNode: 60,
            services: [.ana, .workstation],
            parentID: "port:eth:en0",
            remoteControlHostID: "rc-pm7100"
        )
    }

    private func makeTimbuktuOnlyMacNode(name: String = "Mac Plus") -> NetworkMapNode {
        NetworkMapNode(
            id: "dev:lt:200.88",
            kind: .localDevice,
            fabric: .localTalk,
            icon: .macSystem6,
            title: name,
            subtitle: "200.88 · Timbuktu",
            appleTalkAddress: "200.88",
            appleTalkNetwork: 200,
            appleTalkNode: 88,
            services: [.timbuktu, .workstation],
            parentID: "port:lt:tashtalk",
            remoteControlHostID: "rc-macplus"
        )
    }

    private func makeRouterGatewayNode() -> NetworkMapNode {
        NetworkMapNode(
            id: "gw:router:rtmp-100.1",
            kind: .routerGateway,
            fabric: .router,
            icon: .routerGateway,
            title: "Router 100.1",
            subtitle: "Net 200 · 1 hop",
            services: [.router],
            parentID: NetworkMapSnapshot.hubNodeID,
            routerPortID: "port-0"
        )
    }

    private func makeLocalPortNode() -> NetworkMapNode {
        NetworkMapNode(
            id: "port:eth:en0",
            kind: .localPort,
            fabric: .etherTalk,
            icon: .etherTalkPort,
            title: "EtherTalk",
            subtitle: "en0",
            parentID: NetworkMapSnapshot.hubNodeID
        )
    }

    private func makePassiveWorkstationNode() -> NetworkMapNode {
        NetworkMapNode(
            id: "dev:eth:100.99",
            kind: .localDevice,
            fabric: .etherTalk,
            icon: .workstation,
            title: "LC III",
            subtitle: "100.99",
            services: [.workstation],
            parentID: "port:eth:en0"
        )
    }

    // MARK: - File Extension Classification Tests

    func testFileExtensionClassification() {
        for ext in ["dsk", "img", "iso", "toast", "hda", "image", "smi", "dc42", "ndif"] {
            XCTAssertEqual(
                NetworkMapDroppedFileClassifier.classify(filename: "System75.\(ext)"),
                .diskImage,
                "Expected .\(ext) to classify as .diskImage"
            )
            XCTAssertEqual(
                NetworkMapDroppedFileClassifier.classify(filename: "/Users/test/SYSTEM.\(ext.uppercased())"),
                .diskImage,
                "Expected uppercase .\(ext) path to classify as .diskImage"
            )
        }

        for ext in ["sit", "sitx", "hqx", "bin", "cpt", "sea"] {
            XCTAssertEqual(
                NetworkMapDroppedFileClassifier.classify(filename: "Stuff.\(ext)"),
                .classicArchive,
                "Expected .\(ext) to classify as .classicArchive"
            )
        }

        XCTAssertEqual(
            NetworkMapDroppedFileClassifier.classify(filename: "Bundle.zip"),
            .macZip
        )

        for ext in ["pdf", "ps", "eps", "txt", "text", "md", "rtf", "png", "jpg", "jpeg", "gif", "pict", "pct"] {
            XCTAssertEqual(
                NetworkMapDroppedFileClassifier.classify(filename: "Doc.\(ext)"),
                .printableDocument,
                "Expected .\(ext) to classify as .printableDocument"
            )
        }

        XCTAssertEqual(
            NetworkMapDroppedFileClassifier.classify(filename: "Games", isDirectory: true),
            .folder
        )
        XCTAssertEqual(
            NetworkMapDroppedFileClassifier.classify(filename: "Notes"),
            .regularFile
        )
        XCTAssertEqual(
            NetworkMapDroppedFileClassifier.classify(filename: ".DS_Store"),
            .regularFile
        )
        XCTAssertTrue(NetworkMapDroppedFileClassifier.isPrintableCandidate(filename: "Read Me"))
        XCTAssertTrue(NetworkMapDroppedFileClassifier.isPrintableCandidate(filename: "Manual.pdf"))
        XCTAssertFalse(NetworkMapDroppedFileClassifier.isPrintableCandidate(filename: "Disk.dsk"))
        XCTAssertFalse(NetworkMapDroppedFileClassifier.isPrintableCandidate(filename: "Archive.sit"))
        XCTAssertFalse(NetworkMapDroppedFileClassifier.isPrintableCandidate(filename: "Folder", isDirectory: true))
    }

    // MARK: - Printer Node Tests

    func testPrinterNodeAcceptsPrintableFilesAndRejectsDiskImagesOrFolders() {
        let printer = makePrinterNode()
        XCTAssertTrue(NetworkMapDropResolver.isNodeDroppable(printer))

        let pdfPayload = NetworkMapDropPayloadSummary(filenames: ["Brochure.pdf"])
        let pdfAction = NetworkMapDropResolver.resolveAction(for: printer, payload: pdfPayload)
        XCTAssertEqual(pdfAction, .printToPrinter(nodeID: printer.id, printerName: "LaserWriter IIg"))
        XCTAssertEqual(pdfAction?.placardTitle, "Print to LaserWriter IIg")

        let psPayload = NetworkMapDropPayloadSummary(filenames: ["TestPage.ps"])
        XCTAssertEqual(
            NetworkMapDropResolver.resolveAction(for: printer, payload: psPayload),
            .printToPrinter(nodeID: printer.id, printerName: "LaserWriter IIg")
        )

        let opaqueHover = NetworkMapDropPayloadSummary(source: .externalOSFiles, items: [])
        XCTAssertEqual(
            NetworkMapDropResolver.resolveAction(for: printer, payload: opaqueHover),
            .printToPrinter(nodeID: printer.id, printerName: "LaserWriter IIg")
        )

        let diskPayload = NetworkMapDropPayloadSummary(filenames: ["System7.dsk"])
        XCTAssertNil(NetworkMapDropResolver.resolveAction(for: printer, payload: diskPayload))

        let folderPayload = NetworkMapDropPayloadSummary(items: [NetworkMapDroppedItem(filename: "Docs", isDirectory: true)])
        XCTAssertNil(NetworkMapDropResolver.resolveAction(for: printer, payload: folderPayload))
    }

    // MARK: - Mac / File Server Node Tests

    func testAFPMacNodeResolvesOpenVolumeAndConnectFlows() {
        let mac = makeAFPMacNode()
        XCTAssertTrue(NetworkMapDropResolver.isNodeDroppable(mac))

        let osPayload = NetworkMapDropPayloadSummary(source: .externalOSFiles, filenames: ["ClarisWorks.sit"])
        let openCtx = NetworkMapDropContext(
            hasOpenAFPVolumeForNode: true,
            openAFPVolumeTitle: "Macintosh HD"
        )
        let openAction = NetworkMapDropResolver.resolveAction(for: mac, payload: osPayload, context: openCtx)
        XCTAssertEqual(
            openAction,
            .uploadToOpenAFPVolume(
                nodeID: mac.id,
                serverName: "Quadra 800",
                volumeTitle: "Macintosh HD",
                isInAppCopy: false
            )
        )
        XCTAssertEqual(openAction?.placardTitle, "Upload to Quadra 800")

        let closedAction = NetworkMapDropResolver.resolveAction(for: mac, payload: osPayload, context: .init())
        XCTAssertEqual(
            closedAction,
            .uploadToAFPServer(nodeID: mac.id, serverName: "Quadra 800", isInAppCopy: false)
        )
        XCTAssertEqual(closedAction?.placardTitle, "Upload to Quadra 800")

        // In-app drag from another AFP browser uses "Copy to ..." wording
        let inAppPayload = NetworkMapDropPayloadSummary(source: .inAppAFPItems, filenames: ["ReadMe"])
        let inAppAction = NetworkMapDropResolver.resolveAction(for: mac, payload: inAppPayload, context: openCtx)
        XCTAssertEqual(inAppAction?.placardTitle, "Copy to Quadra 800")

        // Dropping items back onto the exact same AFP node returns nil (no self-loop)
        let selfCtx = NetworkMapDropContext(isSourceSameAFPNode: true)
        XCTAssertNil(NetworkMapDropResolver.resolveAction(for: mac, payload: inAppPayload, context: selfCtx))
    }

    func testANAAndTimbuktuOnlyMacNodesFallbackCleanly() {
        let anaMac = makeANAOnlyMacNode()
        let tbMac = makeTimbuktuOnlyMacNode()
        let payload = NetworkMapDropPayloadSummary(filenames: ["SimpleText.bin"])

        let anaAction = NetworkMapDropResolver.resolveAction(for: anaMac, payload: payload)
        XCTAssertEqual(anaAction, .copyViaANA(nodeID: anaMac.id, hostName: "PowerMac 7100"))
        XCTAssertEqual(anaAction?.placardTitle, "Copy Items to PowerMac 7100")

        let tbAction = NetworkMapDropResolver.resolveAction(for: tbMac, payload: payload)
        XCTAssertEqual(tbAction, .sendViaTimbuktu(nodeID: tbMac.id, hostName: "Mac Plus"))
        XCTAssertEqual(tbAction?.placardTitle, "Send to Mac Plus")
    }

    // MARK: - Center AfterTalk Hub Node Tests

    func testHubNodeHandlesDiskImagesArchivesAndLocalSharing() {
        let hub = makeHubNode()
        XCTAssertTrue(NetworkMapDropResolver.isNodeDroppable(hub))

        // Disk images always open in Disk Image Browser regardless of File Sharing state
        let dskPayload = NetworkMapDropPayloadSummary(filenames: ["System755.dsk"])
        let dskAction = NetworkMapDropResolver.resolveAction(for: hub, payload: dskPayload, context: .init())
        XCTAssertEqual(dskAction, .openDiskImage(nodeID: hub.id))
        XCTAssertEqual(dskAction?.placardTitle, "Open Disk Image")

        // Classic archives open for inspection
        let sitPayload = NetworkMapDropPayloadSummary(filenames: ["MacPaint.sit"])
        let sitAction = NetworkMapDropResolver.resolveAction(for: hub, payload: sitPayload, context: .init())
        XCTAssertEqual(sitAction, .inspectArchive(nodeID: hub.id))
        XCTAssertEqual(sitAction?.placardTitle, "Inspect Archive")

        // Regular files share via AfterTalk when File Sharing is running with a shared folder
        let regPayload = NetworkMapDropPayloadSummary(filenames: ["Report.txt"])
        let sharingOn = NetworkMapDropContext(isLocalFileSharingRunning: true, hasLocalSharedFolder: true)
        let shareAction = NetworkMapDropResolver.resolveAction(for: hub, payload: regPayload, context: sharingOn)
        XCTAssertEqual(shareAction, .shareViaAfterTalk(nodeID: hub.id))
        XCTAssertEqual(shareAction?.placardTitle, "Share via AfterTalk")

        // Regular files when File Sharing is off do not highlight Hub
        let sharingOff = NetworkMapDropContext(isLocalFileSharingRunning: false, hasLocalSharedFolder: false)
        XCTAssertNil(NetworkMapDropResolver.resolveAction(for: hub, payload: regPayload, context: sharingOff))

        // Opaque OS hover highlights Hub appropriately depending on File Sharing state
        let opaque = NetworkMapDropPayloadSummary(source: .externalOSFiles, items: [])
        XCTAssertEqual(
            NetworkMapDropResolver.resolveAction(for: hub, payload: opaque, context: sharingOn),
            .shareViaAfterTalk(nodeID: hub.id)
        )
        XCTAssertEqual(
            NetworkMapDropResolver.resolveAction(for: hub, payload: opaque, context: sharingOff),
            .openDiskImage(nodeID: hub.id)
        )
    }

    // MARK: - Non-Droppable Node Tests

    func testNonDroppableNodesRejectAllPayloads() {
        let router = makeRouterGatewayNode()
        let port = makeLocalPortNode()
        let passive = makePassiveWorkstationNode()
        let arapGateway = NetworkMapNode(
            id: NetworkMapSnapshot.arapGatewayNodeID,
            kind: .arapGateway,
            fabric: .arap,
            icon: .arapClient,
            title: "ARAP Dial-In",
            subtitle: "1 active client"
        )

        let payloads: [NetworkMapDropPayloadSummary] = [
            NetworkMapDropPayloadSummary(source: .externalOSFiles, items: []),
            NetworkMapDropPayloadSummary(filenames: ["Doc.pdf"]),
            NetworkMapDropPayloadSummary(filenames: ["Disk.dsk"]),
        ]

        for node in [router, port, passive, arapGateway] {
            XCTAssertFalse(NetworkMapDropResolver.isNodeDroppable(node), "\(node.title) should not be droppable")
            for payload in payloads {
                XCTAssertNil(
                    NetworkMapDropResolver.resolveAction(for: node, payload: payload),
                    "\(node.title) should resolve nil drop action"
                )
            }
        }
    }

    // MARK: - Viewport Projection & Hit-Testing Tests

    func testViewportTransformAndHitTestingAcrossZoomAndPan() {
        let input = NetworkMapInput(
            hubName: "My AfterTalk",
            activeHubServices: ["AFP", "PAP"],
            hubCapabilities: [.afp, .pap],
            localPorts: [
                NetworkMapPortInput(id: "port:eth:en0", label: "EtherTalk", fabric: .etherTalk, interfaceName: "en0"),
            ],
            nbpEntities: [
                NetworkMapNBPEntityInput(id: "q800", object: "Quadra 800", type: "AFPServer", zone: "Studio", network: 100, node: 42, socket: 250, interfaceName: "en0", isAFP: true),
                NetworkMapNBPEntityInput(id: "lw", object: "LaserWriter IIg", type: "LaserWriter", zone: "Studio", network: 100, node: 71, socket: 129, interfaceName: "en0", isPrinter: true),
            ]
        )
        let snapshot = NetworkMapSnapshot.build(from: input)

        for orientation in NetworkMapOrientation.allCases {
            let layout = NetworkMapLayoutEngine.layout(snapshot: snapshot, orientation: orientation)
            let viewport = NetworkMapRect(x: 0, y: 48, width: 752, height: 476)
            let transform = NetworkMapViewportTransform(
                viewportRect: viewport,
                panX: layout.bounds.midX,
                panY: layout.bounds.midY,
                zoom: 0.85
            )

            for placed in layout.nodes {
                let centerWorld = NetworkMapPoint(x: placed.rect.midX, y: placed.rect.midY)
                let centerScreen = transform.worldToScreen(centerWorld)
                // Round-trip world -> screen -> world
                let roundTrip = transform.screenToWorld(centerScreen)
                XCTAssertEqual(roundTrip.x, centerWorld.x, accuracy: 0.001)
                XCTAssertEqual(roundTrip.y, centerWorld.y, accuracy: 0.001)

                let hit = NetworkMapDropHitTester.hitTestNode(
                    atScreenPoint: centerScreen,
                    in: layout,
                    transform: transform
                )
                XCTAssertEqual(hit?.id, placed.id, "Expected hit on \(placed.id) in \(orientation)")
            }

            // Point outside viewport must always return nil
            let outside = NetworkMapDropHitTester.hitTestNode(
                atScreenPoint: NetworkMapPoint(x: 10, y: 10),
                in: layout,
                transform: transform
            )
            XCTAssertNil(outside)
        }
    }
}
