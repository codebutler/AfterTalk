// ScreenshotCapture+NoticesInspector.swift
// AfterTalkGUI
//
// Server notices, Network Inspector, Packet Monitor, P2P Trusted Peers, and AEP Ping capture sequences.

import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import AfterTalkClient
import SwiftImGui
import CImGui
import AFPProtocol
import AFPServer
import AppleTalkCore
import AppleTalkRouter
import RetroProxy
import ClassicMacArchives
import ClassicMacFormats
import AppleTalkP2P

extension ScreenshotCapture {
    /// Capture visual QA screenshots of non-intrusive inline Platinum AFP server
    /// message banners, shutdown countdown warning banner, and Connection & Volume Info history.
    static func runServerMessagesCaptureSequence(appState: AppState, outputDir: URL) async {
        appState.appearance.selectScheme(10, persist: false) // Classic Mac OS 9 Lavender
        appState.discovery.stop()
        appState.discovery.bonjour.clearResults()
        appState.discovery.errorMessage = ""
        appState.showMainWindow = false

        let baseDate = Date(timeIntervalSince1970: 1_728_246_480)
        let demoItems: [AFPFileInfo] = [
            makeDemoItem(nodeID: 10, parentID: 2, name: "Applications", isDir: true, label: 5, loc: (24, 18), offspring: 12, modDate: baseDate),
            makeDemoItem(nodeID: 11, parentID: 2, name: "Documents", isDir: true, label: 7, loc: (132, 18), offspring: 4, modDate: baseDate),
            makeDemoItem(nodeID: 12, parentID: 2, name: "System Folder", isDir: true, label: 0, loc: (240, 18), offspring: 24, modDate: baseDate),
            makeDemoItem(nodeID: 13, parentID: 2, name: "Utilities", isDir: true, label: 2, loc: (348, 18), offspring: 8, modDate: baseDate),
            makeDemoItem(nodeID: 14, parentID: 2, name: "Read Me First", isDir: false, type: "TEXT", creator: "ttxt", label: 0, loc: (24, 102), dataLen: 1120, modDate: baseDate),
            makeDemoItem(nodeID: 15, parentID: 2, name: "SimpleText", isDir: false, type: "APPL", creator: "ttxt", label: 0, loc: (132, 102), dataLen: 4096, rsrcLen: 1837, modDate: baseDate),
            makeDemoItem(nodeID: 16, parentID: 2, name: "Backup Archive.sit", isDir: false, type: "SITD", creator: "SIT!", label: 6, loc: (240, 102), dataLen: 842_240, modDate: baseDate),
        ]

        let client = AFPClient(transport: DemoNoOpAFPTransport())
        let session = BrowserSession(
            client: client,
            volumeID: 1,
            volumeName: "Macintosh HD",
            serverName: "Quadra 800",
            ownsVolume: false
        )
        var volInfo = AFPVolumeInfo()
        volInfo.volumeID = 1
        volInfo.name = "Macintosh HD"
        volInfo.totalBytes = 2_147_483_648
        volInfo.freeBytes = 1_610_612_736
        session.volumeInfo = volInfo

        var dirFI = FinderInfo(isDirectory: true)
        dirFI.windowRect = (top: 80, left: 80, bottom: 440, right: 660)
        session.directoryFinderInfo = dirFI
        session.items = demoItems
        session.rebuildListRows()
        session.viewMode = .icon
        session.selectedNodeIDs = [15]

        let notices = appState.noticeState(for: client, serverName: "Quadra 800")
        notices.machineType = "Macintosh Quadra 800"
        notices.afpVersionString = "AFP 2.2"

        appState.browserSessions = [session]
        SetWindowFocus.now("###browser_\(session.id)")

        // 1. Login greeting / info banner
        notices.record(AFPServerNotice(
            kind: .loginMessage("Welcome to Quadra 800 AppleShare! Nightly backups run at 11:00 PM."),
            receivedAt: Date().addingTimeInterval(-180)
        ))
        await waitFrames(350)
        await snap("01-finder-login-greeting-banner.png", in: outputDir, focusedOnly: true)

        // 2. Shutdown warning banner (dismiss info banner first to show standalone shutdown banner)
        notices.dismissInfoBanner()
        notices.record(AFPServerNotice(
            kind: .shutdownWarning(
                minutes: 5,
                isUserDisconnect: false,
                message: "Scheduled SCSI disk maintenance. Please save open documents."
            ),
            receivedAt: Date(),
            attentionCode: AFPAttentionCode(rawValue: 0xA005)
        ))
        await waitFrames(350)
        await snap("02-finder-shutdown-banner.png", in: outputDir, focusedOnly: true)

        // 3. Both shutdown warning + live broadcast message stacked cleanly in List View
        session.viewMode = .list
        notices.record(AFPServerNotice(
            kind: .serverMessage("Please copy any urgent files to PowerMac G4 before shutdown."),
            receivedAt: Date().addingTimeInterval(5),
            attentionCode: AFPAttentionCode(rawValue: 0x2000)
        ))
        await waitFrames(350)
        await snap("03-finder-stacked-banners-list.png", in: outputDir, focusedOnly: true)

        // 4. Connection & Volume Info window showing full Server Messages history (including dismissed greeting)
        appState.openConnectionInfo(for: session)
        await waitFrames(350)
        await snap("04-connection-info-message-history.png", in: outputDir, focusedOnly: true)

        PlatformBridge.exitProcess(0)
    }


