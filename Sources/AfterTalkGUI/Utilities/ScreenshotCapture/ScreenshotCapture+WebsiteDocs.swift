// ScreenshotCapture+WebsiteDocs.swift
// AfterTalkGUI
//
// Automated 2× Retina headless Metal screenshot capture sequence for the remaining
// documentation website screens in both Light and Dark Platinum (`light/<name>.png`
// and `dark/<name>.png`):
//   1. settings-application  — Settings -> Application -> Appearance
//   2. customize-toolbar     — Customize Toolbar dialog
//   3. appleshare-activity   — AppleShare Activity monitor
//   4. mcp-activity          — MCP Activity monitor
//   5. netboot-activity      — NetBoot Activity monitor
//   6. router-activity       — Router Activity monitor
//   7. program-linking       — Program Linking browser & ports
//   8. helper-monitor        — Helper Monitor (macOS daemon sessions)
//   9. remote-audio          — ANA Audio Announce & Talk dialog
//  10. remote-quit-apps      — ANA Quit Applications confirmation dialog
//
// Triggered via: AFTERTALK_CAPTURE_DIR=/tmp/web-shots AFTERTALK_FORCE_ACTIVE=1 AFTERTALK_WEBSITE_DOCS_CAPTURE=1

import Foundation
import AfterTalkClient
import SwiftImGui
import AFPServer
import AppleTalkCore
import AppleTalkRouter
import AppleNetworkAssistant
import PPCToolbox
import RetroProxy

extension ScreenshotCapture {
    static func runWebsiteDocsCaptureSequence(appState: AppState, outputDir: URL) async {
        let initialAppearance = appState.appearance.modeOverride
        let initialMode = appState.appearance.currentMode
        let savedPinned = appState.pinnedToolbarServices

        appState.discovery.stop()
        appState.discovery.bonjour.clearResults()
        appState.discovery.slp.clearResults()
        appState.discovery.errorMessage = ""
        appState.showMainWindow = false
        appState.showSettings = false
        appState.showCustomizeToolbar = false
        appState.appearance.selectScheme(10, persist: false) // Classic Mac OS 9 Lavender

        let fm = FileManager.default
        let lightDir = outputDir.appendingPathComponent("light", isDirectory: true)
        let darkDir = outputDir.appendingPathComponent("dark", isDirectory: true)
        try? fm.createDirectory(at: lightDir, withIntermediateDirectories: true)
        try? fm.createDirectory(at: darkDir, withIntermediateDirectories: true)

        // Seed clean, realistic, privacy-safe sample service states for Settings & Activity windows
        let now = Date()
        seedAppleShare(appState, now: now)

        appState.retroProxyService.seedDemo(mode: .retro)
        appState.netBootService.seedDemo(withNetBoot1: true)
        appState.netBootService.activityFilterIndex = 0
        appState.p2pService.seedDemo()
        appState.routerService.seedDemo(primaryInterface: "en0")
        renameDemoTunnel(appState.routerService)
        appState.mcpService.seedDemo(active: true)

        // Seed realistic Program Linking (PPC Toolbox) hosts, ports, and event log
        let ppc = appState.ppcService
        seedProgramLinking(ppc)

        seedHelperMonitor(appState, now: now)

        // Seed realistic ANA/ARD lab for Remote Audio & Quit Applications dialogs
        let ana = appState.anaService
        ana.seedDemoLab()
        appState.backupService.seedDemo()
        appState.pinnedToolbarServices = appState.defaultPinnedToolbarServices

        await captureSuite(in: lightDir, mode: .light, appState: appState)
        await captureSuite(in: darkDir, mode: .dark, appState: appState)

        // Cleanup
        appState.fileSharingService.isRunning = false
        appState.fileSharingService.connectedSessions = []
        appState.fileSharingService.boundTCPAddress = ""
        appState.retroProxyService.clearDemo()
        appState.netBootService.clearDemo()
        appState.routerService.clearDemo()
        appState.mcpService.clearDemo()
        appState.helperMonitor.isConnected = false
        appState.helperMonitor.activeConnections = []
        appState.helperMonitor.logs = []
        ana.stopAll()
        ppc.isDemoMode = false
        ppc.hosts = []
        appState.pinnedToolbarServices = savedPinned
        appState.appearance.selectMode(initialMode, persist: false)
        appState.appearance.modeOverride = initialAppearance
        appState.appearance.applyMode()
        await waitFrames(150)
        Application.quit()
    }

