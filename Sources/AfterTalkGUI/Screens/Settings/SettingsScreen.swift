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

/// Companion monitor / activity window button placed consistently in the pane header.
typealias SettingsMonitorAction = ServiceHeaderAction

/// Primary Start / Stop / Cancel service button placed consistently at the top-right of service panes.
typealias SettingsServiceControl = ServiceHeaderControl

/// The Settings window: a list of pages and the selected page.
@MainActor
struct SettingsScreen: Screen {
    let appState: AppState

    var fskit: FSKitMountService { appState.fskitService }
    var sharing: FileSharingService { appState.fileSharingService }
    var printing: PrintSharingService { appState.printSharingService }
    var macip: MacIPGatewayService { appState.macIPGatewayService }
    var timeServer: TimeServerService { appState.timeServerService }
    var chat: ChatRoomService { appState.chatRoomService }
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

    private enum NavRow {
        case sectionHeader(String)
        case pane(SettingsPane)
    }

    private static let generalPanes: [SettingsPane] = [
        .appearance,
        .finder,
        .appleTalk,
    ]

    private func buildNavRows() -> [NavRow] {
        let sortedGeneral = Self.generalPanes.sorted {
            navTitle(for: $0).localizedCaseInsensitiveCompare(navTitle(for: $1)) == .orderedAscending
        }
        let sortedServices = appState.settingsServices.map(\.settingsPane).sorted {
            navTitle(for: $0).localizedCaseInsensitiveCompare(navTitle(for: $1)) == .orderedAscending
        }
        return [.sectionHeader("General")] + sortedGeneral.map(NavRow.pane)
            + [.sectionHeader("Services")] + sortedServices.map(NavRow.pane)
    }

    private var activePane: SettingsPane {
        let pane = appState.selectedSettingsPane
        return Self.generalPanes.contains(pane) || appState.service(for: pane) != nil ? pane : .appleTalk
    }

    @UIBuilder var body: Void {
        Window(appState.windowTitle("Settings", windowID: AfterTalkWindowID.settings),
               style: .fixed,
               open: appState.$showSettings,
               size: ImVec2(panelWidth, panelHeight),
               sizeCondition: .always) { [self] in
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
                appState.selectSettingsPane(pane)
            }
        )

        ListWell(
            "##settings_nav_list",
            size: ImVec2(width, height)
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
    }

    @UIBuilder private func renderNavPaneRow(pane: SettingsPane, isSelected: Bool) -> Void {
        let origin = UI.cursorScreenPos
        let availW = UI.contentRegionAvail.x
        let iconTex = navIcon16(for: pane)
        let title = navTitle(for: pane)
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
        let badgeCount = appState.service(for: pane)?.pendingCount ?? 0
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

        if let dot = serviceDot(for: pane) {
            DrawList(.window) { dl in
                StatusDot.draw(
                    dl: dl,
                    x: origin.x + availW - 9 - 3,
                    y: origin.y + (navRowHeight - StatusDot.diameter) * 0.5,
                    state: dot
                )
            }
        }

        // Reserve row height
        Dummy(size: ImVec2(max(1, availW), navRowHeight))
    }

    private func navTitle(for pane: SettingsPane) -> String {
        switch pane {
        case .appleTalk: "Network"
        case .finder: appState.mountLabels.settingsTabTitle
        case .appearance: "Application"
        default: appState.service(for: pane)?.settingsTitle ?? ""
        }
    }

    private func navIcon16(for pane: SettingsPane) -> ImTextureID {
        let icons = SystemIconTextures.shared
        switch pane {
        case .appleTalk: return icons.appleTalk16
        case .finder: return appState.mountUIPlatform == .macOS ? icons.finder16 : icons.volume16
        case .appearance: return icons.controls16
        default: return icons[keyPath: appState.service(for: pane)?.settingsIcon ?? \.controls16]
        }
    }

    private func serviceDot(for pane: SettingsPane) -> StatusDot.State? {
        if pane == .appleTalk { return hasNetworkPaneError() ? .error : nil }
        return appState.service(for: pane)?.settingsStatus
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
            guard activeBrowseInterfaces.contains(status.interface) else { continue }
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
                case .appearance:
                    renderAppearanceBody(width: paneWidth)
                default:
                    if let service = appState.service(for: pane) {
                        service.settingsBody(in: self, width: paneWidth)
                    }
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
        case .appearance:
            renderAppearanceHeader(width: width)
        default:
            if let service = appState.service(for: pane) {
                service.settingsHeader(in: self, width: width)
            }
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

    /// Renders an optional pane error and/or bottom software links inside a `BottomDockedLayout`
    /// footer without introducing duplicate leading spacing.
    @UIBuilder func renderPaneFooter(
        error: String = "",
        linksPrefix: String? = nil,
        links: [ExternalLinkItem] = [],
        conjunction: String? = nil,
        suffix: String? = nil
    ) -> Void {
        let hasError = !error.isEmpty
        let hasLinks = linksPrefix != nil && !links.isEmpty
        if hasError {
            ErrorText(error)
        }
        if hasError && hasLinks {
            Spacing()
        }
        if let linksPrefix, !links.isEmpty {
            ClassicSoftwareLinks(
                prefix: linksPrefix,
                links: links,
                conjunction: conjunction,
                suffix: suffix
            )
        }
    }

    /// Consistent wrapped error text footer for any Settings pane.
    @UIBuilder func renderPaneError(_ message: String) -> Void {
        if !message.isEmpty {
            Spacing()
            ErrorText(message)
        }
    }
}
