// ChooserScreen.swift
// AfterTalkGUI
//
// Authentic Classic Mac OS 9 Platinum Chooser — frameless resizable split body:
// - Left column: classic Mac OS 9 Chooser 2-column icon well (AppleShare, Printers,
//   Remote Control); splits to show "AppleTalk Zones:" only when 2+ zones exist
//   (matching authentic Classic Mac OS Chooser behavior).
// - Right column:
//   - AppleShare: unified file server list ("On Network" + "Saved Servers"), keyboard
//     Up/Down navigation, Enter/double-click connect.
//   - Printers: AppleTalk printer list (LaserWriter, ImageWriter II/LQ, HP DeskWriter,
//     Color StyleWriter) with live PAP printing & right-click status refresh.
//   - Remote Control: unified multi-interface host list merging ANA / ARD ("MLS 2.0"
//     across all Settings-selected interfaces + IPv4 UDP 3283), Timbuktu, and Program
//     Linking ("PPCToolBox" + eppc:// TCP 3031) with Observe, Control, Program Linking,
//     Add IP, Info, Message, Lock/Unlock, and Admin actions.
// - Runs cleanly directly beneath the unified top toolbar (zero bottom footer bar,
//   zero status bar, zero horizontal dividers).

import Foundation
import SwiftImGui
import CImGui
import AfterTalkClient
import AFPProtocol
import AppleTalkCore
import AppleNetworkAssistant

/// The Chooser in the main window.
@MainActor
struct ChooserBodyView: Screen {
    let state: AppState

    private var ana: ANAService { state.anaService }
    private var tb: TimbuktuService { state.timbuktuService }