    /// Every picture of the website once, in one appearance.
    private static func captureSuite(in themeDir: URL, mode: AppearanceMode, appState: AppState) async {
        let ppc = appState.ppcService
        let ana = appState.anaService
        appState.appearance.selectMode(mode, persist: false)
        appState.appearance.selectScheme(10, persist: false)
        await waitFrames(300)

        // 1. Settings -> Application -> Appearance (French Blue sits cleanly mid-list with zero bottom clipping)
        appState.appearance.selectScheme(7, persist: false)
        appState.selectedSettingsPane = .appearance
        appState.selectedApplicationSettingsTab = 1
        appState.showSettings = true
        SetWindowFocus.now(AfterTalkWindowID.settings)
        await waitFrames(350)
        await snap("settings-application.png", in: themeDir, focusedOnly: true)
        appState.showSettings = false
        appState.appearance.selectScheme(10, persist: false) // Restore Classic Mac OS 9 Lavender for remaining screens
        await waitFrames(150)

        // 2. Customize Toolbar dialog
        appState.pinnedToolbarServices = appState.defaultPinnedToolbarServices
        appState.showCustomizeToolbar = true
        SetWindowFocus.now(AfterTalkWindowID.customizeToolbar)
        await waitFrames(350)
        await snap("customize-toolbar.png", in: themeDir, focusedOnly: true)
        appState.showCustomizeToolbar = false
        await waitFrames(150)

        // 3. AppleShare Activity
        appState.fileSharingService.showServerInfo = true
        appState.fileSharingService.activityWindow.isOpen = true
        SetWindowFocus.now(appState.fileSharingService.activityWindow.id)
        await waitFrames(350)
        await snap("appleshare-activity.png", in: themeDir, focusedOnly: true)
        appState.fileSharingService.activityWindow.isOpen = false
        await waitFrames(150)

        // 4. MCP Activity
        appState.mcpService.activityWindow.isOpen = true
        SetWindowFocus.now(appState.mcpService.activityWindow.id)
        await waitFrames(350)
        await snap("mcp-activity.png", in: themeDir, focusedOnly: true)
        appState.mcpService.activityWindow.isOpen = false
        await waitFrames(150)

        // 4b. Scheduled Backups (Settings & Activity)
        appState.backupService.seedDemo()
        appState.selectedSettingsPane = .backups
        appState.showSettings = true
        SetWindowFocus.now(AfterTalkWindowID.settings)
        await waitFrames(350)
        await snap("settings-backups.png", in: themeDir, focusedOnly: true)
        appState.showSettings = false
        await waitFrames(150)

        appState.backupService.activityWindow.isOpen = true
        SetWindowFocus.now(appState.backupService.activityWindow.id)
        await waitFrames(350)
        await snap("backup-activity.png", in: themeDir, focusedOnly: true)
        appState.backupService.activityWindow.isOpen = false
        await waitFrames(150)

        // 5. NetBoot Activity (re-seed after startup rescan so discoveredImages stays populated)
        appState.netBootService.seedDemo(withNetBoot1: true, withApple2: true)
        appState.netBootService.activityFilterIndex = 0
        appState.netBootService.activityWindow.isOpen = true
        SetWindowFocus.now(appState.netBootService.activityWindow.id)
        await waitFrames(350)
        await snap("netboot-activity.png", in: themeDir, focusedOnly: true)
        appState.netBootService.activityWindow.isOpen = false
        await waitFrames(150)

        // 6. Router Activity (Ports tab with Ports / Routing Table / Zones / Log tabs)
        appState.routerService.selectedTabIndex = 0
        appState.routerService.activityWindow.isOpen = true
        SetWindowFocus.now(appState.routerService.activityWindow.id)
        await waitFrames(350)
        await snap("router-activity.png", in: themeDir, focusedOnly: true)
        appState.routerService.activityWindow.isOpen = false
        await waitFrames(150)

        // 7. Program Linking (Hosts, Running Applications / Ports, Remote Actions, Event Log)
        ppc.selectedTabIndex = 0
        appState.openProgramLinkingWindow()
        SetWindowFocus.now(AfterTalkWindowID.programLinking)
        await waitFrames(400)
        await snap("program-linking.png", in: themeDir, focusedOnly: true)
        appState.showProgramLinking = false
        await waitFrames(150)

        // 8. Helper Monitor
        appState.helperMonitor.selectedTabIndex = 0
        appState.showHelperMonitor = true
        SetWindowFocus.now(AfterTalkWindowID.helperMonitor)
        await waitFrames(350)
        await snap("helper-monitor.png", in: themeDir, focusedOnly: true)
        appState.showHelperMonitor = false
        await waitFrames(150)

        // 9. Remote Audio (ANA Audio Announce & Talk)
        if let first = ana.machines.first {
            ana.audioController.seedForScreenshot(machine: first)
            SetWindowFocus.now(ANAAudioDialog.windowID)
            await waitFrames(350)
            await snap("remote-audio.png", in: themeDir, focusedOnly: true)
            ana.audioController.stop()
            ana.audioController.isOpen = false
            await waitFrames(150)

            // 10. Remote Quit Applications confirmation dialog
            appState.setMainWindowCompact(false, persist: false)
            appState.setMainWindowViewMode(.chooser, persist: false)
            appState.selectChooserService(.remoteControl)
            appState.showMainWindow = true
            SetWindowFocus.now(AfterTalkWindowID.main)
            await waitFrames(250)
            ana.openQuitAppsModal(for: first)
            await waitFrames(350)
            await snap("remote-quit-apps.png", in: themeDir, focusedOnly: true)
            NativeWindowManager.shared.dismissAllModals()
            ana.showQuitAppsModal = false
            appState.showMainWindow = false
            await waitFrames(150)
        }
    }

