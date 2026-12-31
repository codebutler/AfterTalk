// SettingsScreen.swift
// AfterTalkGUI
//
// Unified AfterTalk Settings window (Cmd+,) using a Classic Mac OS 9 Platinum
// master-detail layout:
// - Left navigation list: beveled white inset list box with Platinum CDEF 21
//   section headers ("General" / "Services"), 16x16 Classic Mac icons, and
//   right-aligned service status dots (green = running, amber = starting,
//   red = error, muted = off).
// - Right detail pane: consistent pinned header (32x32 icon, title, 1-line
//   status subtitle, companion monitor window button, and rightmost Start/Stop
//   button), etched separator, and scrollable configuration body.

import Foundation
import RetroProxy
import AfterTalkClient
import SwiftImGui
import CImGui
import AFPServer
import AppleTalkCore
import AppleTalkP2P

/// Stable Settings pane identifiers whose raw values match `AppState.selectedSettingsTab`
/// (preserved for MCP `gui_dispatch`, menus, toolbar shortcuts, and screenshot QA).
enum SettingsPane: Int32 {
    case appleTalk = 0
    case finder = 1
    case appleShare = 2
    case printing = 3
    case macIP = 4
    case time = 5
    case proxy = 6
    case netBoot = 7
    case dialIn = 8
    case appearance = 9
    case mcp = 10
    case p2p = 11
    case router = 12
    case backups = 13
    case remoteManagement = 14
}

/// Status indicator shown as a right-aligned dot in the left nav list.
enum SettingsServiceDotState {
    case none
    case stopped
    case starting
    case running
    case error
}

/// Companion monitor / activity window button placed consistently in the pane header.
typealias SettingsMonitorAction = ServiceHeaderAction

/// Primary Start / Stop / Cancel service button placed consistently at the top-right of service panes.
typealias SettingsServiceControl = ServiceHeaderControl

@MainActor
struct SettingsScreen: Screen {
    let appState: AppState

    var fskit: FSKitMountService { appState.fskitService }
    var sharing: FileSharingService { appState.fileSharingService }
    var printing: PrintSharingService { appState.printSharingService }
    var macip: MacIPGatewayService { appState.macIPGatewayService }
    var timeServer: TimeServerService { appState.timeServerService }
    var netBoot: NetBootSharingService { appState.netBootService }
    var proxy: RetroProxyService { appState.retroProxyService }
    var p2p: P2PService { appState.p2pService }
    var router: AppleTalkRouterService { appState.routerService }

    // Fixed comfortable Platinum Preferences dimensions (no vertical jump when switching panes)
    private let panelWidth: Float = 900
    private let panelHeight: Float = 608
    private let navWidth: Float = 186
    private let columnGutter: Float = 12
    private let navRowHeight: Float = 24
    private let headerHeight: Float = ServiceHeaderBar.height

    /// Default detail-body width before scrollbar adjustment (actual panes receive exact `width`).
    let defaultPaneWidth: Float = 672

    private let windowFlags = ImGuiWindowFlags(
        ImGuiWindowFlags_NoResize.rawValue |
        ImGuiWindowFlags_NoScrollbar.rawValue |
        ImGuiWindowFlags_NoScrollWithMouse.rawValue
    )

    private enum NavRow {
        case sectionHeader(String)
        case pane(SettingsPane)
    }

    private static let generalPanes: [SettingsPane] = [
        .appearance,
        .finder,
        .appleTalk,
    ]

    private static let servicePanes: [SettingsPane] = [
        .appleShare,
        .backups,
        .dialIn,
        .macIP,
        .mcp,
        .netBoot,
        .p2p,
        .printing,
        .proxy,
        .remoteManagement,
        .router,
        .time,
    ]

    private func buildNavRows() -> [NavRow] {
        let sortedGeneral = Self.generalPanes.sorted {
            navTitle(for: $0).localizedCaseInsensitiveCompare(navTitle(for: $1)) == .orderedAscending
        }
        let sortedServices = Self.servicePanes.sorted {
            navTitle(for: $0).localizedCaseInsensitiveCompare(navTitle(for: $1)) == .orderedAscending
        }
        return [.sectionHeader("General")] + sortedGeneral.map(NavRow.pane)
            + [.sectionHeader("Services")] + sortedServices.map(NavRow.pane)
    }

    private var activePane: SettingsPane {
        SettingsPane(rawValue: appState.selectedSettingsTab) ?? .appleTalk
    }

