// ChooserScreen.swift
// AfterTalkGUI
//
// Authentic Classic Mac OS 9 Platinum Chooser — fixed non-scrolling dialog:
// - Left column: classic Mac OS 9 Chooser icon well (AppleShare);
//   interface selection lives in Settings → AppleTalk (Automatic by default).
// - Right column: unified file server list with inline "On Network" and "Saved Servers"
//   section headers, keyboard Up/Down navigation, plain-English Geneva status line,
//   and lower-right AppleTalk Active / Inactive radio buttons.
// - Fixed-frame footer: Server Address... + default OK button.

import Foundation
import SwiftImGui
import CImGui
import AFPProtocol
import AppleTalkCore

@MainActor
struct ChooserScreen: Screen {
    let state: AppState

    // Exact Platinum WDEF insets: left 6 + right 7 + window padding 8*2 = 29pt
    // outerWidth 553 -> usable content width 524pt (176 + 12 + 336 = 524)
    // Left icon well fits the 2-column classic Chooser grid (AppleShare + LaserWriter).
    private let outerWidth: Float = 553
    private let leftWidth: Float = 176
    private let columnGutter: Float = 12
    private let rightWidth: Float = 336
    private let serverListHeight: Float = 178
    private let iconWellHeight: Float = 242

    private let windowFlags = ImGuiWindowFlags(
        ImGuiWindowFlags_NoResize.rawValue |
        ImGuiWindowFlags_NoScrollbar.rawValue |
        ImGuiWindowFlags_NoScrollWithMouse.rawValue |
        ImGuiWindowFlags_AlwaysAutoResize.rawValue
    )

    private let nonScrollingChildFlags = ImGuiWindowFlags(
        ImGuiWindowFlags_NoScrollbar.rawValue |
        ImGuiWindowFlags_NoScrollWithMouse.rawValue
    )

    @UIBuilder var body: Void {
        Window("Chooser\(AfterTalkWindowID.chooser)",
               open: state.$showChooser,
               size: ImVec2(outerWidth, 0),
               sizeCondition: .always,
               flags: windowFlags) { [self] in
            OnWindowFocused { [self] in state._focusedWindow = .chooser }

            let rows = state.chooserRows
            let isLaserWriter = (state.selectedChooserService == .laserWriter)

            KeyboardShortcut(ImGuiKey(ImGuiKey_Enter.rawValue)) { [self] in
                if isLaserWriter {
                    if state.selectedPrinter != nil && !state.isSendingPrintJob {
                        state.printFileToSelectedPrinter()
                    }
                } else if canConnectServer(rows: rows) {
                    handleConnectServer(rows: rows)
                }
            }
            KeyboardShortcut(ImGuiKey(ImGuiKey_KeypadEnter.rawValue)) { [self] in
                if isLaserWriter {
                    if state.selectedPrinter != nil && !state.isSendingPrintJob {
                        state.printFileToSelectedPrinter()
                    }
                } else if canConnectServer(rows: rows) {
                    handleConnectServer(rows: rows)
                }
            }
            KeyboardShortcut(ImGuiKey(ImGuiKey_Escape.rawValue), allowInTextInput: true) { [self] in
                state.stopDiscovery()
                state.showChooser = false
            }
            KeyboardShortcut(ImGuiKey(ImGuiKey_UpArrow.rawValue)) { [self] in
                if isLaserWriter {
                    movePrinterSelection(delta: -1)
                } else {
                    moveSelection(in: rows, delta: -1)
                }
            }
            KeyboardShortcut(ImGuiKey(ImGuiKey_DownArrow.rawValue)) { [self] in
                if isLaserWriter {
                    movePrinterSelection(delta: 1)
                } else {
                    moveSelection(in: rows, delta: 1)
                }
            }

            // Two-column authentic Mac OS 9 Chooser layout
            Group {
                renderLeftIconWell()
            }

            SameLine(spacing: columnGutter)

            Group {
                renderRightColumn(rows: rows)
            }

            Spacing()
            Separator()
            Spacing()

            renderFooter(rows: rows)
        }
    }

    // MARK: - Left Column (Classic Chooser Icon Well + Optional AppleTalk Zones List)

    @UIBuilder private func renderLeftIconWell() -> Void {
        let zones = state.nbpBrowser.availableZones
        if zones.isEmpty {
            // Zoneless network (e.g. vmenet0): icon well expands to full left-column height
            renderIconWellBox(height: iconWellHeight)
        } else {
            // Routed AppleTalk internet with zones: authentic Mac OS 9 split left column
            // Total height: 108 + 6 + 16 + 4 + 108 = 242pt (exact match to iconWellHeight!)
            renderIconWellBox(height: 108)
            Spacing()
            Text("AppleTalk Zones:")
            renderZonesList(zones: zones, height: 108)
        }
    }