    static func runInspectorCaptureSequence(appState: AppState, outputDir: URL) async {
        appState.showMainWindow = false
        appState.appearance.selectScheme(10, persist: false)
        await waitFrames(250)

        let iface = appState.links.defaultInterface.isEmpty ? "vmenet0" : appState.links.defaultInterface
        appState.resolverService.selectedInterface = iface
        appState.networkInspector.seedDemo(interface: iface)
        appState.routerService.seedDemo(primaryInterface: iface)
        appState.macIPGatewayService.seedDemo(interfaces: [iface])

        // 1. Zones & NBP tab (All Zones + live AEP Echo Test)
        appState.resolverService.selectedTabIndex = 0
        appState.showAppleTalkTools = true
        SetWindowFocus.now(AfterTalkWindowID.appleTalkTools)
        await waitFrames(450)
        await snap("inspector-zones-nbp.png", in: outputDir, focusedOnly: true)

        // 2. Routing Table tab (Active RTMP Routes + ZIP Zone Table)
        appState.resolverService.selectedTabIndex = 1
        await waitFrames(300)
        await snap("inspector-routing-table.png", in: outputDir, focusedOnly: true)

        // 3. MacIP Leases tab (Active MacIP Gateway leases)
        appState.resolverService.selectedTabIndex = 2
        await waitFrames(300)
        await snap("inspector-macip-leases.png", in: outputDir, focusedOnly: true)

        // 4. MacIP Leases tab empty state (when gateway is off)
        appState.macIPGatewayService.clearDemo()
        await waitFrames(250)
        await snap("inspector-macip-empty.png", in: outputDir, focusedOnly: true)

        appState.routerService.clearDemo()
        appState.networkInspector.clearDemo()
        appState.resolverService.selectedTabIndex = 0
        appState.showAppleTalkTools = false
        await waitFrames(150)
        Application.quit()
    }


    static func runPacketMonitorCaptureSequence(appState: AppState, outputDir: URL) async {
        appState.showMainWindow = false
        appState.appearance.selectScheme(10, persist: false)
        await waitFrames(250)

        let iface = appState.links.defaultInterface.isEmpty ? "vmenet0" : appState.links.defaultInterface
        appState.resolverService.selectedInterface = iface
        appState.packetMonitor.seedDemo(interface: iface)
        appState.resolverService.selectedTabIndex = 5
        appState.showAppleTalkTools = true
        SetWindowFocus.now(AfterTalkWindowID.appleTalkTools)
        await waitFrames(450)
        await snap("packet-monitor.png", in: outputDir, focusedOnly: true)
        appState.packetMonitor.clear()
        appState.showAppleTalkTools = false
        await waitFrames(150)
        Application.quit()
    }

    static func runP2PCaptureSequence(appState: AppState, outputDir: URL) async {
        appState.showMainWindow = false
        appState.appearance.selectScheme(10, persist: false) // Lavender Platinum
        await waitFrames(250)

        let savedVolumes = appState.fileSharingService.volumes
        appState.fileSharingService.volumes = [
            SharedVolumeConfig(name: "Software Archive", path: "/Users/Shared/Software Archive", p2pAudience: .trustedReadOnly),
            SharedVolumeConfig(name: "Drop Box", path: "/Users/Shared/Drop Box", p2pAudience: .trustedReadWrite),
            SharedVolumeConfig(name: "Private Backups", path: "/Users/Shared/Private Backups", p2pAudience: .localLANOnly),
        ]
        appState.fileSharingService.selectedVolumeIndex = 0
        appState.p2pService.seedDemo()

        // 1. Compact Main Toolbar with Peers button + live red pending badge ("2")
        appState.setMainWindowCompact(true, persist: false)
        appState.showMainWindow = true
        SetWindowFocus.now(AfterTalkWindowID.main)
        await waitFrames(400)
        await snap("01-toolbar-peers-badge.png", in: outputDir, focusedOnly: true)
        appState.demoOpenToolbarPopupID = "##bevel_menu_tb_peers"
        await waitFrames(350)
        await snap("01b-toolbar-peers-menu.png", in: outputDir, focusedOnly: false)
        NativeWindowManager.shared.dismissAllPopups()
        appState.showMainWindow = false

        await captureTrustedPeersAndRequests(appState: appState, outputDir: outputDir)

        await capturePeerDirectoryAndActivity(appState: appState, outputDir: outputDir)

        await captureNetworkAndSharingSettings(appState: appState, outputDir: outputDir)

        await captureAppleShareWithPeer(appState: appState, outputDir: outputDir)

        await captureRouterWithPeerPort(appState: appState, outputDir: outputDir)

        appState.fileSharingService.volumes = savedVolumes
        await waitFrames(150)
        Application.quit()
    }

