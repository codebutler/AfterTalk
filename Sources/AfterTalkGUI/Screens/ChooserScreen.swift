// ChooserScreen.swift
// AfterTalkGUI
//
// Authentic Classic Mac OS 9 Platinum Chooser — resizable split dialog:
// - Left column: classic Mac OS 9 Chooser 2-column icon well (AppleShare, Printers,
//   Remote Control); splits to show "AppleTalk Zones:" only when 2+ zones exist
//   (matching authentic Classic Mac OS Chooser behavior).
// - Right column:
//   - AppleShare: unified file server list ("On Network" + "Saved Servers"), keyboard
//     Up/Down navigation, Enter/double-click connect.
//   - Printers: AppleTalk printer list (LaserWriter, ImageWriter II/LQ, HP DeskWriter,
//     Color StyleWriter) with live PAP status & Print File...
//   - Remote Control: unified multi-interface host list merging ANA / ARD ("MLS 2.0"
//     across all Settings-selected interfaces + IPv4 UDP 3283) and Program Linking
//     ("PPCToolBox" + eppc:// TCP 3031) with Observe, Control, Program Linking, Add IP,
//     Info, Message, Lock/Unlock, and Admin actions.
// - Responsive footer button bar pinned cleanly above the Platinum WDEF grow box
//   (which ImGui's Platinum WDEF already reserves in `contentRegionAvail.y`).

import Foundation
import SwiftImGui
import CImGui
import AfterTalkClient
import AFPProtocol
import AppleTalkCore
import AppleNetworkAssistant

@MainActor
struct ChooserBodyView: Screen {
    let state: AppState

    private static let anaSoftwareLinks: [ExternalLinkItem] = [
        ExternalLinkItem(
            label: "Apple Network Assistant 4.0.3",
            url: "https://macintoshgarden.org/apps/apple-network-assistant-403"
        ),
        ExternalLinkItem(
            label: "Apple Remote Desktop 1.2",
            url: "https://macintoshgarden.org/apps/apple-remote-desktop-12"
        ),
    ]

    private var ana: ANAService { state.anaService }
    private var tb: TimbuktuService { state.timbuktuService }

    // Left column fits the 2-column classic Chooser icon grid even with a vertical scrollbar.
    private let leftWidth: Float = 192
    private let columnGutter: Float = 12

    private let nonScrollingChildFlags = ImGuiWindowFlags(
        ImGuiWindowFlags_NoScrollbar.rawValue |
        ImGuiWindowFlags_NoScrollWithMouse.rawValue
    )

    private func useHelper(for machine: ANALabMachine?) -> Bool {
        guard let iface = machine?.endpoint.interface, !iface.isEmpty, iface != "udp" else {
            return false
        }
        return state.shouldUseHelper(forInterface: iface)
    }

    private var isAnyANAModalOpen: Bool {
        ana.showConnectIPModal || ana.showPasswordModal || ana.showSendMessageModal
            || ana.showLockModal || ana.showInventoryModal || ana.showLaunchAppModal
            || ana.showPowerConfirmModal
    }

    @UIBuilder var body: Void {
        let rows = state.chooserRows
        let service = state.selectedChooserService

        KeyboardShortcut(ImGuiKey(ImGuiKey_Enter.rawValue), suppressWhenControlFocused: true) { [self] in
            handlePrimaryEnterAction(service: service, rows: rows)
        }
        KeyboardShortcut(ImGuiKey(ImGuiKey_KeypadEnter.rawValue), suppressWhenControlFocused: true) { [self] in
            handlePrimaryEnterAction(service: service, rows: rows)
        }
        KeyboardShortcut(ImGuiKey(ImGuiKey_UpArrow.rawValue), suppressWhenControlFocused: true) { [self] in
            switch service {
            case .appleShare:
                moveSelection(in: rows, delta: -1)
            case .printers:
                movePrinterSelection(delta: -1)
            case .remoteControl:
                moveRemoteControlSelection(delta: -1)
            }
        }
        KeyboardShortcut(ImGuiKey(ImGuiKey_DownArrow.rawValue), suppressWhenControlFocused: true) { [self] in
            switch service {
            case .appleShare:
                moveSelection(in: rows, delta: 1)
            case .printers:
                movePrinterSelection(delta: 1)
            case .remoteControl:
                moveRemoteControlSelection(delta: 1)
            }
        }
        KeyboardShortcut(ImGuiKey(ImGuiKey_Home.rawValue), suppressWhenControlFocused: true) { [self] in
            moveSelectionToEdge(service: service, rows: rows, toStart: true)
        }
        KeyboardShortcut(ImGuiKey(ImGuiKey_End.rawValue), suppressWhenControlFocused: true) { [self] in
            moveSelectionToEdge(service: service, rows: rows, toStart: false)
        }
        handleChooserTypeAheadIfFocused(service: service, rows: rows)

        // Responsive Platinum two-column split layout pinned above footer + WDEF grow box.
        // Note: `avail.y` already excludes the 15pt Platinum grow gutter via `DecoOuterSizeY2`.
        ContentRegion { [self] avail in
            let itemGap = UI.itemSpacing.y
            // Exact height below ContentRegion: ItemSpacing.y + Spacing() + Separator(1 + ItemSpacing.y) + Spacing() + DialogButtonBar(frameHeight) + 1pt default-ring margin
            let footerReserve = (itemGap * 4 + 1 + UI.frameHeight + 1).rounded(.up)
            let bodyHeight = max(180, avail.y - footerReserve)
            let rightWidth = max(320, avail.x - leftWidth - columnGutter)

            Group {
                renderLeftColumn(bodyHeight: bodyHeight)
            }

            SameLine(spacing: columnGutter)

            Group {
                renderRightColumn(rows: rows, width: rightWidth, bodyHeight: bodyHeight)
            }
        }

        Spacing()
        Separator()
        Spacing()

        renderFooter(rows: rows)

        // Network Assistant & Timbuktu actions popup menu & Classic Mac OS 9 modals
        renderANAActionsPopup()
        ANAActionModals(appState: state)
        TimbuktuActionModals(appState: state)
    }

    // MARK: - Left Column (Classic Chooser Icon Well + Optional AppleTalk Zones List)

