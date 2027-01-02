// ScreenshotCapture+SettingsNav.swift
// AfterTalkGUI
//
// Automated Retina Metal screenshot capture sequence verifying the left-side
// Settings navigation list (alphabetical General & Services sections, Classic Mac
// OS 9 icons, inline pending counter badges, and right-aligned service status dots)
// and all 8 unified Service Activity windows in Light & Dark Platinum.
// Triggered via AFTERTALK_SETTINGS_NAV_CAPTURE=1.

import Foundation
import SwiftImGui
import AppleTalkCore
import AppleTalkP2P
import AFPServer
import RetroProxy

extension ScreenshotCapture {
    static func runSettingsNavCaptureSequence(appState: AppState, outputDir: URL) async {
        appState.showMainWindow = false
        let initialAppearance = appState.appearance.modeOverride ?? .light
        appState.appearance.selectScheme(10, persist: false)
        appState.appearance.modeOverride = initialAppearance
        appState.appearance.applyMode()
        await waitFrames(250)

        // Seed a realistic mix of service statuses so all dot states and inline badges are visible:
        // Running (green): AppleShare, MCP (badge 1), NetBoot, Peers (badge 2), Proxy, Router
        // Starting (amber): Time
        // Error (red): Dial-In
        // Stopped (muted gray): MacIP, Printing
        seedAppleShareWithBackupFolder(appState)

        appState.retroProxyService.seedDemo(mode: .retro)
        appState.netBootService.seedDemo(withNetBoot1: false, withApple2: true)
        appState.p2pService.seedDemo()
        appState.backupService.seedDemo()
        let routerIface = appState.links.defaultInterface.isEmpty ? "en0" : appState.links.defaultInterface
        appState.routerService.seedDemo(primaryInterface: routerIface)
        appState.mcpService.seedDemo(active: true)

        let demoSavedTCP = SavedServer(
            name: "Snow Leopard Mac",
            transportType: "tcp",
            host: "192.168.1.50",
            port: 548,
            interface: nil,
            isGuest: false,
            username: "eric",
            lastVolume: "Macintosh HD"
        )
        let savedServersBackup = appState.savedServerStore.servers
        appState.savedServerStore.seedDemo([
            demoSavedTCP,
            SavedServer(
                name: "Quadra 800",
                transportType: "ethertalk",
                host: "65280.88.250",
                port: 548,
                interface: "en0",
                isGuest: false,
                username: "alex",
                lastVolume: "Macintosh HD"
            ),
        ])

        appState.timeServerService.seedDemo(interfaces: ["en0", LToUDPConstants.interfaceString()])
        appState.arapService.errorMessage = "Serial port /dev/cu.usbserial-FT232R not connected."

        appState.showSettings = true
        SetWindowFocus.now(AfterTalkWindowID.settings)

        // 01–03: General section (alphabetical: Application, Finder, Network)
        appState.selectedSettingsPane = .appearance
        appState.selectedApplicationSettingsTab = 0
        await waitFrames(250)
        await snap("01a-application-general.png", in: outputDir, focusedOnly: true)
        appState.selectedApplicationSettingsTab = 1
        await waitFrames(200)
        await snap("01b-application-appearance.png", in: outputDir, focusedOnly: true)
        appState.selectedApplicationSettingsTab = 0

        appState.selectedSettingsPane = .finder
        await waitFrames(250)
        await snap("02-finder.png", in: outputDir, focusedOnly: true)

        await captureNetworkSettings(appState: appState, outputDir: outputDir)

        // 04–13: Services section (alphabetical: AppleShare .. Time) + refactored modals
        let servicePanes: [(Int32, String)] = [
            (2,  "04-appleshare.png"),
            (13, "04b-backups.png"),
            (8,  "05-dialin.png"),
            (4,  "06-macip.png"),
            (10, "07-mcp.png"),
            (7,  "08-netboot.png"),
            (11, "09-peers-identity.png"),
            (3,  "10-printing.png"),
            (6,  "11-proxy.png"),
            (12, "12a-router-ports.png"),
            (5,  "13-time.png"),
        ]
        appState.routerService.selectedSettingsTab = 0
        appState.netBootService.selectedModeTab = 0
        appState.p2pService.selectedPeersTab = 0
        for (tab, filename) in servicePanes {
            appState.selectedSettingsPane = SettingsPane(rawValue: tab)
            await waitFrames(250)
            await snap(filename, in: outputDir, focusedOnly: true)
            if tab == 2 {
                await captureAppleShareModals(savedServer: demoSavedTCP, appState: appState, outputDir: outputDir)
            } else if tab == 13 {
                await captureBackupTargetModal(appState: appState, outputDir: outputDir)
            } else if tab == 7 {
                await captureApple2NetBoot(appState: appState, outputDir: outputDir)
            } else if tab == 11 {
                await capturePeerTabsAndModals(appState: appState, outputDir: outputDir)
            } else if tab == 6 {
                await captureProxyRuleModal(appState: appState, outputDir: outputDir)
            } else if tab == 12 {
                await captureRouterModals(appState: appState, outputDir: outputDir)
            }
        }

        // 14–15: Dark Platinum spot-checks (AppleShare + Peers)
        appState.appearance.modeOverride = .dark
        appState.appearance.applyMode()
        appState.selectedSettingsPane = .appleShare
        await waitFrames(300)
        await snap("14-appleshare-dark.png", in: outputDir, focusedOnly: true)

        appState.selectedSettingsPane = .p2p
        await waitFrames(250)
        await snap("15-peers-dark.png", in: outputDir, focusedOnly: true)

        // 16–23: All 8 unified Service Activity windows (alphabetical, respecting --light/--dark)
        appState.showSettings = false
        appState.appearance.modeOverride = initialAppearance
        appState.appearance.applyMode()
        await waitFrames(200)

        await captureActivityWindows(appState: appState, outputDir: outputDir)

        // Cleanup
        appState.savedServerStore.seedDemo(savedServersBackup)
        appState.fileSharingService.isRunning = false
        appState.fileSharingService.connectedSessions = []
        appState.fileSharingService.boundTCPAddress = ""
        appState.retroProxyService.clearDemo()
        appState.netBootService.clearDemo()
        appState.routerService.clearDemo()
        appState.mcpService.clearDemo()
        appState.timeServerService.clearDemo()
        appState.arapService.errorMessage = ""
        appState.showSettings = false
        appState.appearance.modeOverride = initialAppearance
        appState.appearance.applyMode()
        await waitFrames(150)
        Application.quit()
    }

