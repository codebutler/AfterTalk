// ToolbarScreen.swift
// AfterTalkGUI
//
// Floating Classic Mac OS 9 AppleShare IP–style icon toolbar palette.
// Six focused buttons with clear visual semantics:
// 1. Chooser       — Open Chooser, Server Address..., Saved Servers
// 2. Finder        — Mounted Volumes, Mount in Finder, live mounted volumes, Finder Settings
// 3. AppleShare    — Toggle AppleShare, AppleShare Activity monitor, AppleShare & Service Settings
// 4. Printers      — Printers monitor window, Toggle Virtual Printers, Printing Settings
// 5. Peers         — Serverless P2P Trusted Peers, Pending Requests, Invite Links
// 6. Utilities     — Network Inspector, Packet Monitor, AppleTalk Router, Helper Monitor, Settings

import SwiftImGui
import CImGui
import AppleTalkP2P

@MainActor
struct ToolbarScreen: Screen {
    let appState: AppState

    private let windowFlags = ImGuiWindowFlags(
        ImGuiWindowFlags_NoResize.rawValue |
        ImGuiWindowFlags_NoCollapse.rawValue |
        ImGuiWindowFlags_NoScrollbar.rawValue |
        ImGuiWindowFlags_NoScrollWithMouse.rawValue |
        ImGuiWindowFlags_AlwaysAutoResize.rawValue
    )