    /// Identity, trusted peers and trust requests.
    private static func captureTrustedPeersAndRequests(appState: AppState, outputDir: URL) async {
        // 2. Settings → P2P — Identity tab (first), then Trusted tab + Trusted Peer detail modal
        appState.p2pService.selectedPeersTab = 0
        appState.selectedSettingsPane = .p2p
        appState.showSettings = true
        SetWindowFocus.now(AfterTalkWindowID.settings)
        await waitFrames(450)
        await snap("02a-peers-identity.png", in: outputDir, focusedOnly: true)

        appState.p2pService.selectedPeersTab = 1
        appState.p2pService.selectedPeerID = appState.p2pService.snapshot.trustedPeers.first?.peerID
        await waitFrames(350)
        await snap("02-peers-trusted.png", in: outputDir, focusedOnly: true)

        if let firstTrusted = appState.p2pService.snapshot.trustedPeers.first {
            appState.p2pService.detailTrustedPeerID = firstTrusted.peerID
            appState.p2pService.showTrustedDetailModal = true
            await waitFrames(350)
            await snap("02b-peers-trusted-dialog.png", in: outputDir, focusedOnly: false)
            NativeWindowManager.shared.dismissAllModals()
            appState.p2pService.showTrustedDetailModal = false
            await waitFrames(250)
        }

        // 3. Peers — Requests (2) tab (clean list only) + Trust Request detail modal (full fingerprint!)
        appState.p2pService.selectedPeersTab = 2
        appState.p2pService.selectedRequestID = appState.p2pService.snapshot.incomingRequests.first?.id
        await waitFrames(350)
        await snap("03-peers-requests.png", in: outputDir, focusedOnly: true)

        if let firstReq = appState.p2pService.snapshot.incomingRequests.first {
            appState.p2pService.detailRequestPeerID = firstReq.peerID
            appState.p2pService.detailRequestDirection = .incoming
            appState.p2pService.showRequestDetailModal = true
            await waitFrames(350)
            await snap("03b-peers-request-dialog.png", in: outputDir, focusedOnly: false)
            NativeWindowManager.shared.dismissAllModals()
            appState.p2pService.showRequestDetailModal = false
            await waitFrames(250)
        }

        // 3c. Outgoing requests: one that waits for the peer's keys and is not sent yet, and one that
        // was sent and waits for an answer.
        let demoSnapshot = appState.p2pService.snapshot
        let waiting = PendingTrustRequest(
            direction: .outgoing,
            peerID: String(repeating: "5c", count: 32),
            displayName: "Omar's Quadra 700",
            zoneName: "Omar's Loft"
        )
        var sent = PendingTrustRequest(
            direction: .outgoing,
            peerID: String(repeating: "7e", count: 32),
            displayName: "Lena's PowerBook 180",
            zoneName: "Lena's Office"
        )
        sent.sentAt = Date()
        appState.p2pService.snapshot.outgoingRequests = [waiting, sent]
        await waitFrames(350)
        await snap("03c-peers-requests-outgoing.png", in: outputDir, focusedOnly: true)
        appState.p2pService.detailRequestPeerID = waiting.peerID
        appState.p2pService.detailRequestDirection = .outgoing
        appState.p2pService.showRequestDetailModal = true
        await waitFrames(350)
        await snap("03d-peers-request-not-sent-dialog.png", in: outputDir, focusedOnly: false)
        NativeWindowManager.shared.dismissAllModals()
        appState.p2pService.showRequestDetailModal = false
        appState.p2pService.snapshot = demoSnapshot
        await waitFrames(250)
    }