    @UIBuilder private func renderLeftColumn(bodyHeight: Float) -> Void {
        let zones = state.nbpBrowser.availableZones
        if zones.count <= 1 {
            // Authentic Classic Mac OS Chooser: hide AppleTalk Zones list when 0 or 1 zone exists
            // and give the full left-column height to the device icon well.
            renderIconWellBox(height: bodyHeight)
        } else {
            // Routed AppleTalk internet with 2+ zones: authentic Mac OS 9 split left column.
            // Exact inter-box chrome: ItemSpacing.y + Spacing() + "AppleTalk Zones:" + ItemSpacing.y
            let itemGap = UI.itemSpacing.y
            let zoneHeaderReserve = (itemGap * 2 + ceil(UI.calcTextSize("Ag").y) + itemGap).rounded(.up)
            let minZonesH: Float = 96
            let maxIconWellH: Float = 176
            let iconWellH = max(92, min(maxIconWellH, bodyHeight - zoneHeaderReserve - minZonesH))
            let zonesH = max(72, bodyHeight - zoneHeaderReserve - iconWellH)

            renderIconWellBox(height: iconWellH)
            Spacing()
            Text("AppleTalk Zones:")
            renderZonesList(zones: zones, height: zonesH)
        }
    }

    @UIBuilder private func renderIconWellBox(height: Float) -> Void {
        Child(
            "##chooser_service_well",
            size: ImVec2(leftWidth, height),
            childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)
        ) { [self] in
            // Classic 2-column Mac OS 9 Chooser icon grid (scrollable if needed when zones are shown)
            ContentRegion { [self] wellAvail in
                let tileW: Float = 80
                let tileH: Float = 72
                let tileGap: Float = 6
                let rowGap: Float = 4
                let gridW = tileW * 2 + tileGap
                let startX = max(4, ((wellAvail.x - gridW) * 0.5).rounded(.down))
                let startY: Float = 8

                // Row 0: AppleShare | Printers
                SetCursorPos(ImVec2(startX, startY))
                renderServiceTile(
                    id: "tile_appleshare",
                    lines: ["AppleShare"],
                    icon: SystemIconTextures.shared.appleShare32,
                    selected: state.selectedChooserService == .appleShare,
                    width: tileW,
                    height: tileH
                ) {
                    state.selectChooserService(.appleShare)
                }

                SetCursorPos(ImVec2(startX + tileW + tileGap, startY))
                renderServiceTile(
                    id: "tile_printers",
                    lines: ["Printers"],
                    icon: SystemIconTextures.shared.laserWriter32,
                    selected: state.selectedChooserService == .printers,
                    width: tileW,
                    height: tileH
                ) {
                    state.selectChooserService(.printers)
                }

                // Row 1: Remote Control
                SetCursorPos(ImVec2(startX, startY + tileH + rowGap))
                renderServiceTile(
                    id: "tile_remote_control",
                    lines: ["Remote", "Control"],
                    icon: SystemIconTextures.shared.remoteControl32,
                    selected: state.selectedChooserService == .remoteControl,
                    width: tileW,
                    height: tileH
                ) {
                    state.selectChooserService(.remoteControl)
                }

                // Ensure scroll content height encompasses the bottom margin cleanly
                SetCursorPos(ImVec2(0, startY + (tileH + rowGap) * 2))
                Dummy(size: ImVec2(1, 2))
            }
        }
        .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
    }

    @UIBuilder private func renderZonesList(zones: [String], height: Float) -> Void {
        let currentZone = state.nbpBrowser.selectedZone
        let currentIndex = Int32(
            zones.firstIndex(where: { $0.caseInsensitiveCompare(currentZone) == .orderedSame }) ?? 0
        )
        let zoneSelection = Binding<Int32>(
            get: { currentIndex },
            set: { newIdx in
                let i = Int(newIdx)
                if i >= 0 && i < zones.count {
                    state.selectAppleTalkZone(zones[i])
                }
            }
        )

        Child(
            "##chooser_zones",
            size: ImVec2(leftWidth, height),
            childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)
        ) {
            SelectableList(count: zones.count, selection: zoneSelection) { i in
                Text(zones[i])
            }
            .typeAheadLabels { i in zones[i] }
        }
        .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
    }

    @UIBuilder private func renderServiceTile(
        id: String,
        lines: [String],
        icon: ImTextureID,
        selected: Bool,
        width: Float,
        height: Float,
        onSelect: @escaping () -> Void
    ) -> Void {
        let winActive = UI.isWindowActive
        let iconTint = UI.platinumSelectedIconTintColor(selected: selected, active: winActive)

        TapArea(id, size: ImVec2(width, height)) { [self] in
            let origin = UI.cursorPos
            let iconX = origin.x + (width - 32) * 0.5
            let iconY = origin.y + 4
            SetCursorPos(ImVec2(iconX, iconY))
            Image(textureID: icon, size: ImVec2(32, 32), tintColor: iconTint)

            // Classic Mac OS 9 Chooser icon caption (readable Geneva) with inverted highlight when selected
            WithFont(AppFonts.genevaMedium ?? AppFonts.genevaList) {
                let lineStep: Float = 15
                ForEachIndex(0..<lines.count) { lineIdx in
                    let lineText = lines[lineIdx]
                    let textSz = UI.calcTextSize(lineText)
                    let labelX = origin.x + max(2, (width - textSz.x) * 0.5)
                    let labelY = origin.y + 39 + Float(lineIdx) * lineStep
                    if selected {
                        let pillMin = ImVec2(labelX - 3, labelY - 1)
                        let pillW = textSz.x + 6
                        let pillH = textSz.y + 2
                        SetCursorPos(pillMin)
                        Child("##pill_\(id)_\(lineIdx)", size: ImVec2(pillW, pillH),
                              childFlags: 0, windowFlags: nonScrollingChildFlags) {
                            SetCursorPos(ImVec2(3, 1))
                            Text(lineText)
                                .styleColor(
                                    ImGuiCol(ImGuiCol_Text.rawValue),
                                    UI.platinumRowTextColor(selected: true)
                                )
                        }
                        .styleColor(
                            ImGuiCol(ImGuiCol_ChildBg.rawValue),
                            winActive ? UI.platinumHighlightColor : UI.platinumInactiveSelectionBgColor
                        )
                    } else {
                        SetCursorPos(ImVec2(labelX, labelY))
                        Text(lineText)
                    }
                }
            }
        }
        .onTap { onSelect() }
    }

    // MARK: - Right Column (Service List + Status / Classic Software Links)

    @UIBuilder private func renderRightColumn(rows: [ChooserServerRow], width: Float, bodyHeight: Float) -> Void {
        // Exact vertical chrome inside right column so the gap above and below the
        // single-line status / Classic Mac software footer are strictly equal (2 * ItemSpacing.y = 8pt):
        // header ("Select a ...") + ItemSpacing.y + list + ItemSpacing.y + Spacing() + statusRowH == bodyHeight
        let itemGap = UI.itemSpacing.y
        let headerRowH = ceil(UI.calcTextSize("Ag").y) + itemGap
        let statusRowH = ceil(UI.calcTextSize("Ag", font: AppFonts.geneva).y) + 1
        let gapAboveStatus = itemGap * 2
        let listHeight = max(100, bodyHeight - headerRowH - gapAboveStatus - statusRowH)

        switch state.selectedChooserService {
        case .appleShare:
            Text("Select a file server:")
            renderAppleShareList(rows: rows, width: width, height: listHeight)
        case .printers:
            Text("Select a printer:")
            renderPrintersList(width: width, height: listHeight)
        case .remoteControl:
            Text("Select a computer:")
            renderRemoteControlList(width: width, height: listHeight)
        }

        Spacing()

        // Reserved single-line status / Classic Mac software links area sized tightly to Geneva text
        // so top spacing (below the list) and bottom spacing (above the footer separator) match cleanly.
        Child(
            "##chooser_status",
            size: ImVec2(width, statusRowH),
            childFlags: 0,
            windowFlags: nonScrollingChildFlags
        ) { [self] in
            switch state.selectedChooserService {
            case .appleShare:
                Caption(statusLineText(rows: rows))
            case .printers:
                Caption(printerStatusLineText())
            case .remoteControl:
                if !ana.errorMessage.isEmpty {
                    GenevaScope {
                        Text(ana.errorMessage)
                            .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), UI.platinumErrorTextColor)
                    }
                } else {
                    ClassicSoftwareLinks(
                        prefix: "Classic Mac software:",
                        links: Self.anaSoftwareLinks
                    )
                }
            }
        }
    }

    // MARK: - AppleShare Server List

    @UIBuilder private func renderAppleShareList(rows: [ChooserServerRow], width: Float, height: Float) -> Void {
        let selectionBinding = Binding<Int32>(
            get: { state.selectedChooserIndex },
            set: { newValue in
                state.selectedChooserIndex = newValue
                state.syncChooserSelectionIDFromIndex()
            }
        )

        // Compute name collisions across live rows so transport/interface suffixes appear only when needed
        let collision = LiveNameCollisionInfo(rows: rows)

        Child(
            "##chooser_servers",
            size: ImVec2(width, height),
            childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)
        ) { [self] in
            if rows.isEmpty {
                if state.isDiscovering || state.isBonjourDiscovering || state.isSLPDiscovering {
                    if state.appleTalkBrowsingMode == 0 {
                        TextDisabled("Looking for TCP/IP file servers...")
                        TextDisabled("AppleTalk is inactive.")
                    } else {
                        TextDisabled("Looking for file servers...")
                    }
                } else if state.appleTalkBrowsingMode == 0 {
                    TextDisabled("AppleTalk is inactive.")
                    TextDisabled("Click Server Address... to connect directly.")
                } else {
                    TextDisabled("No file servers have been found.")
                    TextDisabled("Click Server Address... to connect directly.")
                }
            } else {
                // Authentic Mac OS 9 Chooser LDEF 0: Charcoal system font for server rows,
                // crisp Geneva 13px for beveled Platinum CDEF 21 section header bars.
                SelectableList(count: rows.count, selection: selectionBinding) { [self] i in
                    renderServerRow(rows[i], collision: collision)
                }
                .rowSectionHeader { i in
                    if case .sectionHeader(let title) = rows[i] { return title }
                    return nil
                }
                .sectionHeaderFont(AppFonts.genevaList)
                .rowDisabled { i in
                    !rows[i].isSelectable
                }
                .typeAheadLabels { i in
                    chooserRowSearchLabel(rows[i])
                }
                .onDoubleClick { [self] i in
                    guard i >= 0, i < rows.count, rows[i].isSelectable else { return }
                    state.selectedChooserIndex = Int32(i)
                    state.syncChooserSelectionIDFromIndex()
                    handleConnectServer(rows: rows)
                }
                .rowContextMenu { [self] i in
                    if i >= 0 && i < rows.count {
                        switch rows[i] {
                        case .saved(let saved):
                            MenuItem("Connect...") {
                                state.connectSavedServer(saved)
                            }
                            Separator()
                            MenuItem("Forget Server") {
                                forgetSavedServer(saved)
                            }
                        case .discovered(let srv) where !srv.isUnavailable:
                            MenuItem("Connect...") {
                                state.selectedChooserIndex = Int32(i)
                                state.syncChooserSelectionIDFromIndex()
                                handleConnectServer(rows: rows)
                            }
                        case .bonjour(let srv) where srv.hasCompatibleUAM:
                            MenuItem("Connect...") {
                                state.connectBonjourServer(srv)
                            }
                        case .slp(let srv) where srv.hasCompatibleUAM:
                            MenuItem("Connect...") {
                                state.connectSLPServer(srv)
                            }
                        default:
                            Dummy(size: ImVec2(0, 0))
                        }
                    }
                }
            }
        }
        .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
    }

    private struct LiveNameCollisionInfo {
        let totalByName: [String: Int]
        let hasBonjourByName: Set<String>
        let hasNBPByName: Set<String>
        let nbpCountByName: [String: Int]

        init(rows: [ChooserServerRow]) {
            var total: [String: Int] = [:]
            var hasBonjour = Set<String>()
            var hasNBP = Set<String>()
            var nbpCounts: [String: Int] = [:]

            for row in rows {
                switch row {
                case .bonjour(let srv):
                    let key = srv.displayName.lowercased()
                    total[key, default: 0] += 1
                    hasBonjour.insert(key)
                case .slp(let srv):
                    let key = srv.displayName.lowercased()
                    total[key, default: 0] += 1
                    hasBonjour.insert(key)
                case .discovered(let srv):
                    let key = srv.displayName.lowercased()
                    total[key, default: 0] += 1
                    hasNBP.insert(key)
                    nbpCounts[key, default: 0] += 1
                case .sectionHeader, .saved:
                    break
                }
            }

            self.totalByName = total
            self.hasBonjourByName = hasBonjour
            self.hasNBPByName = hasNBP
            self.nbpCountByName = nbpCounts
        }
    }

    @UIBuilder private func renderServerRow(_ row: ChooserServerRow, collision: LiveNameCollisionInfo) -> Void {
        switch row {
        case .discovered(let srv):
            Image(textureID: SystemIconTextures.shared.appleShare16, size: ImVec2(16, 16))
            SameLine(spacing: 6)
            let key = srv.displayName.lowercased()
            var label = srv.displayName
            if (collision.totalByName[key] ?? 0) > 1 {
                let friendlyIface = NetworkInterfaceDisplay.shortLabel(for: srv.interface)
                if collision.hasBonjourByName.contains(key) {
                    if (collision.nbpCountByName[key] ?? 0) > 1 && !srv.interface.isEmpty {
                        label += " (AppleTalk, \(friendlyIface))"
                    } else {
                        label += " (AppleTalk)"
                    }
                } else if !srv.interface.isEmpty {
                    label += " (\(friendlyIface))"
                }
            }
            Text(label)
        case .bonjour(let srv):
            Image(textureID: SystemIconTextures.shared.appleShare16, size: ImVec2(16, 16))
            SameLine(spacing: 6)
            let key = srv.displayName.lowercased()
            var label = srv.displayName
            if (collision.totalByName[key] ?? 0) > 1 {
                if collision.hasNBPByName.contains(key) {
                    label += " (TCP/IP)"
                } else if let host = srv.resolvedHost, !host.isEmpty {
                    label += " (\(host))"
                } else {
                    label += " (TCP/IP)"
                }
            }
            if !srv.hasCompatibleUAM {
                Text(label).tooltip(srv.incompatibilityTooltip)
            } else {
                Text(label)
            }
        case .slp(let srv):
            Image(textureID: SystemIconTextures.shared.appleShare16, size: ImVec2(16, 16))
            SameLine(spacing: 6)
            let key = srv.displayName.lowercased()
            var label = srv.displayName
            if (collision.totalByName[key] ?? 0) > 1 {
                if collision.hasNBPByName.contains(key) {
                    label += " (TCP/IP)"
                } else {
                    label += " (\(srv.host))"
                }
            }
            if !srv.hasCompatibleUAM {
                Text(label).tooltip(srv.incompatibilityTooltip)
            } else {
                Text(label)
            }
        case .saved(let saved):
            Image(textureID: SystemIconTextures.shared.appleShare16, size: ImVec2(16, 16))
            SameLine(spacing: 6)
            Text(PlatinumForm.formatSavedServer(saved))
        case .sectionHeader:
            Dummy(size: ImVec2(0, 0))
        }
    }

    // MARK: - Printers List

    @UIBuilder private func renderPrintersList(width: Float, height: Float) -> Void {
        let printers = state.discoveredPrinters
        let selectionBinding = Binding<Int32>(
            get: { state.selectedPrinterIndex },
            set: { newValue in
                state.selectPrinter(at: newValue)
            }
        )

        var countsByName: [String: Int] = [:]
        for p in printers {
            countsByName[p.displayName.lowercased(), default: 0] += 1
        }

        Child(
            "##chooser_printers",
            size: ImVec2(width, height),
            childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)
        ) { [self] in
            if printers.isEmpty {
                if state.appleTalkBrowsingMode == 0 {
                    TextDisabled("AppleTalk is inactive.")
                    TextDisabled("Turn AppleTalk Active to browse printers.")
                } else if state.isDiscovering {
                    TextDisabled("Looking for printers...")
                } else {
                    TextDisabled("No printers have been found.")
                }
            } else {
                SelectableList(count: printers.count, selection: selectionBinding) { i in
                    let printer = printers[i]
                    Image(
                        textureID: SystemIconTextures.shared.printerIcon(forNBPType: printer.type, large: false),
                        size: ImVec2(16, 16)
                    )
                    SameLine(spacing: 6)
                    let key = printer.displayName.lowercased()
                    var label = printer.displayName
                    if printer.type.caseInsensitiveCompare("LaserWriter") != .orderedSame {
                        label += " (\(AppleTalkDeviceNode.friendlyTypeName(printer.type)))"
                    }
                    if (countsByName[key] ?? 0) > 1 && !printer.interface.isEmpty {
                        label += " (\(NetworkInterfaceDisplay.shortLabel(for: printer.interface)))"
                    }
                    Text(label)
                }
                .typeAheadLabels { i in printers[i].displayName }
                .onDoubleClick { [self] i in
                    guard i >= 0, i < printers.count else { return }
                    state.selectPrinter(at: Int32(i))
                    if !state.isSendingPrintJob {
                        state.printFileToSelectedPrinter()
                    }
                }
                .rowContextMenu { [self] i in
                    if i >= 0 && i < printers.count {
                        let p = printers[i]
                        MenuItem("Print File...") {
                            state.selectPrinter(at: Int32(i))
                            state.printFileToSelectedPrinter()
                        }
                        if p.type.caseInsensitiveCompare("LaserWriter") == .orderedSame {
                            MenuItem("LaserWriter Utility...") {
                                state.selectPrinter(at: Int32(i))
                                state.openLaserWriterUtilityWindow(for: p)
                            }
                        }
                        MenuItem("Refresh Status") {
                            state.selectPrinter(at: Int32(i))
                            state.refreshSelectedPrinterStatus()
                        }
                    }
                }
            }
        }
        .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
    }

    // MARK: - Unified Remote Control Computer List (ANA/ARD + Program Linking)

    @UIBuilder private func renderRemoteControlList(width: Float, height: Float) -> Void {
        let hosts = state.remoteControlHosts
        let selectedHost = state.selectedRemoteControlHost

        if hosts.isEmpty {
            Child(
                "##chooser_rc_empty",
                size: ImVec2(width, height),
                childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)
            ) { [self] in
                if state.isDiscoveringRemoteControl {
                    if state.appleTalkBrowsingMode == 0 {
                        TextDisabled("Looking for IPv4 UDP 3283 computers...")
                        TextDisabled("AppleTalk is inactive.")
                    } else {
                        TextDisabled("Looking for Remote Control computers...")
                    }
                } else if state.appleTalkBrowsingMode == 0 {
                    TextDisabled("AppleTalk is inactive.")
                    TextDisabled("Click Add IP... to add an ANA/ARD or Program Linking host.")
                } else {
                    TextDisabled("No Remote Control computers have been found.")
                    TextDisabled("Click Refresh to scan or Add IP... to connect directly.")
                }
            }
            .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
        } else {
            var countsByName: [String: Int] = [:]
            for h in hosts {
                countsByName[h.name.lowercased(), default: 0] += 1
            }

            ListFontScope { [self] in
                Table(
                    "##chooser_rc_table",
                    columns: 3,
                    flags: PlatinumForm.tableFlags,
                    outerSize: ImVec2(width, height)
                ) { [self] in
                    TableSetupColumn("Computer", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.43)
                    TableSetupColumn("Address", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 78)
                    TableSetupColumn("Status", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.57)
                    TableSetupScrollFreeze(cols: 0, rows: 1)
                    TableHeadersRow()

                    ForEachIndex(0..<hosts.count) { [self] i in
                        let host = hosts[i]
                        let isSel = (selectedHost?.id == host.id)
                        let textCol = UI.platinumRowTextColor(selected: isSel)
                        let nameKey = host.name.lowercased()
                        let displayName: String = {
                            if (countsByName[nameKey] ?? 0) > 1 {
                                if host.isIPOnly {
                                    return "\(host.name) (IP)"
                                } else if !host.primaryInterface.isEmpty {
                                    let shortIface = NetworkInterfaceDisplay.shortLabel(for: host.primaryInterface)
                                    return "\(host.name) (\(shortIface))"
                                }
                            }
                            return host.name
                        }()

                        let detailTooltip = remoteControlTooltip(for: host)

                        TableNextRow()
                        if isSel {
                            TableSetBgColor(
                                target: ImGuiTableBgTarget(ImGuiTableBgTarget_RowBg0.rawValue),
                                color: UI.platinumRowHighlightU32()
                            )
                        }

                        TableNextColumn()
                        Image(textureID: SystemIconTextures.shared.monitor16, size: ImVec2(14, 14))
                        SameLine(spacing: 5)
                        Selectable(
                            "\(displayName)##chooser_rc_row_\(i)",
                            selected: .constant(isSel),
                            flags: ImGuiSelectableFlags(
                                ImGuiSelectableFlags_SpanAllColumns.rawValue |
                                ImGuiSelectableFlags_AllowOverlap.rawValue |
                                ImGuiSelectableFlags_AllowDoubleClick.rawValue
                            )
                        ) { [self] in
                            state.selectRemoteControlHost(host)
                        }
                        .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)
                        .onDoubleClicked { [self] in
                            state.selectRemoteControlHost(host)
                            handlePrimaryRemoteControlAction(for: host)
                        }
                        .contextMenu { [self] in
                            let _ = { state.selectRemoteControlHost(host) }()
                            renderRemoteControlContextMenuItems(for: host)
                        }

                        TableNextColumn()
                        Text(host.addressDisplayString)
                            .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)
                            .tooltip(detailTooltip)

                        TableNextColumn()
                        Text(host.capabilitiesSummary)
                            .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)
                            .tooltip(detailTooltip)
                    }
                }
                .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
                .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), UI.platinumTableRowBgColor)
                .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), UI.platinumTableRowAltBgColor)
            }
        }
    }

    private func remoteControlTooltip(for host: RemoteControlHost) -> String {
        var lines: [String] = [host.name]
        if let ana = host.anaEndpoint {
            let iface = ana.isUDP
                ? "IPv4 UDP 3283"
                : (ana.interface.isEmpty ? "AppleTalk" : NetworkInterfaceDisplay.shortLabel(for: ana.interface))
            let summary = ana.osAndModelSummary.isEmpty ? ana.productLabel : ana.osAndModelSummary
            let locked = ana.isScreenLocked ? " [Screen Locked]" : ""
            lines.append("ANA / ARD: \(summary) · \(ana.addressString) (\(iface))\(locked)")
        }
        if let tbEP = host.timbuktuEndpoint {
            let transport = tbEP.isIP
                ? "TCP/IP (UDP \(tbEP.port ?? 407))"
                : (tbEP.interface.isEmpty ? "AppleTalk ATP/ADSP" : NetworkInterfaceDisplay.shortLabel(for: tbEP.interface))
            lines.append("Timbuktu: \(tbEP.addressString) (\(transport)) · \(tbEP.statusText)")
        }
        if let ppc = host.programLinkingEndpoint {
            let transport = ppc.isEPPCTCP
                ? "TCP/IP eppc://"
                : (ppc.interface.isEmpty ? "AppleTalk ADSP" : NetworkInterfaceDisplay.shortLabel(for: ppc.interface))
            lines.append("Program Linking: \(ppc.addressString) (\(transport))")
        }
        if !host.zone.isEmpty && host.zone != "*" {
            lines.append("Zone: \(host.zone)")
        }
        return lines.joined(separator: "\n")
    }

    @UIBuilder private func renderRemoteControlContextMenuItems(for host: RemoteControlHost) -> Void {
        let machine = state.anaMachine(for: host)
        let tbEntry = state.timbuktuHost(for: host)
        if let machine {
            MenuItem("Observe...") { [self] in
                ana.openRemoteScreen(for: machine, controlMode: false, useHelper: useHelper(for: machine))
            }
            MenuItem("Control...") { [self] in
                ana.openRemoteScreen(for: machine, controlMode: true, useHelper: useHelper(for: machine))
            }
        } else if let tbEntry {
            MenuItem("Observe (Timbuktu)...") { [self] in
                tb.promptAndOpenRemoteScreen(for: tbEntry, controlMode: false)
            }
            MenuItem("Control (Timbuktu)...") { [self] in
                tb.promptAndOpenRemoteScreen(for: tbEntry, controlMode: true)
            }
            MenuItem("Send FlashNote...") { [self] in
                tb.flashNoteHostID = tbEntry.id
                tb.flashNoteDraft = ""
                tb.showFlashNoteModal = true
            }
        }
        if machine != nil, let tbEntry {
            Separator()
            MenuItem("Observe via Timbuktu...") { [self] in
                tb.promptAndOpenRemoteScreen(for: tbEntry, controlMode: false)
            }
            MenuItem("Control via Timbuktu...") { [self] in
                tb.promptAndOpenRemoteScreen(for: tbEntry, controlMode: true)
            }
            MenuItem("Send FlashNote...") { [self] in
                tb.flashNoteHostID = tbEntry.id
                tb.flashNoteDraft = ""
                tb.showFlashNoteModal = true
            }
        }
        if let ppcEP = host.programLinkingEndpoint {
            MenuItem("Program Linking...") { [self] in
                state.openProgramLinkingWindow(for: ppcEP)
            }
        }
        if let machine {
            Separator()
            renderANAAdminMenuItems(for: machine)
        }
    }

    @UIBuilder private func renderANAAdminMenuItems(for machine: ANALabMachine) -> Void {
        MenuItem("Share Screen...") { [self] in
            ana.openShareScreenDialog(for: machine)
        }
        Separator()
        MenuItem("Info...") { [self] in
            ana.requestInventory(for: machine, useHelper: useHelper(for: machine))
        }
        MenuItem("Message...") { [self] in
            ana.messageTitleDraft = "Message from Administrator"
            ana.messageBodyDraft = ""
            ana.showSendMessageModal = true
        }
        MenuItem("Announce / Talk...") { [self] in
            ana.audioController.open(for: machine)
        }
        MenuItem("Text Chat...") { [self] in
            ana.openTextChat(for: machine, useHelper: useHelper(for: machine))
        }
        MenuItem(machine.isScreenLocked ? "Unlock Screen" : "Lock Screen...") { [self] in
            if machine.isScreenLocked {
                ana.setScreenLocked(for: machine, locked: false, message: "", useHelper: useHelper(for: machine))
            } else {
                ana.lockMessageDraft = machine.curtainMessage.isEmpty
                    ? "Eyes on the front of the room."
                    : machine.curtainMessage
                ana.showLockModal = true
            }
        }
        Separator()
        MenuItem("Copy Items...") { [self] in
            ana.openCopyItemsModal(for: machine)
        }
        MenuItem("Open Application...") { [self] in
            ana.launchAppDraft = "SimpleText"
            ana.showLaunchAppModal = true
        }
        MenuItem("Quit Applications...") { [self] in
            ana.openQuitAppsModal(for: machine)
        }
        MenuItem("Empty Trash") { [self] in
            ana.emptyTrash(on: machine, useHelper: useHelper(for: machine))
        }
        MenuItem("Log Out User") { [self] in
            ana.logoutUser(on: machine, useHelper: useHelper(for: machine))
        }
        Separator()
        MenuItem("Sleep Computer...") { [self] in
            ana.pendingPowerAction = .sleep
            ana.showPowerConfirmModal = true
        }
        MenuItem("Restart Computer...") { [self] in
            ana.pendingPowerAction = .restart
            ana.showPowerConfirmModal = true
        }
        MenuItem("Shut Down Computer...") { [self] in
            ana.pendingPowerAction = .shutDown
            ana.showPowerConfirmModal = true
        }
    }

    @UIBuilder private func renderANAActionsPopup() -> Void {
        Popup("##chooser_ana_actions") { [self] in
            if let host = state.selectedRemoteControlHost {
                let machine = state.anaMachine(for: host)
                let tbEntry = state.timbuktuHost(for: host)
                if let tbEntry {
                    MenuItem("Send FlashNote...") { [self] in
                        tb.flashNoteHostID = tbEntry.id
                        tb.flashNoteDraft = ""
                        tb.showFlashNoteModal = true
                    }
                    if machine != nil || host.programLinkingEndpoint != nil {
                        Separator()
                    }
                }
                if let ppcEP = host.programLinkingEndpoint {
                    MenuItem("Program Linking...") { [self] in
                        state.openProgramLinkingWindow(for: ppcEP)
                    }
                    if machine != nil {
                        Separator()
                    }
                }
                if let machine {
                    renderANAAdminMenuItems(for: machine)
                }
            } else {
                TextDisabled("Select a computer first.")
            }
        }
    }

    // MARK: - Responsive Footer

    @UIBuilder private func renderFooter(rows: [ChooserServerRow]) -> Void {
        // Fixed bottom-left `Map | Chooser` toggle in the exact same position as `NetworkMapView`
        MainWindowViewModeToggle(state: state)
        SameLine(spacing: 10)

        switch state.selectedChooserService {
        case .appleShare:
            let enabled = canConnectServer(rows: rows)
            DialogButtonBar(
                trailing: [
                    DialogButton("Server Address...", minWidth: 132) { [self] in
                        state.openServerAddressModal()
                    },
                    DialogButton("OK", minWidth: 96, enabled: enabled, isDefault: enabled) { [self] in
                        handleConnectServer(rows: rows)
                    },
                ],
                spacing: 12
            )

        case .printers:
            let hasPrinter = (state.selectedPrinter != nil)
            let isLaserWriter = state.selectedPrinter?.type.caseInsensitiveCompare("LaserWriter") == .orderedSame
            let canRefresh = hasPrinter && !state.isQueryingPrinterStatus && !state.isSendingPrintJob
            let canPrint = hasPrinter && !state.isSendingPrintJob
            DialogButtonBar(
                trailing: [
                    DialogButton("Utility...", minWidth: 82, enabled: isLaserWriter) { [self] in
                        state.openLaserWriterUtilityWindow(for: state.selectedPrinter)
                    },
                    DialogButton("Refresh Status", minWidth: 112, enabled: canRefresh) { [self] in
                        state.refreshSelectedPrinterStatus()
                    },
                    DialogButton("Print File...", minWidth: 98, enabled: canPrint, isDefault: canPrint) { [self] in
                        state.printFileToSelectedPrinter()
                    },
                ],
                spacing: 8
            )

        case .remoteControl:
            let selected = state.selectedRemoteControlHost
            let selectedANA = state.anaMachine(for: selected)
            let selectedTB = state.timbuktuHost(for: selected)
            let hasScreenControl = (selectedANA != nil || selectedTB != nil)
            let hasActions = (selectedANA != nil || selectedTB != nil || selected?.programLinkingEndpoint != nil)
            let leadingButtons: [DialogButton] = [
                DialogButton("Add IP...", minWidth: 74) { [self] in
                    ana.connectIPProtocol = 0
                    ana.connectIPHostDraft = ""
                    ana.connectIPPortDraft = "3283"
                    ana.showConnectIPModal = true
                },
                DialogButton("Refresh", minWidth: 68, enabled: !state.isDiscoveringRemoteControl) { [self] in
                    state.refreshRemoteControlHosts()
                },
            ]

            if let selected, selected.isProgramLinkingOnly, let ppcEP = selected.programLinkingEndpoint {
                DialogButtonBar(
                    leading: leadingButtons,
                    trailing: [
                        DialogButton("Control...", minWidth: 74, enabled: false) {},
                        DialogButton("Observe...", minWidth: 78, enabled: false) {},
                        DialogButton("Program Linking...", minWidth: 128, enabled: true, isDefault: true) { [self] in
                            state.openProgramLinkingWindow(for: ppcEP)
                        },
                    ],
                    spacing: 6,
                    minGroupGap: 8
                )
            } else {
                DialogButtonBar(
                    leading: leadingButtons,
                    trailing: [
                        DialogButton("Actions...", minWidth: 78, enabled: hasActions) {
                            OpenPopup.now("##chooser_ana_actions")
                        },
                        DialogButton("Control...", minWidth: 76, enabled: hasScreenControl) { [self] in
                            if let m = selectedANA {
                                ana.openRemoteScreen(for: m, controlMode: true, useHelper: useHelper(for: m))
                            } else if let tbEntry = selectedTB {
                                tb.promptAndOpenRemoteScreen(for: tbEntry, controlMode: true)
                            }
                        },
                        DialogButton("Observe...", minWidth: 80, enabled: hasScreenControl, isDefault: hasScreenControl) { [self] in
                            if let m = selectedANA {
                                ana.openRemoteScreen(for: m, controlMode: false, useHelper: useHelper(for: m))
                            } else if let tbEntry = selectedTB {
                                tb.promptAndOpenRemoteScreen(for: tbEntry, controlMode: false)
                            }
                        },
                    ],
                    spacing: 6,
                    minGroupGap: 8
                )
            }
        }
    }

    // MARK: - Status Lines & Actions

    private var activeZoneNameForStatus: String? {
        guard state.nbpBrowser.availableZones.count > 1,
              state.nbpBrowser.selectedZone != "*" else {
            return nil
        }
        return state.nbpBrowser.selectedZone
    }

    private func statusLineText(rows: [ChooserServerRow]) -> String {
        let liveCount = rows.reduce(0) { acc, row in
            switch row {
            case .discovered, .bonjour, .slp: return acc + 1
            case .sectionHeader, .saved: return acc
            }
        }

        if state.appleTalkBrowsingMode == 0 {
            if liveCount > 0 {
                return "\(PlatinumForm.plural(liveCount, "file server")) on network. AppleTalk is inactive."
            }
            if state.isBonjourDiscovering || state.isSLPDiscovering {
                return "Looking for TCP/IP file servers. AppleTalk is inactive."
            }
            return "AppleTalk is inactive."
        }

        let activeZone = activeZoneNameForStatus

        if liveCount > 0 {
            if let zone = activeZone {
                return "\(PlatinumForm.plural(liveCount, "file server")) in \(zone)."
            }
            return "\(PlatinumForm.plural(liveCount, "file server")) on network."
        }
        if state.isDiscovering || state.isBonjourDiscovering || state.isSLPDiscovering {
            if let zone = activeZone {
                return "Looking for file servers in \(zone)..."
            }
            return "Looking for file servers..."
        }
        if let zone = activeZone {
            return "No file servers found in \(zone)."
        }
        return "No file servers found on the network."
    }

    private func printerStatusLineText() -> String {
        if state.isSendingPrintJob && !state.printJobStatusText.isEmpty {
            return state.printJobStatusText
        }
        if state.selectedPrinter != nil {
            if !state.selectedPrinterStatus.isEmpty {
                return state.selectedPrinterStatus
            }
            if state.isQueryingPrinterStatus {
                return "Checking printer status..."
            }
        }
        if state.appleTalkBrowsingMode == 0 {
            return "AppleTalk is inactive."
        }
        let count = state.discoveredPrinters.count
        let activeZone = activeZoneNameForStatus
        if count > 0 {
            if let zone = activeZone {
                return "\(PlatinumForm.plural(count, "printer")) in \(zone)."
            }
            return "\(PlatinumForm.plural(count, "printer")) on network."
        }
        if state.isDiscovering {
            if let zone = activeZone {
                return "Looking for printers in \(zone)..."
            }
            return "Looking for printers..."
        }
        if let zone = activeZone {
            return "No printers found in \(zone)."
        }
        return "No printers found on the network."
    }

    private func handlePrimaryEnterAction(service: ChooserServiceKind, rows: [ChooserServerRow]) {
        switch service {
        case .appleShare:
            if canConnectServer(rows: rows) {
                handleConnectServer(rows: rows)
            }
        case .printers:
            if state.selectedPrinter != nil && !state.isSendingPrintJob {
                state.printFileToSelectedPrinter()
            }
        case .remoteControl:
            guard !isAnyANAModalOpen, let host = state.selectedRemoteControlHost else { return }
            handlePrimaryRemoteControlAction(for: host)
        }
    }

    private func handlePrimaryRemoteControlAction(for host: RemoteControlHost) {
        if let machine = state.anaMachine(for: host) {
            ana.openRemoteScreen(for: machine, controlMode: false, useHelper: useHelper(for: machine))
        } else if let tbEntry = state.timbuktuHost(for: host) {
            tb.promptAndOpenRemoteScreen(for: tbEntry, controlMode: false)
        } else if let ppcEP = host.programLinkingEndpoint {
            state.openProgramLinkingWindow(for: ppcEP)
        }
    }

    private func moveRemoteControlSelection(delta: Int) {
        let hosts = state.remoteControlHosts
        guard !hosts.isEmpty else { return }
        if let currentID = state.selectedRemoteControlHost?.id,
           let idx = hosts.firstIndex(where: { $0.id == currentID }) {
            let next = max(0, min(hosts.count - 1, idx + delta))
            state.selectRemoteControlHost(hosts[next])
        } else {
            state.selectRemoteControlHost(delta > 0 ? hosts.first : hosts.last)
        }
    }

    private func movePrinterSelection(delta: Int) {
        let count = state.discoveredPrinters.count
        guard count > 0 else { return }
        let current = Int(state.selectedPrinterIndex)
        let next: Int
        if current >= 0 && current < count {
            next = max(0, min(count - 1, current + delta))
        } else {
            next = delta > 0 ? 0 : count - 1
        }
        state.selectPrinter(at: Int32(next))
    }

    private func moveSelection(in rows: [ChooserServerRow], delta: Int) {
        let selectableIndices = rows.indices.filter { rows[$0].isSelectable }
        guard !selectableIndices.isEmpty else { return }
        let current = Int(state.selectedChooserIndex)
        if let pos = selectableIndices.firstIndex(of: current) {
            let nextPos = max(0, min(selectableIndices.count - 1, pos + delta))
            state.selectedChooserIndex = Int32(selectableIndices[nextPos])
        } else {
            state.selectedChooserIndex = Int32(delta > 0 ? selectableIndices.first! : selectableIndices.last!)
        }
        state.syncChooserSelectionIDFromIndex()
    }

    private func moveSelectionToEdge(service: ChooserServiceKind, rows: [ChooserServerRow], toStart: Bool) {
        switch service {
        case .appleShare:
            let selectableIndices = rows.indices.filter { rows[$0].isSelectable }
            guard let target = toStart ? selectableIndices.first : selectableIndices.last else { return }
            state.selectedChooserIndex = Int32(target)
            state.syncChooserSelectionIDFromIndex()
        case .printers:
            let count = state.discoveredPrinters.count
            guard count > 0 else { return }
            state.selectPrinter(at: Int32(toStart ? 0 : count - 1))
        case .remoteControl:
            let hosts = state.remoteControlHosts
            guard let target = toStart ? hosts.first : hosts.last else { return }
            state.selectRemoteControlHost(target)
        }
    }

    private func chooserRowSearchLabel(_ row: ChooserServerRow) -> String? {
        switch row {
        case .discovered(let srv): return srv.displayName
        case .bonjour(let srv): return srv.displayName
        case .slp(let srv): return srv.displayName
        case .saved(let saved): return PlatinumForm.formatSavedServer(saved)
        case .sectionHeader: return nil
        }
    }

    @UIBuilder private func handleChooserTypeAheadIfFocused(service: ChooserServiceKind, rows: [ChooserServerRow]) -> Void {
        // When a SelectableList row already has visible keyboard focus, SelectableList handles
        // its own type-ahead (including AppleTalk Zones). Otherwise, route window-level typing
        // directly to the active Chooser list (AppleShare, Printers, or Remote Control).
        if UI.isWindowFocused() && !UI.isWantTextInput && !UI.hasVisibleNavFocus && !isAnyANAModalOpen {
            let typed = UI.typedCharacters
            if !typed.isEmpty {
                let _ = {
                    switch service {
                    case .appleShare:
                        let labels = rows.map { chooserRowSearchLabel($0) ?? "" }
                        if let match = KeyboardNavState.shared.matchListTypeAhead(
                            listID: 0xC005_0001,
                            typed: typed,
                            labels: labels,
                            isSelectable: { rows[$0].isSelectable },
                            currentIndex: Int(state.selectedChooserIndex)
                        ) {
                            state.selectedChooserIndex = Int32(match)
                            state.syncChooserSelectionIDFromIndex()
                        }
                    case .printers:
                        let labels = state.discoveredPrinters.map(\.displayName)
                        if let match = KeyboardNavState.shared.matchListTypeAhead(
                            listID: 0xC005_0002,
                            typed: typed,
                            labels: labels,
                            isSelectable: { _ in true },
                            currentIndex: Int(state.selectedPrinterIndex)
                        ) {
                            state.selectPrinter(at: Int32(match))
                        }
                    case .remoteControl:
                        let hosts = state.remoteControlHosts
                        let labels = hosts.map(\.name)
                        let curIdx = state.selectedRemoteControlHost.flatMap { sel in
                            hosts.firstIndex(where: { $0.id == sel.id })
                        } ?? -1
                        if let match = KeyboardNavState.shared.matchListTypeAhead(
                            listID: 0xC005_0003,
                            typed: typed,
                            labels: labels,
                            isSelectable: { _ in true },
                            currentIndex: curIdx
                        ) {
                            state.selectRemoteControlHost(hosts[match])
                        }
                    }
                }()
            }
        }
    }

    private func canConnectServer(rows: [ChooserServerRow]) -> Bool {
        let idx = Int(state.selectedChooserIndex)
        guard idx >= 0, idx < rows.count else { return false }
        return rows[idx].isSelectable
    }

    private func handleConnectServer(rows: [ChooserServerRow]) {
        let idx = Int(state.selectedChooserIndex)
        guard idx >= 0, idx < rows.count else { return }
        switch rows[idx] {
        case .discovered(let server):
            guard !server.isUnavailable else { return }
            guard let selection = state.serverSelection(for: server) else {
                state.showError(title: "No Network Interface", message: "No active network interface is available.")
                return
            }
            state.beginLogin(for: selection)

        case .bonjour(let server):
            guard server.hasCompatibleUAM else { return }
            state.connectBonjourServer(server)

        case .slp(let server):
            guard server.hasCompatibleUAM else { return }
            state.connectSLPServer(server)

        case .saved(let saved):
            state.connectSavedServer(saved)

        case .sectionHeader:
            break
        }
    }

    private func forgetSavedServer(_ saved: SavedServer) {
        let key = saved.key
        state.selectedChooserRowID = nil
        state.selectedChooserIndex = -1
        state.savedServerStore.deferredRemove(key: key)
    }
}