    /// AppleShare with a folder for Time Machine and one person connected.
    private static func seedAppleShareWithBackupFolder(_ appState: AppState) {
        appState.fileSharingService.enableTCP = true
        appState.fileSharingService.enableBonjour = true
        appState.fileSharingService.enableSLP = true
        appState.fileSharingService.tcpPort = "548"
        appState.fileSharingService.volumes = [
            SharedVolumeConfig(name: "Macintosh Files", path: "/Users/eric/Shared/Macintosh Files"),
            SharedVolumeConfig(name: "Time Machine Backups", path: "/Users/eric/Shared/Time Machine", isTimeMachineTarget: true, quotaMegabytes: 512_000),
        ]
        appState.fileSharingService.selectedVolumeIndex = 1
        appState.fileSharingService.isRunning = true
        appState.fileSharingService.serverName = appState.computerName.name
        appState.fileSharingService.boundTCPAddress = "192.168.1.42:548"
        appState.fileSharingService.connectedSessions = [
            AFPServerSessionInfo(
                id: 1, aspSessionID: 1,
                client: AppleTalkAddress(network: 65280, node: 226, socket: 251),
                userName: "Akira", isLoggedIn: true, isGuest: false, openForks: 1,
                openVolumes: ["Macintosh Files"],
                connectedSince: Date().addingTimeInterval(-1800)
            ),
        ]
    }

