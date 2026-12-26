// ChooserScreen.swift
// AfterTalkGUI
//
// Authentic Classic Mac OS 9 Platinum Chooser — resizable split dialog:
// - Left column: classic Mac OS 9 Chooser 2-column icon well (AppleShare, LaserWriter,
//   Network Assistant); splits to show "AppleTalk Zones:" only when 2+ zones exist
//   (matching authentic Classic Mac OS Chooser behavior).
// - Right column:
//   - AppleShare: unified file server list ("On Network" + "Saved Servers"), keyboard
//     Up/Down navigation, Enter/double-click connect.
//   - LaserWriter: PostScript printer list with live PAP status & Print File...
//   - Network Assistant: multi-interface ANA / ARD computer list (AppleTalk "MLS 2.0"
//     across all Settings-selected interfaces + IPv4 UDP 3283) with Observe, Control,
//     Add IP, Info, Message, Lock/Unlock, and Admin actions.
// - Lower-right AppleTalk Active / Inactive radio buttons and responsive footer button bar
//   pinned cleanly above the Platinum WDEF grow box (`PlatinumForm.resizableBottomGutter`).

import Foundation
import SwiftImGui
import CImGui
import AFPProtocol
import AppleTalkCore
import AppleNetworkAssistant

@MainActor
struct ChooserScreen: Screen {
    let state: AppState

    private var ana: ANAService { state.anaService }

    // Left column fits the 2-column classic Chooser icon grid even with a vertical scrollbar.
    private let leftWidth: Float = 192
    private let columnGutter: Float = 12

    private let windowFlags = ImGuiWindowFlags(
        ImGuiWindowFlags_NoScrollbar.rawValue |
        ImGuiWindowFlags_NoScrollWithMouse.rawValue
    )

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
        Window("Chooser\(AfterTalkWindowID.chooser)",
               open: state.$showChooser,
               size: ImVec2(640, 416),
               sizeCondition: .firstUseEver,
               minSize: ImVec2(580, 360),
               maxSize: ImVec2(1200, 900),
               flags: windowFlags) { [self] in
            OnWindowFocused { [self] in state._focusedWindow = .chooser }

            let rows = state.chooserRows
            let service = state.selectedChooserService

            KeyboardShortcut(ImGuiKey(ImGuiKey_Enter.rawValue)) { [self] in
                handlePrimaryEnterAction(service: service, rows: rows)
            }
            KeyboardShortcut(ImGuiKey(ImGuiKey_KeypadEnter.rawValue)) { [self] in
                handlePrimaryEnterAction(service: service, rows: rows)
            }
            KeyboardShortcut(ImGuiKey(ImGuiKey_Escape.rawValue), allowInTextInput: true) { [self] in
                guard !isAnyANAModalOpen else { return }
                state.stopDiscovery()
                state.showChooser = false
            }
            KeyboardShortcut(ImGuiKey(ImGuiKey_UpArrow.rawValue)) { [self] in
                switch service {
                case .appleShare:
                    moveSelection(in: rows, delta: -1)
                case .laserWriter:
                    movePrinterSelection(delta: -1)
                case .networkAssistant:
                    moveANASelection(delta: -1)
                }
            }
            KeyboardShortcut(ImGuiKey(ImGuiKey_DownArrow.rawValue)) { [self] in
                switch service {
                case .appleShare:
                    moveSelection(in: rows, delta: 1)
                case .laserWriter:
                    movePrinterSelection(delta: 1)
                case .networkAssistant:
                    moveANASelection(delta: 1)
                }
            }

            // Responsive Platinum two-column split layout pinned above footer + WDEF grow box
            ContentRegion { [self] avail in
                let footerReserve: Float = 44 + PlatinumForm.resizableBottomGutter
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

            // Network Assistant actions popup menu & Classic Mac OS 9 modals
            renderANAActionsPopup()
            ANAActionModals(appState: state)
        }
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
            let zoneHeaderReserve: Float = 24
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

                // Row 0: AppleShare | LaserWriter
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
                    id: "tile_laserwriter",
                    lines: ["LaserWriter"],
                    icon: SystemIconTextures.shared.laserWriter32,
                    selected: state.selectedChooserService == .laserWriter,
                    width: tileW,
                    height: tileH
                ) {
                    state.selectChooserService(.laserWriter)
                }