    /// A running AppleShare server with three people connected.
    private static func seedAppleShare(_ appState: AppState, now: Date) {
        appState.fileSharingService.serverName = "AfterTalk Server"
        appState.computerName.choose("AfterTalk Server", save: false)
        appState.fileSharingService.networks = Self.sharingNetworks
        appState.fileSharingService.enableTCP = true
        appState.fileSharingService.enableBonjour = true
        appState.fileSharingService.enableSLP = true
        appState.fileSharingService.slpActive = true
        appState.fileSharingService.allowGuest = true
        appState.fileSharingService.readOnly = false
        appState.fileSharingService.tcpPort = "548"
        appState.fileSharingService.boundTCPAddress = "192.168.1.42:548"
        appState.fileSharingService.startedAt = now.addingTimeInterval(-5420)
        appState.fileSharingService.volumes = [
            SharedVolumeConfig(name: "Macintosh Files", path: "/Users/Shared/Macintosh Files"),
            SharedVolumeConfig(name: "Classic Software", path: "/Users/Shared/Classic Software"),
        ]
        appState.fileSharingService.selectedVolumeIndex = 0
        appState.fileSharingService.isRunning = true
        appState.fileSharingService.serverName = appState.computerName.name
        appState.fileSharingService.showServerInfo = true
        appState.fileSharingService.connectedSessions = [
            AFPServerSessionInfo(
                id: 1, aspSessionID: 1,
                client: AppleTalkAddress(network: 65280, node: 226, socket: 251),
                userName: "Akira", isLoggedIn: true, isGuest: false, openForks: 2,
                openVolumes: ["Macintosh Files"],
                connectedSince: now.addingTimeInterval(-1860)
            ),
            AFPServerSessionInfo(
                id: 2, aspSessionID: 0,
                client: nil,
                clientDescription: "192.168.1.54:49182",
                userName: "alex", isLoggedIn: true, isGuest: false, openForks: 1,
                openVolumes: ["Classic Software"],
                connectedSince: now.addingTimeInterval(-840)
            ),
            AFPServerSessionInfo(
                id: 3, aspSessionID: 2,
                client: AppleTalkAddress(network: 65280, node: 88, socket: 250),
                userName: "", isLoggedIn: true, isGuest: true, openForks: 0,
                openVolumes: ["Macintosh Files"],
                connectedSince: now.addingTimeInterval(-245)
            ),
        ]
    }

