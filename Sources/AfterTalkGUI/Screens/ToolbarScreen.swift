// ToolbarScreen.swift
// AfterTalkGUI
//
// Adaptive Classic Mac OS 9 Platinum top toolbar strip embedded inside the
// unified main "AfterTalk" window:
//
// - Expanded mode (above the classic 32x32 Chooser body):
//   Sleek Mac OS 9 Control-Strip / CDEF 2 compact bevel-button bar (28pt tall)
//   with crisp 16x16 icons + host-oriented Charcoal labels (`Mounts ▾`,
//   `File Sharing ▾`, `Print Server ▾`, `Peers ▾`, ..., right-aligned `Utilities ▾`),
//   50% checkerboard disabled 16x16 icons + muted labels when stopped, and
//   clean multi-row wrapping when many services are pinned.
//
// - Zoom-collapsed mode (toolbar-only, Chooser hidden):
//   Classic larger 48x42 icon-only Platinum bevel buttons with 32x32 icons
//   (no text labels), 50% checkerboard 32x32 disabled icons when stopped,
//   classic top-right 3x5 pixel badges, and overflowing 1:1 popup menus.
//
// Right-clicking anywhere on the toolbar strip opens Customize Toolbar...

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

    // Expanded Control-Strip metrics (16x16 icon + label)
    static let expandedButtonHeight: Float = PlatinumBevelButton.compactHeight // 28pt
    static let expandedButtonSpacing: Float = 2
    static let expandedUtilitiesGap: Float = 8
    static let expandedRowSpacing: Float = 3

    // Zoom-Collapsed classic icon-only toolbar metrics (32x32 icon, no label)
    static let compactIconButtonSize = ImVec2(48, 42)
    private static let minCompactIconStripWidth: Float = 196

    private let nonScrollingChildFlags = ImGuiWindowFlags(
        ImGuiWindowFlags_NoScrollbar.rawValue |
        ImGuiWindowFlags_NoScrollWithMouse.rawValue
    )

    private enum StripEntry {
        case mounts(width: Float)
        case service(ToolbarServiceButton, width: Float)

        var width: Float {
            switch self {
            case .mounts(let w), .service(_, let w): return w
            }
        }
    }

    private struct ExpandedStripLayout {
        let width: Float
        let height: Float
        let rows: [[StripEntry]]
        let utilitiesWidth: Float
        let utilitiesX: Float
    }

    private func computeExpandedLayout(availableWidth: Float, font: UnsafeMutablePointer<ImFont>?) -> ExpandedStripLayout {
        let mountsW = PlatinumBevelButton.compactWidth(label: "Mounts", iconSize: 16, font: font)
        let utilitiesW = PlatinumBevelButton.compactWidth(label: "Utilities", iconSize: 16, font: font)

        var entries: [StripEntry] = [.mounts(width: mountsW)]
        entries.reserveCapacity(1 + visibleServices.count)
        for service in visibleServices {
            let state = serviceStates[service] ?? .stopped
            let w = PlatinumBevelButton.compactWidth(
                label: service.toolbarLabel,
                badgeCount: state.pendingBadgeCount,
                iconSize: 16,
                font: font
            )
            entries.append(.service(service, width: w))
        }

        let targetWidth = max(560, availableWidth)

        // Pack entries into rows, reserving right-aligned space on row 0 for Utilities ▾.
        var rows: [[StripEntry]] = [[]]
        let row0LeftLimit = max(mountsW, targetWidth - utilitiesW - Self.expandedUtilitiesGap)
        var currentRowWidth: Float = 0

        for entry in entries {
            let rowIdx = rows.count - 1
            let limit = (rowIdx == 0) ? row0LeftLimit : targetWidth
            let extra = rows[rowIdx].isEmpty ? entry.width : (Self.expandedButtonSpacing + entry.width)
            if !rows[rowIdx].isEmpty && currentRowWidth + extra > limit {
                rows.append([entry])
                currentRowWidth = entry.width
            } else {
                rows[rowIdx].append(entry)
                currentRowWidth += extra
            }
        }

        let totalHeight = Float(rows.count) * Self.expandedButtonHeight
            + Float(max(0, rows.count - 1)) * Self.expandedRowSpacing
        let row0LeftW = rows[0].enumerated().reduce(Float(0)) { acc, pair in
            acc + (pair.offset > 0 ? Self.expandedButtonSpacing : 0) + pair.element.width
        }
        let utilitiesX = max(row0LeftW + Self.expandedUtilitiesGap, (targetWidth - utilitiesW).rounded(.down))

        return ExpandedStripLayout(
            width: targetWidth,
            height: totalHeight,
            rows: rows,
            utilitiesWidth: utilitiesW,
            utilitiesX: utilitiesX
        )
    }

    @UIBuilder var body: Void {
        if isCompact {
            renderCompactIconOnlyStrip()
        } else {
            renderExpandedControlStrip()
        }
    }

    // MARK: - Expanded Mode: Compact 16x16 Icon + Host-Label Control Strip

    @UIBuilder private func renderExpandedControlStrip() -> Void {
        let icons = SystemIconTextures.shared
        let labelFont = AppFonts.charcoalToolbar ?? AppFonts.charcoal
        let layout = computeExpandedLayout(availableWidth: UI.contentRegionAvail.x, font: labelFont)

        Child(
            "##main_toolbar_strip",
            size: ImVec2(layout.width, layout.height),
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

            ForEachIndex(layout.rows.indices) { rowIdx in
                let row = layout.rows[rowIdx]
                let rowY = Float(rowIdx) * (Self.expandedButtonHeight + Self.expandedRowSpacing)
                SetCursorPos(ImVec2(0, rowY))

                ForEachIndex(row.indices) { colIdx in
                    if colIdx > 0 {
                        SameLine(spacing: Self.expandedButtonSpacing)
                    }
                    switch row[colIdx] {
                    case .mounts(let width):
                        renderExpandedMountsButton(icons: icons, width: width, labelFont: labelFont)
                    case .service(let service, let width):
                        let state = serviceStates[service] ?? .stopped
                        renderExpandedServiceButton(
                            service,
                            state: state,
                            icons: icons,
                            width: width,
                            labelFont: labelFont
                        )
                    }
                }

                // Right-aligned Utilities ▾ sits cleanly on row 0
                if rowIdx == 0 {
                    SameLine(offsetFromStartX: layout.utilitiesX)
                    renderExpandedUtilitiesButton(icons: icons, width: layout.utilitiesWidth, labelFont: labelFont)
                }
            }
        }
        .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), ImVec4(0, 0, 0, 0))
    }

    // MARK: - Zoom-Collapsed Mode: Classic 32x32 Icon-Only Platinum Toolbar

    @UIBuilder private func renderCompactIconOnlyStrip() -> Void {
        let icons = SystemIconTextures.shared
        let btnSize = Self.compactIconButtonSize
        let totalButtons = 1 + visibleServices.count + 1
        let stripWidth = max(Self.minCompactIconStripWidth, Float(totalButtons) * btnSize.x)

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

            // 1. Finder / Mounts (32x32 full color)
            let labels = appState.mountLabels
            let mounted = appState.fskitService.mountedVolumes
            PlatinumBevelButton(
                "tb_finder",
                icon: icons.finder32,
                iconSize: 32,
                size: btnSize,
                tooltip: mounted.isEmpty ? labels.toolbarTooltipEmpty : labels.toolbarTooltipMounted(count: mounted.count)
            ) { [self] in
                renderMountsMenuItems()
            }

            // 2. 1:1 Visible Service Buttons (32x32 full color when active, 50% checkerboard when stopped)
            ForEachIndex(visibleServices.indices) { i in
                let service = visibleServices[i]
                let state = serviceStates[service] ?? .stopped
                SameLine(spacing: 0)
                PlatinumBevelButton(
                    "tb_\(service.rawValue)",
                    icon: icons.serviceIcon32(for: service, active: state.isActiveForIcon),
                    iconSize: 32,
                    size: btnSize,
                    badgeCount: state.pendingBadgeCount,
                    tooltip: tooltip(for: service, state: state)
                ) { [self] in
                    renderServiceMenuItems(service, state: state)
                }
            }

            // 3. Utilities (32x32 full color, right-aligned when strip hits minimum titlebar width)
            let leftGroupWidth = Float(1 + visibleServices.count) * btnSize.x
            let utilitiesX = max(leftGroupWidth, (stripWidth - btnSize.x).rounded(.down))
            SameLine(offsetFromStartX: utilitiesX)
            PlatinumBevelButton(
                "tb_utilities",
                icon: icons.appleTalk32,
                iconSize: 32,
                size: btnSize,
                tooltip: "Utilities & Settings"
            ) { [self] in
                renderUtilitiesMenuItems()
            }
        }
        .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), ImVec4(0, 0, 0, 0))
    }

    // MARK: - Expanded Labeled Button Wrappers

    @UIBuilder private func renderExpandedMountsButton(
        icons: SystemIconTextures,
        width: Float,
        labelFont: UnsafeMutablePointer<ImFont>?
    ) -> Void {
        let labels = appState.mountLabels
        let mounted = appState.fskitService.mountedVolumes
        PlatinumBevelButton(
            "tb_finder",
            label: "Mounts",
            labelFont: labelFont,
            icon: icons.finder16,
            iconSize: 16,
            size: ImVec2(width, Self.expandedButtonHeight),
            tooltip: mounted.isEmpty ? labels.toolbarTooltipEmpty : labels.toolbarTooltipMounted(count: mounted.count)
        ) { [self] in
            renderMountsMenuItems()
        }
    }

    @UIBuilder private func renderExpandedUtilitiesButton(
        icons: SystemIconTextures,
        width: Float,
        labelFont: UnsafeMutablePointer<ImFont>?
    ) -> Void {
        PlatinumBevelButton(
            "tb_utilities",
            label: "Utilities",
            labelFont: labelFont,
            icon: icons.appleTalk16,
            iconSize: 16,
            size: ImVec2(width, Self.expandedButtonHeight),
            tooltip: "Utilities & Settings"
        ) { [self] in
            renderUtilitiesMenuItems()
        }
    }

    @UIBuilder private func renderExpandedServiceButton(
        _ service: ToolbarServiceButton,
        state: ToolbarServiceRuntimeState,
        icons: SystemIconTextures,
        width: Float,
        labelFont: UnsafeMutablePointer<ImFont>?
    ) -> Void {
        let isActive = state.isActiveForIcon
        PlatinumBevelButton(
            "tb_\(service.rawValue)",
            label: service.toolbarLabel,
            labelFont: labelFont,
            dimmedLabel: !isActive,
            icon: icons.serviceIcon16(for: service, active: isActive),
            iconSize: 16,
            size: ImVec2(width, Self.expandedButtonHeight),
            badgeCount: state.pendingBadgeCount,
            tooltip: tooltip(for: service, state: state)
        ) { [self] in
            renderServiceMenuItems(service, state: state)
        }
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
        if labels.supportsHelperDaemon && PlatformBridge.supportsPrivilegedHelper {
            MenuItem("Helper Monitor...") {
                appState.openHelperMonitorWindow()
            }
        }
        Separator()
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

    private func tooltip(for service: ToolbarServiceButton, state: ToolbarServiceRuntimeState) -> String {
        switch service {
        case .printing:
            if state.isRunning {
                let jobs = appState.printSharingService.receivedJobs.count
                if jobs > 0 {
                    return "Print Server (Running · \(PlatinumForm.plural(jobs, "Job")))"
                }
                return "Print Server (Running)"
            }
            if state.isStarting { return "Print Server (Starting...)" }
            return "Print Server (Stopped)"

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
            if state.isRunning { return "\(service.toolbarLabel) (Running)" }
            if state.isStarting { return "\(service.toolbarLabel) (Starting...)" }
            if state.hasError { return "\(service.toolbarLabel) (Error)" }
            return "\(service.toolbarLabel) (Stopped)"
        }
    }
}