    /// Network settings, also while the helper is missing.
    private static func captureNetworkSettings(appState: AppState, outputDir: URL) async {
        let savedIfaces = appState.links.interfaces
        let savedOff = appState.links.offInterfaces
        appState.links.interfaces = ["en0", "en5", "vmenet0"]
        appState.discovery.nbp.seedDemo(
            entries: [
                DiscoveredServer(object: "Mac9", type: "AFPServer", zone: "Engineering", network: 100, node: 42, socket: 254, interface: "en0"),
                DiscoveredServer(object: "Quadra 800", type: "AFPServer", zone: "Engineering", network: 100, node: 88, socket: 254, interface: "en0"),
                DiscoveredServer(object: "Mac7", type: "AFPServer", zone: "*", network: 65280, node: 226, socket: 254, interface: "vmenet0"),
            ],
            statuses: [
                InterfaceBrowseStatus(interface: "en0", state: .browsing, serverCount: 2, deviceCount: 2),
                InterfaceBrowseStatus(interface: "en5", state: .browsing, serverCount: 0, deviceCount: 0),
                InterfaceBrowseStatus(interface: "vmenet0", state: .browsing, serverCount: 1, deviceCount: 1),
            ]
        )

        appState.selectedSettingsPane = .appleTalk
        appState.selectedNetworkSettingsTab = 0
        appState.links.offInterfaces = []
        await waitFrames(250)
        await snap("03a-network-interfaces.png", in: outputDir, focusedOnly: true)
        appState.links.offInterfaces = ["en5"]
        await waitFrames(200)
        await snap("03a2-network-interfaces-manual.png", in: outputDir, focusedOnly: true)
        appState.links.offInterfaces = []

        // Network error state: physical interfaces needing AfterTalk Helper
        let savedHelperStatus = appState.fskitService.helperStatus
        appState.fskitService.helperStatus = .notRegistered
        appState.discovery.nbp.seedDemo(
            entries: [
                DiscoveredServer(object: "Mac7", type: "AFPServer", zone: "*", network: 65280, node: 226, socket: 254, interface: "vmenet0"),
            ],
            statuses: [
                InterfaceBrowseStatus(interface: "en0", state: .needsHelper, serverCount: 0, deviceCount: 0),
                InterfaceBrowseStatus(interface: "en5", state: .needsHelper, serverCount: 0, deviceCount: 0),
                InterfaceBrowseStatus(interface: "vmenet0", state: .browsing, serverCount: 1, deviceCount: 1),
            ]
        )
        await waitFrames(200)
        await snap("03a3-network-interfaces-needs-helper.png", in: outputDir, focusedOnly: true)
        appState.selectedSettingsPane = .appearance
        await waitFrames(200)
        await snap("03a4-network-needs-helper-unselected.png", in: outputDir, focusedOnly: true)
        appState.selectedSettingsPane = .appleTalk
        appState.fskitService.helperStatus = savedHelperStatus
        appState.discovery.nbp.seedDemo(
            entries: [
                DiscoveredServer(object: "Mac9", type: "AFPServer", zone: "Engineering", network: 100, node: 42, socket: 254, interface: "en0"),
                DiscoveredServer(object: "Quadra 800", type: "AFPServer", zone: "Engineering", network: 100, node: 88, socket: 254, interface: "en0"),
                DiscoveredServer(object: "Mac7", type: "AFPServer", zone: "*", network: 65280, node: 226, socket: 254, interface: "vmenet0"),
            ],
            statuses: [
                InterfaceBrowseStatus(interface: "en0", state: .browsing, serverCount: 2, deviceCount: 2),
                InterfaceBrowseStatus(interface: "en5", state: .browsing, serverCount: 0, deviceCount: 0),
                InterfaceBrowseStatus(interface: "vmenet0", state: .browsing, serverCount: 1, deviceCount: 1),
            ]
        )

        appState.selectedNetworkSettingsTab = 1
        await waitFrames(200)
        await snap("03b-network-localtalk.png", in: outputDir, focusedOnly: true)
        appState.selectedNetworkSettingsTab = 2
        await waitFrames(200)
        await snap("03c-network-advanced.png", in: outputDir, focusedOnly: true)
        appState.selectedNetworkSettingsTab = 0
        appState.links.interfaces = savedIfaces
        appState.links.offInterfaces = savedOff
    }

