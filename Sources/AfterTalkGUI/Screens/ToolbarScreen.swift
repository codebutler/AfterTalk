// ToolbarScreen.swift
// AfterTalkGUI
//
// Unified Classic Mac OS 9 Platinum 48x42 large 32x32 icon-only top toolbar
// embedded inside the main "AfterTalk" window:
//
// - Identical 48x42 large 32x32 icon-only Platinum bevel buttons in BOTH expanded
//   mode AND zoom-collapsed mini mode (zero jarring morph on collapse/expand).
// - Single clean horizontal row:
//   - Far left (separated by a clean gap): Connect... (`connect_32.png`, Cmd+K)
//   - Middle-left: Mounts (`finder_32.png`) + pinned/active 1:1 service buttons
//     with 50% checkerboard disabled 32x32 icons when stopped, crisp 3x5 pixel
//     badges, hover tooltips, and overflowing 1:1 dropdown popup menus.
//   - Right-aligned: Utilities (`utilities_32.png`) + (when expanded) icon-only
//     `Map | Chooser` segmented Platinum bevel toggle (`networkMap_32.png` |
//     `chooser_32.png`) with pressed accent-tinted active segment.
//
// Right-clicking anywhere on the toolbar strip opens Customize Toolbar...

import AfterTalkClient
import SwiftImGui
import CImGui
import AppleTalkP2P

/// The line where a toolbar strip ends and the window's contents begin. Draw it last inside the strip.
@MainActor
struct ToolbarEdge: Screen {
    let width: Float
    let stripHeight: Float

    @UIBuilder var body: Void {
        DrawList(.window) { dl in
            let origin = ImGui.GetWindowPos()
            let y = (origin.y + stripHeight - 2).rounded()
            let isDark = UI.isDarkMode
            let bevel = isDark ? IM_COL32(0x1C, 0x1E, 0x28) : IM_COL32(0xBB, 0xBB, 0xBB)
            let border = UI.isWindowActive
                ? (isDark ? IM_COL32(0x0E, 0x10, 0x16) : IM_COL32(0x00, 0x00, 0x00))
                : (isDark ? IM_COL32(0x36, 0x38, 0x44) : IM_COL32(0x77, 0x77, 0x77))
            CImGui_DrawListAddRectFilled(dl, origin.x, y, origin.x + width, y + 1, bevel)
            CImGui_DrawListAddRectFilled(dl, origin.x, y + 1, origin.x + width, y + 2, border)
        }
    }
}

// MARK: - Unified 48x42 Icon-Only Main Toolbar Strip

/// The toolbar of the main window.
@MainActor
struct MainToolbarStrip: Screen {
    let appState: AppState
    let isCompact: Bool
    let visibleServices: [ToolbarServiceButton]
    let serviceStates: [ToolbarServiceButton: ToolbarServiceRuntimeState]

    // Unified 48x42 large 32x32 icon-only Platinum bevel button metrics
    static let buttonSize = ImVec2(48, 42)
    static let padX: Float = 6
    static let padY: Float = 4
    /// Height of the compact toolbar strip (no bottom separator).
    static let compactStripHeight: Float = buttonSize.y + padY * 2 // 50pt
    /// Height of the expanded toolbar strip including the crisp 2pt Platinum CDEF 21 bottom border.
    static let expandedStripHeight: Float = buttonSize.y + padY * 2 + 2 // 52pt
    static let stripHeight: Float = expandedStripHeight
    static let connectGap: Float = 10
    static let utilitiesGap: Float = 10
    private static let minCompactStripWidth: Float = 240

    private let nonScrollingChildFlags = ImGuiWindowFlags(
        ImGuiWindowFlags_NoScrollbar.rawValue |
        ImGuiWindowFlags_NoScrollWithMouse.rawValue
    )

    /// Minimum expanded main-window content width needed to fit all visible toolbar buttons
    /// (`[Connect][Mounts][Utilities]` + `[Services...]` + right-aligned `[Map | Chooser]`) on one row.
    static func minimumExpandedWidth(serviceCount: Int) -> Float {
        let toolsGroupW = buttonSize.x * 3 // Connect... + Mounts + Utilities
        let servicesGroupW = Float(serviceCount) * buttonSize.x
        let leftGroupW = toolsGroupW + (serviceCount > 0 ? connectGap + servicesGroupW : 0)
        let rightGroupW = buttonSize.x * 2
        return (padX * 2 + leftGroupW + utilitiesGap + rightGroupW).rounded(.up)
    }