    @UIBuilder var body: Void {
        let icons = SystemIconTextures.shared
        let btnSize = ImVec2(48, 42)

        Window("AfterTalk\(AfterTalkWindowID.toolbar)", open: appState.$showToolbar, isPalette: true, flags: windowFlags) { [self] in
            OnWindowFocused { [self] in appState._focusedWindow = .toolbar }
            if let popupID = appState.demoOpenToolbarPopupID {
                OpenPopup(popupID)
                let _ = { appState.demoOpenToolbarPopupID = nil }()
            }

            // 1. Chooser / Saved Servers
            PlatinumBevelButton(
                "tb_chooser",
                icon: icons.chooser32,
                size: btnSize,
                toggled: appState.showChooser,
                tooltip: "Chooser & Saved Servers"
            ) { [self] in
                MenuItem("Chooser...") {
                    appState.openChooserWindow()
                }
                MenuItem("Server Address...") {
                    appState.openServerAddressModal()
                }
                if !appState.savedServerStore.servers.isEmpty {
                    Separator()
                    ForEachIndex(0..<min(8, appState.savedServerStore.servers.count)) { i in
                        let saved = appState.savedServerStore.servers[i]
                        MenuItem(PlatinumForm.formatSavedServer(saved)) {
                            appState.connectSavedServer(saved)
                        }
                    }
                }
            }

            SameLine(spacing: 0)

            // 2. Finder (macOS) / FUSE Mounts (Linux) & Mounted Volumes
            let labels = appState.mountLabels
            let mounted = appState.fskitService.mountedVolumes
            let canMountActive = appState.fskitService.extensionStatus.isWorking && appState.activeBrowserSession != nil
            PlatinumBevelButton(
                "tb_finder",
                icon: icons.finder32,
                size: btnSize,
                toggled: !mounted.isEmpty,
                tooltip: mounted.isEmpty ? labels.toolbarTooltipEmpty : labels.toolbarTooltipMounted(count: mounted.count)
            ) { [self] in
                MenuItem("Mounted Volumes...") {
                    appState.openMountedVolumesWindow()
                }
                MenuItem(labels.toolbarMountCurrentItem, enabled: canMountActive) {
                    appState.mountFocusedSessionInFinder()
                }
                if !mounted.isEmpty {
                    Separator()
                    ForEachIndex(0..<min(8, mounted.count)) { i in
                        let entry = mounted[i]
                        MenuItem(entry.name) {
                            appState.fskitService.revealInFinder(entry)
                        }
                    }
                }
                Separator()
                MenuItem(labels.toolbarSettingsItem) {
                    appState.openFinderIntegrationWindow()
                }
            }

            SameLine(spacing: 0)

            // 3. AppleShare & Network Services (AFP 2.x Server, MacIP, Time, Retro Proxy)
            let sharing = appState.fileSharingService
            let sharingToggle = Binding<Bool>(
                get: { sharing.isRunning },
                set: { _ in }
            )
            let canToggleAppleShare = sharing.isRunning || (!sharing.isStarting && !sharing.volumes.isEmpty)
            PlatinumBevelButton(
                "tb_filesharing",
                icon: icons.appleShare32,
                size: btnSize,
                toggled: sharing.isRunning || appState.showAppleShareActivity,
                tooltip: sharing.isRunning ? "AppleShare & Services (Running)" : "AppleShare & Services"
            ) { [self] in
                MenuItem("AppleShare", selected: sharingToggle, enabled: canToggleAppleShare) {
                    if sharing.isRunning {
                        sharing.stop()
                    } else {
                        let iface = sharing.selectedInterface.isEmpty ? appState.selectedInterfaceName : sharing.selectedInterface
                        sharing.start(
                            availableInterfaces: appState.availableInterfaces,
                            useXPC: appState.shouldUseHelper(forInterface: iface)
                        )
                    }
                }
                MenuItem("AppleShare Activity...") {
                    appState.openAppleShareActivityWindow()
                }
                MenuItem("AppleShare Settings...") {
                    appState.openAppleShareSettingsWindow()
                }
                Separator()
                MenuItem("MacIP Gateway Settings...") {
                    appState.openMacIPSettingsWindow()
                }
                MenuItem("Network Time Settings...") {
                    appState.openTimeSettingsWindow()
                }
                MenuItem("Retro Proxy Settings...") {
                    appState.openRetroProxySettingsWindow()
                }
                MenuItem("Proxy Activity...") {
                    appState.openRetroProxyLogWindow()
                }
                MenuItem("NetBoot Settings...") {
                    appState.openNetBootSettingsWindow()
                }
                MenuItem("NetBoot Activity...") {
                    appState.openNetBootActivityWindow()
                }
                MenuItem("Dial-In Settings...") {
                    appState.openARAPSettingsWindow()
                }
                MenuItem("Dial-In Activity...") {
                    appState.openARAPActivityWindow()
                }
            }

            SameLine(spacing: 0)

            // 4. Printers (Dedicated Print Monitor window + Virtual Printers toggle & Printing Settings)
            let printing = appState.printSharingService
            let printingToggle = Binding<Bool>(
                get: { printing.isRunning },
                set: { _ in }
            )
            let printInterfaces = appState.printSharingInterfaces
            let hasAnyPrinter = !printing.enabledPrinterTypes.isEmpty || printing.enableLPR
            let canTogglePrinting = printing.isRunning || (!printing.isStarting && hasAnyPrinter && (!printInterfaces.isEmpty || printing.enableLPR) && printing.currentOutputMode != nil)
            let printersTooltip: String = {
                if printing.isRunning {
                    if !printing.receivedJobs.isEmpty {
                        return "Printers (Running · \(PlatinumForm.plural(printing.receivedJobs.count, "Job")))"
                    }
                    return "Printers (Running)"
                }
                return "Printers"
            }()
            PlatinumBevelButton(
                "tb_printers",
                icon: icons.laserWriter32,
                size: btnSize,
                toggled: appState.showPrinters || printing.isRunning,
                tooltip: printersTooltip
            ) { [self] in
                MenuItem("Printing Activity...") {
                    appState.openPrintersWindow()
                }
                MenuItem("Virtual Printers", selected: printingToggle, enabled: canTogglePrinting) {
                    if printing.isRunning {
                        printing.stop()
                    } else {
                        let iface = (!printing.selectedInterface.isEmpty && printInterfaces.contains(printing.selectedInterface))
                            ? printing.selectedInterface
                            : (appState.selectedInterfaceName.isEmpty ? (printInterfaces.first ?? "") : appState.selectedInterfaceName)
                        printing.start(
                            availableInterfaces: printInterfaces,
                            useXPC: appState.shouldUseHelper(forInterface: iface)
                        )
                    }
                }
                Separator()
                MenuItem("Printing Settings...") {
                    appState.openPrintingSettingsWindow()
                }
            }

            SameLine(spacing: 0)

            // 5. Peers (Serverless P2P Trusted Peers + pending-request badge)
            let p2p = appState.p2pService
            let p2pSnap = p2p.snapshot
            let pendingCount = p2pSnap.pendingRequestCount
            let peersTooltip: String = {
                if pendingCount > 0 {
                    return "Peers (\(PlatinumForm.plural(pendingCount, "Pending Request")))"
                }
                if p2pSnap.isRunning {
                    return "Peers (\(PlatinumForm.plural(p2pSnap.onlineTrustedCount, "Online")))"
                }
                return "Peers"
            }()
            PlatinumBevelButton(
                "tb_peers",
                icon: icons.peers32,
                size: btnSize,
                toggled: appState.showP2PActivity || p2pSnap.isRunning,
                badgeCount: pendingCount,
                tooltip: peersTooltip
            ) { [self] in
                MenuItem("Peers Activity...") {
                    appState.openP2PActivityWindow()
                }
                MenuItem("Peers Settings...") {
                    appState.openP2PSettingsWindow(tab: 0)
                }
                if pendingCount > 0 {
                    MenuItem("Pending Requests (\(pendingCount))...") {
                        appState.openP2PSettingsWindow(tab: 1)
                    }
                }
                Separator()
                MenuItem("Copy My Peer Code") {
                    p2p.copyMyPeerCode()
                }
                MenuItem("Create Invite Link...") {
                    appState.openP2PSettingsWindow(tab: 0)
                    p2p.openCreateInviteModal()
                }
            }

            SameLine(spacing: 0)

            // 6. Network Utilities & Settings
            let router = appState.routerService
            let mcp = appState.mcpService
            let helperOpen = labels.supportsHelperDaemon && appState.showHelperMonitor
            PlatinumBevelButton(
                "tb_utilities",
                icon: icons.appleTalk32,
                size: btnSize,
                toggled: appState.showAppleTalkTools || appState.showRouterActivity || appState.showProgramLinking || appState.showNetworkAssistant || appState.showMCPActivity || helperOpen || router.isRunning,
                badgeCount: mcp.pendingApprovals.count,
                tooltip: router.isRunning ? "Network Utilities (Router Running)" : "Network Utilities"
            ) { [self] in
                MenuItem("Network Assistant...") {
                    appState.openNetworkAssistantWindow()
                }
                MenuItem("Network Inspector...") {
                    appState.openNetworkInspectorWindow()
                }
                MenuItem("Packet Monitor...") {
                    appState.openPacketMonitorWindow()
                }
                MenuItem("Program Linking...") {
                    appState.openProgramLinkingWindow()
                }
                if labels.supportsHelperDaemon {
                    MenuItem("Helper Monitor...") {
                        appState.openHelperMonitorWindow()
                    }
                }
                Separator()
                MenuItem("Router Activity...") {
                    appState.openRouterActivityWindow()
                }
                MenuItem("Router Settings...") {
                    appState.openRouterSettingsWindow()
                }
                Separator()
                MenuItem("MCP Activity...") {
                    appState.openMCPActivityWindow()
                }
                MenuItem("MCP Settings...") {
                    appState.openMCPSettingsWindow()
                }
                if !mcp.pendingApprovals.isEmpty {
                    MenuItem("Pending MCP Approvals (\(mcp.pendingApprovals.count))...") {
                        appState.openMCPSettingsWindow()
                    }
                }
                Separator()
                MenuItem("Setup Assistant...") {
                    appState.openSetupWizard()
                }
                MenuItem("Network Settings...") {
                    appState.openAppleTalkSettingsWindow()
                }
            }
        }
        .styleVar(ImGuiStyleVar(ImGuiStyleVar_WindowPadding.rawValue), ImVec2(4, 4))
    }
}