    // Left column fits the 2-column classic Chooser icon grid even with a vertical scrollbar.
    private let leftWidth: Float = 192
    private let columnGutter: Float = 12
    private let outerPadX: Float = 8
    private let outerPadTop: Float = 4
    private let outerPadBottom: Float = 8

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
            || ana.showConfirmModal
    }

    @UIBuilder var body: Void {
        let rows = state.chooserServers.rows
        let service = state.selectedChooserService

        KeyboardShortcut(ImGuiKey(ImGuiKey_I.rawValue), modifiers: .command) { [self] in
            if !isAnyANAModalOpen {
                state.openGetInfoForSelectedChooserItem()
            }
        }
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
            case .chat:
                moveChatRoomSelection(delta: -1)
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
            case .chat:
                moveChatRoomSelection(delta: 1)
            }
        }
        KeyboardShortcut(ImGuiKey(ImGuiKey_Home.rawValue), suppressWhenControlFocused: true) { [self] in
            moveSelectionToEdge(service: service, rows: rows, toStart: true)
        }
        KeyboardShortcut(ImGuiKey(ImGuiKey_End.rawValue), suppressWhenControlFocused: true) { [self] in
            moveSelectionToEdge(service: service, rows: rows, toStart: false)
        }
        handleChooserTypeAheadIfFocused(service: service, rows: rows)

        // Frameless edge-to-edge Platinum two-column split layout directly beneath the unified
        // top toolbar (zero bottom footer bar, zero status bar, zero horizontal dividers).
        // Note: `avail.y` already excludes the 15pt Platinum grow gutter via `DecoOuterSizeY2`.
        ContentRegion { [self] avail in
            let bodyHeight = max(180, avail.y - outerPadTop - outerPadBottom)
            let rightWidth = max(320, avail.x - outerPadX * 2 - leftWidth - columnGutter)

            Child(
                "##chooser_frameless_body",
                size: ImVec2(avail.x, avail.y),
                childFlags: 0,
                windowFlags: nonScrollingChildFlags
            ) { [self] in
                SetCursorPos(ImVec2(outerPadX, outerPadTop))
                Group {
                    renderLeftColumn(bodyHeight: bodyHeight)
                }

                SameLine(spacing: columnGutter)

                Group {
                    renderRightColumn(rows: rows, width: rightWidth, bodyHeight: bodyHeight)
                }
            }
            .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), ImVec4(0, 0, 0, 0))
            .styleVar(ImGuiStyleVar(ImGuiStyleVar_WindowPadding.rawValue), ImVec2(0, 0))
        }
    }

    // MARK: - Left Column (Classic Chooser Icon Well + Optional AppleTalk Zones List)

    @UIBuilder private func renderLeftColumn(bodyHeight: Float) -> Void {
        let zones = state.discovery.nbp.availableZones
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
        ListWell(
            "##chooser_service_well",
            size: ImVec2(leftWidth, height)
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

                // Row 1: Remote Control | Chat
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

                SetCursorPos(ImVec2(startX + tileW + tileGap, startY + tileH + rowGap))
                renderServiceTile(
                    id: "tile_chat",
                    lines: ["Chat"],
                    icon: SystemIconTextures.shared.chat32,
                    selected: state.selectedChooserService == .chat,
                    width: tileW,
                    height: tileH
                ) {
                    state.selectChooserService(.chat)
                }

                // Ensure scroll content height encompasses the bottom margin cleanly
                SetCursorPos(ImVec2(0, startY + (tileH + rowGap) * 2))
                Dummy(size: ImVec2(1, 2))
            }
        }
    }

    @UIBuilder private func renderZonesList(zones: [String], height: Float) -> Void {
        let currentZone = state.discovery.nbp.selectedZone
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

        ListWell(
            "##chooser_zones",
            size: ImVec2(leftWidth, height),
            padding: ImVec2(6, 4)
        ) {
            SelectableList(count: zones.count, selection: zoneSelection) { i in
                Text(zones[i])
            }
            .typeAheadLabels { i in zones[i] }
        }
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

    // MARK: - Right Column (Full-Height Service List)

    @UIBuilder private func renderRightColumn(rows: [ChooserServerRow], width: Float, bodyHeight: Float) -> Void {
        let itemGap = UI.itemSpacing.y
        let headerRowH = ceil(UI.calcTextSize("Ag").y) + itemGap
        let listHeight = max(100, bodyHeight - headerRowH)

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
        case .chat:
            Text("Select a chat room:")
            renderChatRoomList(width: width, height: listHeight)
        }
    }

    // MARK: - AppleShare Server List

    @UIBuilder private func renderAppleShareList(rows: [ChooserServerRow], width: Float, height: Float) -> Void {
        let selectionBinding = Binding<Int32>(
            get: { state.chooserServers.selectedIndex },
            set: { newValue in
                state.chooserServers.selectedIndex = newValue
            }
        )

        // Compute name collisions across live rows so transport/interface suffixes appear only when needed
        let collision = LiveNameCollisionInfo(rows: rows)

        ListWell(
            "##chooser_servers",
            size: ImVec2(width, height),
            padding: ImVec2(6, 4)
        ) { [self] in
            if rows.isEmpty {
                if state.discovery.isBrowsing {
                    TextDisabled("Looking for file servers...")
                } else {
                    TextDisabled("No file servers have been found.")
                    TextDisabled("Click Connect or press \(ShortcutText.shown("Cmd+K")) to connect directly.")
                }
            } else {
                // Authentic Mac OS 9 Chooser LDEF 0: Charcoal system font for server rows,
                // crisp Geneva 13px for beveled Platinum CDEF 21 section header bars.
                SelectableList(count: rows.count, selection: selectionBinding) { [self] i in
                    renderServerRow(rows[i], collision: collision)
                }
                .rowID { rows[$0].stableID }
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
                    state.chooserServers.selectedIndex = Int32(i)
                    handleConnectServer(rows: rows)
                }
                .rowContextMenu { [self] i in
                    if i >= 0 && i < rows.count {
                        switch rows[i] {
                        case .saved(let saved):
                            MenuItem("Connect...") {
                                state.connectSavedServer(saved)
                            }
                            MenuItem("Get Info", shortcut: "Cmd+I") {
                                state.openGetInfoForChooserServerRow(.saved(saved))
                            }
                            Separator()
                            MenuItem("Forget Server") {
                                forgetSavedServer(saved)
                            }
                        case .discovered(let srv) where !srv.isUnavailable:
                            MenuItem("Connect...") {
                                state.chooserServers.selectedIndex = Int32(i)
                                handleConnectServer(rows: rows)
                            }
                            MenuItem("Get Info", shortcut: "Cmd+I") {
                                state.chooserServers.selectedIndex = Int32(i)
                                state.openGetInfoForChooserServerRow(.discovered(srv))
                            }
                            if let saved = state.chooserServers.savedServer(for: srv) {
                                Separator()
                                MenuItem("Forget Server") {
                                    forgetSavedServer(saved)
                                }
                            }
                        case .bonjour(let srv) where srv.hasCompatibleUAM:
                            MenuItem("Connect...") {
                                state.connectBonjourServer(srv)
                            }
                            MenuItem("Get Info", shortcut: "Cmd+I") {
                                state.openGetInfoForChooserServerRow(.bonjour(srv))
                            }
                        case .slp(let srv) where srv.hasCompatibleUAM:
                            MenuItem("Connect...") {
                                state.connectSLPServer(srv)
                            }
                            MenuItem("Get Info", shortcut: "Cmd+I") {
                                state.openGetInfoForChooserServerRow(.slp(srv))
                            }
                        default:
                            Dummy(size: ImVec2(0, 0))
                        }
                    }
                }
            }
        }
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
            Image(textureID: state.resolvedChooserServerIcon(for: row), size: ImVec2(16, 16))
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
            Image(textureID: state.resolvedChooserServerIcon(for: row), size: ImVec2(16, 16))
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
            Image(textureID: state.resolvedChooserServerIcon(for: row), size: ImVec2(16, 16))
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
            Image(textureID: state.resolvedChooserServerIcon(for: row), size: ImVec2(16, 16))
            SameLine(spacing: 6)
            Text(PlatinumForm.formatSavedServer(saved))
        case .sectionHeader:
            Dummy(size: ImVec2(0, 0))
        }
    }

    // MARK: - Printers List

    @UIBuilder private func renderPrintersList(width: Float, height: Float) -> Void {
        let printers = state.chooserPrinters.printers
        let selectionBinding = Binding<Int32>(
            get: { state.chooserPrinters.selectedIndex },
            set: { newValue in
                state.chooserPrinters.select(at: newValue)
            }
        )

        var countsByName: [String: Int] = [:]
        for p in printers {
            countsByName[p.displayName.lowercased(), default: 0] += 1
        }

        ListWell(
            "##chooser_printers",
            size: ImVec2(width, height),
            padding: ImVec2(6, 4)
        ) { [self] in
            if printers.isEmpty {
                if state.discovery.nbp.isBrowsing {
                    TextDisabled("Looking for printers...")
                } else {
                    TextDisabled("No printers have been found.")
                }
            } else {
                SelectableList(count: printers.count, selection: selectionBinding) { i in
                    let printer = printers[i]
                    Image(
                        textureID: state.resolvedChooserPrinterIcon(for: printer),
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
                .rowID { printers[$0].id }
                .typeAheadLabels { i in printers[i].displayName }
                .onDoubleClick { [self] i in
                    guard i >= 0, i < printers.count else { return }
                    state.chooserPrinters.select(at: Int32(i))
                    if !state.chooserPrinters.isPrinting {
                        state.chooserPrinters.chooseAndPrintFile()
                    }
                }
                .rowContextMenu { [self] i in
                    if i >= 0 && i < printers.count {
                        let p = printers[i]
                        MenuItem("Print File...") {
                            state.chooserPrinters.select(at: Int32(i))
                            state.chooserPrinters.chooseAndPrintFile()
                        }
                        if p.type.caseInsensitiveCompare("LaserWriter") == .orderedSame {
                            MenuItem("LaserWriter Utility...") {
                                state.chooserPrinters.select(at: Int32(i))
                                state.openLaserWriterUtilityWindow(for: p)
                            }
                        }
                        MenuItem("Get Info", shortcut: "Cmd+I") {
                            state.chooserPrinters.select(at: Int32(i))
                            state.openGetInfoForChooserPrinter(p)
                        }
                        MenuItem("Refresh Status") {
                            state.chooserPrinters.select(at: Int32(i))
                            state.chooserPrinters.refreshStatus()
                        }
                    }
                }
            }
        }
    }

    // MARK: - Chat Room List

    @UIBuilder private func renderChatRoomList(width: Float, height: Float) -> Void {
        let rooms = state.chooserChatRooms
        let service = state.chatRoomService
        let counts = Dictionary(grouping: rooms) { $0.displayName.lowercased() }

        if rooms.isEmpty {
            ListWell("##chooser_chat_rooms", size: ImVec2(width, height), padding: ImVec2(6, 4)) { [self] in
                TextDisabled(state.discovery.nbp.isBrowsing ? "Looking for chat rooms..." : "No chat rooms have been found.")
                if !service.isRunning {
                    TextDisabled("You can open one in Settings > Chat.")
                }
            }
        } else {
            ListTable("##chooser_chat_rooms", columns: 2, size: ImVec2(width, height)) { [self] in
                TableSetupColumn("Room", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue))
                TableSetupColumn("People", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 52)
                TableSetupScrollFreeze(cols: 0, rows: 1)
                TableHeadersRow()
                WithFont(AppFonts.charcoal) { [self] in
                    ForEachValue(rooms) { [self] room in
                        let hasNamesake = (counts[room.displayName.lowercased()]?.count ?? 0) > 1
                        chatRoomRow(room, hasNamesake: hasNamesake)
                    }
                }
            }
        }
    }

    @UIBuilder private func chatRoomRow(_ room: AppState.ChooserChatRoom, hasNamesake: Bool) -> Void {
        let icons = SystemIconTextures.shared
        let isSelected = state.selectedChatRoomID == room.id
        let textColor = UI.platinumRowTextColor(selected: isSelected)
        let people = state.peopleCount(in: room)
        // The icon tells the Lobby and the room of this computer from the others.
        let (icon, name, detail): (ImTextureID, String, String) = switch room {
        case .lobby:
            (icons.peers16, room.displayName, "The room that you share with your peers and their peers.")
        case .network(let found) where state.chatRoomService.isOwn(found):
            (icons.monitor16, room.displayName, "The room on this computer.")
        case .network(let found) where hasNamesake && !found.interface.isEmpty:
            (icons.chat16, "\(room.displayName) (\(NetworkInterfaceDisplay.shortLabel(for: found.interface)))", "")
        case .network:
            (icons.chat16, room.displayName, "")
        }

        ListTableRow(selected: isSelected)
        TableNextColumn()
        Image(textureID: icon, size: ImVec2(16, 16))
        SameLine(spacing: 5)
        Selectable(
            "\(name)##chat_\(room.id)", selected: .constant(isSelected),
            flags: ImGuiSelectableFlags(
                ImGuiSelectableFlags_SpanAllColumns.rawValue | ImGuiSelectableFlags_AllowOverlap.rawValue
                    | ImGuiSelectableFlags_AllowDoubleClick.rawValue
            )
        ) { [self] in
            state.selectedChatRoomID = room.id
        }
        .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textColor)
        .onDoubleClicked { [self] in
            state.selectedChatRoomID = room.id
            state.openChatRoom(room)
        }
        .onReturnKey { [self] in
            state.selectedChatRoomID = room.id
            state.openChatRoom(room)
        }
        .contextMenu { [self] in
            MenuItem("Join") { [self] in
                state.selectedChatRoomID = room.id
                state.openChatRoom(room)
            }
            switch room {
            case .lobby:
                MenuItem("Chat Settings...") { [self] in state.openSettingsWindow(.chat) }
            case .network(let found) where state.chatRoomService.isOwn(found):
                MenuItem("Chat Activity...") { [self] in state.openActivityWindow(of: state.chatRoomService) }
                MenuItem("Chat Settings...") { [self] in state.openSettingsWindow(.chat) }
            case .network:
                let _ = ()
            }
        }
        .tooltip(detail)

        TableNextColumn()
        Text(people.map(String.init) ?? "")
            .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textColor)
    }
    // MARK: - Unified Remote Control Computer List (ANA/ARD + Program Linking)

    @UIBuilder private func renderRemoteControlList(width: Float, height: Float) -> Void {
        let hosts = state.remoteControlHosts
        let selectedHost = state.selectedRemoteControlHost

        if hosts.isEmpty {
            ListWell(
                "##chooser_rc_empty",
                size: ImVec2(width, height),
                padding: ImVec2(6, 4)
            ) { [self] in
                if state.isDiscoveringRemoteControl {
                    TextDisabled("Looking for Remote Control computers...")
                } else {
                    TextDisabled("No Remote Control computers have been found.")
                    TextDisabled("Right-click to Refresh or Add IP...")
                    if !ana.discoveryError.isEmpty {
                        Spacing()
                        ErrorText(ana.discoveryError)
                    }
                }
                PopupContextWindow("##chooser_rc_empty_ctx", allowOverItems: true) { [self] in
                    MenuItem("Add IP...") {
                        ana.connectIPProtocol = 0
                        ana.connectIPHostDraft = ""
                        ana.connectIPPortDraft = "3283"
                        ana.showConnectIPModal = true
                    }
                    MenuItem("Refresh", enabled: !state.isDiscoveringRemoteControl) {
                        state.refreshRemoteControlHosts()
                    }
                }
            }
        } else {
            var countsByName: [String: Int] = [:]
            for h in hosts {
                countsByName[h.name.lowercased(), default: 0] += 1
            }

            ListTable(
                "##chooser_rc_table",
                columns: 3,
                size: ImVec2(width, height)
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

                    ListTableRow(selected: isSel)

                    TableNextColumn()
                    Image(textureID: state.resolvedChooserRemoteHostIcon(for: host), size: ImVec2(14, 14))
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
            lines.append("ANA / ARD: \(summary), \(ana.addressString) (\(iface))\(locked)")
        }
        if let tbEP = host.timbuktuEndpoint {
            let transport = tbEP.isIP
                ? "TCP/IP (UDP \(tbEP.port ?? 407))"
                : (tbEP.interface.isEmpty ? "AppleTalk ATP/ADSP" : NetworkInterfaceDisplay.shortLabel(for: tbEP.interface))
            lines.append("Timbuktu: \(tbEP.addressString) (\(transport)), \(tbEP.statusText)")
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
                tb.promptFlashNote(to: tbEntry)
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
                tb.promptFlashNote(to: tbEntry)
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
        Separator()
        MenuItem("Get Info", shortcut: "Cmd+I") { [self] in
            state.openGetInfoForChooserRemoteControlHost(host)
        }
        MenuItem("Add IP...") { [self] in
            ana.connectIPProtocol = 0
            ana.connectIPHostDraft = ""
            ana.connectIPPortDraft = "3283"
            ana.showConnectIPModal = true
        }
        MenuItem("Refresh", enabled: !state.isDiscoveringRemoteControl) { [self] in
            state.refreshRemoteControlHosts()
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
            ana.openMessageDialog(for: machine)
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
                ana.openLockDialog(for: machine)
            }
        }
        Separator()
        MenuItem("Copy Items...") { [self] in
            ana.openCopyItemsModal(for: machine)
        }
        MenuItem("Open Application...") { [self] in
            ana.openLaunchDialog(for: machine)
        }
        MenuItem("Quit Applications...") { [self] in
            ana.openQuitAppsModal(for: machine)
        }
        MenuItem("Empty Trash...") { [self] in
            ana.confirm(.emptyTrash, for: machine)
        }
        MenuItem("Log Out User...") { [self] in
            ana.confirm(.logoutUser, for: machine)
        }
        Separator()
        MenuItem("Sleep Computer...") { [self] in
            ana.confirm(.power(.sleep), for: machine)
        }
        MenuItem("Restart Computer...") { [self] in
            ana.confirm(.power(.restart), for: machine)
        }
        MenuItem("Shut Down Computer...") { [self] in
            ana.confirm(.power(.shutDown), for: machine)
        }
    }

    // MARK: - Keyboard & Selection Actions

    private func handlePrimaryEnterAction(service: ChooserServiceKind, rows: [ChooserServerRow]) {
        switch service {
        case .appleShare:
            if canConnectServer(rows: rows) {
                handleConnectServer(rows: rows)
            }
        case .printers:
            if state.chooserPrinters.selected != nil && !state.chooserPrinters.isPrinting {
                state.chooserPrinters.chooseAndPrintFile()
            }
        case .remoteControl:
            guard !isAnyANAModalOpen, let host = state.selectedRemoteControlHost else { return }
            handlePrimaryRemoteControlAction(for: host)
        case .chat:
            state.openSelectedChatRoom()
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

    private func moveChatRoomSelection(delta: Int) {
        let count = state.chooserChatRooms.count
        guard count > 0 else { return }
        let current = Int(state.selectedChatRoomIndex)
        let next = current < 0 ? (delta > 0 ? 0 : count - 1) : max(0, min(count - 1, current + delta))
        state.selectedChatRoomIndex = Int32(next)
    }

    private func movePrinterSelection(delta: Int) {
        let count = state.chooserPrinters.printers.count
        guard count > 0 else { return }
        let current = Int(state.chooserPrinters.selectedIndex)
        let next: Int
        if current >= 0 && current < count {
            next = max(0, min(count - 1, current + delta))
        } else {
            next = delta > 0 ? 0 : count - 1
        }
        state.chooserPrinters.select(at: Int32(next))
    }

    private func moveSelection(in rows: [ChooserServerRow], delta: Int) {
        let selectableIndices = rows.indices.filter { rows[$0].isSelectable }
        guard !selectableIndices.isEmpty else { return }
        let current = Int(state.chooserServers.selectedIndex)
        if let pos = selectableIndices.firstIndex(of: current) {
            let nextPos = max(0, min(selectableIndices.count - 1, pos + delta))
            state.chooserServers.selectedIndex = Int32(selectableIndices[nextPos])
        } else {
            state.chooserServers.selectedIndex = Int32(delta > 0 ? selectableIndices.first! : selectableIndices.last!)
        }
    }

    private func moveSelectionToEdge(service: ChooserServiceKind, rows: [ChooserServerRow], toStart: Bool) {
        switch service {
        case .appleShare:
            let selectableIndices = rows.indices.filter { rows[$0].isSelectable }
            guard let target = toStart ? selectableIndices.first : selectableIndices.last else { return }
            state.chooserServers.selectedIndex = Int32(target)
        case .printers:
            let count = state.chooserPrinters.printers.count
            guard count > 0 else { return }
            state.chooserPrinters.select(at: Int32(toStart ? 0 : count - 1))
        case .remoteControl:
            let hosts = state.remoteControlHosts
            guard let target = toStart ? hosts.first : hosts.last else { return }
            state.selectRemoteControlHost(target)
        case .chat:
            state.selectedChatRoomIndex = toStart ? 0 : Int32(state.chooserChatRooms.count) - 1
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
                            currentIndex: Int(state.chooserServers.selectedIndex)
                        ) {
                            state.chooserServers.selectedIndex = Int32(match)
                        }
                    case .printers:
                        let labels = state.chooserPrinters.printers.map(\.displayName)
                        if let match = KeyboardNavState.shared.matchListTypeAhead(
                            listID: 0xC005_0002,
                            typed: typed,
                            labels: labels,
                            isSelectable: { _ in true },
                            currentIndex: Int(state.chooserPrinters.selectedIndex)
                        ) {
                            state.chooserPrinters.select(at: Int32(match))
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
                    case .chat:
                        if let match = KeyboardNavState.shared.matchListTypeAhead(
                            listID: 0xC005_0004,
                            typed: typed,
                            labels: state.chooserChatRooms.map(\.displayName),
                            isSelectable: { _ in true },
                            currentIndex: Int(state.selectedChatRoomIndex)
                        ) {
                            state.selectedChatRoomIndex = Int32(match)
                        }
                    }
                }()
            }
        }
    }

    private func canConnectServer(rows: [ChooserServerRow]) -> Bool {
        let idx = Int(state.chooserServers.selectedIndex)
        guard idx >= 0, idx < rows.count else { return false }
        return rows[idx].isSelectable
    }

    private func handleConnectServer(rows: [ChooserServerRow]) {
        let idx = Int(state.chooserServers.selectedIndex)
        guard idx >= 0, idx < rows.count else { return }
        switch rows[idx] {
        case .discovered(let server):
            guard !server.isUnavailable else { return }
            guard let selection = state.serverSelection(for: server) else {
                state.showError(title: "No Network Interface", message: "No active network interface is available.")
                return
            }
            state.login.begin(for: selection)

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
        state.chooserServers.clearSelection()
        state.savedServerStore.deferredRemove(key: key)
    }
}
