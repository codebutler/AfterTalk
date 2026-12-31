// AppleTalkToolsScreen.swift
// AfterTalkGUI
//
// Resizable Classic Mac OS 9 Platinum InterPoll-style AppleTalk diagnostics &
// network inspection utility with CDEF 8 tabs, shared EtherTalk/LToUDP/AURP
// transport selector, and multi-column Geneva tables:
// - Zones & NBP: Multi-zone NBP entity browser (`=:=`), type/text filters,
//   sortable entity table, and live AEP Echo / Ping test per node
// - Routing Table: Read-only snapshot of active AppleTalkRouter RTMP & ZIP tables
// - MacIP Leases: Read-only snapshot of active MacIPGateway IPv4-to-AppleTalk leases
// - Resolve: NBP name & AARP MAC lookup (`aft talk resolve`)
// - Ping: Standalone AppleTalk Echo Protocol ping (`aft talk ping`)
// - Packet Monitor: Live AppleTalk protocol dissector (`aft talk sniff`)

import Foundation
import CImGui
import SwiftImGui
import AppleTalkCore
import AppleTalkRouter
import MacIPGateway

@MainActor
struct AppleTalkToolsScreen: Screen {
    let appState: AppState

    private var inspector: AppleTalkInspectorService { appState.networkInspector }
    private var resolver: AppleTalkResolverService { appState.resolverService }
    private var pingService: AppleTalkPingService { appState.pingService }
    private var monitor: AppleTalkPacketMonitorService { appState.packetMonitor }
    private var routerService: AppleTalkRouterService { appState.routerService }
    private var macipService: MacIPGatewayService { appState.macIPGatewayService }

    private let windowFlags = ImGuiWindowFlags(
        ImGuiWindowFlags_NoScrollbar.rawValue |
        ImGuiWindowFlags_NoScrollWithMouse.rawValue
    )

    private let sortableTableFlags: Int32 = Int32(
        PlatinumForm.tableFlags |
        Int32(ImGuiTableFlags_Sortable.rawValue)
    )

    @UIBuilder var body: Void {
        Window("AppleTalk Tools\(AfterTalkWindowID.appleTalkTools)",
               open: appState.$showAppleTalkTools,
               size: ImVec2(900, 620),
               sizeCondition: .firstUseEver,
               minSize: ImVec2(760, 500),
               maxSize: ImVec2(1440, 1080),
               flags: windowFlags) { [self] in
            OnWindowFocused { [self] in appState._focusedWindow = .appleTalkTools }

            let ifaceBinding = Binding<String>(
                get: {
                    if !resolver.selectedInterface.isEmpty && appState.links.interfaces.contains(resolver.selectedInterface) {
                        return resolver.selectedInterface
                    }
                    return appState.links.defaultInterface
                },
                set: { newBSD in
                    resolver.selectedInterface = newBSD
                }
            )
            let activeIface = ifaceBinding.value

            KeyboardShortcut(ImGuiKey(ImGuiKey_Enter.rawValue), suppressWhenControlFocused: true) { [self] in
                handleEnterShortcut(ifaceName: activeIface)
            }
            KeyboardShortcut(ImGuiKey(ImGuiKey_KeypadEnter.rawValue), suppressWhenControlFocused: true) { [self] in
                handleEnterShortcut(ifaceName: activeIface)
            }

            // Shared top bar: Transport (EtherTalk / LToUDP / AURP) + router summary
            renderTransportBar(ifaceBinding: ifaceBinding)

            Spacing()

            PlatinumTabView(
                "##at_tools_tabs",
                tabs: ["Zones & NBP", "Routing Table", "MacIP Leases", "Resolve", "Ping", "Packet Monitor"],
                selection: resolver.$selectedTabIndex,
                width: 0,
                height: -2
            ) { [self] in
                switch resolver.selectedTabIndex {
                case 0:
                    renderZonesAndNBPTab(ifaceName: activeIface)
                case 1:
                    renderRoutingTableTab()
                case 2:
                    renderMacIPLeasesTab()
                case 3:
                    renderResolveTab(ifaceName: activeIface)
                case 4:
                    renderPingTab(ifaceName: activeIface)
                default:
                    renderPacketMonitorTab(ifaceName: activeIface)
                }
            }
        }
    }

    // MARK: - Shared Transport Bar (EtherTalk / LToUDP / AURP)

    @UIBuilder private func renderTransportBar(ifaceBinding: Binding<String>) -> Void {
        ContentRegion { [self] avail in
            let originX = UI.cursorPos.x
            let transports = AppleTalkToolTransportMode.available(on: appState.mountLabels)
            let transportIndex = Binding<Int32>(
                get: { Int32(transports.firstIndex(of: resolver.activeTransportMode) ?? 0) },
                set: { resolver.transportMode = transports[max(0, min(Int($0), transports.count - 1))].rawValue }
            )
            Text("Transport:").alignTextToFramePadding()
            SameLine(spacing: 6)
            SetNextItemWidth(104)
            Combo("##at_tool_transport", currentItem: transportIndex, items: transports.map(\.label))
            SameLine(spacing: 12)

            switch resolver.activeTransportMode {
            case .etherTalk:
                Text("Interface:").alignTextToFramePadding()
                SameLine(spacing: 6)
                NetworkInterfacePicker(
                    "##at_tool_iface",
                    items: appState.links.interfaceItems,
                    selectedBSDName: ifaceBinding,
                    width: 240
                )
            case .ltoUDP:
                Text("Group:").alignTextToFramePadding()
                SameLine(spacing: 6)
                SetNextItemWidth(136)
                InputText("##at_ltoudp_group", text: resolver.$ltoUDPGroup)
                SameLine(spacing: 10)
                Text("Port:").alignTextToFramePadding()
                SameLine(spacing: 6)
                SetNextItemWidth(58)
                InputText("##at_ltoudp_port", text: resolver.$ltoUDPPort)
            case .aurp:
                let _ = {
                    if resolver.aurpPeerHost.isEmpty, let firstPeer = appState.aurpPeers.first {
                        resolver.aurpPeerHost = firstPeer
                    }
                }()
                Text("Peer:").alignTextToFramePadding()
                SameLine(spacing: 6)
                SetNextItemWidth(180)
                InputTextWithHint("##at_aurp_peer", hint: "host or host:387", text: resolver.$aurpPeerHost)
                SameLine(spacing: 10)
                Text("Local Port:").alignTextToFramePadding()
                SameLine(spacing: 6)
                SetNextItemWidth(58)
                InputText("##at_aurp_local_port", text: resolver.$aurpLocalPort)
            }

            let routerText = inspector.routerSummaryText
            if !routerText.isEmpty && avail.x >= 720 {
                GenevaScope {
                    let summaryW = UI.calcTextSize(routerText).x
                    let targetX = originX + avail.x - summaryW
                    if targetX >= UI.cursorPos.x + 12 {
                        SameLine(spacing: 0)
                        SetCursorPosX(targetX)
                        Caption(routerText).alignTextToFramePadding()
                    }
                }
            }
        }
    }

