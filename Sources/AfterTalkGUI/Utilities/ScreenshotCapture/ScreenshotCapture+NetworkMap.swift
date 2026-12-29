// ScreenshotCapture+NetworkMap.swift
// AfterTalkGUI
//
// Automated Retina Metal screenshot capture sequence verifying the live
// Centered Orthogonal Bus Network Map in `MainWindowScreen`:
// - Multi-fabric topology: EtherTalk + TashTalk LocalTalk (with teal MacIP IPv4 pill)
//   + WebRTC P2P Peer + RTMP/AURP Router + ARAP Dial-In
// - Single top toolbar (no second toolbar), floating bottom-left legend chip,
//   bottom-right `- | Fit | +` zoom controls, strictly straight orthogonal lines,
//   and bottom `Map | Chooser` + live node inspector footer!
// - Both Light Platinum and Dark Platinum at 2x Retina.
// Triggered via AFTERTALK_NETWORK_MAP_CAPTURE=1.

import Foundation
import AfterTalkClient
import SwiftImGui
import AFPServer
import AppleTalkCore
import AppleTalkP2P
import AppleTalkRouter
import AppleNetworkAssistant
import MacIPGateway
import ARAPServer
import RetroProxy
import PPCToolbox

extension ScreenshotCapture {
    static func runNetworkMapCaptureSequence(appState: AppState, outputDir: URL) async {
        let initialAppearance = appState.appearanceOverride
        let initialViewMode = appState.mainWindowViewMode
        let savedPinned = appState.pinnedToolbarServices

        appState.selectScheme(10) // Classic Mac OS 9 Lavender
        appState.stopDiscovery()
        appState.bonjourBrowser.clearResults()
        appState.slpBrowser.clearResults()
        appState.discoveryError = ""
        appState.showSettings = false
        appState.showCustomizeToolbar = false

        // Clean isolated saved servers (zero personal hostnames or IPs!)
        appState.savedServerStore.seedDemo([
            SavedServer(
                name: "AppleShare IP 6.3",
                transportType: "tcp",
                host: "appleshare.local",
                port: 548,
                interface: nil,
                isGuest: false,
                username: "macuser",
                lastVolume: "Macintosh HD"
            ),
            SavedServer(
                name: "PowerMac 8500",
                transportType: "ethertalk",
                host: "100.55.250",
                port: 548,
                interface: "en0",
                isGuest: true,
                username: "",
                lastVolume: "System 8.6"
            ),
        ])

        // Keep the top toolbar crisp and realistic
        appState.pinnedToolbarServices = ToolbarServiceButton.defaultPinned
        appState.fileSharingService.serverName = "AfterTalk"
        appState.fileSharingService.volumes = [
            SharedVolumeConfig(name: "Public", path: "/Users/Shared/Public"),
        ]
        appState.fileSharingService.isRunning = true
        appState.printSharingService.isRunning = true
        appState.retroProxyService.seedDemo(mode: .retro)
        appState.timeServerService.isRunning = true
        appState.mcpService.seedDemo(active: true)

        // Multi-fabric local ports: EtherTalk (en0) + TashTalk USB LocalTalk
        let tashTalkIface = TashTalkConstants.interfaceString(device: "/dev/cu.usbserial-FT1")
        appState.appleTalkBrowsingMode = 1
        appState.browseScope = .automatic
        appState.availableInterfaces = ["en0"]
        appState.interfaceItems = NetworkInterfaceDisplay.items(for: appState.availableInterfaces)
        appState.enableTashTalk = true
        appState.tashTalkDevicePath = "/dev/cu.usbserial-FT1"
        appState.enableLToUDP = false

        // Seed realistic multi-fabric NBP devices:
        // - EtherTalk (en0): Quadra 800 (AFP + ANA merged into 1 card!), LaserWriter 16/600 PS
        // - TashTalk USB: Macintosh SE/30 (AFP + MacIP 10.42.0.5 teal pill!)
        // - P2P Peer (alice): PowerMac G4 on virtual network 41000
        // - AURP Router: AppleShare IP 6.3 on remote network 4201
        func seedDemoNBPEntries() {
            appState.nbpBrowser.seedDemo(
                entries: [
                    DiscoveredServer(object: "Quadra 800", type: "AFPServer", zone: "Engineering", network: 100, node: 42, socket: 250, interface: "en0"),
                    DiscoveredServer(object: "Quadra 800", type: "Workstation", zone: "Engineering", network: 100, node: 42, socket: 4, interface: "en0"),
                    DiscoveredServer(object: "LaserWriter 16/600 PS", type: "LaserWriter", zone: "Engineering", network: 100, node: 71, socket: 129, interface: "en0"),
                    DiscoveredServer(object: "Macintosh SE/30", type: "AFPServer", zone: "LocalTalk", network: 200, node: 88, socket: 254, interface: tashTalkIface),
                    DiscoveredServer(object: "PowerMac G4", type: "AFPServer", zone: "Alice Lab", network: 41000, node: 12, socket: 254, interface: "p2p:alice-peer-01"),
                    DiscoveredServer(object: "AppleShare IP 6.3", type: "AFPServer", zone: "GlobalTalk", network: 4201, node: 9, socket: 254, interface: "aurp:air.globaltalk.example:387"),
                ],
                statuses: [
                    InterfaceBrowseStatus(interface: "en0", state: .browsing),
                    InterfaceBrowseStatus(interface: tashTalkIface, state: .browsing),
                ],
                zones: ["Engineering", "LocalTalk", "Alice Lab", "GlobalTalk", "Dial-In"],
                selectedZone: "Engineering"
            )
        }
        seedDemoNBPEntries()

        // Merge ANA + Program Linking (PPC) onto Quadra 800 (100.42) so both Remote Control
        // and #348 Clipboard Sync / Typing actions appear in its context menu & Get Info modal!
        appState.anaService.isDemoMode = true
        appState.anaService.machines = [
            ANALabMachine(
                endpoint: ANAClientEndpoint(
                    name: "Quadra 800",
                    nbpType: ANAConstants.primaryNBPType,
                    zone: "Engineering",
                    address: AppleTalkAddress(network: 100, node: 42, socket: 39),
                    interface: "en0"
                ),
                statusText: "Available",
                isScreenLocked: false
            ),
        ]
        appState.ppcService.isDemoMode = true
        appState.ppcService.hosts = [
            PPCHostEntry(
                host: PPCHost(
                    name: "Quadra 800",
                    zone: "Engineering",
                    address: AppleTalkAddress(network: 100, node: 42, socket: 251)
                ),
                interface: "en0"
            ),
        ]
        appState.ppcService.manualEPPCHosts = []

        // Seed MacIP lease for Macintosh SE/30 (200.88 -> 10.42.0.5) so it gets the crisp teal MacIP pill!
        let now = Date()
        appState.macIPGatewayService.isRunning = true
        appState.macIPGatewayService.boundInterface = tashTalkIface
        appState.macIPGatewayService.boundAddress = "200.1.72"
        appState.macIPGatewayService.gatewayIPDisplay = "10.42.0.1"
        appState.macIPGatewayService.leases = [
            MacIPLease(
                ipAddress: IPv4Address(10, 42, 0, 5),
                appleTalkAddress: AppleTalkAddress(network: 200, node: 88, socket: 72),
                kind: .dynamic,
                assignedAt: now.addingTimeInterval(-1200),
                lastSeen: now.addingTimeInterval(-2),
                expiresAt: now.addingTimeInterval(2400),
                bytesTx: 142_000,
                bytesRx: 48_000,
                packetsTx: 410,
                packetsRx: 190
            ),
        ]

        // Seed 1 connected P2P WebRTC peer ("Alice's PowerBook", Direct · 18 ms)
        let aliceRecord = TrustedPeerRecord(
            peerID: "alice-peer-01",
            encryptionPublicKeyHex: String(repeating: "a", count: 64),
            displayName: "Alice's PowerBook",
            zoneName: "Alice Lab"
        )
        appState.p2pService.snapshot = P2PSnapshot(
            isRunning: true,
            peerID: "local-peer-00",
            peerCode: "AFTER-TALK",
            fingerprint: "AA11:BB22",
            virtualNetwork: 40000,
            visibility: .discoverable,
            connectedRelayCount: 2,
            trustedPeers: [aliceRecord],
            connectionStates: [
                "alice-peer-01": .connectedDirect(latencyMs: 18),
            ],
            activeAliases: [
                "alice-peer-01": [
                    NetworkRangeAlias(
                        remoteRange: AppleTalkNetworkRange(start: 100, end: 100),
                        localAliasRange: AppleTalkNetworkRange(start: 41000, end: 41000)
                    ),
                ],
            ]
        )

        // Seed RTMP / AURP Router snapshot with AURP tunnel (2 hops -> Net 4200-4210)
        appState.routerService.isRunning = true
        appState.routerService.snapshot = RouterSnapshot(
            isRunning: true,
            startedAt: now.addingTimeInterval(-1800),
            ports: [
                RouterPortSnapshot(
                    id: "en0",
                    kind: .etherTalk,
                    interface: "en0",
                    seedMode: .softSeed,
                    isExtended: true,
                    isActive: true,
                    isSeeded: true,
                    address: AppleTalkAddress(network: 100, node: 1, socket: 0),
                    networkRange: AppleTalkNetworkRange(start: 100, end: 105),
                    zones: ["Engineering"],
                    defaultZone: "Engineering",
                    rxPackets: 1240,
                    txPackets: 980
                ),
                RouterPortSnapshot(
                    id: "aurp:air.globaltalk.example:387",
                    kind: .aurp,
                    interface: "air.globaltalk.example",
                    seedMode: .nonSeed,
                    isExtended: true,
                    isActive: true,
                    isSeeded: true,
                    address: nil,
                    networkRange: nil,
                    zones: ["GlobalTalk"],
                    defaultZone: "GlobalTalk",
                    rxPackets: 420,
                    txPackets: 390,
                    forwardedPackets: 610
                ),
            ],
            routes: [
                RouteTableEntrySnapshot(
                    networkRange: AppleTalkNetworkRange(start: 100, end: 105),
                    portID: "en0",
                    nextHop: nil,
                    hops: 0,
                    state: .good,
                    isExtended: true,
                    zones: ["Engineering"]
                ),
                RouteTableEntrySnapshot(
                    networkRange: AppleTalkNetworkRange(start: 4200, end: 4210),
                    portID: "aurp:air.globaltalk.example:387",
                    nextHop: nil,
                    hops: 2,
                    state: .good,
                    isExtended: true,
                    zones: ["GlobalTalk"]
                ),
            ],
            zones: [
                ZoneTableEntrySnapshot(zoneName: "Engineering", networks: [AppleTalkNetworkRange(start: 100, end: 105)], portIDs: ["en0"]),
                ZoneTableEntrySnapshot(zoneName: "GlobalTalk", networks: [AppleTalkNetworkRange(start: 4200, end: 4210)], portIDs: ["aurp:air.globaltalk.example:387"]),
            ],
            stats: RouterStatsSnapshot(totalForwarded: 610, totalDropped: 0, totalLocalDelivered: 1420)
        )

        // Seed 1 active ARAP 2.0 Dial-In client ("PowerBook 1400" at 500.2)
        appState.arapService.isRunning = true
        appState.arapService.snapshot = ARAPServerSnapshot(
            isRunning: true,
            startedAt: now.addingTimeInterval(-600),
            protocolMode: .auto,
            serialDevice: "/dev/cu.usbserial-FT232R",
            serialActive: true,
            tcpBoundAddress: "0.0.0.0:2323",
            tcpBoundPort: 2323,
            network: 500,
            zone: "Dial-In",
            clients: [
                ARAPClientSnapshot(
                    id: "pb1400",
                    transportDescription: "/dev/cu.usbserial-FT232R",
                    phase: .active,
                    username: "PowerBook 1400",
                    isGuest: false,
                    arapVersion: .v2_0,
                    assignedAddress: AppleTalkAddress(network: 500, node: 2, socket: 0),
                    connectSpeed: 57_600,
                    connectedAt: now.addingTimeInterval(-320),
                    rxPackets: 240,
                    txPackets: 310,
                    rxBytes: 42_000,
                    txBytes: 88_000,
                    dialInProtocol: .arap,
                    authMethod: "DES"
                ),
            ],
            totalSessionsServed: 1
        )

        // Generous crisp window size showing the full multi-fabric orthogonal bus comfortably
        appState.mainWindowExpandedSize = ImVec2(920, 560)
        appState.pendingMainWindowSizeRestore = true

        func capturePair(_ suffix: String, mode: AppearanceMode) async {
            appState.appearanceOverride = mode
            appState.applyCurrentAppearance()
            seedDemoNBPEntries()
            await waitFrames(250)

            // 1. Multi-fabric Network Map — Top-Down Overview
            appState.setMainWindowViewMode(.map, persist: false)
            appState.setMainWindowCompact(false, persist: false)
            appState.setNetworkMapOrientation(.topDown, persist: false)
            appState.networkMapState.selectedNodeID = nil
            appState.closeNetworkMapInspector()
            appState.networkMapState.requestFit()
            appState.showMainWindow = true
            SetWindowPosition.now(AfterTalkWindowID.main, x: 80, y: 60)
            SetWindowFocus.now(AfterTalkWindowID.main)
            await waitFrames(400)
            await snap("01-network-map-topdown-\(suffix).png", in: outputDir, focusedOnly: true)

            // 2. Multi-fabric Network Map — Selected node ("Quadra 800" with accent-derived fill)
            let snapNow = appState.buildNetworkMapSnapshot()
            if let q800 = snapNow.nodes.first(where: { $0.title == "Quadra 800" }) {
                appState.networkMapState.selectedNodeID = q800.id
            }
            await waitFrames(300)
            await snap("02-network-map-selected-\(suffix).png", in: outputDir, focusedOnly: true)

            // 3. Multi-fabric Network Map — Left-to-Right Orientation
            appState.setNetworkMapOrientation(.leftToRight, persist: false)
            await waitFrames(350)
            await snap("03-network-map-leftright-\(suffix).png", in: outputDir, focusedOnly: true)

            // 4. #349 Capability-Aware Right-Click Context Menu (on Quadra 800)
            appState.setNetworkMapOrientation(.topDown, persist: false)
            await waitFrames(200)
            if let q800 = snapNow.nodes.first(where: { $0.title == "Quadra 800" }) {
                appState.networkMapState.selectedNodeID = q800.id
                appState.networkMapState.contextMenuNodeID = q800.id
                appState.networkMapState.pendingOpenContextMenu = true
            }
            await waitFrames(250)
            await snap("04-network-map-context-menu-\(suffix).png", in: outputDir, focusedOnly: false)
            NativeWindowManager.shared.dismissAllPopups()
            await waitFrames(150)

            // 5. Unified Platinum Get Info Inspector Modal (100% action parity!)
            if let q800 = snapNow.nodes.first(where: { $0.title == "Quadra 800" }) {
                appState.openNetworkMapInspector(for: q800)
            }
            await waitFrames(300)
            await snap("05-network-map-inspector-\(suffix).png", in: outputDir, focusedOnly: true)
            appState.closeNetworkMapInspector()

            // 6. Toggled to Classic Chooser via top-right icon-only `Map | Chooser` toggle
            appState.setNetworkMapOrientation(.topDown, persist: false)
            appState.setMainWindowViewMode(.chooser, persist: false)
            appState.selectChooserService(.appleShare)
            await waitFrames(300)
            await snap("06-network-map-chooser-toggle-\(suffix).png", in: outputDir, focusedOnly: true)

            // 7. Zoom-collapsed mini toolbar mode (identical 48x42 buttons, Map|Chooser hidden)
            appState.setMainWindowCompact(true, persist: false)
            SetWindowPosition.now(AfterTalkWindowID.main, x: 80, y: 60)
            SetWindowFocus.now(AfterTalkWindowID.main)
            await waitFrames(300)
            await snap("07-toolbar-compact-\(suffix).png", in: outputDir, focusedOnly: true)
            appState.setMainWindowCompact(false, persist: false)
        }

        await capturePair("light", mode: .light)
        await capturePair("dark", mode: .dark)

        // Cleanup
        appState.appearanceOverride = initialAppearance
        appState.applyCurrentAppearance()
        appState.setMainWindowViewMode(initialViewMode, persist: false)
        appState.pinnedToolbarServices = savedPinned
        appState.fileSharingService.isRunning = false
        appState.printSharingService.isRunning = false
        appState.timeServerService.isRunning = false
        appState.retroProxyService.clearDemo()
        appState.macIPGatewayService.clearDemo()
        appState.routerService.clearDemo()
        appState.arapService.clearDemo()
        appState.mcpService.clearDemo()
        appState.anaService.stopAll()
        appState.ppcService.isDemoMode = false
        appState.ppcService.hosts = []
        appState.showMainWindow = false
        await waitFrames(150)
        Application.quit()
    }
}
