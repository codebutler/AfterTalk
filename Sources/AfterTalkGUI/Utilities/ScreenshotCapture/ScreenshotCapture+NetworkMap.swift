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
import TimbuktuProtocol

extension ScreenshotCapture {
    /// Interactive live mock mode (`AFTERTALK_MOCK=1` or `--mock`) & canonical screenshot dataset.
    /// Populates a clean, recognizable retro-Mac home lab topology using the everyday core transports
    /// (EtherTalk, LocalTalk/TashTalk, and Direct + Relayed AfterTalk P2P peers — skipping lesser-known
    /// transports like ARAP/AURP) without overriding the user's Light/Dark appearance or exiting.
    static func setupInteractiveMockMode(appState: AppState) async {
        seedCanonicalMockTopology(appState: appState)
        appState.mainWindowExpandedSize = ImVec2(752, 524)
        appState.pendingMainWindowSizeRestore = true
        appState.setMainWindowViewMode(.map, persist: false)
        appState.setMainWindowCompact(false, persist: false)
        appState.networkMapState.requestFit()
        appState.showMainWindow = true
        await waitFrames(150)
        SetWindowFocus.now(AfterTalkWindowID.main)
    }

    /// Canonical shared mock dataset used by both live `--mock` iteration and PR/README screenshots.
    static func seedCanonicalMockTopology(appState: AppState, includeRelayedPeer: Bool = false) {
        appState.discovery.stop()
        appState.discovery.bonjour.clearResults()
        appState.discovery.slp.clearResults()
        appState.discovery.errorMessage = ""

        appState.savedServerStore.seedDemo([
            SavedServer(
                name: "Macintosh SE/30",
                transportType: "ethertalk",
                host: "100.55.254",
                port: 548,
                interface: "en0",
                isGuest: false,
                username: "macuser",
                lastVolume: "Macintosh HD"
            ),
            SavedServer(
                name: "Quadra 800",
                transportType: "ethertalk",
                host: "100.42.250",
                port: 548,
                interface: "en0",
                isGuest: true,
                username: "",
                lastVolume: "Quadra 800 HD"
            ),
        ])

        appState.fileSharingService.serverName = "My AfterTalk"
        appState.computerName.choose("My AfterTalk", save: false)
        appState.fileSharingService.volumes = [
            SharedVolumeConfig(name: "Public", path: "/Users/Shared/Public"),
        ]
        appState.fileSharingService.isRunning = true
        appState.printSharingService.isRunning = true
        appState.retroProxyService.seedDemo(mode: .retro)
        appState.timeServerService.isRunning = true
        appState.mcpService.clearDemo()
        appState.routerService.clearDemo()
        appState.arapService.clearDemo()

        // Era-accurate OS/AFP hints so the demo showcases hardware-specific vintage Mac
        // & printer silhouettes alongside OS-era fallback
        appState.networkMapState.demoDeviceHints = [
            "macintosh se/30": (osVersion: "System 7.5.5", machineType: "Macintosh SE/30", afpVersions: ["AFPVersion 2.1"]),
            "quadra 800": (osVersion: "Mac OS 8.1", machineType: "Macintosh Quadra 800", afpVersions: ["AFPVersion 2.1", "AFP2.2"]),
            "mac plus": (osVersion: "System 6.0.8", machineType: "Macintosh Plus", afpVersions: []),
            "powerbook g3": (osVersion: "Mac OS 8.6", machineType: "PowerBook G3", afpVersions: ["AFP2.2"]),
            "bondi imac": (osVersion: "Mac OS 9.2.2", machineType: "iMac G3", afpVersions: ["AFP2.2"]),
        ]

        // Rich deterministic Remote Computer Get Info snapshots for screenshot & --mock mode
        appState.networkMapState.remoteHostInspector.demoInfoByTitle = [
            "quadra 800": RemoteHostInfo(
                id: "dev:en0:100.42",
                title: "Quadra 800",
                zone: "Studio",
                fabricLabel: "EtherTalk",
                interfaceName: "en0",
                appleTalkNetwork: 100,
                appleTalkNode: 42,
                macAddress: "08:00:07:1A:2B:3C",
                ping: RemoteHostPingInfo(
                    transmitted: 3,
                    received: 3,
                    lossPercent: 0.0,
                    minMs: 1.1,
                    avgMs: 1.4,
                    maxMs: 1.8
                ),
                nbpEntities: [
                    RemoteHostNBPEntity(object: "Quadra 800", type: "AFPServer", zone: "Studio", network: 100, node: 42, socket: 250),
                    RemoteHostNBPEntity(object: "Quadra 800", type: "MLS 2.0", zone: "Studio", network: 100, node: 42, socket: 39),
                    RemoteHostNBPEntity(object: "Quadra 800", type: "PPCToolBox", zone: "Studio", network: 100, node: 42, socket: 251),
                    RemoteHostNBPEntity(object: "Quadra 800", type: "Workstation", zone: "Studio", network: 100, node: 42, socket: 4),
                ],
                afp: AFPServerProbeResult(
                    serverName: "Quadra 800",
                    machineType: "Macintosh Quadra 800",
                    afpVersions: ["AFPVersion 2.1", "AFP2.2"],
                    supportedUAMs: ["No User Authent", "Randnum exchange", "DHCAST128"],
                    flags: 0x001F,
                    supportsCopyFile: true,
                    supportsChangePassword: true,
                    supportsServerMessages: true,
                    supportsTCP: true,
                    supportsReconnect: true
                ),
                ppcPorts: [
                    RemoteHostPPCPort(name: "Finder", creator: "MACS", portType: "ep01", authRequired: true),
                    RemoteHostPPCPort(name: "SimpleText", creator: "ttxt", portType: "ep01", authRequired: false),
                    RemoteHostPPCPort(name: "Script Editor", creator: "ToyS", portType: "ep01", authRequired: false),
                ],
                ana: RemoteHostANAStatusInfo(
                    computerName: "Quadra 800",
                    osVersion: "Mac OS 8.1",
                    clientVersion: "4.0.3",
                    currentUser: "Alex",
                    frontmostApp: "Finder",
                    frontmostCreator: "MACS",
                    activityLabel: "Active",
                    idleSeconds: 2,
                    isScreenLocked: false,
                    macAddress: "08:00:07:1A:2B:3C",
                    screenWidth: 800,
                    screenHeight: 600,
                    colorDepthBits: 24,
                    isColorDisplay: true,
                    machineModel: "Macintosh Quadra 800",
                    cpuDescription: "Motorola 68040 @ 33 MHz",
                    ramMegabytes: 64,
                    mountedVolumes: ["Quadra 800 HD", "Classic Apps"],
                    isDeepInventory: true
                ),
                finder: RemoteHostFinderSystemInfo(
                    finderVersion: "Mac OS 8.1",
                    startupDisk: "Quadra 800 HD",
                    mountedVolumes: [
                        RemoteHostVolumeInfo(name: "Quadra 800 HD", capacityBytes: 2_147_483_648, freeBytes: 1_932_735_283, isStartupDisk: true, isLocal: true),
                        RemoteHostVolumeInfo(name: "Classic Apps", capacityBytes: 524_288_000, freeBytes: 188_743_680, isStartupDisk: false, isLocal: true),
                    ],
                    runningProcesses: ["Finder", "SimpleText", "Script Editor", "ClarisWorks"]
                ),
                stage: .complete
            ),
            "laserwriter iig": RemoteHostInfo(
                id: "dev:en0:100.71",
                title: "LaserWriter IIg",
                zone: "Studio",
                fabricLabel: "EtherTalk",
                interfaceName: "en0",
                appleTalkNetwork: 100,
                appleTalkNode: 71,
                macAddress: "08:00:07:88:99:AA",
                isDedicatedPrinter: true,
                ping: RemoteHostPingInfo(
                    transmitted: 3,
                    received: 3,
                    lossPercent: 0.0,
                    minMs: 1.5,
                    avgMs: 1.8,
                    maxMs: 2.1
                ),
                nbpEntities: [
                    RemoteHostNBPEntity(object: "LaserWriter IIg", type: "LaserWriter", zone: "Studio", network: 100, node: 71, socket: 129),
                ],
                pap: RemoteHostPAPInfo(
                    printerType: "LaserWriter",
                    statusText: "status: idle",
                    isLaserWriter: true,
                    isBusy: false
                ),
                stage: .complete
            ),
        ]

        let tashTalkIface = TashTalkConstants.interfaceString(device: "/dev/cu.usbserial-FT1")
        appState.links.offInterfaces = []
        appState.links.interfaces = ["en0"]
        appState.links.enableTashTalk = true
        appState.links.tashTalkDevice = "/dev/cu.usbserial-FT1"
        appState.links.enableLToUDP = false

        var demoEntries: [DiscoveredServer] = [
                // EtherTalk (Studio): Macintosh SE/30, Quadra 800, LaserWriter IIg (built-in AAUI Ethernet, 1991)
                DiscoveredServer(object: "Macintosh SE/30", type: "AFPServer", zone: "Studio", network: 100, node: 55, socket: 254, interface: "en0"),
                DiscoveredServer(object: "Macintosh SE/30", type: "Timbuktu Host", zone: "Studio", network: 100, node: 55, socket: 141, interface: "en0"),
                DiscoveredServer(object: "Macintosh SE/30", type: "PPCToolBox", zone: "Studio", network: 100, node: 55, socket: 70, interface: "en0"),
                DiscoveredServer(object: "Quadra 800", type: "AFPServer", zone: "Studio", network: 100, node: 42, socket: 250, interface: "en0"),
                DiscoveredServer(object: "Quadra 800", type: "Workstation", zone: "Studio", network: 100, node: 42, socket: 4, interface: "en0"),
                DiscoveredServer(object: "Quadra 800", type: "Bolo", zone: "Studio", network: 100, node: 42, socket: 144, interface: "en0"),
                DiscoveredServer(object: "LaserWriter IIg", type: "LaserWriter", zone: "Studio", network: 100, node: 71, socket: 129, interface: "en0"),
                // LocalTalk (TashTalk USB): Mac Plus (Compact Mac + Timbuktu + MacIP), ImageWriter II, Color StyleWriter
                DiscoveredServer(object: "Mac Plus", type: "Timbuktu Host", zone: "LocalTalk", network: 200, node: 88, socket: 141, interface: tashTalkIface),
                DiscoveredServer(object: "Mac Plus", type: "Workstation", zone: "LocalTalk", network: 200, node: 88, socket: 4, interface: tashTalkIface),
                DiscoveredServer(object: "ImageWriter II", type: "ImageWriter", zone: "LocalTalk", network: 200, node: 91, socket: 130, interface: tashTalkIface),
                DiscoveredServer(object: "Color StyleWriter", type: "Color StyleWriter", zone: "LocalTalk", network: 200, node: 92, socket: 130, interface: tashTalkIface),
                // P2P Peer (Direct): Alice's MacBook Pro (hosts AFP + Print) -> PowerBook G3 (Marathon 2 lobby) + Bondi iMac
                DiscoveredServer(object: "Alice's MacBook Pro", type: "AFPServer", zone: "Alice Lab", network: 41000, node: 1, socket: 250, interface: "p2p:alice-peer-01"),
                DiscoveredServer(object: "Alice's MacBook Pro", type: "LaserWriter", zone: "Alice Lab", network: 41000, node: 1, socket: 251, interface: "p2p:alice-peer-01"),
                DiscoveredServer(object: "PowerBook G3", type: "AFPServer", zone: "Alice Lab", network: 41000, node: 12, socket: 254, interface: "p2p:alice-peer-01"),
                DiscoveredServer(object: "PowerBook G3", type: "Marathon 2", zone: "Alice Lab", network: 41000, node: 12, socket: 150, interface: "p2p:alice-peer-01"),
                DiscoveredServer(object: "Bondi iMac", type: "AFPServer", zone: "Alice Lab", network: 41000, node: 14, socket: 254, interface: "p2p:alice-peer-01"),
            ]
        var demoZones = ["Studio", "LocalTalk", "Alice Lab"]
        if includeRelayedPeer {
            demoEntries.append(
                DiscoveredServer(object: "Power Mac G4", type: "AFPServer", zone: "Bob Studio", network: 41001, node: 15, socket: 254, interface: "p2p:bob-peer-02")
            )
            demoZones.append("Bob Studio")
        }

        appState.discovery.nbp.seedDemo(
            entries: demoEntries,
            statuses: [
                InterfaceBrowseStatus(interface: "en0", state: .browsing),
                InterfaceBrowseStatus(interface: tashTalkIface, state: .browsing),
            ],
            zones: demoZones,
            selectedZone: "Studio"
        )

        appState.anaService.isDemoMode = true
        appState.anaService.machines = [
            ANALabMachine(
                endpoint: ANAClientEndpoint(
                    name: "Quadra 800",
                    nbpType: ANAConstants.primaryNBPType,
                    zone: "Studio",
                    address: AppleTalkAddress(network: 100, node: 42, socket: 39),
                    interface: "en0"
                ),
                statusText: "Available",
                isScreenLocked: false
            ),
        ]
        appState.timbuktuService.isDemoMode = true
        appState.timbuktuService.hosts = [
            TimbuktuHostEntry(
                endpoint: TimbuktuEndpoint(
                    name: "Macintosh SE/30",
                    nbpType: "Timbuktu Host",
                    zone: "Studio",
                    address: .appleTalk(AppleTalkAddress(network: 100, node: 55, socket: 141)),
                    interface: "en0"
                )
            ),
            TimbuktuHostEntry(
                endpoint: TimbuktuEndpoint(
                    name: "Mac Plus",
                    nbpType: "Timbuktu Host",
                    zone: "LocalTalk",
                    address: .appleTalk(AppleTalkAddress(network: 200, node: 88, socket: 141)),
                    interface: tashTalkIface
                )
            ),
        ]
        appState.ppcService.isDemoMode = true
        appState.ppcService.hosts = [
            PPCHostEntry(
                host: PPCHost(
                    name: "Macintosh SE/30",
                    zone: "Studio",
                    address: AppleTalkAddress(network: 100, node: 55, socket: 70)
                ),
                interface: "en0"
            ),
            PPCHostEntry(
                host: PPCHost(
                    name: "Quadra 800",
                    zone: "Studio",
                    address: AppleTalkAddress(network: 100, node: 42, socket: 251)
                ),
                interface: "en0"
            ),
        ]
        appState.ppcService.manualEPPCHosts = []

        let now = Date()
        appState.macIPGatewayService.isRunning = true
        appState.macIPGatewayService.networks = [
            AppleTalkServedNetwork(interface: tashTalkIface, address: AppleTalkAddress(network: 200, node: 1, socket: 72)),
        ]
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

        let aliceRecord = TrustedPeerRecord(
            peerID: "alice-peer-01",
            displayName: "Alice's MacBook Pro",
            zoneName: "Alice Lab"
        )
        var trustedPeers = [aliceRecord]
        var connectionStates: [String: PeerConnectionState] = [
            "alice-peer-01": .connectedDirect(latencyMs: 18),
        ]
        var activeAliases: [String: [NetworkRangeAlias]] = [
            "alice-peer-01": [
                NetworkRangeAlias(
                    remoteRange: AppleTalkNetworkRange(start: 100, end: 100),
                    localAliasRange: AppleTalkNetworkRange(start: 41000, end: 41000)
                ),
            ],
        ]
        if includeRelayedPeer {
            trustedPeers.append(TrustedPeerRecord(
                peerID: "bob-peer-02",
                displayName: "Bob's iMac",
                zoneName: "Bob Studio"
            ))
            connectionStates["bob-peer-02"] = .connectedRelayed(latencyMs: 62)
            activeAliases["bob-peer-02"] = [
                NetworkRangeAlias(
                    remoteRange: AppleTalkNetworkRange(start: 100, end: 100),
                    localAliasRange: AppleTalkNetworkRange(start: 41001, end: 41001)
                ),
            ]
        }
        appState.p2pService.seedCustomDemoSnapshot(P2PSnapshot(
            isRunning: true,
            peerID: "local-peer-00",
            peerCode: "AFTER-TALK",
            fingerprint: "AA11:BB22",
            virtualNetwork: 40000,
            visibility: .discoverable,
            connectedRelayCount: 2,
            trustedPeers: trustedPeers,
            connectionStates: connectionStates,
            activeAliases: activeAliases
        ))

        // Seed deterministic AEP Echo RTT/jitter for active demo game lobbies (0% idle CPU)
        appState.gameLobbies.showDemo([
            "100.42@en0": NetworkMapGameLatencyMetrics(rttMs: 4.0, jitterMs: 1.0, minRttMs: 3.0, maxRttMs: 5.0, packetLossPercent: 0.0, sampleCount: 6),
            "41000.12@p2p:alice-peer-01": NetworkMapGameLatencyMetrics(rttMs: 18.0, jitterMs: 2.0, minRttMs: 16.0, maxRttMs: 21.0, packetLossPercent: 0.0, sampleCount: 6),
        ])
    }

