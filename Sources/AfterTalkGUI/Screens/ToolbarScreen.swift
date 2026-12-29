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

// MARK: - Icon-Only `Map | Chooser` Segmented Platinum Bevel Toggle

/// 2-segment Classic Mac OS 9 Platinum icon-only bevel toggle (`networkMap_32` | `chooser_32`)
/// matching the exact 48x42 height and chrome of adjacent `PlatinumBevelButton` controls.
/// The active half renders pressed with a subtle `PlatinumTheme` accent tint.
@MainActor
private struct ToolbarViewModeSegmentedToggle: Screen {
    static let segmentWidth: Float = 48
    static let height: Float = 42
    static let totalWidth: Float = segmentWidth * 2

    let appState: AppState

    @UIBuilder var body: Void {
        let icons = SystemIconTextures.shared
        let mode = appState.mainWindowViewMode
        let isDark = UI.isDarkMode
        let winActive = UI.isWindowActive
        let accent = UI.platinumHighlightColor
        let segW = Self.segmentWidth
        let h = Self.height
        let totalW = Self.totalWidth

        Group {
            let origin = UI.cursorPos
            Canvas(width: totalW, height: h) { dl, rect in
                let x0 = rect.minX.rounded()
                let y0 = rect.minY.rounded()
                let midX = (x0 + segW).rounded()
                let x1 = (x0 + totalW).rounded()
                let y1 = (y0 + h).rounded()

                Self.drawSegment(
                    dl: dl,
                    bounds: (x0, y0, midX, y1),
                    icon: icons.networkMap32,
                    isSelected: mode == .map,
                    isLeftCap: true,
                    winActive: winActive,
                    isDark: isDark,
                    accent: accent
                )
                Self.drawSegment(
                    dl: dl,
                    bounds: (midX, y0, x1, y1),
                    icon: icons.chooser32,
                    isSelected: mode == .chooser,
                    isLeftCap: false,
                    winActive: winActive,
                    isDark: isDark,
                    accent: accent
                )
            }
            SetCursorPos(origin)
            TapArea("##tb_view_mode_map", size: ImVec2(segW, h))
                .onTap { appState.setMainWindowViewMode(.map) }
                .tooltip("Network Map (⌘1)")
            SetCursorPos(ImVec2(origin.x + segW, origin.y))
            TapArea("##tb_view_mode_chooser", size: ImVec2(segW, h))
                .onTap { appState.setMainWindowViewMode(.chooser) }
                .tooltip("Chooser (⌘2)")
            let _ = {
                appState.networkMapState.lastToolbarNavID = ImGui.GetItemID()
            }()
        }
    }

    private static func blendU32(
        base: (Float, Float, Float),
        tint: (Float, Float, Float),
        factor: Float
    ) -> ImU32 {
        let t = min(max(factor, 0.0), 1.0)
        let r = UInt8(min(255, max(0, Int(((base.0 * (1.0 - t) + tint.0 * t) * 255.0).rounded()))))
        let g = UInt8(min(255, max(0, Int(((base.1 * (1.0 - t) + tint.1 * t) * 255.0).rounded()))))
        let b = UInt8(min(255, max(0, Int(((base.2 * (1.0 - t) + tint.2 * t) * 255.0).rounded()))))
        return IM_COL32(r, g, b, 0xFF)
    }

    private static func drawSegment(
        dl: UnsafeMutablePointer<ImDrawList>,
        bounds: (minX: Float, minY: Float, maxX: Float, maxY: Float),
        icon: ImTextureID,
        isSelected: Bool,
        isLeftCap: Bool,
        winActive: Bool,
        isDark: Bool,
        accent: ImVec4
    ) {
        let l = Int32(bounds.minX.rounded())
        let t = Int32(bounds.minY.rounded())
        let r = Int32(bounds.maxX.rounded())
        let b = Int32(bounds.maxY.rounded())

        // Base authentic CDEF 2 Platinum bevel button chrome
        platinum_draw_bevel_button(dl, l, t, r, b, winActive, isSelected && winActive, isSelected, 0)

        // When selected in an active window, apply pressed PlatinumTheme accent tinting inside the bevel
        if isSelected && winActive {
            let acc = (accent.x, accent.y, accent.z)
            let fillCol: ImU32
            let tlShadow: ImU32
            let brHighlight: ImU32

            if isDark {
                let darkBase: (Float, Float, Float) = (0.145, 0.155, 0.200)
                let darkShade: (Float, Float, Float) = (0.075, 0.082, 0.110)
                let brightAcc: (Float, Float, Float) = (
                    min(1.0, acc.0 * 1.15 + 0.18),
                    min(1.0, acc.1 * 1.15 + 0.18),
                    min(1.0, acc.2 * 1.15 + 0.18)
                )
                fillCol = blendU32(base: darkBase, tint: acc, factor: 0.36)
                tlShadow = blendU32(base: darkShade, tint: acc, factor: 0.20)
                brHighlight = blendU32(base: darkBase, tint: brightAcc, factor: 0.44)
            } else {
                let lightPressed: (Float, Float, Float) = (0.76, 0.77, 0.80)
                let darkEdge: (Float, Float, Float) = (0.34, 0.35, 0.40)
                let lightEdge: (Float, Float, Float) = (0.94, 0.95, 0.98)
                fillCol = blendU32(base: lightPressed, tint: acc, factor: 0.36)
                tlShadow = blendU32(base: darkEdge, tint: acc, factor: 0.42)
                brHighlight = blendU32(base: lightEdge, tint: acc, factor: 0.20)
            }

            let ix0 = bounds.minX + 1
            let iy0 = bounds.minY + 1
            let ix1 = bounds.maxX - 1
            let iy1 = bounds.maxY - 1

            // Pressed accent-tinted fill
            CImGui_DrawListAddRectFilled(dl, ix0, iy0, ix1, iy1, fillCol)
            // Crisp 1px inner recessed bevel (top/left shadow, bottom/right highlight)
            CImGui_DrawListAddRectFilled(dl, ix0, iy0, ix1, iy0 + 1, tlShadow)
            CImGui_DrawListAddRectFilled(dl, ix0, iy0, ix0 + 1, iy1, tlShadow)
            CImGui_DrawListAddRectFilled(dl, ix0 + 1, iy1 - 1, ix1, iy1, brHighlight)
            CImGui_DrawListAddRectFilled(dl, ix1 - 1, iy0 + 1, ix1, iy1, brHighlight)
        }

        // Crisp 1px shared center seam uniting the two segments without double-thick borders
        if !isLeftCap {
            let seamCol: ImU32 = !winActive
                ? (isDark ? IM_COL32(0x46, 0x48, 0x52, 0xFF) : IM_COL32(0x99, 0x99, 0x99, 0xFF))
                : (isDark ? IM_COL32(0x12, 0x13, 0x18, 0xFF) : IM_COL32(0x44, 0x44, 0x44, 0xFF))
            CImGui_DrawListAddRectFilled(dl, bounds.minX, bounds.minY + 1, bounds.minX + 1, bounds.maxY - 1, seamCol)
        }

        // Centered 32x32 icon (+1px pressed nudge when selected & active)
        if icon != ImTextureID_Invalid {
            let iconSize: Float = 32
            let pressShift: Float = (isSelected && winActive) ? 1.0 : 0.0
            let ix = (bounds.minX + (bounds.maxX - bounds.minX - iconSize) * 0.5).rounded() + pressShift
            let iy = (bounds.minY + (bounds.maxY - bounds.minY - iconSize) * 0.5).rounded() + pressShift
            let iconTint: ImU32 = !winActive ? 0x99FFFFFF : 0xFFFFFFFF
            CImGui_DrawListAddImage(dl, icon, ix, iy, ix + iconSize, iy + iconSize, iconTint)
        }
    }
}

