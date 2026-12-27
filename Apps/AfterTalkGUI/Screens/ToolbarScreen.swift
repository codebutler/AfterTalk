// ToolbarScreen.swift
// AfterTalkGUI
//
// Sleek Classic Mac OS 9 Control-Strip / CDEF 2 compact bevel-button bar
// (~26pt tall) embedded at the top of the unified main "AfterTalk" window
// (visible in both Expanded and Zoom-collapsed compact modes).
//
// 1:1 customizable architecture with crisp 16x16 icons + host-oriented labels:
// - Left group:
//   1. Mounts ▾       — Mounted Volumes..., Mount Current..., live mounts, Finder Settings...
//   2. 1:1 Services   — File Sharing ▾, Print Server ▾, Peers ▾, Proxy ▾, Router ▾, ...
//                       Full-color 16x16 icon + full-contrast label when running/starting;
//                       Classic Mac OS 50% checkerboard (kTransformDisabled) 16x16 icon +
//                       muted Platinum label when stopped; raised bevel at rest and sunken
//                       bevel ONLY while clicked or while its popup menu is open.
// - Right-aligned:
//   3. Utilities ▾    — Network Inspector..., Packet Monitor..., Program Linking...,
//                       Helper Monitor... (macOS), Customize Toolbar..., Setup Assistant..., Settings...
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

    static let buttonHeight: Float = PlatinumBevelButton.compactHeight // 26pt
    static let buttonSpacing: Float = 2
    static let utilitiesGap: Float = 8
    static let rowSpacing: Float = 3
    private static let minCompactStripWidth: Float = 220
    private static let maxSingleRowCompactWidth: Float = 820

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

    private struct StripLayout {
        let width: Float
        let height: Float
        let rows: [[StripEntry]]
        let utilitiesWidth: Float
        let utilitiesX: Float
    }

    private func computeLayout(availableWidth: Float, font: UnsafeMutablePointer<ImFont>?) -> StripLayout {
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

        let leftSum = entries.enumerated().reduce(Float(0)) { acc, pair in
            acc + (pair.offset > 0 ? Self.buttonSpacing : 0) + pair.element.width
        }
        let singleRowNeeded = leftSum + Self.utilitiesGap + utilitiesW

        let targetWidth: Float
        if isCompact {
            if singleRowNeeded <= Self.maxSingleRowCompactWidth {
                targetWidth = max(Self.minCompactStripWidth, singleRowNeeded)
            } else {
                targetWidth = min(Self.maxSingleRowCompactWidth, singleRowNeeded)
            }
        } else {
            targetWidth = max(560, availableWidth)
        }

        // Pack entries into rows, reserving right-aligned space on row 0 for Utilities ▾.
        var rows: [[StripEntry]] = [[]]
        let row0LeftLimit = max(mountsW, targetWidth - utilitiesW - Self.utilitiesGap)
        var currentRowWidth: Float = 0

        for entry in entries {
            let rowIdx = rows.count - 1
            let limit = (rowIdx == 0) ? row0LeftLimit : targetWidth
            let extra = rows[rowIdx].isEmpty ? entry.width : (Self.buttonSpacing + entry.width)
            if !rows[rowIdx].isEmpty && currentRowWidth + extra > limit {
                rows.append([entry])
                currentRowWidth = entry.width
            } else {
                rows[rowIdx].append(entry)
                currentRowWidth += extra
            }
        }

        // Compute exact compact width after packing so compact mode hugs its buttons cleanly.
        let finalWidth: Float
        if isCompact {
            let row0LeftW = rows[0].enumerated().reduce(Float(0)) { acc, pair in
                acc + (pair.offset > 0 ? Self.buttonSpacing : 0) + pair.element.width
            }
            var maxRowW = row0LeftW + Self.utilitiesGap + utilitiesW
            for row in rows.dropFirst() {
                let rw = row.enumerated().reduce(Float(0)) { acc, pair in
                    acc + (pair.offset > 0 ? Self.buttonSpacing : 0) + pair.element.width
                }
                maxRowW = max(maxRowW, rw)
            }
            finalWidth = max(Self.minCompactStripWidth, maxRowW.rounded(.up))
        } else {
            finalWidth = targetWidth
        }

        let totalHeight = Float(rows.count) * Self.buttonHeight
            + Float(max(0, rows.count - 1)) * Self.rowSpacing
        let row0LeftW = rows[0].enumerated().reduce(Float(0)) { acc, pair in
            acc + (pair.offset > 0 ? Self.buttonSpacing : 0) + pair.element.width
        }
        let utilitiesX = max(row0LeftW + Self.utilitiesGap, (finalWidth - utilitiesW).rounded(.down))

        return StripLayout(
            width: finalWidth,
            height: totalHeight,
            rows: rows,
            utilitiesWidth: utilitiesW,
            utilitiesX: utilitiesX
        )
    }

    @UIBuilder var body: Void {
        let icons = SystemIconTextures.shared
        let labelFont = AppFonts.charcoalSmall ?? AppFonts.genevaList
        let layout = computeLayout(availableWidth: UI.contentRegionAvail.x, font: labelFont)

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
                let rowY = Float(rowIdx) * (Self.buttonHeight + Self.rowSpacing)
                SetCursorPos(ImVec2(0, rowY))

                ForEachIndex(row.indices) { colIdx in
                    if colIdx > 0 {
                        SameLine(spacing: Self.buttonSpacing)
                    }
                    switch row[colIdx] {
                    case .mounts(let width):
                        renderMountsButton(icons: icons, width: width, labelFont: labelFont)
                    case .service(let service, let width):
                        let state = serviceStates[service] ?? .stopped
                        renderServiceButton(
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
                    renderUtilitiesButton(icons: icons, width: layout.utilitiesWidth, labelFont: labelFont)
                }
            }
        }
        .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), ImVec4(0, 0, 0, 0))
    }

    // MARK: - Mounts & Utilities Buttons

    @UIBuilder private func renderMountsButton(
        icons: SystemIconTextures,
        width: Float,
        labelFont: UnsafeMutablePointer<ImFont>?
    ) -> Void {
        let labels = appState.mountLabels
        let mounted = appState.fskitService.mountedVolumes
        let canMountActive = appState.fskitService.extensionStatus.isWorking && appState.activeBrowserSession != nil

        PlatinumBevelButton(
            "tb_finder",
            label: "Mounts",
            labelFont: labelFont,
            icon: icons.finder16,
            iconSize: 16,
            size: ImVec2(width, Self.buttonHeight),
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
    }

    @UIBuilder private func renderUtilitiesButton(
        icons: SystemIconTextures,
        width: Float,
        labelFont: UnsafeMutablePointer<ImFont>?
    ) -> Void {
        let labels = appState.mountLabels
        PlatinumBevelButton(
            "tb_utilities",
            label: "Utilities",
            labelFont: labelFont,
            icon: icons.appleTalk16,
            iconSize: 16,
            size: ImVec2(width, Self.buttonHeight),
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

    // MARK: - 1:1 Service Button Renderer

    @UIBuilder private func renderServiceButton(
        _ service: ToolbarServiceButton,
        state: ToolbarServiceRuntimeState,
        icons: SystemIconTextures,
        width: Float,
        labelFont: UnsafeMutablePointer<ImFont>?
    ) -> Void {
        let isActive = state.isActiveForIcon
        let iconTex = icons.serviceIcon16(for: service, active: isActive)
        let toggleBinding = Binding<Bool>(
            get: { state.isRunning },
            set: { _ in }
        )
        let toggleTitle = state.isStarting ? "\(service.menuTitle) (Starting...)" : service.menuTitle

        PlatinumBevelButton(
            "tb_\(service.rawValue)",
            label: service.toolbarLabel,
            labelFont: labelFont,
            dimmedLabel: !isActive,
            icon: iconTex,
            iconSize: 16,
            size: ImVec2(width, Self.buttonHeight),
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