    /// Editing a shared folder, and adding a volume of another server.
    private static func captureAppleShareModals(savedServer demoSavedTCP: SavedServer, appState: AppState, outputDir: URL) async {
        // AppleShare Shared Folder Edit modal (Time Machine + Max Size quota)
        appState.p2pService.showFolderEditModal = true
        await waitFrames(300)
        await snap("04-appleshare-edit-modal.png", in: outputDir, focusedOnly: false)
        NativeWindowManager.shared.dismissAllModals()
        appState.p2pService.showFolderEditModal = false
        await waitFrames(200)

        // AppleShare Add Remote AFP Volume modal (saved server selected, no redundant Address row)
        appState.fileSharingService.openAddProxyVolumeModal(compatibleServers: [demoSavedTCP])
        appState.fileSharingService.proxyDisplayName = "Snow Leopard HD"
        appState.fileSharingService.proxyP2PAudienceIndex = 1
        await waitFrames(300)
        await snap("04-appleshare-proxy-saved.png", in: outputDir, focusedOnly: false)
        NativeWindowManager.shared.dismissAllModals()
        appState.fileSharingService.showProxyVolumeModal = false
        await waitFrames(200)
    }

    /// Adding a backup target.
    private static func captureBackupTargetModal(appState: AppState, outputDir: URL) async {
        // Backups Add/Edit Target modal (Saved Server picker)
        appState.backupService.openAddTargetModal(
            savedServers: appState.savedServerStore.servers,
            defaultInterface: "en0"
        )
        appState.backupService.draftDestinationPath = "/Users/Shared/Vintage Backups/Snow Leopard Mac"
        await waitFrames(300)
        await snap("04b-backups-add-modal.png", in: outputDir, focusedOnly: false)
        NativeWindowManager.shared.dismissAllModals()
        appState.backupService.showTargetModal = false
        await waitFrames(200)
    }

    /// NetBoot for the Apple II.
    private static func captureApple2NetBoot(appState: AppState, outputDir: URL) async {
        // NetBoot Apple IIgs / IIe tab
        appState.netBootService.selectedModeTab = 1
        await waitFrames(250)
        await snap("08b-netboot-apple2.png", in: outputDir, focusedOnly: true)
        appState.netBootService.selectedModeTab = 0
    }