                // Row 1: Network Assistant
                SetCursorPos(ImVec2(startX, startY + tileH + rowGap))
                renderServiceTile(
                    id: "tile_network_assistant",
                    lines: ["Network", "Assistant"],
                    icon: SystemIconTextures.shared.monitor32,
                    selected: state.selectedChooserService == .networkAssistant,
                    width: tileW,
                    height: tileH
                ) {
                    state.selectChooserService(.networkAssistant)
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
        let iconTint = selected
            ? (winActive ? ImVec4(0.65, 0.65, 0.78, 1.0) : ImVec4(0.80, 0.80, 0.80, 1.0))
            : ImVec4(1.0, 1.0, 1.0, 1.0)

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

    // MARK: - Right Column (Service List + Status + Lower-Right AppleTalk Active/Inactive)

    @UIBuilder private func renderRightColumn(rows: [ChooserServerRow], width: Float, bodyHeight: Float) -> Void {
        // Vertical chrome inside right column: header (22) + spacing (4) + status (22) + spacing (4) + radios (22) = 74pt
        let listHeight = max(100, bodyHeight - 74)

        switch state.selectedChooserService {
        case .appleShare:
            Text("Select a file server:")
            renderAppleShareList(rows: rows, width: width, height: listHeight)
        case .laserWriter:
            Text("Select a PostScript printer:")
            renderLaserWriterList(width: width, height: listHeight)
        case .networkAssistant:
            Text("Select a computer:")
            renderNetworkAssistantList(width: width, height: listHeight)
        }

        Spacing()

        // Reserved single-line status area (fixed height, black Geneva caption)
        Child(
            "##chooser_status",
            size: ImVec2(width, 18),
            childFlags: 0,
            windowFlags: nonScrollingChildFlags
        ) { [self] in
            switch state.selectedChooserService {
            case .appleShare:
                Caption(statusLineText(rows: rows))
            case .laserWriter:
                Caption(printerStatusLineText())
            case .networkAssistant:
                if !ana.errorMessage.isEmpty && ana.machines.isEmpty {
                    GenevaScope {
                        Text(ana.errorMessage)
                            .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), UI.platinumErrorTextColor)
                    }
                } else {
                    Caption(anaStatusLineText())
                }
            }
        }

        Spacing()

        // Authentic Mac OS 9 lower-right AppleTalk Active / Inactive toggle
        let browsingBinding = Binding<Int32>(
            get: { state.appleTalkBrowsingMode },
            set: { newValue in
                state.setAppleTalkBrowsingActive(newValue == 1)
            }
        )
        Text("AppleTalk:").alignTextToFramePadding()
        SameLine(spacing: 10)
        RadioButtonInt("Active", value: browsingBinding, buttonValue: 1)
        SameLine(spacing: 12)
        RadioButtonInt("Inactive", value: browsingBinding, buttonValue: 0)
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

    // MARK: - LaserWriter Printer List