    /// Shows the demo AURP tunnel under the name that the website uses.
    private static func renameDemoTunnel(_ routerService: AppleTalkRouterService) {
        let baseSnap = routerService.snapshot
        let cleanPorts = baseSnap.ports.map { port -> RouterPortSnapshot in
            guard port.kind == .aurp else { return port }
            return RouterPortSnapshot(
                id: "aurp:globaltalk.example",
                kind: port.kind,
                interface: "globaltalk.example:387",
                seedMode: port.seedMode,
                isExtended: port.isExtended,
                isActive: port.isActive,
                isSeeded: port.isSeeded,
                address: port.address,
                networkRange: port.networkRange,
                zones: port.zones,
                defaultZone: port.defaultZone,
                rxPackets: port.rxPackets,
                txPackets: port.txPackets,
                forwardedPackets: port.forwardedPackets,
                droppedPackets: port.droppedPackets,
                localDeliveredPackets: port.localDeliveredPackets
            )
        }
        routerService.snapshot = RouterSnapshot(
            isRunning: baseSnap.isRunning,
            startedAt: baseSnap.startedAt,
            ports: cleanPorts,
            routes: baseSnap.routes,
            zones: baseSnap.zones,
            stats: baseSnap.stats
        )
    }

    /// Made-up Macs with Program Linking, their programs and an event log.
    private static func seedProgramLinking(_ ppc: PPCService) {
        ppc.isDemoMode = true
        ppc.transportMode = PPCTransportMode.appleTalk.rawValue
        ppc.zone = "Studio"
        ppc.hosts = [
            PPCHostEntry(
                host: PPCHost(name: "Power Mac G4", zone: "Studio", address: AppleTalkAddress(network: 65280, node: 142, socket: 249)),
                interface: "en0"
            ),
            PPCHostEntry(
                host: PPCHost(name: "Quadra 800", zone: "Studio", address: AppleTalkAddress(network: 65280, node: 88, socket: 251)),
                interface: "en0"
            ),
            PPCHostEntry(
                host: PPCHost(name: "PowerBook G3", zone: "Studio", address: AppleTalkAddress(network: 65280, node: 203, socket: 248)),
                interface: "vmenet0"
            ),
        ]
        ppc.selectedHostIndex = 0
        ppc.ports = [
            PortInfoRec(authRequired: true, port: PPCPortRec(name: "Finder", kind: .creatorAndType(creator: "MACS", type: "ep01"))),
            PortInfoRec(authRequired: false, port: PPCPortRec(name: "SimpleText", kind: .creatorAndType(creator: "ttxt", type: "ep01"))),
            PortInfoRec(authRequired: true, port: PPCPortRec(name: "Script Editor", kind: .creatorAndType(creator: "ToyS", type: "ep01"))),
            PortInfoRec(authRequired: false, port: PPCPortRec(name: "FileMaker Pro", kind: .creatorAndType(creator: "FMP3", type: "ep01"))),
        ]
        ppc.selectedPortIndex = 0
        ppc.authMode = 1
        ppc.username = "alex"
        ppc.password = "classic9"
        ppc.customEventClass = "core"
        ppc.customEventID = "getd"
        ppc.customDirectText = ""
        ppc.errorMessage = ""
        ppc.statusMessage = "Connected to Power Mac G4 (65280.142.249), 4 linkable applications."
        ppc.eventLog = [
            PPCEventLogEntry(timestamp: "14:22:08", target: "Finder @ Power Mac G4", summary: "getd ('core'/'getd')", reply: "OK — \"Mac OS 9.2.2\""),
            PPCEventLogEntry(timestamp: "14:21:35", target: "Finder @ Power Mac G4", summary: "empty-trash ('fndr'/'empt')", reply: "OK ('aevt'/'ansr')"),
            PPCEventLogEntry(timestamp: "14:19:54", target: "SimpleText @ Power Mac G4", summary: "oapp ('aevt'/'oapp')", reply: "OK ('aevt'/'ansr')"),
        ]
        ppc.dictionaries = [PPCBuiltinDictionaries.finder]
        ppc.selectedSuiteIndex = 0
        ppc.selectedDictionaryRowIndex = 0
        ppc.selectedTabIndex = 0
    }

