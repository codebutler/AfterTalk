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
import PAPProtocol

/// The AppleTalk Tools window, with a tab for each tool.
@MainActor
struct AppleTalkToolsScreen: Screen {
    let appState: AppState

    private var inspector: AppleTalkInspectorService { appState.networkInspector }
    private var resolver: AppleTalkResolverService { appState.resolverService }
    private var pingService: AppleTalkPingService { appState.pingService }
    private var monitor: AppleTalkPacketMonitorService { appState.packetMonitor }
    private var routerService: AppleTalkRouterService { appState.routerService }
    private var macipService: MacIPGatewayService { appState.macIPGatewayService }

    @UIBuilder var body: Void {
        Window("AppleTalk Tools\(AfterTalkWindowID.appleTalkTools)",
               style: .utility,
               open: appState.$showAppleTalkTools,
               size: ImVec2(900, 620),
               sizeCondition: .firstUseEver,
               minSize: ImVec2(760, 500),
               maxSize: ImVec2(1440, 1080)) { [self] in
            OnWindowFocused { [self] in appState._focusedWindow = .appleTalkTools }

            // Ethernet's, also while another network is chosen. Only for display.
            let activeIface = resolver.etherTalk.usedInterface(on: appState.links)

            KeyboardShortcut(ImGuiKey(ImGuiKey_Enter.rawValue), suppressWhenControlFocused: true) { [self] in
                handleEnterShortcut()
            }
            KeyboardShortcut(ImGuiKey(ImGuiKey_KeypadEnter.rawValue), suppressWhenControlFocused: true) { [self] in
                handleEnterShortcut()
            }

            // Shared top bar: Transport (EtherTalk / LToUDP / AURP) + router summary
            renderTransportBar()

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
                    renderResolveTab()
                case 4:
                    renderPingTab()
                default:
                    renderPacketMonitorTab(ifaceName: activeIface)
                }
            }
        }
    }

    // MARK: - Shared Transport Bar

    @UIBuilder private func renderTransportBar() -> Void {
        ContentRegion { [self] avail in
            let originX = UI.cursorPos.x
            let choice = Binding<Int32>(get: { resolver.choice }, set: { resolver.choose($0) })
            Text("Transport:").alignTextToFramePadding()
            SameLine(spacing: 6)
            SetNextItemWidth(104)
            Combo("##at_tool_transport", currentItem: choice, items: resolver.forms.map(\.title))
            SameLine(spacing: 12)

            resolver.form.fields(state: appState)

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

        // Top control row: Refresh/Stop, Watch, Type filter combo, Search filter
        renderZonesAndNBPControls()

        // Status / Error line
        if !inspector.errorMessage.isEmpty {
            ErrorText(inspector.errorMessage)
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
                PlainList(
                    "##inspector_zones_list",
                    count: zones.count,
                    selection: zoneSelection,
                    size: ImVec2(zonePaneW, max(90, splitH - 20))
                ) { i in
                    PlainListIcon(SystemIconTextures.shared.appleTalk16)
                    Text(zones[i].rowLabel)
                }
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
                    ListWell(
                        "##inspector_entities_empty",
                        size: ImVec2(entityPaneW, tableH)
                    ) { [self] in
                        if inspector.isScanning {
                            TextDisabled("Querying zones and NBP entities on \(NetworkInterfaceDisplay.shortLabel(for: ifaceName))...")
                        } else if totalCount == 0 {
                            TextDisabled("No NBP entities discovered yet. Click Refresh to query =:= across all zones.")
                        } else {
                            TextDisabled("No NBP entities match the selected zone, type, or text filter.")
                        }
                    }
                } else {
                    ListTable(
                        "##inspector_entities_table",
                        columns: 4,
                        size: ImVec2(entityPaneW, tableH),
                        isSortable: true
                    ) { [self] in
                        renderEntityTable(filtered)
                    }
                }
            }

            Spacing()

            // Bottom panel: Live AEP Echo / Ping Test for selected node
            renderAEPEchoPanel(width: avail.x)
        }
    }

    @UIBuilder private func renderZonesAndNBPControls() -> Void {
        ContentRegion { [self] avail in
            let originX = UI.cursorPos.x
            if inspector.isScanning {
                Button("Stop", size: ImVec2(76, 0)) { [self] in
                    inspector.stopScan()
                }
            } else {
                Button("Refresh", size: ImVec2(76, 0)) { [self] in
                    startInspectorScan()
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
                items: inspector.typeFilterChoices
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
    }

    @UIBuilder private func renderEntityTable(_ filtered: [NBPZoneEntity]) -> Void {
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

            ListTableRow(selected: isSelected)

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
                        connectToEntity(entity)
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

    @UIBuilder private func renderAEPEchoPanel(width: Float) -> Void {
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
                            startInspectorPing(entity: e, count: 4)
                        }
                    }
                    SameLine(spacing: 6)
                    Button("Continuous", size: ImVec2(contW, 0)) { [self] in
                        if let e = selected {
                            startInspectorPing(entity: e, count: nil)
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
                    if let e = selected { connectToEntity(e) }
                }
                .isDefault(canConnect)
            }

            // Row 2: Live AEP statistics line — always explicitly labeled with the actually pinged target
            // so selecting another entity in the table never misattributes retained ping results.
            let targetPrefix = inspector.pingTargetLabel.isEmpty ? "" : "Target: \(inspector.pingTargetLabel), "
            if !inspector.pingError.isEmpty {
                ErrorText("\(targetPrefix)\(inspector.pingError)")
            } else if let stats = inspector.pingStatistics {
                Caption("\(targetPrefix)\(inspector.formatPingStatsSummary(stats))")
            } else if !inspector.pingStatus.isEmpty {
                Caption("\(targetPrefix)\(inspector.pingStatus)")
            } else {
                Caption("Sent: 0, Received: 0, Loss: 0.0%. Select a node and click Ping to test AEP latency.")
            }

            // Row 3: Compact live reply log
            ListWell(
                "##aep_ping_replies",
                size: ImVec2(innerW, 76)
            ) { [self] in
                if inspector.pingReplies.isEmpty {
                    TextDisabled("AEP Echo replies (sequence number, responder address, and RTT ms) appear here.")
                } else {
                    MonospaceScope { [self] in
                        ForEachIndex(inspector.pingReplies.indices) { i in
                            let reply = inspector.pingReplies[i]
                            let line = inspector.formatPingReplyLine(reply)
                            StatusText(line, isError: !reply.succeeded)
                        }
                        if inspector.isPinging {
                            ScrollHereY(1.0)
                        }
                    }
                }
            }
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
                appState.openActivityWindow(of: appState.routerService)
            }
        }

        Spacing()

        ContentRegion { avail in
            let rtmpH = max(120, floor((avail.y - 46) * 0.56))
            let zipH = max(96, avail.y - rtmpH - 46)

            Text("RTMP Routing Table (\(snap.routes.count))")
            if snap.routes.isEmpty {
                ListWell(
                    "##insp_rtmp_empty",
                    size: ImVec2(-1, rtmpH)
                ) {
                    TextDisabled(
                        snap.isRunning
                            ? "No RTMP routes learned yet."
                            : "The router is off. Start it in Settings > Router to see its routes."
                    )
                }
            } else {
                ListTable(
                    "##insp_rtmp_table",
                    columns: 6,
                    size: ImVec2(-1, rtmpH)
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
            }

            Spacing()

            Text("ZIP Zone Information Table (\(snap.zones.count))")
            if snap.zones.isEmpty {
                ListWell(
                    "##insp_zip_empty",
                    size: ImVec2(-1, zipH)
                ) {
                    TextDisabled(
                        snap.isRunning
                            ? "No ZIP zone mappings learned yet."
                            : "ZIP zone-to-network mappings appear here when AppleTalk Router is running."
                    )
                }
            } else {
                ListTable(
                    "##insp_zip_table",
                    columns: 3,
                    size: ImVec2(-1, zipH)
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
                    Text("MacIP Gateway \"\(snap.gatewayName)\" is on.")
                    let totalFlows = snap.activeTCPConnections + snap.activeUDPFlows
                    Caption(
                        "\(NetworkInterfaceDisplay.status(of: snap.networks)), Gateway \(snap.gatewayIP), Subnet \(snap.subnet), DNS \(snap.dnsServer), \(PlatinumForm.plural(snap.leases.count, "lease")), \(PlatinumForm.plural(totalFlows, "flow"))"
                    )
                } else {
                    Text("MacIP Gateway is off.")
                    Caption("Enable MacIP Gateway in Settings > MacIP to assign IPv4 addresses to vintage Macs.")
                }
            }
            SameLine(spacing: 0)
            SetCursorPosX(max(UI.cursorPos.x + 12, originX + avail.x - btnW))
            Button("MacIP Settings...", size: ImVec2(btnW, 0)) { [self] in
                appState.openSettingsWindow(.macIP)
            }
        }

        Spacing()

        if !snap.isRunning || snap.leases.isEmpty {
            ListWell(
                "##insp_macip_empty",
                size: ImVec2(-1, -4)
            ) {
                if snap.isRunning {
                    TextDisabled("No vintage Mac has acquired a MacIP IPv4 lease yet.")
                    TextDisabled("Configure MacTCP or Open Transport TCP/IP on a vintage Mac to use AppleTalk (MacIP) and select \"\(snap.gatewayName)\".")
                } else {
                    TextDisabled("MacIP Gateway is not running.")
                    TextDisabled("Click MacIP Settings... above to start the gateway and inspect active IPv4-to-AppleTalk leases here.")
                }
            }
        } else {
            let now = Date()
            GenevaScope {
                let rxBytes = Formatters.formatSize(Int64(min(snap.totalBytesRx, UInt64(Int64.max))))
                let txBytes = Formatters.formatSize(Int64(min(snap.totalBytesTx, UInt64(Int64.max))))
                Text("NAT Flows: \(snap.activeTCPConnections) TCP / \(snap.activeUDPFlows) UDP, Total RX: \(snap.totalPacketsRx) pkts (\(rxBytes)), Total TX: \(snap.totalPacketsTx) pkts (\(txBytes))")
            }
            Spacing()

            ListTable(
                "##insp_macip_leases_table",
                columns: 7,
                size: ImVec2(-1, -4)
            ) {
                TableSetupColumn("Client IP", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 124)
                TableSetupColumn("AppleTalk", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 102)
                TableSetupColumn("Network", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 86)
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
                    Text(NetworkInterfaceDisplay.shortLabel(for: lease.interface))
                        .tooltip(NetworkInterfaceDisplay.label(for: lease.interface))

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
        }
    }

    // MARK: - Tab 3: Resolve Address (NBP + AARP)

    @UIBuilder private func renderResolveTab() -> Void {
        ContentRegion { avail in
            let resolveW: Float = 84
            let targetLabelW = UI.calcTextSize("Target:").x
            let fieldW = max(140, avail.x - targetLabelW - 6 - resolveW - 14)

            Text("Target:").alignTextToFramePadding()
            SameLine(spacing: 6)
            SetNextItemWidth(fieldW)
            InputTextWithHint("##at_target", hint: "Server name or 65280.128.250", text: resolver.$target)
                .onSubmit { [self] in
                    if !resolver.isResolving { startResolve() }
                }
            SameLine(spacing: 10)
            if resolver.isResolving {
                Button("Stop", size: ImVec2(resolveW, 0)) { [self] in resolver.cancel() }
            } else {
                Button("Resolve", size: ImVec2(resolveW, 0)) { [self] in
                    startResolve()
                }
                .isDefault(true)
            }
        }

        if !resolver.resolvedAddress.isEmpty || !resolver.errorMessage.isEmpty {
            Spacing()
            GenevaScope { [self] in
                if !resolver.errorMessage.isEmpty {
                    ErrorText(resolver.errorMessage)
                } else if !resolver.resolvedAddress.isEmpty {
                    let labelX = UI.cursorPos.x + 118
                    LabelValueRow("AppleTalk Address:", resolver.resolvedAddress, labelRightX: labelX)
                    if !resolver.resolvedMAC.isEmpty {
                        LabelValueRow("Hardware MAC:", resolver.resolvedMAC, labelRightX: labelX)
                    }
                }
            }
        }

        Spacing()
        BottomDockedLayout("##at_resolver_layout", spacing: 8, minContentHeight: 100) { [self] logH in
            ListWell("##at_resolver_log", size: ImVec2(-1, logH)) { [self] in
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
        } footer: { [self] in
            BeginDisabled(resolver.resolvedAddress.isEmpty) { [self] in
                Button("Copy Result", size: ImVec2(104, 0)) { [self] in
                    let summary = resolver.resolvedMAC.isEmpty
                        ? resolver.resolvedAddress
                        : "\(resolver.resolvedAddress) (\(resolver.resolvedMAC))"
                    resolver.copyToClipboard(summary)
                }
                SameLine(spacing: 8)
                Button("Ping", size: ImVec2(72, 0)) { [self] in
                    pingTargetFromOtherTab(resolver.resolvedAddress)
                }
            }
            SameLine(spacing: 8)
            Button("Clear Output", size: ImVec2(104, 0)) { [self] in
                resolver.clearOutput()
            }
        }
    }

    // MARK: - Tab 4: Standalone AEP Ping (`aft talk ping`)

    @UIBuilder private func renderPingTab() -> Void {
        ContentRegion { avail in
            let pingW: Float = 84
            let targetLabelW = UI.calcTextSize("Target:").x
            let fieldW = max(140, avail.x - targetLabelW - 6 - pingW - 14)

            Text("Target:").alignTextToFramePadding()
            SameLine(spacing: 6)
            SetNextItemWidth(fieldW)
            InputTextWithHint("##aep_target", hint: "Server name (Mac7) or address (65280.128)", text: pingService.$target)
                .onSubmit { [self] in
                    if !pingService.isPinging { startPingTab() }
                }
            SameLine(spacing: 10)
            if pingService.isPinging {
                Button("Stop", size: ImVec2(pingW, 0)) { [self] in
                    pingService.stop()
                }
            } else {
                Button("Ping", size: ImVec2(pingW, 0)) { [self] in
                    startPingTab()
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
            ErrorText(pingService.errorMessage)
        }

        Spacing()

        BottomDockedLayout("##aep_ping_layout", spacing: 8, minContentHeight: 100) { [self] listH in
            if pingService.replies.isEmpty {
                ListWell("##aep_replies_empty", size: ImVec2(-1, listH)) { [self] in
                    if pingService.isPinging {
                        TextDisabled("Waiting for AEP echo replies...")
                    } else {
                        TextDisabled("Enter an AppleTalk address (65280.128) or NBP name (Mac7) and click Ping.")
                    }
                }
            } else {
                ListTable(
                    "##aep_replies_table",
                    columns: 5,
                    size: ImVec2(-1, listH)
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
            }
        } footer: { [self] in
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
        renderPacketMonitorControls(countText: countText)

        // Compact protocol filter bar
        renderProtocolFilters()

        if !monitor.errorMessage.isEmpty {
            ErrorText(monitor.errorMessage)
        }

        Spacing()

        // Main split area: top live packet table + bottom decoded details & hex dump inspector
        let selected = monitor.selectedPacket
        let pktAvailW = UI.contentRegionAvail.x
        BottomDockedLayout("##pkt_monitor_layout", spacing: 8, minContentHeight: 180) { [self] splitH in
            let tableH = max(108, floor(splitH * 0.50))
            let inspectorH = max(90, splitH - tableH - 6)

            if filtered.isEmpty {
                ListWell("##pkt_table_empty", size: ImVec2(pktAvailW, tableH)) { [self] in
                    if monitor.isCapturing {
                        TextDisabled("Listening for AppleTalk packets on \(NetworkInterfaceDisplay.shortLabel(for: ifaceName))...")
                    } else if monitor.packets.isEmpty {
                        TextDisabled("Click Start to capture live AppleTalk traffic on the selected transport.")
                    } else {
                        TextDisabled("No packets match the active protocol and text filters.")
                    }
                }
            } else {
                ListTable(
                    "##pkt_monitor_table",
                    columns: 7,
                    size: ImVec2(pktAvailW, tableH)
                ) { [self] in
                    renderPacketTable(filtered)
                }
            }

            Spacing()

            renderPacketDetails(width: pktAvailW, height: inspectorH)
        } footer: { [self] in
            // Bottom copy / export bar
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

    @UIBuilder private func renderPacketMonitorControls(countText: String) -> Void {
        ContentRegion { avail in
            let originX = UI.cursorPos.x
            if monitor.isCapturing {
                Button("Stop", size: ImVec2(72, 0)) { [self] in
                    monitor.stop()
                }
            } else {
                Button("Start", size: ImVec2(72, 0)) { [self] in
                    startPacketMonitor()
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
    }

    @UIBuilder private func renderProtocolFilters() -> Void {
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
            SameLine(spacing: 8)
            Checkbox("ADSP", value: monitor.$filterADSP)
            SameLine(spacing: 8)
            Checkbox("DDP", value: monitor.$filterDDP)
        }
    }

    @UIBuilder private func renderPacketTable(_ filtered: [DecodedAppleTalkPacket]) -> Void {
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

            ListTableRow(selected: isSelected)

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

    @UIBuilder private func renderPacketDetails(width pktAvailW: Float, height inspectorH: Float) -> Void {
        let selected = monitor.selectedPacket
        // Side-by-side inspector panes: decoded fields (left) + hex/ASCII dump (right)
        let detailW = floor((pktAvailW - 6) * 0.46)
        let hexW = max(140, pktAvailW - detailW - 6)

        ListWell("##pkt_details", size: ImVec2(detailW, inspectorH)) {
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

        SameLine(spacing: 6)

        ListWell("##pkt_hex", size: ImVec2(hexW, inspectorH), scrollsHorizontally: true) {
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
    }

    // MARK: - Transport & Action Helpers

    /// The network that the fields describe.
    private func chosenNetwork() throws(LinkFormProblem) -> AppleTalkToolNetwork {
        let link = try resolver.form.link(on: appState.links)
        return AppleTalkToolNetwork(link, useXPC: appState.shouldUseHelper(forInterface: link.interface))
    }

    private func handleEnterShortcut() {
        switch resolver.selectedTabIndex {
        case 0:
            if let entity = inspector.selectedEntity,
               AppleTalkNameCodec.equalsCaseInsensitive(entity.type, "AFPServer") {
                connectToEntity(entity)
            } else if !inspector.isScanning {
                startInspectorScan()
            }
        case 3:
            if !resolver.isResolving {
                startResolve()
            }
        case 4:
            if !pingService.isPinging {
                startPingTab()
            }
        default:
            break
        }
    }

    private func startInspectorScan() {
        do {
            let network = try chosenNetwork()
            let spec = network.link.interface
            inspector.startScan(interface: spec, availableInterfaces: [spec], useXPC: network.useXPC)
        } catch { inspector.errorMessage = error.message }
    }

    private func startInspectorPing(entity: NBPZoneEntity, count: Int?) {
        do {
            let network = entity.interface.isEmpty
                ? try chosenNetwork()
                : AppleTalkToolNetwork(
                    interface: entity.interface, useXPC: appState.shouldUseHelper(forInterface: entity.interface))
            inspector.startPing(
                entity: entity, interface: network.link.interface, useXPC: network.useXPC, count: count)
        } catch { inspector.pingError = error.message }
    }

    private func startResolve() {
        do { resolver.resolve(transport: try chosenNetwork(), localNode: appState.links.localNodeNumber) } catch {
            resolver.refuse(error.message)
        }
    }

    private func startPingTab() {
        do { pingService.start(transport: try chosenNetwork(), localNode: appState.links.localNodeNumber) } catch {
            pingService.errorMessage = error.message
        }
    }

    private func startPacketMonitor() {
        do { monitor.start(transport: try chosenNetwork(), localNode: appState.links.localNodeNumber) } catch {
            monitor.errorMessage = error.message
        }
    }

    private func pingTargetFromOtherTab(_ target: String) {
        pingService.target = target
        resolver.selectedTabIndex = 4
        startPingTab()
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

    private func connectToEntity(_ entity: NBPZoneEntity) {
        guard let selection = appState.serverSelection(
            name: entity.object,
            interface: entity.interface.isEmpty ? resolver.etherTalk.usedInterface(on: appState.links) : entity.interface,
            address: entity.address
        ) else { return }
        appState.login.begin(for: selection)
    }
}