    static func runNetworkMapCaptureSequence(appState: AppState, outputDir: URL) async {
        let initialAppearance = appState.appearance.modeOverride
        let initialViewMode = appState.mainWindowViewMode
        let savedPinned = appState.pinnedToolbarServices

        appState.appearance.selectScheme(10, persist: false) // Classic Mac OS 9 Lavender
        appState.showSettings = false
        appState.showCustomizeToolbar = false
        appState.pinnedToolbarServices = appState.defaultPinnedToolbarServices
        seedCanonicalMockTopology(appState: appState)

        // Snug crisp window size so the 3-branch orthogonal tree fits at 1.0x zoom with clean breathing room
        appState.mainWindowExpandedSize = ImVec2(752, 524)
        appState.pendingMainWindowSizeRestore = true

        func capturePair(_ suffix: String, mode: AppearanceMode) async {
            appState.appearance.modeOverride = mode
            appState.appearance.applyMode()
            seedCanonicalMockTopology(appState: appState)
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

            // 1b. Zoomed-in map with both scrollbars showing, which must share the window frame's 1px lines
            appState.networkMapState.zoom = 1.6
            appState.networkMapState.hasManualCamera = true
            await waitFrames(150)
            await snap("01b-network-map-scrollbars-\(suffix).png", in: outputDir, focusedOnly: true)
            appState.networkMapState.requestFit()
            await waitFrames(250)

            // 2. Multi-fabric Network Map — Selected node ("Quadra 800" with accent-derived fill)
            let snapNow = appState.buildNetworkMapSnapshot()
            if let q800 = snapNow.nodes.first(where: { $0.title == "Quadra 800" }) {
                appState.networkMapState.selectedNodeID = q800.id
            }
            await waitFrames(300)
            await snap("02-network-map-selected-\(suffix).png", in: outputDir, focusedOnly: true)

            // 2a. The same selection on the other kinds of card, which must all look alike
            for (name, node) in [
                ("hub", snapNow.nodes.first { $0.kind == .hub }),
                ("ethertalk", snapNow.nodes.first { $0.kind == .localPort && $0.fabric == .etherTalk }),
                ("localtalk", snapNow.nodes.first { $0.kind == .localPort && $0.fabric == .localTalk }),
                ("peer", snapNow.nodes.first { $0.kind == .p2pPeer }),
            ] {
                guard let node else { continue }
                appState.networkMapState.selectedNodeID = node.id
                await waitFrames(60)
                await snap("02a-network-map-selected-\(name)-\(suffix).png", in: outputDir, focusedOnly: true)
            }

            // 2b. Multi-fabric Network Map — Live Drag-and-Drop Hover Highlights (#359)
            if let q800 = snapNow.nodes.first(where: { $0.title == "Quadra 800" }) {
                appState.networkMapState.selectedNodeID = nil
                appState.networkMapState.demoHoveredDropAction = .uploadToAFPServer(
                    nodeID: q800.id,
                    serverName: q800.title,
                    isInAppCopy: false
                )
            }
            await waitFrames(250)
            await snap("02b-network-map-drop-upload-\(suffix).png", in: outputDir, focusedOnly: true)

            if let lw = snapNow.nodes.first(where: { $0.title == "LaserWriter IIg" }) {
                appState.networkMapState.demoHoveredDropAction = .printToPrinter(
                    nodeID: lw.id,
                    printerName: lw.title
                )
            }
            await waitFrames(250)
            await snap("02c-network-map-drop-print-\(suffix).png", in: outputDir, focusedOnly: true)
            appState.networkMapState.demoHoveredDropAction = nil

            // 2d. Multi-fabric Network Map — Live Packet Pulses & Transceiver TX/RX LEDs
            // Exercises real AppleTalkInterfaceTrafficRegistry -> buildNetworkMapSnapshot ->
            // NetworkMapModel -> updateTrafficPulses -> GPU pulse & 7x7 LED jewel rendering!
            appState.networkMapState.selectedNodeID = nil
            await waitFrames(180)
            let tashTalkIface = TashTalkConstants.interfaceString(device: "/dev/cu.usbserial-FT1")
            // Stagger real TX/RX packets across EtherTalk and LocalTalk so pulses are visibly
            // mid-flight on both the top trunk and colored fabric rails while LEDs glow green/amber!
            AppleTalkInterfaceTrafficRegistry.shared.recordTx(
                interface: "en0",
                destinationNetwork: 100,
                destinationNode: 42
            )
            AppleTalkInterfaceTrafficRegistry.shared.recordTx(
                interface: tashTalkIface,
                destinationNetwork: 200,
                destinationNode: 88
            )
            await waitFrames(380)
            AppleTalkInterfaceTrafficRegistry.shared.recordRx(
                interface: "en0",
                sourceNetwork: 100,
                sourceNode: 55
            )
            AppleTalkInterfaceTrafficRegistry.shared.recordTx(
                interface: "en0",
                destinationNetwork: 100,
                destinationNode: 71
            )
            await waitFrames(140)
            await snap("02d-network-map-live-activity-\(suffix).png", in: outputDir, focusedOnly: true)
            // Wait for Hub pulses and LEDs to settle cleanly back to idle (0% idle CPU)
            await waitFrames(1500)

            // 2e. Direct Peer-to-Peer `Node A -> Node B` Pulse on the shared EtherTalk spine:
            // Exercises real AppleTalkInterfaceTrafficRegistry.recordPeerFlow -> buildNetworkMapSnapshot ->
            // NetworkMapLayout.wirePath(fromNodeID:toNodeID:) -> updateTrafficPulses!
            // Packet 1 (SE/30 100.55 -> Quadra 800 100.42) arrives at ~420 ms, lighting Quadra 800's
            // amber RX LED; Packet 2 launches at 450 ms, lighting SE/30's green TX LED and placing
            // the blue 5x5pt pulse squarely mid-spine at ~610 ms while Hub & gateway LEDs remain idle!
            AppleTalkInterfaceTrafficRegistry.shared.recordPeerFlow(
                interface: "en0",
                sourceNetwork: 100,
                sourceNode: 55,
                destinationNetwork: 100,
                destinationNode: 42
            )
            await waitFrames(450)
            AppleTalkInterfaceTrafficRegistry.shared.recordPeerFlow(
                interface: "en0",
                sourceNetwork: 100,
                sourceNode: 55,
                destinationNetwork: 100,
                destinationNode: 42
            )
            await waitFrames(160)
            await snap("02e-network-map-peer-to-peer-pulse-\(suffix).png", in: outputDir, focusedOnly: true)
            // Wait for peer pulse and arrival LED to settle cleanly back to 0% idle CPU
            await waitFrames(1000)

            // 3. Multi-fabric Network Map — Left-to-Right Orientation
            appState.setNetworkMapOrientation(.leftToRight, persist: false)
            await waitFrames(350)
            await snap("03-network-map-leftright-\(suffix).png", in: outputDir, focusedOnly: true)

            // 3b/3c. Direct P2P (Dashed) vs Relayed P2P (Dotted) side-by-side comparison
            seedCanonicalMockTopology(appState: appState, includeRelayedPeer: true)
            appState.setNetworkMapOrientation(.topDown, persist: false)
            appState.networkMapState.requestFit()
            await waitFrames(350)
            await snap("03b-network-map-relayed-topdown-\(suffix).png", in: outputDir, focusedOnly: true)

            appState.setNetworkMapOrientation(.leftToRight, persist: false)
            appState.networkMapState.requestFit()
            await waitFrames(350)
            await snap("03c-network-map-relayed-leftright-\(suffix).png", in: outputDir, focusedOnly: true)

            seedCanonicalMockTopology(appState: appState)
            await waitFrames(200)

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

            // 5. Unified Platinum Get Info Inspector Modal (100% action parity + Active Game Lobbies + clickable 32x32 host icon)
            if let pb = snapNow.nodes.first(where: { $0.title == "PowerBook G3" }) {
                appState.openNetworkMapInspector(for: pb)
            } else if let q800 = snapNow.nodes.first(where: { $0.title == "Quadra 800" }) {
                appState.openNetworkMapInspector(for: q800)
            }
            await waitFrames(300)
            await snap("05-network-map-inspector-\(suffix).png", in: outputDir, focusedOnly: true)

            // 5b. Classic Mac Platinum "Choose Icon" modal opened from Get Info host icon
            appState.networkMapState.pendingOpenIconPicker = true
            await waitFrames(300)
            await snap("05b-network-map-icon-picker-\(suffix).png", in: outputDir, focusedOnly: true)
            NativeWindowManager.shared.dismissAllPopups()
            await waitFrames(150)
            appState.closeNetworkMapInspector()

            // 5b. Focused Game Lobby joystick tooltip on PowerBook G3 (no latency overlaid on map canvas)
            if let pb = snapNow.nodes.first(where: { $0.title == "PowerBook G3" }) {
                appState.networkMapState.selectedNodeID = pb.id
                appState.networkMapState.focusedServiceCapability = .game
                appState.networkMapState.isKeyboardFocusVisible = true
            }
            await waitFrames(300)
            await snap("08-network-map-game-tooltip-\(suffix).png", in: outputDir, focusedOnly: true)
            appState.networkMapState.focusedServiceCapability = nil
            appState.networkMapState.isKeyboardFocusVisible = false
            appState.networkMapState.selectedNodeID = nil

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
            await captureTunnels(suffix)
        }

        /// 9. Three AURP tunnels in one item, and a router on the Ethernet
        func captureTunnels(_ suffix: String) async {
            let map = appState.networkMapState
            let tunnels = NetworkMapSnapshot.tunnelGroupNodeID
            let zone = "zone:\(tunnels):BASEMENT LAB"
            map.openNodes = [:]
            map.tunnelGroupName = nil
            seedCanonicalMockTopology(appState: appState)
            appState.seedNetworkMapRouters()
            appState.setMainWindowViewMode(.map, persist: false)
            map.requestFit()
            await waitFrames(350)
            await snap("09-network-map-tunnels-closed-\(suffix).png", in: outputDir, focusedOnly: true)

            appState.setNetworkMapNode(tunnels, open: true, persist: false)
            appState.setNetworkMapNode(zone, open: true, persist: false)
            map.requestFit()
            await waitFrames(350)
            await snap("09b-network-map-tunnels-open-\(suffix).png", in: outputDir, focusedOnly: true)

            appState.setNetworkMapOrientation(.leftToRight, persist: false)
            await waitFrames(350)
            await snap("09c-network-map-tunnels-leftright-\(suffix).png", in: outputDir, focusedOnly: true)
            appState.setNetworkMapOrientation(.topDown, persist: false)
            map.contextMenuNodeID = tunnels
            map.pendingOpenContextMenu = true
            await waitFrames(250)
            await snap("09d-network-map-tunnels-menu-\(suffix).png", in: outputDir, focusedOnly: false)
            NativeWindowManager.shared.dismissAllPopups()
            await waitFrames(150)

            map.showRenameTunnelGroup = true
            await waitFrames(300)
            await snap("09e-network-map-tunnels-rename-\(suffix).png", in: outputDir, focusedOnly: false)
            NativeWindowManager.shared.dismissAllModals()
            await waitFrames(150)

            if let node = appState.buildNetworkMapSnapshot().node(withID: tunnels) {
                appState.openNetworkMapInspector(for: node)
            }
            await waitFrames(300)
            await snap("09f-network-map-tunnels-info-\(suffix).png", in: outputDir, focusedOnly: true)
            appState.closeNetworkMapInspector()
            appState.routerService.clearDemo()
            map.openNodes = [:]
        }

        await capturePair("light", mode: .light)
        await capturePair("dark", mode: .dark)

        // Cleanup
        appState.appearance.modeOverride = initialAppearance
        appState.appearance.applyMode()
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
        appState.networkMapState.demoDeviceHints = [:]
        AppleTalkInterfaceTrafficRegistry.shared.resetForTesting()
        appState.gameLobbies.showDemo(nil)
        appState.networkMapState.remoteHostInspector.demoInfoByTitle = [:]
        appState.showMainWindow = false
        await waitFrames(150)
        Application.quit()
    }
}