    @UIBuilder private func renderLaserWriterList(width: Float, height: Float) -> Void {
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
                    TextDisabled("Looking for PostScript printers...")
                } else {
                    TextDisabled("No PostScript printers have been found.")
                }
            } else {
                SelectableList(count: printers.count, selection: selectionBinding) { i in
                    let printer = printers[i]
                    Image(textureID: SystemIconTextures.shared.laserWriter16, size: ImVec2(16, 16))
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
                .onDoubleClick { [self] i in
                    guard i >= 0, i < printers.count else { return }
                    state.selectPrinter(at: Int32(i))
                    if !state.isSendingPrintJob {
                        state.printFileToSelectedPrinter()
                    }
                }
                .rowContextMenu { [self] i in
                    if i >= 0 && i < printers.count {
                        MenuItem("Print File...") {
                            state.selectPrinter(at: Int32(i))
                            state.printFileToSelectedPrinter()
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

    // MARK: - Network Assistant Computer List

    @UIBuilder private func renderNetworkAssistantList(width: Float, height: Float) -> Void {
        let machines = ana.machines

        if machines.isEmpty {
            Child(
                "##chooser_ana_empty",
                size: ImVec2(width, height),
                childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)
            ) { [self] in
                if ana.isDiscovering {
                    if state.appleTalkBrowsingMode == 0 {
                        TextDisabled("Looking for IPv4 UDP 3283 computers...")
                        TextDisabled("AppleTalk is inactive.")
                    } else {
                        TextDisabled("Looking for Network Assistant computers...")
                    }
                } else if state.appleTalkBrowsingMode == 0 {
                    TextDisabled("AppleTalk is inactive.")
                    TextDisabled("Click Add IP... to add a workstation by IPv4 address.")
                } else {
                    TextDisabled("No Network Assistant computers have been found.")
                    TextDisabled("Click Refresh to scan or Add IP... to connect directly.")
                }
            }
            .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
        } else {
            var countsByName: [String: Int] = [:]
            for m in machines {
                countsByName[m.endpoint.name.lowercased(), default: 0] += 1
            }

            ListFontScope { [self] in
                Table(
                    "##chooser_ana_table",
                    columns: 3,
                    flags: PlatinumForm.tableFlags,
                    outerSize: ImVec2(width, height)
                ) { [self] in
                    TableSetupColumn("Computer", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.50)
                    TableSetupColumn("Address", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 88)
                    TableSetupColumn("Status", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.50)
                    TableSetupScrollFreeze(cols: 0, rows: 1)
                    TableHeadersRow()

                    ForEachIndex(0..<machines.count) { [self] i in
                        let machine = machines[i]
                        let isSel = (ana.selectedMachineID == machine.id)
                        let textCol = UI.platinumRowTextColor(selected: isSel)
                        let nameKey = machine.endpoint.name.lowercased()
                        let displayName: String = {
                            if (countsByName[nameKey] ?? 0) > 1 {
                                if machine.endpoint.transportKind == .udpIPv4 {
                                    return "\(machine.endpoint.name) (UDP)"
                                } else if !machine.endpoint.interface.isEmpty {
                                    let shortIface = NetworkInterfaceDisplay.shortLabel(for: machine.endpoint.interface)
                                    return "\(machine.endpoint.name) (\(shortIface))"
                                }
                            }
                            return machine.endpoint.name
                        }()

                        let statusSummary: String = {
                            let stateLabel = machine.isScreenLocked ? "Locked" : machine.statusText
                            if let inv = machine.inventory, !inv.osVersion.isEmpty {
                                return "\(inv.osVersion) · \(stateLabel)"
                            }
                            let protoLabel = machine.endpoint.transportKind == .udpIPv4 ? "UDP 3283" : "MLS 2.0"
                            return "\(protoLabel) · \(stateLabel)"
                        }()

                        let detailTooltip: String = {
                            let ifaceStr: String
                            if machine.endpoint.transportKind == .udpIPv4 {
                                ifaceStr = "IPv4 UDP 3283"
                            } else if !machine.endpoint.interface.isEmpty {
                                ifaceStr = NetworkInterfaceDisplay.shortLabel(for: machine.endpoint.interface)
                            } else {
                                ifaceStr = "AppleTalk"
                            }
                            let lockedNote = machine.isScreenLocked ? " [Screen Locked]" : ""
                            return "\(machine.osAndModelSummary) · \(ifaceStr)\(lockedNote)"
                        }()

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
                            "\(displayName)##chooser_ana_row_\(i)",
                            selected: .constant(isSel),
                            flags: ImGuiSelectableFlags(
                                ImGuiSelectableFlags_SpanAllColumns.rawValue |
                                ImGuiSelectableFlags_AllowOverlap.rawValue |
                                ImGuiSelectableFlags_AllowDoubleClick.rawValue
                            )
                        ) { [self] in
                            ana.selectedMachineID = machine.id
                        }
                        .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)
                        .onDoubleClicked { [self] in
                            ana.selectedMachineID = machine.id
                            ana.openRemoteScreen(for: machine, controlMode: false, useHelper: useHelper(for: machine))
                        }
                        .contextMenu { [self] in
                            let _ = { ana.selectedMachineID = machine.id }()
                            renderANAContextMenuItems(for: machine)
                        }

                        TableNextColumn()
                        Text(machine.endpoint.addressString)
                            .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)
                            .tooltip(detailTooltip)

                        TableNextColumn()
                        Text(statusSummary)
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

    @UIBuilder private func renderANAContextMenuItems(for machine: ANALabMachine) -> Void {
        MenuItem("Observe...") { [self] in
            ana.openRemoteScreen(for: machine, controlMode: false, useHelper: useHelper(for: machine))
        }
        MenuItem("Control...") { [self] in
            ana.openRemoteScreen(for: machine, controlMode: true, useHelper: useHelper(for: machine))
        }
        Separator()
        renderANAAdminMenuItems(for: machine)
    }

    @UIBuilder private func renderANAAdminMenuItems(for machine: ANALabMachine) -> Void {
        MenuItem("Info...") { [self] in
            ana.requestInventory(for: machine, useHelper: useHelper(for: machine))
        }
        MenuItem("Message...") { [self] in
            ana.messageTitleDraft = "Message from Administrator"
            ana.messageBodyDraft = ""
            ana.showSendMessageModal = true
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
        MenuItem("Open Application...") { [self] in
            ana.launchAppDraft = "SimpleText"
            ana.showLaunchAppModal = true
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
            if let m = ana.selectedMachine {
                renderANAAdminMenuItems(for: m)
            } else {
                TextDisabled("Select a computer first.")
            }
        }
    }

    // MARK: - Responsive Footer

    @UIBuilder private func renderFooter(rows: [ChooserServerRow]) -> Void {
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

        case .laserWriter:
            let hasPrinter = (state.selectedPrinter != nil)
            let canRefresh = hasPrinter && !state.isQueryingPrinterStatus && !state.isSendingPrintJob
            let canPrint = hasPrinter && !state.isSendingPrintJob
            DialogButtonBar(
                trailing: [
                    DialogButton("Refresh Status", minWidth: 124, enabled: canRefresh) { [self] in
                        state.refreshSelectedPrinterStatus()
                    },
                    DialogButton("Print File...", minWidth: 104, enabled: canPrint, isDefault: canPrint) { [self] in
                        state.printFileToSelectedPrinter()
                    },
                ],
                spacing: 12
            )

        case .networkAssistant:
            let selected = ana.selectedMachine
            let hasSelection = (selected != nil)
            DialogButtonBar(
                leading: [
                    DialogButton("Add IP...", minWidth: 82) { [self] in
                        ana.connectIPHostDraft = ""
                        ana.connectIPPortDraft = "3283"
                        ana.showConnectIPModal = true
                    },
                    DialogButton("Refresh", minWidth: 78, enabled: !ana.isDiscovering) { [self] in
                        state.refreshNetworkAssistantClients()
                    },
                ],
                trailing: [
                    DialogButton("Actions...", minWidth: 84, enabled: hasSelection) {
                        OpenPopup.now("##chooser_ana_actions")
                    },
                    DialogButton("Control...", minWidth: 82, enabled: hasSelection) { [self] in
                        if let m = selected {
                            ana.openRemoteScreen(for: m, controlMode: true, useHelper: useHelper(for: m))
                        }
                    },
                    DialogButton("Observe...", minWidth: 86, enabled: hasSelection, isDefault: hasSelection) { [self] in
                        if let m = selected {
                            ana.openRemoteScreen(for: m, controlMode: false, useHelper: useHelper(for: m))
                        }
                    },
                ],
                spacing: 8,
                minGroupGap: 12
            )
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
                return "\(PlatinumForm.plural(count, "PostScript printer")) in \(zone)."
            }
            return "\(PlatinumForm.plural(count, "PostScript printer")) on network."
        }
        if state.isDiscovering {
            if let zone = activeZone {
                return "Looking for PostScript printers in \(zone)..."
            }
            return "Looking for PostScript printers..."
        }
        if let zone = activeZone {
            return "No PostScript printers found in \(zone)."
        }
        return "No PostScript printers found on the network."
    }

    private func anaStatusLineText() -> String {
        if ana.isDiscovering {
            if state.appleTalkBrowsingMode == 0 {
                return "Looking for IPv4 UDP 3283 computers..."
            }
            if let zone = activeZoneNameForStatus {
                return "Looking for Network Assistant computers in \(zone)..."
            }
            return "Looking for Network Assistant computers..."
        }
        if !ana.statusFeedback.isEmpty {
            return ana.statusFeedback
        }
        let count = ana.machines.count
        if count > 0 {
            let lockedCount = ana.machines.filter(\.isScreenLocked).count
            let lockSuffix = lockedCount > 0 ? " · \(PlatinumForm.plural(lockedCount, "locked"))" : ""
            if let zone = activeZoneNameForStatus {
                return "\(PlatinumForm.plural(count, "computer")) in \(zone)\(lockSuffix)."
            }
            return "\(PlatinumForm.plural(count, "computer")) on network\(lockSuffix)."
        }
        if state.appleTalkBrowsingMode == 0 {
            return "AppleTalk is inactive."
        }
        if let zone = activeZoneNameForStatus {
            return "No Network Assistant computers found in \(zone)."
        }
        return "No Network Assistant computers found on the network."
    }

    private func handlePrimaryEnterAction(service: ChooserServiceKind, rows: [ChooserServerRow]) {
        switch service {
        case .appleShare:
            if canConnectServer(rows: rows) {
                handleConnectServer(rows: rows)
            }
        case .laserWriter:
            if state.selectedPrinter != nil && !state.isSendingPrintJob {
                state.printFileToSelectedPrinter()
            }
        case .networkAssistant:
            guard !isAnyANAModalOpen, let m = ana.selectedMachine else { return }
            ana.openRemoteScreen(for: m, controlMode: false, useHelper: useHelper(for: m))
        }
    }

    private func moveANASelection(delta: Int) {
        let machines = ana.machines
        guard !machines.isEmpty else { return }
        if let currentID = ana.selectedMachineID,
           let idx = machines.firstIndex(where: { $0.id == currentID }) {
            let next = max(0, min(machines.count - 1, idx + delta))
            ana.selectedMachineID = machines[next].id
        } else {
            ana.selectedMachineID = (delta > 0 ? machines.first : machines.last)?.id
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