    @UIBuilder private func renderIconWellBox(height: Float) -> Void {
        Child(
            "##chooser_service_well",
            size: ImVec2(leftWidth, height),
            childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue),
            windowFlags: nonScrollingChildFlags
        ) { [self] in
            // Classic 2-column Mac OS 9 Chooser icon grid: AppleShare + LaserWriter side-by-side
            let tileW: Float = 76
            let tileH: Float = 64
            let startX: Float = 4
            let startY: Float = 10
            let tileGap: Float = 4

            SetCursorPos(ImVec2(startX, startY))
            renderServiceTile(
                id: "tile_appleshare",
                title: "AppleShare",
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
                title: "LaserWriter",
                icon: SystemIconTextures.shared.laserWriter32,
                selected: state.selectedChooserService == .laserWriter,
                width: tileW,
                height: tileH
            ) {
                state.selectChooserService(.laserWriter)
            }
        }
        .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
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
        .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
    }

    @UIBuilder private func renderServiceTile(
        id: String,
        title: String,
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

            // Classic Mac OS 9 Chooser icon caption (readable Geneva 15px) with inverted highlight pill when selected
            WithFont(AppFonts.genevaMedium ?? AppFonts.genevaList) {
                let textSz = UI.calcTextSize(title)
                let labelX = origin.x + max(2, (width - textSz.x) * 0.5)
                let labelY = origin.y + 40
                if selected {
                    let pillMin = ImVec2(labelX - 4, labelY - 1)
                    let pillMax = ImVec2(labelX + textSz.x + 4, labelY + textSz.y + 2)
                    SetCursorPos(pillMin)
                    Child("##pill_\(id)", size: ImVec2(pillMax.x - pillMin.x, pillMax.y - pillMin.y),
                          childFlags: 0, windowFlags: nonScrollingChildFlags) {
                        SetCursorPos(ImVec2(4, 1))
                        Text(title)
                            .styleColor(
                                ImGuiCol(ImGuiCol_Text.rawValue),
                                winActive ? ImVec4(1, 1, 1, 1) : ImVec4(0.27, 0.27, 0.27, 1)
                            )
                    }
                    .styleColor(
                        ImGuiCol(ImGuiCol_ChildBg.rawValue),
                        winActive ? UI.platinumHighlightColor : ImVec4(0.80, 0.80, 0.80, 1.0)
                    )
                } else {
                    SetCursorPos(ImVec2(labelX, labelY))
                    Text(title)
                }
            }
        }
        .onTap { onSelect() }
    }

    // MARK: - Right Column (Unified Server List + Status + Lower-Right AppleTalk Active/Inactive)

    @UIBuilder private func renderRightColumn(rows: [ChooserServerRow]) -> Void {
        if state.selectedChooserService == .laserWriter {
            Text("Select a PostScript printer:")
            renderLaserWriterList()
        } else {
            Text("Select a file server:")
            renderAppleShareList(rows: rows)
        }

        Spacing()

        // Reserved single-line status area (fixed height, black Geneva caption)
        Child(
            "##chooser_status",
            size: ImVec2(rightWidth, 18),
            childFlags: 0,
            windowFlags: nonScrollingChildFlags
        ) { [self] in
            if state.selectedChooserService == .laserWriter {
                Caption(printerStatusLineText())
            } else {
                Caption(statusLineText(rows: rows))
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

    @UIBuilder private func renderAppleShareList(rows: [ChooserServerRow]) -> Void {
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
            size: ImVec2(rightWidth, serverListHeight),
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
        .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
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

    @UIBuilder private func renderLaserWriterList() -> Void {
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
            size: ImVec2(rightWidth, serverListHeight),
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
                SelectableList(count: printers.count, selection: selectionBinding) { [self] i in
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
        .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
    }

    // MARK: - Footer

    @UIBuilder private func renderFooter(rows: [ChooserServerRow]) -> Void {
        let totalContentWidth = leftWidth + columnGutter + rightWidth
        let leftBtnWidth: Float = 136
        let rightBtnWidth: Float = 104
        let spacing: Float = 12
        // Window-local right edge is windowPadX + totalContentWidth; leave 3pt for default ring
        let rightEdgeX = PlatinumForm.windowPadX + totalContentWidth - 3
        let startX = rightEdgeX - (leftBtnWidth + spacing + rightBtnWidth)

        Dummy(size: ImVec2(0, 0))
        SameLine(offsetFromStartX: startX)

        if state.selectedChooserService == .laserWriter {
            let hasPrinter = (state.selectedPrinter != nil)
            let canRefresh = hasPrinter && !state.isQueryingPrinterStatus && !state.isSendingPrintJob
            BeginDisabled(!canRefresh) { [self] in
                Button("Refresh Status", size: ImVec2(leftBtnWidth, 0)) {
                    state.refreshSelectedPrinterStatus()
                }
            }

            SameLine(spacing: spacing)

            let canPrint = hasPrinter && !state.isSendingPrintJob
            BeginDisabled(!canPrint) { [self] in
                Button("Print File...", size: ImVec2(rightBtnWidth, 0)) {
                    state.printFileToSelectedPrinter()
                }
                .isDefault(canPrint)
            }
        } else {
            Button("Server Address...", size: ImVec2(leftBtnWidth, 0)) { [self] in
                state.openServerAddressModal()
            }

            SameLine(spacing: spacing)

            let enabled = canConnectServer(rows: rows)
            BeginDisabled(!enabled) { [self] in
                Button("OK", size: ImVec2(rightBtnWidth, 0)) {
                    handleConnectServer(rows: rows)
                }
                .isDefault(enabled)
            }
        }
        Spacing()
    }

    // MARK: - Status & Actions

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

        let activeZone = (!state.nbpBrowser.availableZones.isEmpty && state.nbpBrowser.selectedZone != "*")
            ? state.nbpBrowser.selectedZone
            : nil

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
        let activeZone = (!state.nbpBrowser.availableZones.isEmpty && state.nbpBrowser.selectedZone != "*")
            ? state.nbpBrowser.selectedZone
            : nil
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