    /// The directory of peers, invitations and the Peers Activity window.
    private static func capturePeerDirectoryAndActivity(appState: AppState, outputDir: URL) async {
        // 4. Peers — Directory (4) tab (clean list, no embedded buttons) + Directory Peer detail modal
        appState.p2pService.selectedPeersTab = 3
        appState.p2pService.selectedDirectoryPeerID = appState.p2pService.snapshot.directoryPeers.dropFirst().first?.peerID
        await waitFrames(350)
        await snap("04-peers-directory.png", in: outputDir, focusedOnly: true)

        if appState.p2pService.snapshot.directoryPeers.count > 1 {
            appState.p2pService.detailDirectoryPeerID = appState.p2pService.snapshot.directoryPeers[1].peerID
            appState.p2pService.directoryRequestNoteDraft = "Hey Kira! Love your IIci setup."
            appState.p2pService.showDirectoryDetailModal = true
            await waitFrames(350)
            await snap("04b-peers-directory-dialog.png", in: outputDir, focusedOnly: false)
            NativeWindowManager.shared.dismissAllModals()
            appState.p2pService.showDirectoryDetailModal = false
            await waitFrames(250)
        }

        // 4b2. Directory Peer on another protocol version: Connect is disabled and says why
        if let outdated = appState.p2pService.snapshot.directoryPeers.first(where: { $0.versionProblem != nil }) {
            appState.p2pService.detailDirectoryPeerID = outdated.peerID
            appState.p2pService.showDirectoryDetailModal = true
            await waitFrames(350)
            await snap("04b2-peers-directory-incompatible.png", in: outputDir, focusedOnly: false)
            NativeWindowManager.shared.dismissAllModals()
            appState.p2pService.showDirectoryDetailModal = false
            await waitFrames(250)
        }

        // 4c. Create Invite Link modal
        appState.p2pService.openCreateInviteModal()
        await waitFrames(350)
        await snap("04c-peers-create-invite-dialog.png", in: outputDir, focusedOnly: false)
        NativeWindowManager.shared.dismissAllModals()
        appState.p2pService.showCreateInviteModal = false
        await waitFrames(250)

        // 4d. Add Peer modal
        appState.p2pService.addPeerCodeDraft = "aft1qpzry9x8gf2tvdw0s3jn54khce6mua7l..."
        appState.p2pService.addPeerNoteDraft = "Hey! Met on 68kMLA — want to share fonts?"
        appState.p2pService.showAddPeerModal = true
        await waitFrames(350)
        await snap("04d-peers-add-peer-dialog.png", in: outputDir, focusedOnly: false)
        NativeWindowManager.shared.dismissAllModals()
        appState.p2pService.showAddPeerModal = false
        appState.p2pService.addPeerCodeDraft = ""
        appState.p2pService.addPeerNoteDraft = ""
        await waitFrames(250)
        appState.showSettings = false

        // 4e. P2P Activity window (Peers, Relays, Log)
        appState.p2pService.selectedActivityTab = 0
        appState.p2pService.activityWindow.isOpen = true
        SetWindowFocus.now(appState.p2pService.activityWindow.id)
        await waitFrames(350)
        await snap("04e-p2p-activity-peers.png", in: outputDir, focusedOnly: true)
        appState.p2pService.selectedActivityTab = 1
        await waitFrames(250)
        await snap("04f-p2p-activity-relays.png", in: outputDir, focusedOnly: true)
        appState.p2pService.selectedActivityTab = 2
        await waitFrames(250)
        await snap("04g-p2p-activity-log.png", in: outputDir, focusedOnly: true)
        appState.p2pService.selectedActivityTab = 0
        appState.p2pService.activityWindow.isOpen = false
    }

    /// Network settings, and the settings of a shared folder.
    private static func captureNetworkAndSharingSettings(appState: AppState, outputDir: URL) async {
        // 5. Settings — Network pane (Interfaces & Advanced tabs)
        appState.selectedNetworkSettingsTab = 0
        appState.selectedSettingsPane = .appleTalk
        appState.showSettings = true
        SetWindowFocus.now(AfterTalkWindowID.settings)
        await waitFrames(350)
        await snap("05-settings-network-interfaces.png", in: outputDir, focusedOnly: true)

        appState.selectedNetworkSettingsTab = 2
        await waitFrames(300)
        await snap("05b-settings-network-advanced.png", in: outputDir, focusedOnly: true)
        appState.selectedNetworkSettingsTab = 0

        // 6. Settings — AppleShare tab (multi-column Shared Folders list) + Shared Folder edit modal
        appState.selectedSettingsPane = .appleShare
        appState.fileSharingService.selectedVolumeIndex = 0
        await waitFrames(350)
        await snap("06-settings-appleshare-p2p.png", in: outputDir, focusedOnly: true)

        appState.p2pService.showFolderEditModal = true
        await waitFrames(350)
        await snap("06b-settings-appleshare-folder-dialog.png", in: outputDir, focusedOnly: false)
        NativeWindowManager.shared.dismissAllModals()
        appState.p2pService.showFolderEditModal = false
        await waitFrames(250)
        appState.showSettings = false
    }

