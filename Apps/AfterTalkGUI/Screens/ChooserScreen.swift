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
    // outerWidth 541 -> usable content width 512pt (164 + 12 + 336 = 512)
    private let outerWidth: Float = 541
    private let leftWidth: Float = 164
    private let columnGutter: Float = 12
    private let rightWidth: Float = 336
    private let serverListHeight: Float = 178
    private let iconWellHeight: Float = 242

    private let windowFlags = ImGuiWindowFlags(
        ImGuiWindowFlags_NoResize.rawValue |
        ImGuiWindowFlags_NoDocking.rawValue |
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

            KeyboardShortcut(ImGuiKey(ImGuiKey_Enter.rawValue)) { [self] in
                if canConnectServer(rows: rows) {
                    handleConnectServer(rows: rows)
                }
            }
            KeyboardShortcut(ImGuiKey(ImGuiKey_KeypadEnter.rawValue)) { [self] in
                if canConnectServer(rows: rows) {
                    handleConnectServer(rows: rows)
                }
            }
            KeyboardShortcut(ImGuiKey(ImGuiKey_Escape.rawValue), allowInTextInput: true) { [self] in
                state.stopDiscovery()
                state.showChooser = false
            }
            KeyboardShortcut(ImGuiKey(ImGuiKey_UpArrow.rawValue)) { [self] in
                moveSelection(in: rows, delta: -1)
            }
            KeyboardShortcut(ImGuiKey(ImGuiKey_DownArrow.rawValue)) { [self] in
                moveSelection(in: rows, delta: 1)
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
            let tileW: Float = 84
            let tileH: Float = 64
            let startX: Float = 8
            let startY: Float = 10

            SetCursorPos(ImVec2(startX, startY))
            renderServiceTile(
                id: "tile_appleshare",
                title: "AppleShare",
                icon: SystemIconTextures.shared.appleShare32,
                selected: true,
                width: tileW,
                height: tileH
            ) {}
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
        Text("Select a file server:")

        renderAppleShareList(rows: rows)

        Spacing()

        // Reserved single-line status area (fixed height, black Geneva caption)
        Child(
            "##chooser_status",
            size: ImVec2(rightWidth, 18),
            childFlags: 0,
            windowFlags: nonScrollingChildFlags
        ) { [self] in
            Caption(statusLineText(rows: rows))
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
                if state.isDiscovering || state.isBonjourDiscovering {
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
        case .saved(let saved):
            Image(textureID: SystemIconTextures.shared.appleShare16, size: ImVec2(16, 16))
            SameLine(spacing: 6)
            Text(PlatinumForm.formatSavedServer(saved))
        case .sectionHeader:
            Dummy(size: ImVec2(0, 0))
        }
    }

    // MARK: - Footer

    @UIBuilder private func renderFooter(rows: [ChooserServerRow]) -> Void {
        let totalContentWidth = leftWidth + columnGutter + rightWidth
        let leftBtnWidth: Float = 136
        let rightBtnWidth: Float = 92
        let spacing: Float = 12
        // Window-local right edge is windowPadX + totalContentWidth; leave 3pt for default ring
        let rightEdgeX = PlatinumForm.windowPadX + totalContentWidth - 3
        let startX = rightEdgeX - (leftBtnWidth + spacing + rightBtnWidth)

        Dummy(size: ImVec2(0, 0))
        SameLine(offsetFromStartX: startX)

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
        Spacing()
    }

    // MARK: - Status & Actions

    private func statusLineText(rows: [ChooserServerRow]) -> String {
        let liveCount = rows.reduce(0) { acc, row in
            switch row {
            case .discovered, .bonjour: return acc + 1
            case .sectionHeader, .saved: return acc
            }
        }

        if state.appleTalkBrowsingMode == 0 {
            if liveCount > 0 {
                return "\(PlatinumForm.plural(liveCount, "file server")) on network. AppleTalk is inactive."
            }
            if state.isBonjourDiscovering {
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
        if state.isDiscovering || state.isBonjourDiscovering {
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
            let iface = server.interface.isEmpty ? state.selectedInterfaceName : server.interface
            guard !iface.isEmpty else {
                state.showError(title: "No Network Interface", message: "No active network interface is available.")
                return
            }
            let addr = AppleTalkAddress(network: server.network, node: server.node, socket: server.socket)
            let selection = ServerSelection(
                name: server.displayName,
                transport: .etherTalk(interface: iface, address: addr)
            )
            state.beginLogin(for: selection)

        case .bonjour(let server):
            guard server.hasCompatibleUAM else { return }
            state.connectBonjourServer(server)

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
