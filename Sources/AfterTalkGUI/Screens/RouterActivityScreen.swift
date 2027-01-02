// RouterActivityScreen.swift
// AfterTalkGUI
//
// Dedicated Classic Mac OS 9 Platinum AppleTalk Router Activity monitor window with five CDEF 8 tabs:
// - Ports:         Live runtime port status (AppleTalk address, active range, zones, RX/TX & Fwd/Drop counters)
// - Routing Table: Live RTMP/AURP routes with hops, next hop, state, and packet counters
// - Zones:         Live ZIP Zone Information Table mapped to networks and ports
// - Log:           Timestamped router lifecycle, port, route, and zone events + Clear button
// - Firewall:      What was blocked before it reached a Mac here, by reason and sender + Clear button
//
// Port configuration lives in Settings → Router (SettingsRouterTab).

import Foundation
import CImGui
import SwiftImGui
import AppleTalkCore
import AppleTalkRouter

/// The Router Activity window.
@MainActor
struct RouterActivityScreen: Screen {
    let appState: AppState

    private var router: AppleTalkRouterService { appState.routerService }

    private static let timeFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss"
        return df
    }()

    @UIBuilder var body: Void {
        Window("Router Activity\(AfterTalkWindowID.routerActivity)",
               style: .utility,
               open: appState.$showRouterActivity,
               size: ImVec2(840, 500),
               sizeCondition: .firstUseEver,
               minSize: ImVec2(640, 400),
               maxSize: ImVec2(1400, 1000)) { [self] in
            OnWindowFocused { [self] in appState._focusedWindow = .routerActivity }

            // Consistent Activity window header: icon + status + Settings... + Start/Stop
            ContentRegion { [self] avail in
                let headerTitle: String
                let headerSubtitle: String
                let headerControl: ServiceHeaderControl

                if router.isRunning {
                    let snap = router.snapshot
                    headerTitle = "AppleTalk Router is on."
                    headerSubtitle = "\(PlatinumForm.plural(snap.ports.count, "port")), \(PlatinumForm.plural(snap.routes.count, "route")), \(PlatinumForm.plural(snap.zones.count, "zone")), Forwarded: \(snap.stats.totalForwarded), Dropped: \(snap.stats.totalDropped)"
                    headerControl = .running { [self] in router.stop() }
                } else if router.isStarting {
                    headerTitle = "Starting AppleTalk Router..."
                    headerSubtitle = "Opening ports and acquiring AppleTalk addresses..."
                    headerControl = .starting { [self] in router.stop() }
                } else {
                    headerTitle = "AppleTalk Router is off."
                    headerSubtitle = "Start the router here or configure ports in Settings > Router."
                    headerControl = .stopped(canStart: !router.ports.isEmpty) { [self] in
                        router.ensureDefaultPorts(defaultInterface: appState.links.defaultInterface)
                        router.start()
                    }
                }

                ServiceHeaderBar(
                    id: "router_act",
                    icon: SystemIconTextures.shared.router32,
                    title: headerTitle,
                    subtitle: headerSubtitle,
                    width: avail.x,
                    secondaryAction: ServiceHeaderAction("Settings...", tooltip: "Open Router Settings") { [self] in
                        appState.openRouterSettingsWindow()
                    },
                    serviceControl: headerControl
                )
            }

            if !router.errorMessage.isEmpty {
                ErrorText(router.errorMessage)
                Spacing()
            }

            // `PlatinumTabView` height `-2` sits cleanly above the 15pt Platinum grow gutter
            // (which ImGui already reserves in `DecoOuterSizeY2`).
            PlatinumTabView(
                "##router_activity_tabs",
                tabs: ["Ports", "Routing Table", "Zones", "Log", "Firewall"],
                selection: router.$selectedTabIndex,
                width: 0,
                height: -2
            ) { [self] in
                switch router.selectedTabIndex {
                case 0:
                    renderPortsTab()
                case 1:
                    renderRoutingTableTab()
                case 2:
                    renderZonesTab()
                case 3:
                    renderLogTab()
                default:
                    renderFirewallTab()
                }
            }
        }
    }

    // MARK: - Tab 0: Live Ports

    @UIBuilder private func renderPortsTab() -> Void {
        let snapPorts = router.snapshot.ports
        let stats = router.snapshot.stats

        let tableW = max(240, UI.contentRegionAvail.x)
        BottomDockedLayout("##router_act_ports_layout", spacing: 8, minContentHeight: 120) { [self] tableH in
            if snapPorts.isEmpty {
                ListWell("##router_act_ports_empty", size: ImVec2(tableW, tableH)) {
                    TextDisabled(router.isRunning
                        ? "No active router ports."
                        : "Start the router to view live port telemetry. Configure ports in Settings > Router.")
                }
            } else {
                ListTable(
                    "##router_act_ports_table",
                    columns: 9,
                    size: ImVec2(tableW, tableH)
                ) {
                    TableSetupColumn("Port", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.40)
                    TableSetupColumn("Type", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 126)
                    TableSetupColumn("Phase", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 56)
                    TableSetupColumn("Mode", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 42)
                    TableSetupColumn("Address", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 52)
                    TableSetupColumn("Network", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 56)
                    TableSetupColumn("Zones", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.28)
                    TableSetupColumn("RX / TX", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 68)
                    TableSetupColumn("Fwd / Drop", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 62)
                    TableSetupScrollFreeze(cols: 0, rows: 1)
                    TableHeadersRow()

                    ForEachIndex(0..<snapPorts.count) { i in
                        let port = snapPorts[i]
                        TableNextRow()

                        TableNextColumn()
                        StatusDot(port.problem != nil ? .caution : port.isActive ? .active : .inactive)
                        SameLine(spacing: 5)
                        Text(port.id).tooltip(port.id)

                        TableNextColumn()
                        Text(port.kind.displayName)

                        TableNextColumn()
                        if !port.isExtended {
                            Text("Phase 1")
                                .tooltip("Non-extended AppleTalk Phase 1 port (single network, 3-byte RTMP tuples, single-zone ZIP)")
                        } else if port.phase1TransitionEnabled {
                            Text("Phase 1/2")
                                .tooltip("EtherTalk Phase 1 (0x809B / 0x80F3) & Phase 2 transition routing active")
                        } else {
                            Text("Phase 2")
                                .tooltip("Extended AppleTalk Phase 2 port")
                        }

                        TableNextColumn()
                        Text(port.kind.isExterior ? "Peer" : port.seedMode.displayName)

                        TableNextColumn()
                        Text(port.address.map { "\($0.network).\($0.node)" } ?? "—")

                        TableNextColumn()
                        let netText: String = {
                            guard let r = port.networkRange else { return "—" }
                            return r.start == r.end ? "\(r.start)" : "\(r.start)–\(r.end)"
                        }()
                        Text(netText)

                        TableNextColumn()
                        let zonesDisplay = port.problem
                            ?? (port.zones.isEmpty ? "—" : port.zones.joined(separator: ", "))
                        Text(zonesDisplay).tooltip(zonesDisplay)

                        TableNextColumn()
                        Text("\(port.rxPackets) / \(port.txPackets)")

                        TableNextColumn()
                        Text("\(port.forwardedPackets) / \(port.droppedPackets)")
                    }
                }
            }

        } footer: {
            Caption("Forwarded: \(stats.totalForwarded), Dropped: \(stats.totalDropped), Local: \(stats.totalLocalDelivered)", wrapped: true)
        }
    }

    // MARK: - Tab 1: Routing Table

    @UIBuilder private func renderRoutingTableTab() -> Void {
        let stats = router.snapshot.stats
        let routes = router.snapshot.routes
        let tableW = max(240, UI.contentRegionAvail.x)
        BottomDockedLayout("##router_act_routes_layout", spacing: 8, minContentHeight: 120) { [self] tableH in
            let listSize = ImVec2(tableW, tableH)
            if routes.isEmpty {
                ListWell("##router_act_routes_empty", size: listSize) {
                    TextDisabled(router.isRunning ? "No routes learned yet." : "Start the router to view live routing table entries.")
                }
            } else {
                ListTable(
                    "##router_act_routes_table",
                columns: 7,
                size: listSize
            ) {
                TableSetupColumn("Network", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 88)
                TableSetupColumn("Phase", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 64)
                TableSetupColumn("Port", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.34)
                TableSetupColumn("Next Hop", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 82)
                TableSetupColumn("Hops", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 44)
                TableSetupColumn("State", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 68)
                TableSetupColumn("Zones", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.28)
                TableSetupScrollFreeze(cols: 0, rows: 1)
                TableHeadersRow()

                ForEachIndex(0..<routes.count) { i in
                    let r = routes[i]
                    TableNextRow()
                    TableNextColumn()
                    let rangeText = r.networkRange.start == r.networkRange.end
                        ? "\(r.networkRange.start)"
                        : "\(r.networkRange.start)–\(r.networkRange.end)"
                    Text(rangeText)

                    TableNextColumn()
                    if !r.isExtended {
                        Text("Phase 1")
                            .tooltip("Non-extended AppleTalk Phase 1 route (single network number)")
                    } else {
                        Text("Phase 2")
                            .tooltip("Extended AppleTalk Phase 2 route")
                    }

                    TableNextColumn()
                    Text(r.portID)

                    TableNextColumn()
                    Text(r.nextHop.map { "\($0.network).\($0.node)" } ?? "Direct")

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
        } footer: {
            Caption("Forwarded: \(stats.totalForwarded), Dropped: \(stats.totalDropped), Hop Limit: \(stats.hopLimitDrops), No Route: \(stats.noRouteDrops), Local: \(stats.totalLocalDelivered)", wrapped: true)
        }
    }

    // MARK: - Tab 2: Zones

    @UIBuilder private func renderZonesTab() -> Void {
        let zones = router.snapshot.zones
        if zones.isEmpty {
            ListWell("##router_act_zones_empty", size: ImVec2(-1, -4)) {
                TextDisabled(router.isRunning ? "No zones learned yet." : "Start the router to view active AppleTalk zones.")
            }
        } else {
            ListTable(
                "##router_act_zones_table",
                columns: 3,
                size: ImVec2(-1, -4)
            ) {
                TableSetupColumn("Zone", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.34)
                TableSetupColumn("Networks", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.30)
                TableSetupColumn("Ports", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.36)
                TableSetupScrollFreeze(cols: 0, rows: 1)
                TableHeadersRow()

                ForEachIndex(0..<zones.count) { i in
                    let z = zones[i]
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

    // MARK: - Tab 3: Log

    @UIBuilder private func renderLogTab() -> Void {
        let tableW = max(240, UI.contentRegionAvail.x)
        BottomDockedLayout("##router_act_log_layout", spacing: 8, minContentHeight: 120) { [self] tableH in
            ListTable(
                "##router_act_log_table",
                columns: 4,
                size: ImVec2(tableW, tableH)
            ) { [self] in
                TableSetupColumn("Time", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 70)
                TableSetupColumn("Type", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 68)
                TableSetupColumn("Source", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.28)
                TableSetupColumn("Details", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.56)
                TableSetupScrollFreeze(cols: 0, rows: 1)
                TableHeadersRow()

                let entries = router.activityLog
                if entries.isEmpty {
                    TableNextRow()
                    TableNextColumn()
                    TextDisabled("No router events recorded yet.")
                    TableNextColumn()
                    TableNextColumn()
                    TableNextColumn()
                } else {
                    ForEachIndex(0..<entries.count) { i in
                        let entry = entries[i]
                        TableNextRow()
                        TableNextColumn()
                        Text(Self.timeFormatter.string(from: entry.timestamp))
                        TableNextColumn()
                        StatusText(entry.category, isError: entry.category == "Error")
                        TableNextColumn()
                        Text(entry.source)
                        TableNextColumn()
                        Text(entry.message).tooltip(entry.message)
                    }
                }
            }

        } footer: { [self] in
            let originX = UI.cursorPos.x
            let summaryText = router.activityLog.isEmpty
                ? "Start the AppleTalk Router to record port, route, and zone events."
                : "Showing \(PlatinumForm.plural(router.activityLog.count, "event"))."
            Caption(summaryText).alignTextToFramePadding()

            let clearW: Float = 66
            SameLine(spacing: 0)
            SetCursorPosX(max(UI.cursorPos.x + 8, originX + tableW - clearW))
            BeginDisabled(router.activityLog.isEmpty) { [self] in
                Button("Clear", size: ImVec2(clearW, 0)) { [self] in
                    router.clearActivityLog()
                }
            }
        }
    }

    // MARK: - Tab 4: Firewall

    @UIBuilder private func renderFirewallTab() -> Void {
        let blocked = router.firewallLog.snapshot()
        let tableW = max(240, UI.contentRegionAvail.x)
        BottomDockedLayout("##router_act_firewall_layout", spacing: 8, minContentHeight: 120) { tableH in
            if blocked.isEmpty {
                ListWell("##router_act_firewall_empty", size: ImVec2(tableW, tableH)) {
                    TextDisabled("Nothing was blocked.")
                }
            } else {
                ListTable("##router_act_firewall_table", columns: 6, size: ImVec2(tableW, tableH)) {
                    TableSetupColumn("Time", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 70)
                    TableSetupColumn("Reason", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 170)
                    TableSetupColumn("From", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 100)
                    TableSetupColumn("To", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 100)
                    TableSetupColumn("Port", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 1)
                    TableSetupColumn("Packets", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 56)
                    TableSetupScrollFreeze(cols: 0, rows: 1)
                    TableHeadersRow()

                    ForEachIndex(0..<blocked.count) { i in
                        let entry = blocked[i]
                        TableNextRow()
                        TableNextColumn()
                        Text(Self.timeFormatter.string(from: entry.lastSeen))
                        TableNextColumn()
                        Text(entry.rule.displayName)
                        TableNextColumn()
                        Text(entry.source)
                        TableNextColumn()
                        Text(entry.destination)
                        TableNextColumn()
                        Text(entry.origin).tooltip(entry.origin)
                        TableNextColumn()
                        Text("\(entry.count)")
                    }
                }
            }

        } footer: { [self] in
            let originX = UI.cursorPos.x
            Caption("Traffic from peers, GlobalTalk, MacIP and Dial-In is checked before it reaches your Macs.")
                .alignTextToFramePadding()

            let clearW: Float = 66
            SameLine(spacing: 0)
            SetCursorPosX(max(UI.cursorPos.x + 8, originX + tableW - clearW))
            BeginDisabled(blocked.isEmpty) { [self] in
                Button("Clear", size: ImVec2(clearW, 0)) { [self] in
                    router.firewallLog.clear()
                }
            }
        }
    }
}