    /// AppleShare Activity while a peer is connected.
    private static func captureAppleShareWithPeer(appState: AppState, outputDir: URL) async {
        // 7. AppleShare Activity with a live P2P peer session (single-face icon + display name)
        let savedRunning = appState.fileSharingService.isRunning
        let savedStartedAt = appState.fileSharingService.startedAt
        let savedSessions = appState.fileSharingService.connectedSessions
        appState.fileSharingService.isRunning = true
        appState.fileSharingService.startedAt = Date().addingTimeInterval(-3840)
        appState.fileSharingService.connectedSessions = [
            AFPServerSessionInfo(
                id: 1,
                aspSessionID: 1,
                client: nil,
                clientDescription: "p2p:alice",
                peerID: "a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2",
                peerDisplayName: "Alice's Mac",
                userName: "Guest",
                isLoggedIn: true,
                isGuest: true,
                openForks: 1,
                openVolumes: ["Software Archive"],
                connectedSince: Date().addingTimeInterval(-740)
            ),
            AFPServerSessionInfo(
                id: 2,
                aspSessionID: 2,
                client: AppleTalkAddress(network: 200, node: 42, socket: 251),
                clientDescription: "200.42.251",
                userName: "eric",
                isLoggedIn: true,
                isGuest: false,
                openForks: 0,
                openVolumes: ["Private Backups"],
                connectedSince: Date().addingTimeInterval(-2100)
            ),
        ]
        appState.fileSharingService.activityWindow.isOpen = true
        SetWindowFocus.now(appState.fileSharingService.activityWindow.id)
        await waitFrames(400)
        await snap("07-appleshare-activity-p2p.png", in: outputDir, focusedOnly: true)
        appState.fileSharingService.activityWindow.isOpen = false
        appState.fileSharingService.isRunning = savedRunning
        appState.fileSharingService.startedAt = savedStartedAt
        appState.fileSharingService.connectedSessions = savedSessions
    }

    /// The router with a port that leads to a peer.
    private static func captureRouterWithPeerPort(appState: AppState, outputDir: URL) async {
        // 8. AppleTalk Router showing dynamic Peer-to-Peer port
        let iface = appState.links.defaultInterface.isEmpty ? "en0" : appState.links.defaultInterface
        appState.routerService.seedDemo(primaryInterface: iface)
        appState.routerService.ports.append(
            RouterPortDraft(
                kind: .p2p,
                interface: "p2p:alice",
                seedMode: .nonSeed,
                rangeStart: "",
                rangeEnd: "",
                zones: "Alice's Studio"
            )
        )
        let oldSnap = appState.routerService.snapshot
        appState.routerService.snapshot = RouterSnapshot(
            isRunning: oldSnap.isRunning,
            startedAt: oldSnap.startedAt,
            ports: oldSnap.ports + [
                RouterPortSnapshot(
                    id: "p2p:alice",
                    kind: .p2p,
                    interface: "p2p:alice",
                    seedMode: .nonSeed,
                    isExtended: true,
                    isActive: true,
                    isSeeded: false,
                    address: AppleTalkAddress(network: 65001, node: 1, socket: 0),
                    networkRange: AppleTalkNetworkRange(start: 65001, end: 65001),
                    zones: ["Alice's Studio"],
                    defaultZone: "Alice's Studio",
                    rxPackets: 612,
                    txPackets: 648,
                    forwardedPackets: 390,
                    droppedPackets: 0,
                    localDeliveredPackets: 222
                ),
            ],
            routes: oldSnap.routes,
            zones: oldSnap.zones,
            stats: oldSnap.stats
        )
        appState.routerService.selectedPortIndex = Int32(appState.routerService.ports.count - 1)
        appState.routerService.selectedTabIndex = 0
        appState.routerService.activityWindow.isOpen = true
        SetWindowFocus.now(appState.routerService.activityWindow.id)
        await waitFrames(400)
        await snap("08-appletalk-router-p2p.png", in: outputDir, focusedOnly: true)
        appState.routerService.activityWindow.isOpen = false
        appState.routerService.clearDemo()
    }

    static func runPingCaptureSequence(appState: AppState, outputDir: URL) async {
        appState.showMainWindow = false
        appState.appearance.selectScheme(10, persist: false)
        await waitFrames(250)

        let iface = appState.links.defaultInterface.isEmpty ? "vmenet0" : appState.links.defaultInterface
        appState.resolverService.selectedInterface = iface
        appState.resolverService.selectedTabIndex = 0
        appState.showAppleTalkTools = true
        SetWindowFocus.now(AfterTalkWindowID.appleTalkTools)
        await waitFrames(350)
        await snap("appletalk-tools-nbp.png", in: outputDir, focusedOnly: true)

        appState.resolverService.selectedTabIndex = 1
        await waitFrames(350)
        await snap("appletalk-tools-zones.png", in: outputDir, focusedOnly: true)

        appState.pingService.seedDemo()
        appState.resolverService.transportMode = AppleTalkToolTransportMode.ltoUDP.rawValue
        appState.resolverService.selectedTabIndex = 4
        await waitFrames(350)
        await snap("appletalk-tools-ping.png", in: outputDir, focusedOnly: true)

        appState.resolverService.transportMode = AppleTalkToolTransportMode.etherTalk.rawValue
        appState.pingService.clear()
        appState.packetMonitor.seedDemo(interface: iface)
        appState.resolverService.selectedTabIndex = 5
        await waitFrames(350)
        await snap("appletalk-tools-packet-monitor.png", in: outputDir, focusedOnly: true)

        appState.packetMonitor.clear()
        appState.showAppleTalkTools = false
        await waitFrames(150)
        Application.quit()
    }