    /// The tabs of the Peers settings with their dialogs.
    private static func capturePeerTabsAndModals(appState: AppState, outputDir: URL) async {
        // Peers Trusted, Requests, Directory + all 5 modals
        appState.p2pService.selectedPeersTab = 1
        appState.p2pService.selectedPeerID = appState.p2pService.snapshot.trustedPeers.first?.peerID
        await waitFrames(250)
        await snap("09b-peers-trusted.png", in: outputDir, focusedOnly: true)
        if let firstTrusted = appState.p2pService.snapshot.trustedPeers.first {
            appState.p2pService.detailTrustedPeerID = firstTrusted.peerID
            appState.p2pService.showTrustedDetailModal = true
            await waitFrames(300)
            await snap("09c-peers-trusted-dialog.png", in: outputDir, focusedOnly: false)
            NativeWindowManager.shared.dismissAllModals()
            appState.p2pService.showTrustedDetailModal = false
            await waitFrames(200)
        }

        appState.p2pService.selectedPeersTab = 2
        appState.p2pService.selectedRequestID = appState.p2pService.snapshot.incomingRequests.first?.id
        await waitFrames(250)
        await snap("09c2-peers-requests.png", in: outputDir, focusedOnly: true)
        if let firstReq = appState.p2pService.snapshot.incomingRequests.first {
            appState.p2pService.detailRequestPeerID = firstReq.peerID
            appState.p2pService.detailRequestDirection = .incoming
            appState.p2pService.showRequestDetailModal = true
            await waitFrames(300)
            await snap("09d-peers-request-dialog.png", in: outputDir, focusedOnly: false)
            NativeWindowManager.shared.dismissAllModals()
            appState.p2pService.showRequestDetailModal = false
            await waitFrames(200)
        }

        appState.p2pService.selectedPeersTab = 3
        appState.p2pService.selectedDirectoryPeerID = appState.p2pService.snapshot.directoryPeers.dropFirst().first?.peerID
        await waitFrames(250)
        if appState.p2pService.snapshot.directoryPeers.count > 1 {
            appState.p2pService.detailDirectoryPeerID = appState.p2pService.snapshot.directoryPeers[1].peerID
            appState.p2pService.directoryRequestNoteDraft = "Hey Kira! Love your IIci setup."
            appState.p2pService.showDirectoryDetailModal = true
            await waitFrames(300)
            await snap("09e-peers-directory-dialog.png", in: outputDir, focusedOnly: false)
            NativeWindowManager.shared.dismissAllModals()
            appState.p2pService.showDirectoryDetailModal = false
            await waitFrames(200)
        }

        appState.p2pService.openCreateInviteModal()
        await waitFrames(300)
        await snap("09f-peers-create-invite-dialog.png", in: outputDir, focusedOnly: false)
        NativeWindowManager.shared.dismissAllModals()
        appState.p2pService.showCreateInviteModal = false
        await waitFrames(200)

        appState.p2pService.addPeerCodeDraft = "aft1qpzry9x8gf2tvdw0s3jn54khce6mua7l..."
        appState.p2pService.addPeerNoteDraft = "Hey! Met on 68kMLA — want to share fonts?"
        appState.p2pService.showAddPeerModal = true
        await waitFrames(300)
        await snap("09g-peers-add-peer-dialog.png", in: outputDir, focusedOnly: false)
        NativeWindowManager.shared.dismissAllModals()
        appState.p2pService.showAddPeerModal = false
        appState.p2pService.addPeerCodeDraft = ""
        appState.p2pService.addPeerNoteDraft = ""
        appState.p2pService.selectedPeersTab = 0
        await waitFrames(200)
    }

    /// Adding a TLS bridge rule.
    private static func captureProxyRuleModal(appState: AppState, outputDir: URL) async {
        // Retro Proxy Add TLS Bridge Rule modal
        appState.retroProxyService.openAddRuleModal()
        appState.retroProxyService.applyDraftPreset(index: 1)
        await waitFrames(300)
        await snap("11b-proxy-add-modal.png", in: outputDir, focusedOnly: false)
        NativeWindowManager.shared.dismissAllModals()
        appState.retroProxyService.showAddRuleModal = false
        await waitFrames(200)
    }

    /// Editing a router port and an AURP tunnel, and the Advanced tab.
    private static func captureRouterModals(appState: AppState, outputDir: URL) async {
        // Router Port Edit modal
        appState.routerService.openEditPortModal(at: 1)
        await waitFrames(300)
        await snap("12a2-router-port-modal.png", in: outputDir, focusedOnly: false)
        NativeWindowManager.shared.dismissAllModals()
        appState.routerService.showPortModal = false
        await waitFrames(200)

        // Router AURP Tunnels tab + Edit AURP Tunnel modal
        appState.routerService.selectedSettingsTab = 1
        await waitFrames(250)
        await snap("12b-router-aurp.png", in: outputDir, focusedOnly: true)
        appState.routerService.openEditAURPModal(rowIndex: 0)
        await waitFrames(300)
        await snap("12b2-router-aurp-modal.png", in: outputDir, focusedOnly: false)
        NativeWindowManager.shared.dismissAllModals()
        appState.routerService.showAURPModal = false

        // Router Advanced tab (Phase 1 transition routing)
        appState.routerService.selectedSettingsTab = 2
        await waitFrames(250)
        await snap("12c-router-advanced.png", in: outputDir, focusedOnly: true)
        appState.routerService.selectedSettingsTab = 0
        await waitFrames(200)
    }