    // MARK: - Tab 0: InterPoll Zones & NBP Inspector + Live AEP Echo Test

    @UIBuilder private func renderZonesAndNBPTab(ifaceName: String) -> Void {
        let filtered = inspector.filteredEntities
        let totalCount = inspector.inspection.entities.count
        let typeChoices = inspector.typeFilterChoices

        // Top control row: Refresh/Stop, Watch, Type filter combo, Search filter
        ContentRegion { [self] avail in
            let originX = UI.cursorPos.x
            if inspector.isScanning {
                Button("Stop", size: ImVec2(76, 0)) { [self] in
                    inspector.stopScan()
                }
            } else {
                Button("Refresh", size: ImVec2(76, 0)) { [self] in
                    startInspectorScan(ifaceName: ifaceName)
                }
            }

            SameLine(spacing: 10)
            Checkbox("Watch", value: inspector.$watchMode)

            SameLine(spacing: 14)
            Text("Type:").alignTextToFramePadding()
            SameLine(spacing: 6)
            let typeIndexBinding = Binding<Int32>(
                get: { inspector.selectedTypeFilterIndex },
                set: { newIdx in inspector.selectTypeFilter(at: newIdx) }
            )
            Combo(
                "##nbp_type_filter",
                currentItem: typeIndexBinding,
                items: typeChoices
            )
            .itemWidth(148)

            let searchW: Float = max(130, min(220, avail.x - 420))
            if avail.x >= 540 {
                SameLine(spacing: 0)
                SetCursorPosX(max(UI.cursorPos.x + 10, originX + avail.x - searchW))
            }
            SetNextItemWidth(searchW)
            InputTextWithHint("##nbp_search", hint: "Filter name, type, address...", text: inspector.$searchText)
        }

        // Status / Error line
        if !inspector.errorMessage.isEmpty {
            Text(inspector.errorMessage)
                .wrapped()
                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), UI.platinumErrorTextColor)
        } else {
            let summaryText: String = {
                if !inspector.statusMessage.isEmpty {
                    if filtered.count != totalCount && totalCount > 0 {
                        return "\(inspector.statusMessage) Showing \(filtered.count) of \(totalCount)."
                    }
                    return inspector.statusMessage
                }
                return "Click Refresh to discover AppleTalk zones and all NBP entities (=:=)."
            }()
            Caption(summaryText)
        }

        Spacing()

        // Main split area: top InterPoll Zones + NBP Entities table, bottom AEP Echo Test box
        ContentRegion { [self] avail in
            let aepPanelH: Float = 168
            let splitH = max(150, avail.y - aepPanelH - 8)
            let zonePaneW: Float = min(204, max(156, floor(avail.x * 0.24)))
            let entityPaneW = max(240, avail.x - zonePaneW - 8)

            // Left pane: AppleTalk Zones list (including All Zones (*))
            Group { [self] in
                Text("AppleTalk Zones")
                let zones = inspector.zoneOptions
                let zoneSelection = Binding<Int32>(
                    get: { inspector.selectedZoneIndex },
                    set: { newIdx in inspector.selectZone(at: newIdx) }
                )
                Child(
                    "##inspector_zones_list",
                    size: ImVec2(zonePaneW, max(90, splitH - 20)),
                    childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)
                ) {
                    ListFontScope {
                        SelectableList(count: zones.count, selection: zoneSelection) { i in
                            let opt = zones[i]
                            Image(textureID: SystemIconTextures.shared.appleTalk16, size: ImVec2(14, 14))
                            SameLine(spacing: 5)
                            Text(opt.rowLabel)
                        }
                    }
                }
                .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
            }

            SameLine(spacing: 8)

            // Right pane: Sortable per-zone NBP Entity Table
            Group { [self] in
                let zoneHeading: String = {
                    if inspector.selectedZone == NBPZoneInspectionResult.allZonesSentinel {
                        return "NBP Entities — All Zones (\(filtered.count))"
                    }
                    return "NBP Entities — \(inspector.selectedZone) (\(filtered.count))"
                }()
                Text(zoneHeading)

                let tableH = max(90, splitH - 20)
                if filtered.isEmpty {
                    Child(
                        "##inspector_entities_empty",
                        size: ImVec2(entityPaneW, tableH),
                        childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)
                    ) { [self] in
                        if inspector.isScanning {
                            TextDisabled("Querying zones and NBP entities on \(NetworkInterfaceDisplay.shortLabel(for: ifaceName))...")
                        } else if totalCount == 0 {
                            TextDisabled("No NBP entities discovered yet. Click Refresh to query =:= across all zones.")
                        } else {
                            TextDisabled("No NBP entities match the selected zone, type, or text filter.")
                        }
                    }
                    .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
                } else {
                    ListFontScope { [self] in
                        Table(
                            "##inspector_entities_table",
                            columns: 4,
                            flags: sortableTableFlags,
                            outerSize: ImVec2(entityPaneW, tableH)
                        ) { [self] in
                            TableSetupColumn(
                                "Name",
                                flags: ImGuiTableColumnFlags(
                                    ImGuiTableColumnFlags_WidthStretch.rawValue |
                                    ImGuiTableColumnFlags_DefaultSort.rawValue |
                                    ImGuiTableColumnFlags_PreferSortAscending.rawValue
                                ),
                                initWidthOrWeight: 0.34,
                                userId: UInt32(NBPEntitySortField.name.rawValue)
                            )
                            TableSetupColumn(
                                "Type",
                                flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue),
                                initWidthOrWeight: 0.25,
                                userId: UInt32(NBPEntitySortField.type.rawValue)
                            )
                            TableSetupColumn(
                                "Zone",
                                flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue),
                                initWidthOrWeight: 0.21,
                                userId: UInt32(NBPEntitySortField.zone.rawValue)
                            )
                            TableSetupColumn(
                                "Address",
                                flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue),
                                initWidthOrWeight: 98,
                                userId: UInt32(NBPEntitySortField.address.rawValue)
                            )
                            TableSetupScrollFreeze(cols: 0, rows: 1)
                            TableHeadersRow()

                            OnTableSortSpecs { [self] colID, ascending in
                                let newField = NBPEntitySortField(rawValue: Int(colID)) ?? .name
                                if newField != inspector.sortField || ascending != inspector.sortAscending {
                                    inspector.sortField = newField
                                    inspector.sortAscending = ascending
                                }
                            }

                            ForEachIndex(0..<filtered.count) { [self] i in
                                let entity = filtered[i]
                                let isSelected = inspector.selectedEntityID == entity.id
                                let textCol = UI.platinumRowTextColor(selected: isSelected)

                                TableNextRow()
                                if isSelected {
                                    TableSetBgColor(
                                        target: ImGuiTableBgTarget(ImGuiTableBgTarget_RowBg0.rawValue),
                                        color: UI.platinumRowHighlightU32()
                                    )
                                }

                                TableNextColumn()
                                Image(textureID: iconTexture(for: entity), size: ImVec2(14, 14))
                                SameLine(spacing: 5)
                                let selFlags = ImGuiSelectableFlags(
                                    ImGuiSelectableFlags_SpanAllColumns.rawValue |
                                    ImGuiSelectableFlags_AllowOverlap.rawValue
                                )
                                let selBinding = Binding<Bool>(
                                    get: { isSelected },
                                    set: { if $0 { inspector.selectedEntityID = entity.id } }
                                )
                                Selectable("\(entity.object)##insp_\(i)", selected: selBinding, flags: selFlags)
                                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)
                                    .onDoubleClicked { [self] in
                                        if AppleTalkNameCodec.equalsCaseInsensitive(entity.type, "AFPServer") {
                                            connectToEntity(entity, fallbackInterface: ifaceName)
                                        }
                                    }

                                TableNextColumn()
                                Text(entity.type).styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)

                                TableNextColumn()
                                Text(entity.zone).styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)

                                TableNextColumn()
                                Text(entity.addressString).styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)
                            }
                        }
                        .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
                        .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), UI.platinumTableRowBgColor)
                        .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), UI.platinumTableRowAltBgColor)
                    }
                }
            }

            Spacing()

            // Bottom panel: Live AEP Echo / Ping Test for selected node
            renderAEPEchoPanel(width: avail.x, ifaceName: ifaceName)
        }
    }

    @UIBuilder private func renderAEPEchoPanel(width: Float, ifaceName: String) -> Void {
        let selected = inspector.selectedEntity
        let canConnect = selected.map { AppleTalkNameCodec.equalsCaseInsensitive($0.type, "AFPServer") } ?? false
        let innerW = max(260, width - 20)

        PlatinumGroupBox("AEP Echo Test (Socket 4)", width: width) { [self] in
            // Row 1: Selected node action header + Ping / Continuous / Stop + Copy Addr + Connect
            let originX = UI.cursorPos.x
            if let entity = selected {
                Text("Selected: \(entity.object), \(entity.addressString) (\(entity.type))")
                    .alignTextToFramePadding()
            } else {
                TextDisabled("No node selected").alignTextToFramePadding()
            }

            let pingW: Float = 72
            let contW: Float = 86
            let copyW: Float = 98
            let connW: Float = 84
            let controlsW = pingW + 6 + contW + 10 + copyW + 6 + connW + 3

            SameLine(spacing: 0)
            SetCursorPosX(max(UI.cursorPos.x + 12, originX + innerW - controlsW))

            if inspector.isPinging {
                Button("Stop", size: ImVec2(pingW, 0)) { [self] in
                    inspector.stopPing()
                }
                SameLine(spacing: 6)
                BeginDisabled(true) {
                    Button("Continuous", size: ImVec2(contW, 0)) {}
                }
            } else {
                BeginDisabled(selected == nil) { [self] in
                    Button("Ping (4)", size: ImVec2(pingW, 0)) { [self] in
                        if let e = selected {
                            startInspectorPing(entity: e, fallbackInterface: ifaceName, count: 4)
                        }
                    }
                    SameLine(spacing: 6)
                    Button("Continuous", size: ImVec2(contW, 0)) { [self] in
                        if let e = selected {
                            startInspectorPing(entity: e, fallbackInterface: ifaceName, count: nil)
                        }
                    }
                }
            }

            SameLine(spacing: 10)
            BeginDisabled(selected == nil) { [self] in
                Button("Copy Addr", size: ImVec2(copyW, 0)) { [self] in
                    if let e = selected { resolver.copyToClipboard(e.addressString) }
                }
            }

            SameLine(spacing: 6)
            BeginDisabled(!canConnect) { [self] in
                Button("Connect...", size: ImVec2(connW, 0)) { [self] in
                    if let e = selected { connectToEntity(e, fallbackInterface: ifaceName) }
                }
                .isDefault(canConnect)
            }

            // Row 2: Live AEP statistics line — always explicitly labeled with the actually pinged target
            // so selecting another entity in the table never misattributes retained ping results.
            let targetPrefix = inspector.pingTargetLabel.isEmpty ? "" : "Target: \(inspector.pingTargetLabel), "
            if !inspector.pingError.isEmpty {
                GenevaScope {
                    Text("\(targetPrefix)\(inspector.pingError)")
                        .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), UI.platinumErrorTextColor)
                }
            } else if let stats = inspector.pingStatistics {
                Caption("\(targetPrefix)\(inspector.formatPingStatsSummary(stats))")
            } else if !inspector.pingStatus.isEmpty {
                Caption("\(targetPrefix)\(inspector.pingStatus)")
            } else {
                Caption("Sent: 0, Received: 0, Loss: 0.0%. Select a node and click Ping to test AEP latency.")
            }

            // Row 3: Compact live reply log
            Child(
                "##aep_ping_replies",
                size: ImVec2(innerW, 76),
                childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)
            ) { [self] in
                if inspector.pingReplies.isEmpty {
                    TextDisabled("AEP Echo replies (sequence number, responder address, and RTT ms) appear here.")
                } else {
                    MonospaceScope { [self] in
                        ForEachIndex(inspector.pingReplies.indices) { i in
                            let reply = inspector.pingReplies[i]
                            let line = inspector.formatPingReplyLine(reply)
                            if reply.succeeded {
                                Text(line)
                            } else {
                                Text(line)
                                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), UI.platinumErrorTextColor)
                            }
                        }
                        if inspector.isPinging {
                            ScrollHereY(1.0)
                        }
                    }
                }
            }
            .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
        }
    }

    // MARK: - Tab 1: Active AppleTalkRouter RTMP & ZIP Tables

    @UIBuilder private func renderRoutingTableTab() -> Void {
        let snap = routerService.snapshot

        ContentRegion { [self] avail in
            let originX = UI.cursorPos.x
            let btnLabel = "Router Activity..."
            let btnW: Float = max(140, ceil(UI.calcTextSize(btnLabel).x + 28))
            Image(textureID: SystemIconTextures.shared.appleTalk32, size: ImVec2(32, 32))
            SameLine(spacing: 10)
            Group {
                if snap.isRunning {
                    Text("AppleTalk Router is active.")
                    let summary = "\(PlatinumForm.plural(snap.ports.count, "port")), \(PlatinumForm.plural(snap.routes.count, "route")), \(PlatinumForm.plural(snap.zones.count, "zone")), Forwarded: \(snap.stats.totalForwarded), Dropped: \(snap.stats.totalDropped)"
                    Caption(summary)
                } else {
                    Text("AppleTalk Router is off.")
                    Caption("Start the built-in Phase 2 router to inspect live RTMP routes and ZIP zone mappings.")
                }
            }
            SameLine(spacing: 0)
            SetCursorPosX(max(UI.cursorPos.x + 12, originX + avail.x - btnW))
            Button(btnLabel, size: ImVec2(btnW, 0)) { [self] in
                appState.openRouterActivityWindow()
            }
        }

        Spacing()

        ContentRegion { avail in
            let rtmpH = max(120, floor((avail.y - 46) * 0.56))
            let zipH = max(96, avail.y - rtmpH - 46)

            Text("RTMP Routing Table (\(snap.routes.count))")
            if snap.routes.isEmpty {
                Child(
                    "##insp_rtmp_empty",
                    size: ImVec2(-1, rtmpH),
                    childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)
                ) {
                    TextDisabled(
                        snap.isRunning
                            ? "No RTMP routes learned yet."
                            : "AppleTalk Router is off. Open Network > AppleTalk Router to view active RTMP routing entries."
                    )
                }
                .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
            } else {
                ListFontScope {
                    Table(
                        "##insp_rtmp_table",
                        columns: 6,
                        flags: PlatinumForm.tableFlags,
                        outerSize: ImVec2(-1, rtmpH)
                    ) {
                        TableSetupColumn("Network", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 92)
                        TableSetupColumn("Port", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.34)
                        TableSetupColumn("Next Hop", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 82)
                        TableSetupColumn("Hops", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 46)
                        TableSetupColumn("State", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 68)
                        TableSetupColumn("Zones", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.30)
                        TableSetupScrollFreeze(cols: 0, rows: 1)
                        TableHeadersRow()

                        ForEachIndex(0..<snap.routes.count) { i in
                            let r = snap.routes[i]
                            TableNextRow()
                            TableNextColumn()
                            Text(r.networkDisplay)

                            TableNextColumn()
                            Text(r.portID)

                            TableNextColumn()
                            Text(r.nextHopDisplay)

                            TableNextColumn()
                            Text("\(r.hops)")

                            TableNextColumn()
                            if r.state == .good {
                                Text(r.state.rawValue)
                            } else {
                                Text(r.state.rawValue)
                                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), UI.platinumWarningTextColor)
                            }

                            TableNextColumn()
                            Text(r.zones.isEmpty ? "Querying..." : r.zones.joined(separator: ", "))
                        }
                    }
                    .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
                    .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), UI.platinumTableRowBgColor)
                    .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), UI.platinumTableRowAltBgColor)
                }
            }

            Spacing()

            Text("ZIP Zone Information Table (\(snap.zones.count))")
            if snap.zones.isEmpty {
                Child(
                    "##insp_zip_empty",
                    size: ImVec2(-1, zipH),
                    childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)
                ) {
                    TextDisabled(
                        snap.isRunning
                            ? "No ZIP zone mappings learned yet."
                            : "ZIP zone-to-network mappings appear here when AppleTalk Router is running."
                    )
                }
                .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
            } else {
                ListFontScope {
                    Table(
                        "##insp_zip_table",
                        columns: 3,
                        flags: PlatinumForm.tableFlags,
                        outerSize: ImVec2(-1, zipH)
                    ) {
                        TableSetupColumn("Zone", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.32)
                        TableSetupColumn("Networks", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.30)
                        TableSetupColumn("Ports", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.38)
                        TableSetupScrollFreeze(cols: 0, rows: 1)
                        TableHeadersRow()

                        ForEachIndex(0..<snap.zones.count) { i in
                            let z = snap.zones[i]
                            TableNextRow()
                            TableNextColumn()
                            Image(textureID: SystemIconTextures.shared.appleTalk16, size: ImVec2(14, 14))
                            SameLine(spacing: 5)
                            Text(z.zoneName)

                            TableNextColumn()
                            let netsText = z.networks.map {
                                $0.start == $0.end ? "\($0.start)" : "\($0.start)–\($0.end)"
                            }.joined(separator: ", ")
                            Text(netsText)

                            TableNextColumn()
                            Text(z.portIDs.joined(separator: ", "))
                        }
                    }
                    .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
                    .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), UI.platinumTableRowBgColor)
                    .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), UI.platinumTableRowAltBgColor)
                }
            }
        }
    }

    // MARK: - Tab 2: Active MacIP Gateway Leases

    @UIBuilder private func renderMacIPLeasesTab() -> Void {
        let snap = macipService.snapshot

        ContentRegion { [self] avail in
            let originX = UI.cursorPos.x
            let btnW: Float = 136
            Image(textureID: SystemIconTextures.shared.appleTalk32, size: ImVec2(32, 32))
            SameLine(spacing: 10)
            Group {
                if snap.isRunning {
                    let addrText = snap.boundAddress.map { "\($0.network).\($0.node).\($0.socket)" } ?? "—"
                    Text("MacIP Gateway \"\(snap.gatewayName)\" is active (\(addrText)).")
                    let totalFlows = snap.activeTCPConnections + snap.activeUDPFlows
                    Caption(
                        "Gateway \(snap.gatewayIP), Subnet \(snap.subnet), DNS \(snap.dnsServer), \(PlatinumForm.plural(snap.leases.count, "lease")), \(PlatinumForm.plural(totalFlows, "flow"))"
                    )
                } else {
                    Text("MacIP Gateway is off.")
                    Caption("Enable MacIP Gateway in Settings > MacIP to assign IPv4 addresses to Classic Macs.")
                }
            }
            SameLine(spacing: 0)
            SetCursorPosX(max(UI.cursorPos.x + 12, originX + avail.x - btnW))
            Button("MacIP Settings...", size: ImVec2(btnW, 0)) { [self] in
                appState.openMacIPSettingsWindow()
            }
        }

        Spacing()

        if !snap.isRunning || snap.leases.isEmpty {
            Child(
                "##insp_macip_empty",
                size: ImVec2(-1, -4),
                childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)
            ) {
                if snap.isRunning {
                    TextDisabled("No Classic Mac clients have acquired a MacIP IPv4 lease yet.")
                    TextDisabled("Configure MacTCP or Open Transport TCP/IP on a Classic Mac to use AppleTalk (MacIP) and select \"\(snap.gatewayName)\".")
                } else {
                    TextDisabled("MacIP Gateway is not running.")
                    TextDisabled("Click MacIP Settings... above to start the gateway and inspect active IPv4-to-AppleTalk leases here.")
                }
            }
            .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
        } else {
            let now = Date()
            GenevaScope {
                let rxBytes = Formatters.formatSize(Int64(min(snap.totalBytesRx, UInt64(Int64.max))))
                let txBytes = Formatters.formatSize(Int64(min(snap.totalBytesTx, UInt64(Int64.max))))
                Text("NAT Flows: \(snap.activeTCPConnections) TCP / \(snap.activeUDPFlows) UDP, Total RX: \(snap.totalPacketsRx) pkts (\(rxBytes)), Total TX: \(snap.totalPacketsTx) pkts (\(txBytes))")
            }
            Spacing()

            ListFontScope {
                Table(
                    "##insp_macip_leases_table",
                    columns: 6,
                    flags: PlatinumForm.tableFlags,
                    outerSize: ImVec2(-1, -4)
                ) {
                    TableSetupColumn("Client IP", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 124)
                    TableSetupColumn("AppleTalk", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 102)
                    TableSetupColumn("Kind", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 74)
                    TableSetupColumn("Packets (Rx / Tx)", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 118)
                    TableSetupColumn("Traffic (Rx / Tx)", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.34)
                    TableSetupColumn("Lease Status", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.28)
                    TableSetupScrollFreeze(cols: 0, rows: 1)
                    TableHeadersRow()

                    ForEachIndex(0..<snap.leases.count) { i in
                        let lease = snap.leases[i]
                        TableNextRow()

                        TableNextColumn()
                        Image(textureID: SystemIconTextures.shared.finder16, size: ImVec2(14, 14))
                        SameLine(spacing: 5)
                        Text(lease.ipAddress.description)

                        TableNextColumn()
                        Text(lease.appleTalkAddressString)

                        TableNextColumn()
                        Text(lease.kind.displayLabel)

                        TableNextColumn()
                        Text("\(lease.packetsRx) / \(lease.packetsTx)")

                        TableNextColumn()
                        let rx = Formatters.formatSize(Int64(min(lease.bytesRx, UInt64(Int64.max))))
                        let tx = Formatters.formatSize(Int64(min(lease.bytesTx, UInt64(Int64.max))))
                        Text("\(rx) / \(tx)")

                        TableNextColumn()
                        let statusText: String = {
                            if let expires = lease.expiresAt {
                                let remaining = max(0, expires.timeIntervalSince(now))
                                return "Expires in \(PlatinumForm.formatDuration(remaining))"
                            }
                            return "Static (no expiry)"
                        }()
                        Text(statusText)
                    }
                }
                .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
                .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), UI.platinumTableRowBgColor)
                .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), UI.platinumTableRowAltBgColor)
            }
        }
    }

    // MARK: - Tab 3: Resolve Address (NBP + AARP)

    @UIBuilder private func renderResolveTab(ifaceName: String) -> Void {
        ContentRegion { avail in
            let resolveW: Float = 84
            let targetLabelW = UI.calcTextSize("Target:").x
            let fieldW = max(140, avail.x - targetLabelW - 6 - resolveW - 14)

            Text("Target:").alignTextToFramePadding()
            SameLine(spacing: 6)
            SetNextItemWidth(fieldW)
            InputTextWithHint("##at_target", hint: "Server name or 65280.128.250", text: resolver.$target)
                .onSubmit { [self] in
                    if !resolver.isResolving { startResolve(ifaceName: ifaceName) }
                }
            SameLine(spacing: 10)
            if resolver.isResolving {
                Button("Stop", size: ImVec2(resolveW, 0)) { [self] in resolver.cancel() }
            } else {
                Button("Resolve", size: ImVec2(resolveW, 0)) { [self] in
                    startResolve(ifaceName: ifaceName)
                }
                .isDefault(true)
            }
        }

        if !resolver.resolvedAddress.isEmpty || !resolver.errorMessage.isEmpty {
            Spacing()
            GenevaScope { [self] in
                if !resolver.resolvedAddress.isEmpty {
                    PlatinumKeyValueRow(label: "AppleTalk Address:", value: resolver.resolvedAddress, labelRightX: 118)
                    if !resolver.resolvedMAC.isEmpty {
                        PlatinumKeyValueRow(label: "Hardware MAC:", value: resolver.resolvedMAC, labelRightX: 118)
                    }
                } else if !resolver.errorMessage.isEmpty {
                    Text(resolver.errorMessage)
                        .wrapped()
                        .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), UI.platinumErrorTextColor)
                }
            }
        }

        Spacing()
        Child("##at_resolver_log", size: ImVec2(-1, -34),
              childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)) { [self] in
            if resolver.outputLines.isEmpty {
                TextDisabled("Enter an NBP name or AppleTalk address (65280.128.250) and click Resolve.")
            } else {
                MonospaceScope { [self] in
                    ForEachIndex(resolver.outputLines.indices) { i in
                        Text(resolver.outputLines[i]).wrapped()
                    }
                }
            }
        }
        .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)

        Spacing()
        BeginDisabled(resolver.resolvedAddress.isEmpty) { [self] in
            Button("Copy Result", size: ImVec2(104, 0)) { [self] in
                let summary = resolver.resolvedMAC.isEmpty
                    ? resolver.resolvedAddress
                    : "\(resolver.resolvedAddress) (\(resolver.resolvedMAC))"
                resolver.copyToClipboard(summary)
            }
            SameLine(spacing: 8)
            Button("Ping", size: ImVec2(72, 0)) { [self] in
                pingTargetFromOtherTab(resolver.resolvedAddress, ifaceName: ifaceName)
            }
        }
        SameLine(spacing: 8)
        Button("Clear Output", size: ImVec2(104, 0)) { [self] in
            resolver.clearOutput()
        }
    }

    // MARK: - Tab 4: Standalone AEP Ping (`aft talk ping`)

    @UIBuilder private func renderPingTab(ifaceName: String) -> Void {
        ContentRegion { avail in
            let pingW: Float = 84
            let targetLabelW = UI.calcTextSize("Target:").x
            let fieldW = max(140, avail.x - targetLabelW - 6 - pingW - 14)

            Text("Target:").alignTextToFramePadding()
            SameLine(spacing: 6)
            SetNextItemWidth(fieldW)
            InputTextWithHint("##aep_target", hint: "Server name (Mac7) or address (65280.128)", text: pingService.$target)
                .onSubmit { [self] in
                    if !pingService.isPinging { startPingTab(ifaceName: ifaceName) }
                }
            SameLine(spacing: 10)
            if pingService.isPinging {
                Button("Stop", size: ImVec2(pingW, 0)) { [self] in
                    pingService.stop()
                }
            } else {
                Button("Ping", size: ImVec2(pingW, 0)) { [self] in
                    startPingTab(ifaceName: ifaceName)
                }
                .isDefault(true)
            }
        }

        // Compact options row
        GenevaScope { [self] in
            BeginDisabled(pingService.continuous) { [self] in
                Text("Count:").alignTextToFramePadding()
                SameLine(spacing: 4)
                SetNextItemWidth(44)
                InputText("##aep_count", text: pingService.$countText)
            }
            SameLine(spacing: 8)
            Checkbox("Continuous", value: pingService.$continuous)
            SameLine(spacing: 12)
            Text("Size:").alignTextToFramePadding()
            SameLine(spacing: 4)
            SetNextItemWidth(46)
            InputText("##aep_size", text: pingService.$payloadSizeText)
            SameLine(spacing: 10)
            Text("Interval:").alignTextToFramePadding()
            SameLine(spacing: 4)
            SetNextItemWidth(44)
            InputText("##aep_interval", text: pingService.$intervalText)
            SameLine(spacing: 10)
            Text("Timeout:").alignTextToFramePadding()
            SameLine(spacing: 4)
            SetNextItemWidth(44)
            InputText("##aep_timeout", text: pingService.$timeoutText)
            SameLine(spacing: 10)
            Checkbox("Auto-scroll", value: pingService.$autoScroll)
        }

        if !pingService.errorMessage.isEmpty {
            Text(pingService.errorMessage)
                .wrapped()
                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), UI.platinumErrorTextColor)
        }

        Spacing()

        if pingService.replies.isEmpty {
            Child("##aep_replies_empty", size: ImVec2(-1, -34),
                  childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)) { [self] in
                if pingService.isPinging {
                    TextDisabled("Waiting for AEP echo replies...")
                } else {
                    TextDisabled("Enter an AppleTalk address (65280.128) or NBP name (Mac7) and click Ping.")
                }
            }
            .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
        } else {
            ListFontScope { [self] in
                Table(
                    "##aep_replies_table",
                    columns: 5,
                    flags: PlatinumForm.tableFlags,
                    outerSize: ImVec2(-1, -34)
                ) { [self] in
                    TableSetupColumn("Seq", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 48)
                    TableSetupColumn("From", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.34)
                    TableSetupColumn("Bytes", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 68)
                    TableSetupColumn("RTT", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 92)
                    TableSetupColumn("Status", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.34)
                    TableSetupScrollFreeze(cols: 0, rows: 1)
                    TableHeadersRow()

                    ForEachIndex(0..<pingService.replies.count) { [self] i in
                        let reply = pingService.replies[i]
                        let isTimeout = !reply.succeeded
                        let rowColor = isTimeout
                            ? UI.platinumErrorTextColor
                            : UI.platinumRowTextColor(selected: false)

                        TableNextRow()

                        TableNextColumn()
                        Text("\(reply.sequence)").styleColor(ImGuiCol(ImGuiCol_Text.rawValue), rowColor)

                        TableNextColumn()
                        Text(reply.responder?.description ?? reply.target.description)
                            .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), rowColor)

                        TableNextColumn()
                        Text(isTimeout ? "—" : "\(reply.ddpPayloadSize) B")
                            .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), rowColor)

                        TableNextColumn()
                        if let ms = reply.roundTripMilliseconds {
                            Text(String(format: "%.2f ms", ms))
                                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), rowColor)
                        } else {
                            Text("—").styleColor(ImGuiCol(ImGuiCol_Text.rawValue), rowColor)
                        }

                        TableNextColumn()
                        Text(isTimeout ? "Request timeout" : "Echo reply")
                            .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), rowColor)
                    }

                    if pingService.autoScroll && pingService.needsScrollToBottom {
                        ScrollHereY(1.0)
                        let _ = { pingService.needsScrollToBottom = false }()
                    }
                }
                .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
                .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), UI.platinumTableRowBgColor)
                .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), UI.platinumTableRowAltBgColor)
            }
        }

        Spacing()

        ContentRegion { [self] avail in
            let originX = UI.cursorPos.x
            BeginDisabled(pingService.replies.isEmpty) { [self] in
                Button("Copy Log", size: ImVec2(88, 0)) { [self] in
                    pingService.copyToClipboard(pingService.exportLogText())
                }
            }
            SameLine(spacing: 8)
            Button("Clear", size: ImVec2(72, 0)) { [self] in
                pingService.clear()
            }

            let statusText: String = {
                let statsLine = pingService.formattedStatsLine()
                if !statsLine.isEmpty {
                    let prefix: String
                    if pingService.isPinging {
                        prefix = "Pinging"
                    } else if pingService.statusMessage == "Stopped." {
                        prefix = "Stopped"
                    } else {
                        prefix = "Done"
                    }
                    let compactStats = statsLine.replacingOccurrences(of: "  —  ", with: ", ")
                    return "\(prefix) — \(compactStats)"
                }
                if !pingService.statusMessage.isEmpty {
                    return pingService.statusMessage
                }
                return "AEP Echo (DDP type 4, socket 4)"
            }()

            let statusW = UI.calcTextSize(statusText, font: AppFonts.geneva).x
            let targetX = max(UI.cursorPos.x + 12, originX + avail.x - statusW)
            SameLine(spacing: 0)
            SetCursorPosX(targetX)
            Caption(statusText).alignTextToFramePadding()
        }
    }

    // MARK: - Tab 5: Live Packet Monitor

    @UIBuilder private func renderPacketMonitorTab(ifaceName: String) -> Void {
        let filtered = monitor.filteredPackets
        let total = monitor.packets.count
        let countText: String = {
            if filtered.count == total {
                return PlatinumForm.plural(total, "packet")
            }
            return "\(filtered.count) of \(PlatinumForm.plural(total, "packet"))"
        }()

        // Top controls row: Start/Stop, Clear, Auto-scroll, live count, search box
        ContentRegion { avail in
            let originX = UI.cursorPos.x
            if monitor.isCapturing {
                Button("Stop", size: ImVec2(72, 0)) { [self] in
                    monitor.stop()
                }
            } else {
                Button("Start", size: ImVec2(72, 0)) { [self] in
                    startPacketMonitor(ifaceName: ifaceName)
                }
            }
            SameLine(spacing: 8)
            Button("Clear", size: ImVec2(62, 0)) { [self] in
                monitor.clear()
            }
            SameLine(spacing: 10)
            Checkbox("Auto-scroll", value: monitor.$autoScroll)
            SameLine(spacing: 10)
            Caption(countText).alignTextToFramePadding()

            let searchW: Float = max(130, min(200, avail.x - 360))
            if avail.x >= 490 {
                SameLine(spacing: 0)
                SetCursorPosX(max(UI.cursorPos.x + 10, originX + avail.x - searchW))
            }
            SetNextItemWidth(searchW)
            InputTextWithHint("##pkt_search", hint: "Filter text...", text: monitor.$searchText)
        }

        // Compact protocol filter bar
        GenevaScope { [self] in
            Text("Protocols:").alignTextToFramePadding()
            SameLine(spacing: 8)
            Checkbox("AARP", value: monitor.$filterAARP)
            SameLine(spacing: 8)
            Checkbox("RTMP", value: monitor.$filterRTMP)
            SameLine(spacing: 8)
            Checkbox("ZIP", value: monitor.$filterZIP)
            SameLine(spacing: 8)
            Checkbox("NBP", value: monitor.$filterNBP)
            SameLine(spacing: 8)
            Checkbox("ASP", value: monitor.$filterASP)
            SameLine(spacing: 8)
            Checkbox("PAP", value: monitor.$filterPAP)
            SameLine(spacing: 8)
            Checkbox("AEP", value: monitor.$filterAEP)
        }

        if !monitor.errorMessage.isEmpty {
            Text(monitor.errorMessage)
                .wrapped()
                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), UI.platinumErrorTextColor)
        }

        Spacing()

        // Main split area: top live packet table + bottom decoded details & hex dump inspector
        let selected = monitor.selectedPacket
        ContentRegion { avail in
            let bottomBarH: Float = 32
            let splitH = max(180, avail.y - bottomBarH)
            let tableH = max(108, floor(splitH * 0.50))
            let inspectorH = max(90, splitH - tableH - 6)

            if filtered.isEmpty {
                Child("##pkt_table_empty", size: ImVec2(-1, tableH),
                      childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)) { [self] in
                    if monitor.isCapturing {
                        TextDisabled("Listening for AppleTalk packets on \(NetworkInterfaceDisplay.shortLabel(for: ifaceName))...")
                    } else if monitor.packets.isEmpty {
                        TextDisabled("Click Start to capture live AppleTalk traffic on the selected transport.")
                    } else {
                        TextDisabled("No packets match the active protocol and text filters.")
                    }
                }
                .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
            } else {
                ListFontScope { [self] in
                    Table(
                        "##pkt_monitor_table",
                        columns: 7,
                        flags: PlatinumForm.tableFlags,
                        outerSize: ImVec2(-1, tableH)
                    ) { [self] in
                        TableSetupColumn("#", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 28)
                        TableSetupColumn("Time", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 82)
                        TableSetupColumn("Proto", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 44)
                        TableSetupColumn("Source", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 86)
                        TableSetupColumn("Destination", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 96)
                        TableSetupColumn("Len", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 34)
                        TableSetupColumn("Summary", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 1.0)
                        TableSetupScrollFreeze(cols: 0, rows: 1)
                        TableHeadersRow()

                        ForEachIndex(0..<filtered.count) { [self] i in
                            let pkt = filtered[i]
                            let isSelected = monitor.selectedPacketID == pkt.id
                            let textCol = UI.platinumRowTextColor(selected: isSelected)

                            TableNextRow()
                            if isSelected {
                                TableSetBgColor(
                                    target: ImGuiTableBgTarget(ImGuiTableBgTarget_RowBg0.rawValue),
                                    color: UI.platinumRowHighlightU32()
                                )
                            }

                            TableNextColumn()
                            let selFlags = ImGuiSelectableFlags(
                                ImGuiSelectableFlags_SpanAllColumns.rawValue |
                                ImGuiSelectableFlags_AllowOverlap.rawValue
                            )
                            let selBinding = Binding<Bool>(
                                get: { isSelected },
                                set: { if $0 { monitor.selectedPacketID = pkt.id } }
                            )
                            Selectable("\(pkt.id)##pkt_\(pkt.id)", selected: selBinding, flags: selFlags)
                                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)

                            TableNextColumn()
                            Text(monitor.formatTimestamp(pkt.timestamp))
                                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)

                            TableNextColumn()
                            Text(pkt.protocolKind.displayLabel)
                                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)

                            TableNextColumn()
                            Text(pkt.sourceAddress)
                                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)

                            TableNextColumn()
                            Text(pkt.destinationAddress)
                                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)

                            TableNextColumn()
                            Text("\(pkt.length)")
                                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)

                            TableNextColumn()
                            Text(pkt.summary)
                                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)
                        }

                        if monitor.autoScroll && monitor.needsScrollToBottom {
                            ScrollHereY(1.0)
                            let _ = { monitor.needsScrollToBottom = false }()
                        }
                    }
                    .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
                    .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), UI.platinumTableRowBgColor)
                    .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), UI.platinumTableRowAltBgColor)
                }
            }

            Spacing()

            // Side-by-side inspector panes: decoded fields (left) + hex/ASCII dump (right)
            let detailW = floor((avail.x - 6) * 0.46)
            let hexW = max(140, avail.x - detailW - 6)

            Child("##pkt_details", size: ImVec2(detailW, inspectorH),
                  childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)) {
                if let pkt = selected {
                    GenevaScope {
                        Text("#\(pkt.id) \(pkt.protocolKind.displayLabel) — \(pkt.summary)").wrapped()
                        Separator()
                        ForEachIndex(0..<pkt.details.count) { idx in
                            let item = pkt.details[idx]
                            Text("\(item.field): \(item.value)").wrapped()
                        }
                    }
                } else {
                    TextDisabled("Select a packet above to inspect its decoded protocol fields.")
                }
            }
            .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)

            SameLine(spacing: 6)

            Child("##pkt_hex", size: ImVec2(hexW, inspectorH),
                  childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue),
                  windowFlags: ImGuiWindowFlags(ImGuiWindowFlags_HorizontalScrollbar.rawValue)) {
                if let pkt = selected {
                    let bytesPerLine = hexW >= 500 ? 16 : 8
                    let lines = pkt.formattedHexDump(bytesPerLine: bytesPerLine)
                        .split(separator: "\n", omittingEmptySubsequences: false)
                    MonospaceScope {
                        ForEachIndex(0..<lines.count) { idx in
                            Text(String(lines[idx]))
                        }
                    }
                } else {
                    TextDisabled("Hex / ASCII payload dump appears here.")
                }
            }
            .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
        }

        Spacing()

        // Bottom copy / export bar
        ContentRegion { _ in
            BeginDisabled(selected == nil) { [self] in
                Button("Copy Summary", size: ImVec2(114, 0)) { [self] in
                    if let pkt = selected {
                        monitor.copyToClipboard(monitor.summaryText(for: pkt))
                    }
                }
                SameLine(spacing: 8)
                Button("Copy Hex", size: ImVec2(88, 0)) { [self] in
                    if let pkt = selected {
                        monitor.copyToClipboard(pkt.formattedHexDump(bytesPerLine: 16))
                    }
                }
            }
            SameLine(spacing: 8)
            BeginDisabled(filtered.isEmpty) { [self] in
                Button("Copy Log", size: ImVec2(84, 0)) { [self] in
                    monitor.copyToClipboard(monitor.exportText())
                }
            }
            if !monitor.statusMessage.isEmpty {
                SameLine(spacing: 12)
                Caption(monitor.statusMessage).alignTextToFramePadding()
            }
        }
    }

    // MARK: - Transport & Action Helpers

    private func resolvedTransport(ifaceName: String) -> Result<AppleTalkToolTransportSpec, AppleTalkToolTransportError> {
        let result = resolver.buildTransportSpec(
            interface: ifaceName,
            availableInterfaces: appState.links.interfaces,
            useXPC: appState.shouldUseHelper(forInterface: ifaceName)
        )
        if case .success(.aurp(let peerHost, _, _)) = result,
           let reason = PlatformBridge.validateTCPUDPAddress(peerHost) {
            return .failure(AppleTalkToolTransportError(message: reason))
        }
        return result
    }

    private func handleEnterShortcut(ifaceName: String) {
        switch resolver.selectedTabIndex {
        case 0:
            if let entity = inspector.selectedEntity,
               AppleTalkNameCodec.equalsCaseInsensitive(entity.type, "AFPServer") {
                connectToEntity(entity, fallbackInterface: ifaceName)
            } else if !inspector.isScanning {
                startInspectorScan(ifaceName: ifaceName)
            }
        case 3:
            if !resolver.isResolving {
                startResolve(ifaceName: ifaceName)
            }
        case 4:
            if !pingService.isPinging {
                startPingTab(ifaceName: ifaceName)
            }
        default:
            break
        }
    }

    private func startInspectorScan(ifaceName: String) {
        switch resolvedTransport(ifaceName: ifaceName) {
        case .success(let transport):
            let spec = transport.interfaceSpec
            let useXPC: Bool
            if case .etherTalk(_, let xpc) = transport {
                useXPC = xpc
            } else {
                useXPC = false
            }
            inspector.startScan(
                interface: spec,
                availableInterfaces: [spec],
                useXPC: useXPC
            )
        case .failure(let error):
            inspector.errorMessage = error.message
        }
    }

    private func startInspectorPing(entity: NBPZoneEntity, fallbackInterface: String, count: Int?) {
        let targetIface: String
        let useXPC: Bool
        if !entity.interface.isEmpty {
            targetIface = entity.interface
            useXPC = appState.shouldUseHelper(forInterface: entity.interface)
        } else {
            switch resolvedTransport(ifaceName: fallbackInterface) {
            case .success(let transport):
                targetIface = transport.interfaceSpec
                if case .etherTalk(_, let xpc) = transport {
                    useXPC = xpc
                } else {
                    useXPC = false
                }
            case .failure(let error):
                inspector.pingError = error.message
                return
            }
        }
        inspector.startPing(
            entity: entity,
            interface: targetIface,
            useXPC: useXPC,
            count: count
        )
    }

    private func startResolve(ifaceName: String) {
        switch resolvedTransport(ifaceName: ifaceName) {
        case .success(let transport):
            resolver.resolve(transport: transport, localNode: appState.links.localNodeNumber)
        case .failure(let error):
            resolver.errorMessage = error.message
        }
    }

    private func startPingTab(ifaceName: String) {
        switch resolvedTransport(ifaceName: ifaceName) {
        case .success(let transport):
            pingService.start(transport: transport, localNode: appState.links.localNodeNumber)
        case .failure(let error):
            pingService.errorMessage = error.message
        }
    }

    private func startPacketMonitor(ifaceName: String) {
        switch resolvedTransport(ifaceName: ifaceName) {
        case .success(let transport):
            monitor.start(transport: transport, localNode: appState.links.localNodeNumber)
        case .failure(let error):
            monitor.errorMessage = error.message
        }
    }

    private func pingTargetFromOtherTab(_ target: String, ifaceName: String) {
        pingService.target = target
        resolver.selectedTabIndex = 4
        startPingTab(ifaceName: ifaceName)
    }

    private func iconTexture(for entity: NBPZoneEntity) -> ImTextureID {
        let icons = SystemIconTextures.shared
        switch entity.category {
        case .fileServer:
            return icons.appleShare16
        case .printer:
            return icons.printerIcon(forNBPType: entity.type, large: false)
        case .workstation:
            return icons.finder16
        case .remoteAdmin:
            return icons.monitor16
        case .timeService, .gateway:
            return icons.tools16
        case .game:
            return icons.application16
        case .other:
            return icons.appleTalk16
        }
    }

    private func connectToEntity(_ entity: NBPZoneEntity, fallbackInterface: String) {
        let iface = entity.interface.isEmpty ? fallbackInterface : entity.interface
        let addr = entity.address
        let lower = iface.lowercased()
        let selection: ServerSelection
        if lower.hasPrefix(LToUDPConstants.interfacePrefix) {
            let parsed = LToUDPConstants.parseSpec(iface)
            selection = ServerSelection(
                name: entity.object,
                transport: .ltoUDP(
                    group: parsed?.group ?? LToUDPConstants.defaultMulticastGroup,
                    port: parsed?.port ?? LToUDPConstants.defaultPort,
                    address: addr
                )
            )
        } else if lower.hasPrefix(AURPConstants.interfacePrefix),
                  let parsed = AURPConstants.parseSpec(iface) {
            selection = ServerSelection(
                name: entity.object,
                transport: .aurp(
                    peerHost: parsed.peerHost,
                    peerPort: parsed.peerPort,
                    localPort: parsed.localPort,
                    address: addr
                )
            )
        } else {
            selection = ServerSelection(
                name: entity.object,
                transport: .etherTalk(interface: iface, address: addr)
            )
        }
        appState.login.begin(for: selection)
    }
}