    /// Captures Settings → AppleShare in Light and Dark Platinum showing:
    /// - AppleShare running with live `Add...`, `Remove`, and `Edit...` enabled
    /// - Global `Read-only access` enabled with clamped `Read-Only (global)` / `LAN Only (RO)`
    ///   indicators in the Shared Folders table
    /// - Live `Shared Folder` Edit modal with enabled Volume Name, Read-only, and Peer Access.
    static func runAppleShareLiveCaptureSequence(appState: AppState, outputDir: URL) async {
        let initialAppearance = appState.appearance.modeOverride
        let sharing = appState.fileSharingService
        let savedVolumes = sharing.volumes
        let savedRunning = sharing.isRunning
        let savedReadOnly = sharing.readOnly
        let savedAllowGuest = sharing.allowGuest
        let savedServerName = sharing.serverName
        let savedTCPAddress = sharing.boundTCPAddress
        let savedSelectedIdx = sharing.selectedVolumeIndex

        appState.showMainWindow = false
        appState.appearance.selectScheme(10, persist: false) // Lavender Platinum
        appState.p2pService.seedDemo()

        sharing.serverName = "Macintosh Quadra"
        sharing.enableTCP = true
        sharing.boundTCPAddress = "192.168.1.42"
        sharing.allowGuest = false
        sharing.authUsername = "admin"
        sharing.readOnly = true
        sharing.isRunning = true
        sharing.volumes = [
            SharedVolumeConfig(name: "Software Archive", path: "/Users/Shared/Software Archive", p2pAudience: .trustedReadOnly),
            SharedVolumeConfig(name: "Drop Box", path: "/Users/Shared/Drop Box", p2pAudience: .trustedReadWrite),
            SharedVolumeConfig(name: "Private Backups", path: "/Users/Shared/Private Backups", p2pAudience: .localLANOnly),
        ]
        sharing.selectedVolumeIndex = 1 // Highlight "Drop Box" ("Read-Only (global)")

        appState.selectedSettingsPane = .appleShare
        appState.showSettings = true
        SetWindowFocus.now(AfterTalkWindowID.settings)

        // 1. Light Platinum: Settings → AppleShare (running, global read-only clamped indicator)
        appState.appearance.modeOverride = .light
        appState.appearance.applyMode()
        await waitFrames(450)
        await snap("appleshare-live-settings-light.png", in: outputDir, focusedOnly: true)

        // 2. Light Platinum: Live Shared Folder Edit Modal (while AppleShare is running, global RO off to show per-folder checkbox)
        sharing.readOnly = false
        sharing.volumes[2].isReadOnly = true
        sharing.selectedVolumeIndex = 1
        appState.p2pService.showFolderEditModal = true
        await waitFrames(400)
        await snap("appleshare-live-edit-modal-light.png", in: outputDir, focusedOnly: false)
        NativeWindowManager.shared.dismissAllModals()
        appState.p2pService.showFolderEditModal = false
        await waitFrames(250)

        // 3. Dark Platinum: Settings → AppleShare (running, global read-only clamped indicator)
        sharing.readOnly = true
        sharing.selectedVolumeIndex = 1
        appState.appearance.modeOverride = .dark
        appState.appearance.applyMode()
        SetWindowFocus.now(AfterTalkWindowID.settings)
        await waitFrames(450)
        await snap("appleshare-live-settings-dark.png", in: outputDir, focusedOnly: true)

        // Restore state
        appState.showSettings = false
        sharing.volumes = savedVolumes
        sharing.isRunning = savedRunning
        sharing.readOnly = savedReadOnly
        sharing.allowGuest = savedAllowGuest
        sharing.serverName = savedServerName
        sharing.boundTCPAddress = savedTCPAddress
        sharing.selectedVolumeIndex = savedSelectedIdx
        appState.appearance.modeOverride = initialAppearance
        appState.appearance.applyMode()
        await waitFrames(150)
        Application.quit()
    }

