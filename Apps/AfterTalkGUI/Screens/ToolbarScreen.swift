// ToolbarScreen.swift
// AfterTalkGUI
//
// Top Classic Mac OS 9 AppleShare IP–style Platinum icon toolbar strip embedded
// inside the unified main "AfterTalk" window (visible in both Expanded and
// Zoom-collapsed compact modes).
//
// 1:1 customizable architecture:
// - Left-aligned, always full color:
//   1. Finder/Mounts — Mounted Volumes..., Mount Current..., live mounts, Finder Settings...
// - 1:1 Service Buttons (between Finder and Utilities):
//   Full-color 32x32 icon when running/starting, Classic Mac OS 50% checkerboard
//   (kTransformDisabled) when stopped; raised bevel at rest and sunken bevel ONLY
//   while clicked or while its popup menu is open.
// - Right-aligned, always full color:
//   2. Utilities — Network Inspector..., Packet Monitor..., Program Linking...,
//                  Helper Monitor... (macOS), Customize Toolbar..., Setup Assistant..., Settings...
// - Right-clicking anywhere on the toolbar strip opens Customize Toolbar...

import AfterTalkClient
import SwiftImGui
import CImGui
import AppleTalkP2P

@MainActor
struct MainToolbarStrip: Screen {
    let appState: AppState
    let isCompact: Bool
    let visibleServices: [ToolbarServiceButton]
    let serviceStates: [ToolbarServiceButton: ToolbarServiceRuntimeState]

    static let buttonSize = ImVec2(48, 42)

    private static let minCompactStripWidth: Float = 196

    private let nonScrollingChildFlags = ImGuiWindowFlags(
        ImGuiWindowFlags_NoScrollbar.rawValue |
        ImGuiWindowFlags_NoScrollWithMouse.rawValue
    )

    /// Minimum Expanded window width so every visible toolbar button plus right-aligned
    /// Utilities fits comfortably without wrapping or clipping.
    static func minimumExpandedWidth(visibleServiceCount: Int) -> Float {
        let totalButtons = 1 + visibleServiceCount + 1 // Finder + services + Utilities
        let stripMin = Float(totalButtons) * buttonSize.x + 28
        return max(580, stripMin + 28)
    }

    /// Exact-fit compact strip width (enforcing a clean minimum so the "AfterTalk"
    /// titlebar and Close/Zoom/Collapse boxes never crowd when few services are pinned).
    static func compactStripWidth(visibleServiceCount: Int) -> Float {
        let totalButtons = 1 + visibleServiceCount + 1
        return max(minCompactStripWidth, Float(totalButtons) * buttonSize.x)
    }

    @UIBuilder var body: Void {
        let icons = SystemIconTextures.shared
        let btnSize = Self.buttonSize
        let stripWidth: Float = isCompact
            ? Self.compactStripWidth(visibleServiceCount: visibleServices.count)
            : max(Self.compactStripWidth(visibleServiceCount: visibleServices.count), UI.contentRegionAvail.x)

        Child(
            "##main_toolbar_strip",
            size: ImVec2(stripWidth, btnSize.y),
            childFlags: 0,
            windowFlags: nonScrollingChildFlags
        ) { [self] in
            if let popupID = appState.demoOpenToolbarPopupID {
                OpenPopup(popupID)
                let _ = { appState.demoOpenToolbarPopupID = nil }()
            }

            // Right-clicking anywhere on the toolbar strip opens Customize Toolbar...
            PopupContextWindow("##toolbar_context_menu", allowOverItems: true) { [self] in
                MenuItem("Customize Toolbar...") {
                    appState.openCustomizeToolbarDialog()
                }
            }

            // 1. Finder / Mounts (always visible, always full color)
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

            // 2. 1:1 Visible Service Buttons (pinned + auto-shown while active/errored/badged)
            ForEachIndex(visibleServices.indices) { i in
                let service = visibleServices[i]
                let state = serviceStates[service] ?? .stopped
                SameLine(spacing: 0)
                renderServiceButton(service, state: state, icons: icons, btnSize: btnSize)
            }

            // 3. Utilities (right-aligned, always visible, always full color)
            let leftGroupWidth = Float(1 + visibleServices.count) * btnSize.x
            let utilitiesX = max(leftGroupWidth, (stripWidth - btnSize.x).rounded(.down))
            SameLine(offsetFromStartX: utilitiesX)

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
        .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), ImVec4(0, 0, 0, 0))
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