    /// Made-up connections and log lines of the privileged helper.
    private static func seedHelperMonitor(_ appState: AppState, now: Date) {
        // Seed realistic Helper Monitor daemon sessions and logs
        appState.helperMonitor.isConnected = true
        appState.helperMonitor.connectionCount = 2
        appState.helperMonitor.selectedTabIndex = 0
        appState.helperMonitor.errorMessage = ""
        appState.helperMonitor.activeConnections = [
            HelperConnectionRow(id: "dsi-01", transportType: "dsi", serverAddress: "192.168.1.50:548", connectedAt: now.addingTimeInterval(-425), isSessionOpen: true),
            HelperConnectionRow(id: "ddp-02", transportType: "ddp", serverAddress: "en0 (200.42.250)", connectedAt: now.addingTimeInterval(-190), isSessionOpen: true),
            HelperConnectionRow(id: "ddp-03", transportType: "ddp", serverAddress: "vmenet0 (65280.226.251)", connectedAt: now.addingTimeInterval(-64), isSessionOpen: true),
        ]
        appState.helperMonitor.logs = [
            HelperLogRow(timestamp: now.addingTimeInterval(-430), level: "info", category: "xpc", message: "Accepted FSKit client connection (2 active clients)."),
            HelperLogRow(timestamp: now.addingTimeInterval(-425), level: "info", category: "dsi", message: "Opened TCP/IP AFP session dsi-01 to 192.168.1.50:548."),
            HelperLogRow(timestamp: now.addingTimeInterval(-195), level: "info", category: "bpf", message: "Opened /dev/bpf0 for EtherTalk Phase 2 on en0."),
            HelperLogRow(timestamp: now.addingTimeInterval(-190), level: "info", category: "ddp", message: "Acquired AppleTalk node 200.42 on en0 (session ddp-02)."),
            HelperLogRow(timestamp: now.addingTimeInterval(-64), level: "info", category: "ddp", message: "Opened ASP session ddp-03 to 65280.226.251 via vmenet0."),
        ]
    }

    /// Targeted Light & Dark 2× Retina headless Metal capture for Scheduled Backups
    /// (`light/backup-activity.png`, `dark/backup-activity.png`,
    ///  `light/settings-backups.png`, `dark/settings-backups.png`).
    static func runBackupCaptureSequence(appState: AppState, outputDir: URL) async {
        let initialAppearance = appState.appearance.modeOverride
        let initialMode = appState.appearance.currentMode
        let initialSavedServers = appState.savedServerStore.servers

        appState.discovery.stop()
        appState.discovery.bonjour.clearResults()
        appState.discovery.slp.clearResults()
        appState.discovery.errorMessage = ""
        appState.showMainWindow = false
        appState.showSettings = false
        appState.backupService.activityWindow.isOpen = false
        appState.appearance.selectScheme(10, persist: false) // Classic Mac OS 9 Lavender
        appState.savedServerStore.seedDemo([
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
            SavedServer(
                name: "Power Mac G4",
                transportType: "tcp",
                host: "192.168.1.54",
                port: 548,
                interface: nil,
                isGuest: false,
                username: "akira",
                lastVolume: "Studio HD"
            ),
        ])

        let fm = FileManager.default
        let lightDir = outputDir.appendingPathComponent("light", isDirectory: true)
        let darkDir = outputDir.appendingPathComponent("dark", isDirectory: true)
        try? fm.createDirectory(at: lightDir, withIntermediateDirectories: true)
        try? fm.createDirectory(at: darkDir, withIntermediateDirectories: true)

        func capturePair(in themeDir: URL, mode: AppearanceMode) async {
            appState.appearance.selectMode(mode, persist: false)
            appState.appearance.selectScheme(10, persist: false)
            appState.backupService.seedDemo()
            await waitFrames(300)

            // 1. Settings -> Backups
            appState.selectedSettingsPane = .backups
            appState.showSettings = true
            SetWindowFocus.now(AfterTalkWindowID.settings)
            await waitFrames(350)
            await snap("settings-backups.png", in: themeDir, focusedOnly: true)
            appState.showSettings = false
            await waitFrames(150)

            // 2. Backup Activity monitor window
            appState.backupService.seedDemo()
            appState.backupService.activityWindow.isOpen = true
            SetWindowFocus.now(appState.backupService.activityWindow.id)
            await waitFrames(350)
            await snap("backup-activity.png", in: themeDir, focusedOnly: true)
            appState.backupService.activityWindow.isOpen = false
            await waitFrames(150)
        }

        await capturePair(in: lightDir, mode: .light)
        await capturePair(in: darkDir, mode: .dark)

        appState.savedServerStore.seedDemo(initialSavedServers)
        appState.appearance.selectMode(initialMode, persist: false)
        appState.appearance.modeOverride = initialAppearance
        appState.appearance.applyMode()
        await waitFrames(150)
        Application.quit()
    }
}