    /// Captures Settings → AppleShare in Light and Dark Platinum showing classic Mac disk images
    /// (`.iso`, `.dsk`, `.hda`) served as live read-only AFP volumes alongside shared folders.
    static func runDiskImageSharingCaptureSequence(appState: AppState, outputDir: URL) async {
        let initialAppearance = appState.appearance.modeOverride
        let sharing = appState.fileSharingService
        let savedVolumes = sharing.volumes
        let savedRunning = sharing.isRunning
        let savedReadOnly = sharing.readOnly
        let savedAllowGuest = sharing.allowGuest
        let savedServerName = sharing.serverName
        let savedTCPAddress = sharing.boundTCPAddress
        let savedSelectedIdx = sharing.selectedVolumeIndex

        appState.showMainWindow = false
        appState.appearance.selectScheme(10, persist: false) // Lavender Platinum
        appState.p2pService.seedDemo()

        sharing.serverName = "Macintosh Quadra"
        sharing.enableTCP = true
        sharing.boundTCPAddress = "192.168.1.42"
        sharing.allowGuest = true
        sharing.authUsername = "admin"
        sharing.readOnly = false
        sharing.isRunning = true
        sharing.volumes = [
            SharedVolumeConfig(
                name: "Software Archive",
                path: "/Users/Shared/Software Archive",
                kind: .folder,
                p2pAudience: .trustedReadOnly
            ),
            SharedVolumeConfig(
                name: "Mac OS 9.2.2 Install",
                path: "/Users/Shared/Images/MacOS922.iso",
                kind: .diskImage,
                p2pAudience: .localLANOnly
            ),
            SharedVolumeConfig(
                name: "System 7.5.3 Tools",
                path: "/Users/Shared/Images/DiskTools.dsk",
                kind: .diskImage,
                p2pAudience: .trustedReadOnly
            ),
            SharedVolumeConfig(
                name: "BlueSCSI Games HD",
                path: "/Users/Shared/Images/GamesHD.hda",
                kind: .diskImage,
                p2pAudience: .publicReadOnly
            ),
        ]
        sharing.selectedVolumeIndex = 1 // Highlight "Mac OS 9.2.2 Install" disk image

        appState.selectedSettingsPane = .appleShare
        appState.showSettings = true
        SetWindowFocus.now(AfterTalkWindowID.settings)

        // 1. Light Platinum: Settings → AppleShare with mixed folders & classic disk images
        appState.appearance.modeOverride = .light
        appState.appearance.applyMode()
        await waitFrames(450)
        await snap("settings-appleshare-disk-images-light.png", in: outputDir, focusedOnly: true)

        // 2. Dark Platinum: Settings → AppleShare with mixed folders & classic disk images
        appState.appearance.modeOverride = .dark
        appState.appearance.applyMode()
        SetWindowFocus.now(AfterTalkWindowID.settings)
        await waitFrames(450)
        await snap("settings-appleshare-disk-images-dark.png", in: outputDir, focusedOnly: true)

        // Restore state
        appState.showSettings = false
        sharing.volumes = savedVolumes
        sharing.isRunning = savedRunning
        sharing.readOnly = savedReadOnly
        sharing.allowGuest = savedAllowGuest
        sharing.serverName = savedServerName
        sharing.boundTCPAddress = savedTCPAddress
        sharing.selectedVolumeIndex = savedSelectedIdx
        appState.appearance.modeOverride = initialAppearance
        appState.appearance.applyMode()
        await waitFrames(150)
        Application.quit()
    }