    /// The activity window of every service.
    private static func captureActivityWindows(appState: AppState, outputDir: URL) async {
        appState.fileSharingService.activityWindow.isOpen = true
        SetWindowFocus.now(appState.fileSharingService.activityWindow.id)
        await waitFrames(300)
        await snap("16-activity-appleshare.png", in: outputDir, focusedOnly: true)
        appState.fileSharingService.activityWindow.isOpen = false

        appState.arapService.seedDemo(active: true)
        appState.arapService.activityWindow.isOpen = true
        SetWindowFocus.now(appState.arapService.activityWindow.id)
        await waitFrames(300)
        await snap("17-activity-dialin.png", in: outputDir, focusedOnly: true)
        appState.arapService.activityWindow.isOpen = false
        appState.arapService.clearDemo()

        appState.mcpService.activityWindow.isOpen = true
        SetWindowFocus.now(appState.mcpService.activityWindow.id)
        await waitFrames(300)
        await snap("18-activity-mcp.png", in: outputDir, focusedOnly: true)
        appState.mcpService.activityWindow.isOpen = false

        appState.netBootService.activityWindow.isOpen = true
        SetWindowFocus.now(appState.netBootService.activityWindow.id)
        await waitFrames(300)
        await snap("19-activity-netboot.png", in: outputDir, focusedOnly: true)
        appState.netBootService.activityWindow.isOpen = false

        appState.p2pService.selectedActivityTab = 0
        appState.p2pService.selectedPeerID = appState.p2pService.snapshot.trustedPeers.first?.peerID
        appState.p2pService.activityWindow.isOpen = true
        SetWindowFocus.now(appState.p2pService.activityWindow.id)
        await waitFrames(300)
        await snap("20a-activity-peers-peers.png", in: outputDir, focusedOnly: true)
        appState.p2pService.selectedActivityTab = 1
        await waitFrames(250)
        await snap("20b-activity-peers-relays.png", in: outputDir, focusedOnly: true)
        appState.p2pService.selectedActivityTab = 2
        await waitFrames(250)
        await snap("20c-activity-peers-log.png", in: outputDir, focusedOnly: true)
        appState.p2pService.selectedActivityTab = 0
        appState.p2pService.activityWindow.isOpen = false

        appState.printSharingService.isRunning = true
        appState.printSharingService.networks = Self.printingNetworks
        appState.printSharingService.activityWindow.isOpen = true
        SetWindowFocus.now(appState.printSharingService.activityWindow.id)
        await waitFrames(300)
        await snap("21-activity-printing.png", in: outputDir, focusedOnly: true)
        appState.printSharingService.activityWindow.isOpen = false
        appState.printSharingService.isRunning = false
        appState.printSharingService.networks = []

        appState.retroProxyService.activityWindow.isOpen = true
        SetWindowFocus.now(appState.retroProxyService.activityWindow.id)
        await waitFrames(300)
        await snap("22-activity-proxy.png", in: outputDir, focusedOnly: true)
        appState.retroProxyService.activityWindow.isOpen = false

        appState.routerService.selectedTabIndex = 0
        appState.routerService.activityWindow.isOpen = true
        SetWindowFocus.now(appState.routerService.activityWindow.id)
        await waitFrames(300)
        await snap("23a-activity-router-ports.png", in: outputDir, focusedOnly: true)
        appState.routerService.selectedTabIndex = 1
        await waitFrames(250)
        await snap("23b-activity-router-routes.png", in: outputDir, focusedOnly: true)
        appState.routerService.selectedTabIndex = 2
        await waitFrames(250)
        await snap("23c-activity-router-zones.png", in: outputDir, focusedOnly: true)
        appState.routerService.selectedTabIndex = 3
        await waitFrames(250)
        await snap("23d-activity-router-log.png", in: outputDir, focusedOnly: true)
        appState.routerService.selectedTabIndex = 4
        await waitFrames(250)
        await snap("23e-activity-router-firewall.png", in: outputDir, focusedOnly: true)
        appState.routerService.selectedTabIndex = 0
        appState.routerService.activityWindow.isOpen = false

        appState.timeServerService.activityFilterIndex = 0
        appState.timeServerService.activityWindow.isOpen = true
        SetWindowFocus.now(appState.timeServerService.activityWindow.id)
        await waitFrames(300)
        await snap("24-activity-time.png", in: outputDir, focusedOnly: true)
        appState.timeServerService.activityWindow.isOpen = false
    }
}