    @UIBuilder var body: Void {
        let icons = SystemIconTextures.shared
        let btnSize = Self.buttonSize
        let toolsGroupW = btnSize.x * 3 // Connect... + Mounts + Utilities
        let servicesGroupW = Float(visibleServices.count) * btnSize.x
        let leftGroupW = toolsGroupW + (visibleServices.isEmpty ? 0 : Self.connectGap + servicesGroupW)
        let rightGroupW: Float = isCompact ? 0 : btnSize.x * 2

        let currentStripHeight = isCompact ? Self.compactStripHeight : Self.expandedStripHeight
        let availW = UI.contentRegionAvail.x
        let minNeededW = (Self.padX * 2 + leftGroupW + (isCompact ? 0 : Self.utilitiesGap + rightGroupW)).rounded(.up)
        let stripWidth: Float = isCompact
            ? max(Self.minCompactStripWidth, minNeededW)
            : max(availW, minNeededW)

        let rightClusterX = max(
            Self.padX + leftGroupW + Self.utilitiesGap,
            (stripWidth - Self.padX - rightGroupW).rounded(.down)
        )

        Child(
            "##main_toolbar_strip",
            size: ImVec2(stripWidth, currentStripHeight),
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

            let rowY = Self.padY

            // 1. Far-left group: Connect to Server... (Cmd+K) + Mounts + Utilities
            SetCursorPos(ImVec2(Self.padX, rowY))
            PlatinumBevelButton(
                "tb_connect",
                icon: icons.connect32,
                iconSize: 32,
                size: btnSize,
                hasPopupArrow: false,
                tooltip: "Connect to Server... (⌘K)",
                action: { [self] in
                    appState.openServerAddressModal()
                }
            )
            let _ = {
                appState.networkMapState.firstToolbarNavID = ImGui.GetItemID()
            }()

            let mountsX = Self.padX + btnSize.x
            SetCursorPos(ImVec2(mountsX, rowY))
            PlatinumBevelButton(
                "tb_finder",
                icon: icons.finder32,
                iconSize: 32,
                size: btnSize,
                tooltip: "Mounted Volumes"
            ) { [self] in
                renderMountsMenuItems()
            }

            let utilitiesX = Self.padX + btnSize.x * 2
            SetCursorPos(ImVec2(utilitiesX, rowY))
            PlatinumBevelButton(
                "tb_utilities",
                icon: icons.utilities32,
                iconSize: 32,
                size: btnSize,
                tooltip: "Utilities"
            ) { [self] in
                renderUtilitiesMenuItems()
            }

            // 2. Separate hosted-services group (after clean gap)
            let servicesStartX = Self.padX + btnSize.x * 3 + Self.connectGap
            ForEachIndex(visibleServices.indices) { i in
                let service = visibleServices[i]
                let state = serviceStates[service] ?? .stopped
                let btnX = servicesStartX + Float(i) * btnSize.x
                SetCursorPos(ImVec2(btnX, rowY))
                PlatinumBevelButton(
                    "tb_\(service.rawValue)",
                    icon: icons.serviceIcon32(for: service, active: state.isActiveForIcon),
                    iconSize: 32,
                    size: btnSize,
                    badgeCount: state.pendingBadgeCount,
                    statusDot: serviceStatusDot(state),
                    tooltip: serviceTooltip(service, state: state)
                ) { [self] in
                    renderServiceMenuItems(service, state: state)
                }
            }

            // 3. Right-aligned (when expanded): icon-only Map | Chooser toggle
            if !isCompact {
                SetCursorPos(ImVec2(rightClusterX, rowY))
                let viewMode = SegmentedControl("##tb_view_mode", segmentSize: btnSize, iconSize: 32, segments: [
                    SegmentedControl.Segment(
                        .icon(icons.networkMap32),
                        isSelected: appState.mainWindowViewMode == .map,
                        tooltip: "Network Map (⌘1)"
                    ) { appState.setMainWindowViewMode(.map) },
                    SegmentedControl.Segment(
                        .icon(icons.chooser32),
                        isSelected: appState.mainWindowViewMode == .chooser,
                        tooltip: "Chooser (⌘2)"
                    ) { appState.setMainWindowViewMode(.chooser) },
                ])
                viewMode
                let _ = {
                    appState.networkMapState.lastToolbarNavID = viewMode.lastItemID
                }()

                ToolbarEdge(width: stripWidth, stripHeight: currentStripHeight)
            }
        }
        .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), ImVec4(0, 0, 0, 0))
        .styleVar(ImGuiStyleVar(ImGuiStyleVar_WindowPadding.rawValue), ImVec2(0, 0))
    }

    /// Only show a top-right status LED when a service is NOT healthy/running (i.e. error, starting, or stopped).
    private func serviceStatusDot(_ state: ToolbarServiceRuntimeState) -> StatusDot.State? {
        if state.hasError { return .error }
        if state.isStarting { return .caution }
        if !state.isRunning { return .inactive }
        return nil
    }

    private func serviceTooltip(_ service: ToolbarServiceButton, state: ToolbarServiceRuntimeState) -> String {
        if state.isStarting {
            return "\(service.toolbarLabel) (Starting...)"
        }
        if state.hasError {
            return "\(service.toolbarLabel) (Error)"
        }
        return state.isRunning
            ? "\(service.toolbarLabel) (Running)"
            : "\(service.toolbarLabel) (Stopped)"
    }

    // MARK: - Shared 1:1 Popup Menus

    @UIBuilder private func renderMountsMenuItems() -> Void {
        let labels = appState.mountLabels
        let mounted = appState.fskitService.mountedVolumes

        MenuItem("Mounted Volumes...") {
            appState.openMountedVolumesWindow()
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

    @UIBuilder private func renderUtilitiesMenuItems() -> Void {
        let labels = appState.mountLabels
        MenuItem("Network Inspector...") {
            appState.openNetworkInspectorWindow()
        }
        MenuItem("Packet Monitor...") {
            appState.openPacketMonitorWindow()
        }
        MenuItem("Program Linking...") {
            appState.openProgramLinkingWindow()
        }
        MenuItem("Script Editor...") {
            appState.openScriptEditorWindow()
        }
        MenuItem("LaserWriter Utility...") {
            appState.openLaserWriterUtilityWindow()
        }
        if labels.supportsHelperDaemon && PlatformBridge.supportsPrivilegedHelper {
            MenuItem("Helper Monitor...") {
                appState.openHelperMonitorWindow()
            }
        }
        Separator()
        MenuItem("Switch Host...") {
            appState.remoteHost.openSwitcher()
        }
        MenuItem("Customize Toolbar...") {
            appState.openCustomizeToolbarDialog()
        }
        MenuItem("Settings...") {
            appState.openSettingsWindow()
        }
        Separator()
        MenuItem("About AfterTalk...") {
            appState.openAboutDialog()
        }
    }

    @UIBuilder private func renderServiceMenuItems(
        _ service: ToolbarServiceButton,
        state: ToolbarServiceRuntimeState
    ) -> Void {
        let toggleBinding = Binding<Bool>(
            get: { state.isRunning },
            set: { _ in }
        )
        let toggleTitle = state.isStarting ? "\(service.menuTitle) (Starting...)" : service.menuTitle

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
            MenuItem("LaserWriter Utility...") {
                appState.openLaserWriterUtilityWindow()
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
                    appState.openP2PSettingsWindow(tab: 2)
                }
            }
            Separator()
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
            MenuItem("Time Activity...") {
                appState.openTimeActivityWindow()
            }
            Separator()
            MenuItem("Time Settings...") {
                appState.openTimeSettingsWindow()
            }

        case .chat:
            MenuItem("Open Chat Room", enabled: state.isRunning) {
                appState.chatRoomService.openOwnRoom()
            }
            MenuItem("Open Lobby", enabled: appState.hasLobby) {
                appState.chatRoomService.openLobby()
            }
            MenuItem("Chat Activity...") {
                appState.openChatActivityWindow()
            }
            Separator()
            MenuItem("Chat Settings...") {
                appState.openChatSettingsWindow()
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