    /// Captures Settings → AppleShare and the Add Remote AFP Volume dialog (both compatible
    /// Saved Server compact mode and Add New Server full manual mode) in Light and Dark Platinum.
    static func runRemoteAFPProxyCaptureSequence(appState: AppState, outputDir: URL) async {
        let initialAppearance = appState.appearance.modeOverride
        let sharing = appState.fileSharingService
        let savedVolumes = sharing.volumes
        let savedRunning = sharing.isRunning
        let savedNetworks = sharing.networks
        let savedReadOnly = sharing.readOnly
        let savedAllowGuest = sharing.allowGuest
        let savedServerName = sharing.serverName
        let savedTCPAddress = sharing.boundTCPAddress
        let savedSelectedIdx = sharing.selectedVolumeIndex
        let savedServersBackup = appState.savedServerStore.servers

        appState.showMainWindow = false
        appState.appearance.selectScheme(10, persist: false) // Lavender Platinum
        appState.p2pService.seedDemo()

        // Seed both compatible TCP saved servers and an incompatible EtherTalk saved server
        // so the picker demonstrates filtering to TCP/IP AFP servers only.
        let demoTCPServers: [SavedServer] = [
            SavedServer(
                name: "Snow Leopard Mac",
                transportType: "tcp",
                host: "192.168.1.50",
                port: 548,
                interface: nil,
                isGuest: false,
                username: "eric",
                lastVolume: "Macintosh HD",
                hasSavedPassword: true
            ),
            SavedServer(
                name: "Netatalk NAS",
                transportType: "tcp",
                host: "192.168.1.20",
                port: 548,
                interface: nil,
                isGuest: true,
                username: "",
                lastVolume: "RetroArchive",
                hasSavedPassword: false,
                preferredReadOnly: true
            ),
        ]
        let demoAppleTalkServer = SavedServer(
            name: "Macintosh Quadra 650",
            transportType: "ethertalk",
            host: "65280.42.250",
            port: 548,
            interface: "en0",
            isGuest: true,
            username: "",
            lastVolume: "Quadra HD"
        )
        appState.savedServerStore.seedDemo(demoTCPServers + [demoAppleTalkServer])

        let snowLeopardCfg = RemoteAFPProxyConfig(
            host: "192.168.1.50",
            port: 548,
            remoteVolume: "Macintosh HD",
            displayName: "Snow Leopard HD",
            isGuest: false,
            username: "eric",
            isReadOnly: false
        )
        let nasCfg = RemoteAFPProxyConfig(
            host: "192.168.1.20",
            port: 548,
            remoteVolume: "RetroArchive",
            displayName: "NAS Archive",
            isGuest: true,
            isReadOnly: true
        )

        sharing.serverName = "Macintosh Quadra"
        sharing.enableTCP = true
        sharing.boundTCPAddress = "192.168.1.42"
        sharing.allowGuest = true
        sharing.authUsername = "admin"
        sharing.readOnly = false
        sharing.isRunning = true
        sharing.networks = sharingNetworks
        sharing.volumes = [
            SharedVolumeConfig(
                name: "Software Archive",
                path: "/Users/Shared/Software Archive",
                kind: .folder,
                p2pAudience: .trustedReadOnly
            ),
            SharedVolumeConfig(
                name: "Mac OS 9.2.2 Install",
                path: "/Users/Shared/Images/MacOS922.iso",
                kind: .diskImage,
                p2pAudience: .localLANOnly
            ),
            SharedVolumeConfig(
                name: snowLeopardCfg.effectiveDisplayName,
                path: snowLeopardCfg.formattedURL(includeCredentials: false),
                kind: .remoteAFP,
                p2pAudience: .trustedReadWrite,
                isReadOnly: false,
                remoteAFPConfig: snowLeopardCfg
            ),
            SharedVolumeConfig(
                name: nasCfg.effectiveDisplayName,
                path: nasCfg.formattedURL(includeCredentials: false),
                kind: .remoteAFP,
                p2pAudience: .trustedReadOnly,
                isReadOnly: true,
                remoteAFPConfig: nasCfg
            ),
        ]
        sharing.selectedVolumeIndex = 2 // Highlight "Snow Leopard HD" TCP Bridge

        appState.selectedSettingsPane = .appleShare
        appState.showSettings = true
        SetWindowFocus.now(AfterTalkWindowID.settings)

        // 0. Light & Dark Platinum: Settings -> AppleShare with clean Add... popup button + Remove + Edit...
        appState.appearance.modeOverride = .light
        appState.appearance.applyMode()
        await waitFrames(450)
        await snap("settings-appleshare-proxy-light.png", in: outputDir, focusedOnly: true)

        appState.appearance.modeOverride = .dark
        appState.appearance.applyMode()
        await waitFrames(450)
        await snap("settings-appleshare-proxy-dark.png", in: outputDir, focusedOnly: true)

        // 1. Light & Dark Platinum: Add Remote AFP Volume dialog with a compatible Saved Server selected (compact form)
        sharing.openAddProxyVolumeModal(compatibleServers: demoTCPServers)
        sharing.proxyDisplayName = "Snow Leopard HD"
        sharing.proxyP2PAudienceIndex = 1 // Trusted Peers (Read-Only)
        appState.appearance.modeOverride = .light
        appState.appearance.applyMode()
        await waitFrames(450)
        await snap("settings-appleshare-proxy-saved-light.png", in: outputDir, focusedOnly: false)

        appState.appearance.modeOverride = .dark
        appState.appearance.applyMode()
        await waitFrames(450)
        await snap("settings-appleshare-proxy-saved-dark.png", in: outputDir, focusedOnly: false)

        // 2. Light & Dark Platinum: Add Remote AFP Volume dialog with "Add New Server..." selected (full manual form)
        sharing.selectAddNewServerInProxyModal()
        sharing.proxyHost = "snowleopard.local"
        sharing.proxyPort = "548"
        sharing.proxyRemoteVolume = "Macintosh HD"
        sharing.proxyDisplayName = "Snow Leopard HD"
        sharing.proxyIsGuest = false
        sharing.proxyUsername = "eric"
        sharing.proxyPassword = "demo-password"
        sharing.proxyIsReadOnly = false
        sharing.proxyP2PAudienceIndex = 1
        appState.appearance.modeOverride = .light
        appState.appearance.applyMode()
        await waitFrames(450)
        await snap("settings-appleshare-proxy-new-light.png", in: outputDir, focusedOnly: false)

        appState.appearance.modeOverride = .dark
        appState.appearance.applyMode()
        await waitFrames(450)
        await snap("settings-appleshare-proxy-new-dark.png", in: outputDir, focusedOnly: false)

        NativeWindowManager.shared.dismissAllModals()
        sharing.showProxyVolumeModal = false
        sharing.proxyPassword = ""
        await waitFrames(250)

        // Restore state
        appState.showSettings = false
        appState.savedServerStore.seedDemo(savedServersBackup)
        sharing.volumes = savedVolumes
        sharing.isRunning = savedRunning
        sharing.networks = savedNetworks
        sharing.readOnly = savedReadOnly
        sharing.allowGuest = savedAllowGuest
        sharing.serverName = savedServerName
        sharing.boundTCPAddress = savedTCPAddress
        sharing.selectedVolumeIndex = savedSelectedIdx
        appState.appearance.modeOverride = initialAppearance
        appState.appearance.applyMode()
        await waitFrames(150)
        Application.quit()
    }

}