// MARK: - Unified 48x42 Icon-Only Main Toolbar Strip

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
    static let modeToggleGap: Float = 8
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
        let rightGroupW = ToolbarViewModeSegmentedToggle.totalWidth
        return (padX * 2 + leftGroupW + utilitiesGap + rightGroupW).rounded(.up)
    }

    @UIBuilder var body: Void {
        let icons = SystemIconTextures.shared
        let btnSize = Self.buttonSize
        let toolsGroupW = btnSize.x * 3 // Connect... + Mounts + Utilities
        let servicesGroupW = Float(visibleServices.count) * btnSize.x
        let leftGroupW = toolsGroupW + (visibleServices.isEmpty ? 0 : Self.connectGap + servicesGroupW)
        let rightGroupW: Float = isCompact ? 0 : ToolbarViewModeSegmentedToggle.totalWidth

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
                tooltip: "Connect to Server… (⌘K)",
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
                tooltip: "Mounts"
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
                ToolbarViewModeSegmentedToggle(appState: appState)

                // Crisp Classic Mac OS 9 CDEF 21 window-header separation bar between toolbar and canvas
                if let dl = ImGui.GetWindowDrawList() {
                    let wp = ImGui.GetWindowPos()
                    let yBevel = (wp.y + currentStripHeight - 2).rounded()
                    let yBorder = (wp.y + currentStripHeight - 1).rounded()
                    let isDark = UI.isDarkMode
                    let winActive = UI.isWindowActive
                    let bevelCol: ImU32 = isDark
                        ? IM_COL32(0x1C, 0x1E, 0x28, 0xFF)
                        : IM_COL32(0xBB, 0xBB, 0xBB, 0xFF)
                    let borderCol: ImU32 = !winActive
                        ? (isDark ? IM_COL32(0x36, 0x38, 0x44, 0xFF) : IM_COL32(0x77, 0x77, 0x77, 0xFF))
                        : (isDark ? IM_COL32(0x0E, 0x10, 0x16, 0xFF) : IM_COL32(0x00, 0x00, 0x00, 0xFF))
                    CImGui_DrawListAddRectFilled(dl, wp.x, yBevel, wp.x + stripWidth, yBevel + 1, bevelCol)
                    CImGui_DrawListAddRectFilled(dl, wp.x, yBorder, wp.x + stripWidth, yBorder + 1, borderCol)
                }
            }
        }
        .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), ImVec4(0, 0, 0, 0))
        .styleVar(ImGuiStyleVar(ImGuiStyleVar_WindowPadding.rawValue), ImVec2(0, 0))
    }

    /// Only show a top-right status LED when a service is NOT healthy/running (i.e. error, starting, or stopped).
    private func serviceStatusDot(_ state: ToolbarServiceRuntimeState) -> PlatinumStatusDot? {
        if state.hasError { return .error }
        if state.isStarting { return .starting }
        if !state.isRunning { return .inactive }
        return nil
    }

    private func serviceTooltip(_ service: ToolbarServiceButton, state: ToolbarServiceRuntimeState) -> String {
        if state.isStarting {
            return "\(service.toolbarLabel) (Starting…)"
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
            appState.openHostSwitcherDialog()
        }
        MenuItem("Customize Toolbar...") {
            appState.openCustomizeToolbarDialog()
        }
        MenuItem("Settings...") {
            appState.openSettingsWindow()
        }
        Separator()
        #if !AFTERTALK_MAC_APP_STORE
        if appState.updateService.showsUpdateUI {
            MenuItem("Check for Updates...", enabled: PlatformBridge.supportsSoftwareUpdates) {
                appState.checkForUpdates()
            }
        }
        #endif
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