    @UIBuilder var body: Void {
        Window(appState.windowTitle("Settings", windowID: AfterTalkWindowID.settings),
               open: appState.$showSettings,
               size: ImVec2(panelWidth, panelHeight),
               sizeCondition: .always,
               flags: windowFlags) { [self] in
            OnWindowFocused { [self] in appState._focusedWindow = .settings }
            KeyboardShortcut(ImGuiKey(ImGuiKey_Escape.rawValue)) { [self] in
                appState.showSettings = false
            }

            ContentRegion { [self] avail in
                let totalW = max(720, avail.x)
                let totalH = max(440, avail.y)
                let rightW = max(500, totalW - navWidth - columnGutter)

                renderLeftNavList(width: navWidth, height: totalH)

                SameLine(spacing: columnGutter)

                Group { [self] in
                    renderDetailPane(pane: activePane, width: rightW, height: totalH)
                }
            }
        }
    }

    // MARK: - Left Navigation List

    @UIBuilder private func renderLeftNavList(width: Float, height: Float) -> Void {
        let rows = buildNavRows()
        let selectedRowIndex: Int32 = Int32(
            rows.firstIndex(where: {
                if case .pane(let p) = $0 { return p == activePane }
                return false
            }) ?? 1
        )
        let navSelection = Binding<Int32>(
            get: { selectedRowIndex },
            set: { newRow in
                let idx = Int(newRow)
                guard idx >= 0, idx < rows.count, case .pane(let pane) = rows[idx] else { return }
                appState.selectSettingsPane(pane.rawValue)
            }
        )

        Child(
            "##settings_nav_list",
            size: ImVec2(width, height),
            childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)
        ) { [self] in
            SelectableList(count: rows.count, selection: navSelection) { [self] i in
                if case .pane(let pane) = rows[i] {
                    renderNavPaneRow(pane: pane, isSelected: Int32(i) == selectedRowIndex)
                }
            }
            .rowHeight(navRowHeight)
            .rowSectionHeader { i in
                if case .sectionHeader(let title) = rows[i] { return title }
                return nil
            }
            .sectionHeaderFont(AppFonts.genevaList)
            .rowDisabled { i in
                if case .sectionHeader = rows[i] { return true }
                return false
            }
            .typeAheadLabels { i in
                if case .pane(let pane) = rows[i] { return navTitle(for: pane) }
                return nil
            }
        }
        .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
    }

    @UIBuilder private func renderNavPaneRow(pane: SettingsPane, isSelected: Bool) -> Void {
        let origin = UI.cursorScreenPos
        let availW = UI.contentRegionAvail.x
        let iconTex = navIcon16(for: pane)
        let title = navTitle(for: pane)
        let dotState = serviceDotState(for: pane)
        let winActive = UI.isWindowActive

        // Vertically centered 16x16 Classic Mac icon
        let iconX = (origin.x + 2).rounded()
        let iconY = (origin.y + (navRowHeight - 16) * 0.5).rounded()
        DrawList(.window) { dl in
            dl.pointee.AddImage(
                ImTextureRef(iconTex),
                ImVec2(iconX, iconY),
                ImVec2(iconX + 16, iconY + 16),
                ImVec2(0, 0),
                ImVec2(1, 1),
                0xFFFFFFFF
            )
        }

        // Vertically centered Charcoal title + inline Classic Mac OS 9 counter badge (when pending)
        let textH = UI.fontSize
        let textY = (origin.y + (navRowHeight - textH) * 0.5).rounded()
        let textX = iconX + 22
        let textCol: ImU32 = UI.colorU32(UI.platinumRowTextColor(selected: isSelected))
        let badgeCount = pendingBadgeCount(for: pane)
        let titleW = badgeCount > 0 ? UI.calcTextSize(title).x : 0
        DrawList(.window) { dl in
            title.withCString { cstr in
                dl.pointee.AddText(ImVec2(textX, textY), textCol, cstr, nil)
            }
            if badgeCount > 0 {
                let badgeLabel = badgeCount > 99 ? "99+" : "\(badgeCount)"
                PlatinumBevelButton.drawClassicPixelBadge(
                    dl: dl,
                    label: badgeLabel,
                    leftEdge: (textX + titleW + 6).rounded(),
                    topEdge: (origin.y + (navRowHeight - 9.0) * 0.5).rounded(),
                    active: winActive
                )
            }
        }

        // Right-aligned status dot (Services runtime state, plus Network error indicator)
        if dotState != .none {
            let dotCenterX = (origin.x + availW - 9).rounded()
            let dotCenterY = (origin.y + navRowHeight * 0.5).rounded()
            let radius: Float = 3.5
            let (fillCol, ringCol) = statusDotColors(
                state: dotState,
                selected: isSelected,
                winActive: winActive
            )
            DrawList(.window) { dl in
                dl.pointee.AddCircleFilled(ImVec2(dotCenterX, dotCenterY), radius, fillCol, 16)
                dl.pointee.AddCircle(ImVec2(dotCenterX, dotCenterY), radius, ringCol, 16, 1.0)
            }
        }

        // Reserve row height
        Dummy(size: ImVec2(max(1, availW), navRowHeight))
    }

    private func statusDotColors(
        state: SettingsServiceDotState,
        selected: Bool,
        winActive: Bool
    ) -> (fill: ImU32, ring: ImU32) {
        let dark = UI.isDarkMode
        let selectedRing: ImU32 = IM_COL32(0xFF, 0xFF, 0xFF, 215)
        switch state {
        case .running:
            let fill = IM_COL32(0x36, 0xB5, 0x3C, 255)
            let ring = (selected && winActive) ? selectedRing : IM_COL32(0x1C, 0x6B, 0x20, 255)
            return (fill, ring)
        case .starting:
            let fill = IM_COL32(0xE8, 0xA8, 0x24, 255)
            let ring = (selected && winActive) ? selectedRing : IM_COL32(0x8E, 0x5E, 0x08, 255)
            return (fill, ring)
        case .error:
            let fill = IM_COL32(0xCC, 0x2A, 0x2A, 255)
            let ring = (selected && winActive) ? selectedRing : IM_COL32(0x7A, 0x12, 0x12, 255)
            return (fill, ring)
        case .stopped, .none:
            if selected && winActive {
                return (IM_COL32(0xFF, 0xFF, 0xFF, 55), IM_COL32(0xFF, 0xFF, 0xFF, 165))
            }
            if dark {
                return (IM_COL32(0x46, 0x46, 0x52, 255), IM_COL32(0x78, 0x78, 0x8A, 255))
            }
            return (IM_COL32(0xCC, 0xCC, 0xCC, 255), IM_COL32(0x88, 0x88, 0x88, 255))
        }
    }

    private func navTitle(for pane: SettingsPane) -> String {
        switch pane {
        case .appleTalk: return "Network"
        case .finder: return appState.mountLabels.settingsTabTitle
        case .appearance: return "Application"
        case .appleShare: return "AppleShare"
        case .printing: return "Printing"
        case .macIP: return "MacIP"
        case .time: return "Time"
        case .proxy: return "Proxy"
        case .netBoot: return "NetBoot"
        case .dialIn: return "Dial-In"
        case .p2p: return "Peers"
        case .router: return "Router"
        case .mcp: return "MCP"
        case .backups: return "Backups"
        case .remoteManagement: return "Remote"
        }
    }

    private func navIcon16(for pane: SettingsPane) -> ImTextureID {
        let icons = SystemIconTextures.shared
        switch pane {
        case .appleTalk: return icons.appleTalk16
        case .finder: return appState.mountUIPlatform == .macOS ? icons.finder16 : icons.volume16
        case .appearance: return icons.controls16
        case .appleShare: return icons.appleShare16
        case .printing: return icons.laserWriter16
        case .macIP: return icons.macip16
        case .time: return icons.time16
        case .proxy: return icons.proxy16
        case .netBoot: return icons.volume16
        case .dialIn: return icons.modem16
        case .p2p: return icons.peers16
        case .router: return icons.router16
        case .mcp: return icons.mcp16
        case .backups: return icons.volume16
        case .remoteManagement: return icons.remoteManagement16
        }
    }

    private func pendingBadgeCount(for pane: SettingsPane) -> Int {
        switch pane {
        case .p2p:
            return p2p.snapshot.pendingRequestCount
        case .mcp:
            return appState.mcpService.pendingApprovals.count
        case .backups:
            return appState.backupService.overdueCount
        default:
            return 0
        }
    }

    private func serviceDotState(for pane: SettingsPane) -> SettingsServiceDotState {
        switch pane {
        case .appleTalk:
            return hasNetworkPaneError() ? .error : .none
        case .finder, .appearance:
            return .none
        case .appleShare:
            if sharing.isRunning { return .running }
            if sharing.isStarting { return .starting }
            if !sharing.errorMessage.isEmpty { return .error }
            return .stopped
        case .printing:
            if printing.isAnyRunning { return .running }
            if printing.isAnyStarting { return .starting }
            if printing.hasAnyError { return .error }
            return .stopped
        case .macIP:
            if macip.isRunning { return .running }
            if macip.isStarting { return .starting }
            if !macip.errorMessage.isEmpty { return .error }
            return .stopped
        case .time:
            if timeServer.isRunning { return .running }
            if timeServer.isStarting { return .starting }
            if !timeServer.errorMessage.isEmpty { return .error }
            return .stopped
        case .proxy:
            if proxy.isAnyRunning { return .running }
            if proxy.isAnyStarting { return .starting }
            if proxy.hasAnyError { return .error }
            return .stopped
        case .netBoot:
            if netBoot.isRunning { return .running }
            if netBoot.isStarting { return .starting }
            if !netBoot.errorMessage.isEmpty { return .error }
            return .stopped
        case .dialIn:
            let arap = appState.arapService
            if arap.isRunning { return .running }
            if arap.isStarting { return .starting }
            if !arap.errorMessage.isEmpty { return .error }
            return .stopped
        case .p2p:
            if p2p.snapshot.isRunning { return .running }
            if p2p.isStarting { return .starting }
            if !p2p.statusError.isEmpty { return .error }
            return .stopped
        case .router:
            if router.isRunning { return .running }
            if router.isStarting { return .starting }
            if !router.errorMessage.isEmpty { return .error }
            return .stopped
        case .mcp:
            let mcp = appState.mcpService
            if mcp.isListening { return .running }
            if !mcp.errorMessage.isEmpty { return .error }
            return .stopped
        case .backups:
            let bk = appState.backupService
            if !bk.errorMessage.isEmpty { return .error }
            if bk.hasAnyRunning { return .starting }
            if bk.overdueCount > 0 { return .error }
            if bk.isSchedulerRunning { return .running }
            return .stopped
        case .remoteManagement:
            let rm = appState.remoteManagementService
            if !rm.errorMessage.isEmpty { return .error }
            return rm.isRunning ? .running : .stopped
        }
    }

    /// Returns true when any active/enabled interface or configuration on the Network pane
    /// has an error (`.needsHelper` or `.failed(_)` in `NBPBrowseService`, or an invalid
    /// Local Node value on the Advanced tab).
    private func hasNetworkPaneError() -> Bool {
        if !appState.links.isLocalNodeValid {
            return true
        }
        let activeBrowseInterfaces = Set(appState.browseInterfaces)
        for status in appState.discovery.nbp.interfaceStatuses {
            let isActive: Bool
            if activeBrowseInterfaces.contains(status.interface) {
                isActive = true
            } else if status.interface.lowercased().hasPrefix(LToUDPConstants.interfacePrefix)
                || TashTalkConstants.isTashTalkInterface(status.interface)
                || status.interface.lowercased().hasPrefix(AURPConstants.interfacePrefix) {
                isActive = false
            } else {
                switch appState.links.browseScope {
                case .automatic:
                    isActive = true
                case .interfaces(let selected):
                    isActive = selected.contains(status.interface)
                }
            }
            guard isActive else { continue }
            switch status.state {
            case .needsHelper, .failed:
                return true
            case .starting, .browsing:
                break
            }
        }
        return false
    }

    // MARK: - Right Detail Pane Dispatcher

    @UIBuilder private func renderDetailPane(pane: SettingsPane, width: Float, height: Float) -> Void {
        let bodyHeight = max(200, height - headerHeight)

        // 1. Pinned consistent pane header (exact fixed height across all 11 panes)
        renderHeaderForPane(pane, width: width)

        // 2. Scrollable body container (no scrollbar unless pane overflows)
        Child(
            "##settings_pane_body_\(pane.rawValue)",
            size: ImVec2(width, bodyHeight),
            childFlags: 0
        ) { [self] in
            ContentRegion { [self] bodyAvail in
                let paneWidth = max(400, bodyAvail.x - 2)
                Dummy(size: ImVec2(0, 2))
                switch pane {
                case .appleTalk:
                    renderAppleTalkBody(width: paneWidth)
                case .finder:
                    if appState.mountUIPlatform == .linux {
                        renderLinuxFuseBody(width: paneWidth)
                    } else if appState.mountUIPlatform == .web {
                        renderWebVolumesBody(width: paneWidth)
                    } else {
                        renderFinderBody(width: paneWidth)
                    }
                case .appleShare:
                    renderAppleShareBody(width: paneWidth)
                case .printing:
                    renderPrintingBody(width: paneWidth)
                case .macIP:
                    renderMacIPBody(width: paneWidth)
                case .time:
                    renderTimeBody(width: paneWidth)
                case .proxy:
                    renderProxyBody(width: paneWidth)
                case .netBoot:
                    renderNetBootBody(width: paneWidth)
                case .dialIn:
                    renderARAPBody(width: paneWidth)
                case .p2p:
                    renderP2PBody(width: paneWidth)
                case .router:
                    renderRouterBody(width: paneWidth)
                case .appearance:
                    renderAppearanceBody(width: paneWidth)
                case .mcp:
                    renderMCPBody(width: paneWidth)
                case .backups:
                    renderBackupsBody(width: paneWidth)
                case .remoteManagement:
                    renderRemoteManagementBody(width: paneWidth)
                }
            }
        }
        .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), ImVec4(0, 0, 0, 0))
    }

    @UIBuilder private func renderHeaderForPane(_ pane: SettingsPane, width: Float) -> Void {
        switch pane {
        case .appleTalk:
            renderAppleTalkHeader(width: width)
        case .finder:
            if appState.mountUIPlatform == .linux {
                renderLinuxFuseHeader(width: width)
            } else if appState.mountUIPlatform == .web {
                renderWebVolumesHeader(width: width)
            } else {
                renderFinderHeader(width: width)
            }
        case .appleShare:
            renderAppleShareHeader(width: width)
        case .printing:
            renderPrintingHeader(width: width)
        case .macIP:
            renderMacIPHeader(width: width)
        case .time:
            renderTimeHeader(width: width)
        case .proxy:
            renderProxyHeader(width: width)
        case .netBoot:
            renderNetBootHeader(width: width)
        case .dialIn:
            renderARAPHeader(width: width)
        case .p2p:
            renderP2PHeader(width: width)
        case .router:
            renderRouterHeader(width: width)
        case .appearance:
            renderAppearanceHeader(width: width)
        case .mcp:
            renderMCPHeader(width: width)
        case .backups:
            renderBackupsHeader(width: width)
        case .remoteManagement:
            renderRemoteManagementHeader(width: width)
        }
    }

    // MARK: - Consistent Pinned Pane Header & Error Helpers

    /// Renders the unified top header for every Settings pane via `ServiceHeaderBar`.
    @UIBuilder func renderPaneHeader(
        id: String,
        icon: ImTextureID,
        title: String,
        subtitle: String,
        width: Float,
        monitor: SettingsMonitorAction? = nil,
        serviceControl: SettingsServiceControl? = nil
    ) -> Void {
        ServiceHeaderBar(
            id: id,
            icon: icon,
            title: title,
            subtitle: subtitle,
            width: width,
            rightInset: 2,
            secondaryAction: monitor,
            serviceControl: serviceControl
        )
    }

    /// Anchors a `ClassicSoftwareLinks` footer consistently at the very bottom of any Settings pane or tab.
    @UIBuilder func renderBottomSoftwareLinks(
        prefix: String,
        links: [ExternalLinkItem],
        conjunction: String? = nil,
        suffix: String? = nil
    ) -> Void {
        let itemGap = UI.itemSpacing.y
        let linkRowH = ceil(UI.calcTextSize("Ag", font: AppFonts.geneva).y) + 1
        let pad = UI.contentRegionAvail.y - linkRowH
        if pad > itemGap * 2 {
            Dummy(size: ImVec2(0, (pad - itemGap).rounded(.down)))
        } else {
            Spacing()
        }
        ClassicSoftwareLinks(prefix: prefix, links: links, conjunction: conjunction, suffix: suffix)
    }

    /// Consistent wrapped error text footer for any Settings pane.
    @UIBuilder func renderPaneError(_ message: String) -> Void {
        if !message.isEmpty {
            Spacing()
            Text(message)
                .wrapped()
                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), UI.platinumErrorTextColor)
        }
    }
}
