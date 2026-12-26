// ToolbarScreen.swift
// AfterTalkGUI
//
// Floating Classic Mac OS 9 AppleShare IP–style icon toolbar palette.
// 1:1 customizable architecture:
// - Always visible, always full color:
//   1. Chooser       — Chooser..., Server Address..., Saved Servers
//   2. Finder/Mounts — Mounted Volumes..., Mount Current..., live mounts, Finder Settings...
//   3. Utilities     — Network Inspector..., Packet Monitor..., Program Linking...,
//                      Helper Monitor... (macOS), Customize Toolbar..., Setup Assistant..., Settings...
// - 1:1 Service Buttons (between Finder and Utilities):
//   Full-color 32x32 icon when running/starting, Classic Mac OS 50% checkerboard
//   (kTransformDisabled) when stopped; raised bevel at rest and sunken bevel ONLY
//   while clicked or while its popup menu is open.

import AfterTalkClient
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
        let serviceStates = appState.allToolbarServiceStates
        let visibleServices = ToolbarServiceButton.visibleServices(
            pinned: appState.pinnedToolbarServices,
            states: serviceStates
        )

        Window("AfterTalk\(AfterTalkWindowID.toolbar)", open: appState.$showToolbar, isPalette: true, flags: windowFlags) { [self] in
            OnWindowFocused { [self] in appState._focusedWindow = .toolbar }
            if let popupID = appState.demoOpenToolbarPopupID {
                OpenPopup(popupID)
                let _ = { appState.demoOpenToolbarPopupID = nil }()
            }

            // Right-clicking anywhere on the toolbar palette opens Customize Toolbar...
            PopupContextWindow("##toolbar_context_menu", allowOverItems: true) { [self] in
                MenuItem("Customize Toolbar...") {
                    appState.openCustomizeToolbarDialog()
                }
            }

            // 1. Chooser / Saved Servers (always visible, always full color)
            PlatinumBevelButton(
                "tb_chooser",
                icon: icons.chooser32,
                size: btnSize,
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

            // 2. Finder / Mounts (always visible, always full color)
            let labels = appState.mountLabels
            let mounted = appState.fskitService.mountedVolumes
            let canMountActive = appState.fskitService.extensionStatus.isWorking && appState.activeBrowserSession != nil
            PlatinumBevelButton(
                "tb_finder",
                icon: icons.finder32,
                size: btnSize,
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

            // 3. 1:1 Visible Service Buttons (pinned + auto-shown while active/errored/badged)
            ForEachIndex(visibleServices.indices) { i in
                let service = visibleServices[i]
                let state = serviceStates[service] ?? .stopped
                SameLine(spacing: 0)
                renderServiceButton(service, state: state, icons: icons, btnSize: btnSize)
            }

            SameLine(spacing: 0)

            // 4. Utilities (always visible on right, always full color)
            PlatinumBevelButton(
                "tb_utilities",
                icon: icons.appleTalk32,
                size: btnSize,
                tooltip: "Utilities & Settings"
            ) { [self] in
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
                MenuItem("Customize Toolbar...") {
                    appState.openCustomizeToolbarDialog()
                }
                MenuItem("Setup Assistant...") {
                    appState.openSetupWizard()
                }
                MenuItem("Settings...") {
                    appState.openSettingsWindow()
                }
            }
        }
        .styleVar(ImGuiStyleVar(ImGuiStyleVar_WindowPadding.rawValue), ImVec2(4, 4))
    }

    // MARK: - 1:1 Service Button Renderer

    @UIBuilder private func renderServiceButton(
        _ service: ToolbarServiceButton,
        state: ToolbarServiceRuntimeState,
        icons: SystemIconTextures,
        btnSize: ImVec2
    ) -> Void {
        let iconTex = icons.serviceIcon32(for: service, active: state.isActiveForIcon)
        let toggleBinding = Binding<Bool>(
            get: { state.isRunning },
            set: { _ in }
        )
        let toggleTitle = state.isStarting ? "\(service.menuTitle) (Starting...)" : service.menuTitle

        PlatinumBevelButton(
            "tb_\(service.rawValue)",
            icon: iconTex,
            size: btnSize,
            badgeCount: state.pendingBadgeCount,
            tooltip: tooltip(for: service, state: state)
        ) { [self] in
            MenuItem(toggleTitle, selected: toggleBinding, enabled: state.canToggle) {
                appState.toggleService(service)
            }

            switch service {
            case .appleShare:
                MenuItem("AppleShare Activity...") {
                    appState.openAppleShareActivityWindow()
                }
                Separator()
                MenuItem("AppleShare Settings...") {
                    appState.openAppleShareSettingsWindow()
                }

            case .printing:
                MenuItem("Printing Activity...") {
                    appState.openPrintersWindow()
                }
                Separator()
                MenuItem("Printing Settings...") {
                    appState.openPrintingSettingsWindow()
                }

            case .peers:
                let p2p = appState.p2pService
                let pendingCount = state.pendingBadgeCount
                MenuItem("Peers Activity...") {
                    appState.openP2PActivityWindow()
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
                Separator()
                MenuItem("Peers Settings...") {
                    appState.openP2PSettingsWindow(tab: 0)
                }

            case .proxy:
                MenuItem("Proxy Activity...") {
                    appState.openRetroProxyLogWindow()
                }
                Separator()
                MenuItem("Retro Proxy Settings...") {
                    appState.openRetroProxySettingsWindow()
                }

            case .router:
                MenuItem("Router Activity...") {
                    appState.openRouterActivityWindow()
                }
                Separator()
                MenuItem("Router Settings...") {
                    appState.openRouterSettingsWindow()
                }

            case .macIP:
                MenuItem("MacIP Leases...") {
                    appState.openMacIPLeasesWindow()
                }
                Separator()
                MenuItem("MacIP Settings...") {
                    appState.openMacIPSettingsWindow()
                }

            case .time:
                Separator()
                MenuItem("Network Time Settings...") {
                    appState.openTimeSettingsWindow()
                }

            case .netBoot:
                MenuItem("NetBoot Activity...") {
                    appState.openNetBootActivityWindow()
                }
                Separator()
                MenuItem("NetBoot Settings...") {
                    appState.openNetBootSettingsWindow()
                }

            case .dialIn:
                MenuItem("Dial-In Activity...") {
                    appState.openARAPActivityWindow()
                }
                Separator()
                MenuItem("Dial-In Settings...") {
                    appState.openARAPSettingsWindow()
                }

            case .mcp:
                let pendingCount = state.pendingBadgeCount
                MenuItem("MCP Activity...") {
                    appState.openMCPActivityWindow()
                }
                if pendingCount > 0 {
                    MenuItem("Pending Approvals (\(pendingCount))...") {
                        appState.openMCPSettingsWindow()
                    }
                }
                Separator()
                MenuItem("MCP Settings...") {
                    appState.openMCPSettingsWindow()
                }
            }
        }
    }

    private func tooltip(for service: ToolbarServiceButton, state: ToolbarServiceRuntimeState) -> String {
        switch service {
        case .printing:
            if state.isRunning {
                let jobs = appState.printSharingService.receivedJobs.count
                if jobs > 0 {
                    return "Printing (Running · \(PlatinumForm.plural(jobs, "Job")))"
                }
                return "Printing (Running)"
            }
            if state.isStarting { return "Printing (Starting...)" }
            return "Printing (Stopped)"

        case .peers:
            let snap = appState.p2pService.snapshot
            if snap.pendingRequestCount > 0 {
                return "Peers (\(PlatinumForm.plural(snap.pendingRequestCount, "Pending Request")))"
            }
            if snap.isRunning {
                return "Peers (\(PlatinumForm.plural(snap.onlineTrustedCount, "Online")))"
            }
            if state.isStarting { return "Peers (Starting...)" }
            return "Peers (Stopped)"

        case .mcp:
            if state.pendingBadgeCount > 0 {
                return "MCP (\(PlatinumForm.plural(state.pendingBadgeCount, "Pending Approval")))"
            }
            return state.isRunning ? "MCP (Running)" : "MCP (Stopped)"

        default:
            if state.isRunning { return "\(service.displayName) (Running)" }
            if state.isStarting { return "\(service.displayName) (Starting...)" }
            if state.hasError { return "\(service.displayName) (Error)" }
            return "\(service.displayName) (Stopped)"
        }
    }
}
