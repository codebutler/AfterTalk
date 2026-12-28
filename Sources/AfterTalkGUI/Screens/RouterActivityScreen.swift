// RouterActivityScreen.swift
// AfterTalkGUI
//
// Dedicated Classic Mac OS 9 Platinum AppleTalk Router Activity monitor window with four CDEF 8 tabs:
// - Ports:         Live runtime port status (AppleTalk address, active range, zones, RX/TX & Fwd/Drop counters)
// - Routing Table: Live RTMP/AURP routes with hops, next hop, state, and packet counters
// - Zones:         Live ZIP Zone Information Table mapped to networks and ports
// - Log:           Timestamped router lifecycle, port, route, and zone events + Clear button
//
// Port configuration lives in Settings → Router (SettingsRouterTab).

import Foundation
import CImGui
import SwiftImGui
import AppleTalkCore
import AppleTalkRouter

/// Period-authentic Classic Mac OS 9 sharp-cornered Platinum beveled inline tag
/// for Phase 1 non-extended ports/routes and EtherTalk Phase 1/2 transition ports.
private struct PlatinumPhaseTag: Screen {
    let label: String
    let tooltip: String

    @UIBuilder var body: Void {
        let dark = UI.isDarkMode
        let textSize = UI.calcTextSize(label)
        let padX: Float = 4
        let w = (textSize.x + padX * 2).rounded()
        let h: Float = 14

        Canvas(width: w, height: h) { dl, rect in
            let x1 = rect.minX.rounded()
            let y1 = rect.minY.rounded()
            let x2 = (x1 + w).rounded()
            let y2 = (y1 + h).rounded()

            // Neutral Platinum beveled placard (0px corner radius; no modern rounded pill or tint)
            let borderCol: ImU32 = dark ? 0xFF141414 : 0xFF666666
            let fillCol: ImU32   = dark ? 0xFF3A3A3A : 0xFFDDDDDD
            let hiCol: ImU32     = dark ? 0xFF565656 : 0xFFFFFFFF
            let loCol: ImU32     = dark ? 0xFF242424 : 0xFF999999
            let textCol: ImU32   = dark ? 0xFFEAEAEA : 0xFF111111

            dl.pointee.AddRectFilled(ImVec2(x1, y1), ImVec2(x2, y2), borderCol, 0, 0)
            dl.pointee.AddRectFilled(ImVec2(x1 + 1, y1 + 1), ImVec2(x2 - 1, y2 - 1), fillCol, 0, 0)
            dl.pointee.AddRectFilled(ImVec2(x1 + 1, y1 + 1), ImVec2(x2 - 1, y1 + 2), hiCol, 0, 0)
            dl.pointee.AddRectFilled(ImVec2(x1 + 1, y1 + 1), ImVec2(x1 + 2, y2 - 1), hiCol, 0, 0)
            dl.pointee.AddRectFilled(ImVec2(x1 + 1, y2 - 2), ImVec2(x2 - 1, y2 - 1), loCol, 0, 0)
            dl.pointee.AddRectFilled(ImVec2(x2 - 2, y1 + 1), ImVec2(x2 - 1, y2 - 1), loCol, 0, 0)

            let tx = (x1 + (w - textSize.x) * 0.5).rounded()
            let ty = (y1 + (h - textSize.y) * 0.5).rounded()
            label.withCString { cstr in
                dl.pointee.AddText(ImVec2(tx, ty), textCol, cstr, nil)
            }
        }
        .tooltip(tooltip)
    }
}

@MainActor
struct RouterActivityScreen: Screen {
    let appState: AppState

    private var router: AppleTalkRouterService { appState.routerService }

    private static let timeFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss"
        return df
    }()

    private let windowFlags = ImGuiWindowFlags(
        ImGuiWindowFlags_NoScrollbar.rawValue |
        ImGuiWindowFlags_NoScrollWithMouse.rawValue
    )

    @UIBuilder var body: Void {
        Window("Router Activity\(AfterTalkWindowID.routerActivity)",
               open: appState.$showRouterActivity,
               size: ImVec2(840, 500),
               sizeCondition: .firstUseEver,
               minSize: ImVec2(640, 400),
               maxSize: ImVec2(1400, 1000),
               flags: windowFlags) { [self] in
            OnWindowFocused { [self] in appState._focusedWindow = .routerActivity }

            // Consistent Activity window header: icon + status + Settings... + Start/Stop
            ContentRegion { [self] avail in
                let headerTitle: String
                let headerSubtitle: String
                let headerControl: ServiceHeaderControl

                if router.isRunning {
                    let snap = router.snapshot
                    headerTitle = "AppleTalk Router is on."
                    headerSubtitle = "\(PlatinumForm.plural(snap.ports.count, "port")) · \(PlatinumForm.plural(snap.routes.count, "route")) · \(PlatinumForm.plural(snap.zones.count, "zone")) · Forwarded: \(snap.stats.totalForwarded) · Dropped: \(snap.stats.totalDropped)"
                    headerControl = .running { [self] in router.stop() }
                } else if router.isStarting {
                    headerTitle = "Starting AppleTalk Router..."
                    headerSubtitle = "Opening ports and acquiring AppleTalk addresses..."
                    headerControl = .starting { [self] in router.stop() }
                } else {
                    headerTitle = "AppleTalk Router is off."
                    headerSubtitle = "Start the router here or configure ports in Settings → Router."
                    headerControl = .stopped(canStart: !router.ports.isEmpty) { [self] in
                        router.ensureDefaultPorts(defaultInterface: appState.selectedInterfaceName)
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
                Text(router.errorMessage)
                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), UI.platinumErrorTextColor)
                Spacing()
            }

            // `PlatinumTabView` height `-2` sits cleanly above the 15pt Platinum grow gutter
            // (which ImGui already reserves in `DecoOuterSizeY2`).
            PlatinumTabView(
                "##router_activity_tabs",
                tabs: ["Ports", "Routing Table", "Zones", "Log"],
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
                default:
                    renderLogTab()
                }
            }
        }
    }

    // MARK: - Tab 0: Live Ports

    @UIBuilder private func renderPortsTab() -> Void {
        let snapPorts = router.snapshot.ports
        let stats = router.snapshot.stats

        ContentRegion { [self] avail in
            let tableW = max(240, avail.x)
            let footerReserve: Float = 21
            let tableH = max(120, avail.y - footerReserve)

            if snapPorts.isEmpty {
                Child("##router_act_ports_empty", size: ImVec2(tableW, tableH),
                      childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)) {
                    TextDisabled(router.isRunning
                        ? "No active router ports."
                        : "Start the router to view live port telemetry. Configure ports in Settings → Router.")
                }
                .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
            } else {
                ListFontScope {
                    Table(
                        "##router_act_ports_table",
                        columns: 8,
                        flags: PlatinumForm.tableFlags,
                        outerSize: ImVec2(tableW, tableH)
                    ) {
                        TableSetupColumn("Port", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.34)
                        TableSetupColumn("Type", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 102)
                        TableSetupColumn("Mode", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 46)
                        TableSetupColumn("Address", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 58)
                        TableSetupColumn("Network", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 62)
                        TableSetupColumn("Zones", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.28)
                        TableSetupColumn("RX / TX", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 78)
                        TableSetupColumn("Fwd / Drop", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 68)
                        TableSetupScrollFreeze(cols: 0, rows: 1)
                        TableHeadersRow()

                        ForEachIndex(0..<snapPorts.count) { i in
                            let port = snapPorts[i]
                            TableNextRow()

                            TableNextColumn()
                            let dotColor: ImU32 = port.isActive ? 0xFF3CB844 : 0xFF999999
                            Canvas(width: 12, height: 14) { dl, rect in
                                dl.pointee.AddCircleFilled(
                                    ImVec2(rect.minX + 5, rect.minY + 7),
                                    3.5,
                                    dotColor,
                                    12
                                )
                            }
                            SameLine(spacing: 5)
                            Text(port.id).tooltip(port.id)
                            if !port.isExtended {
                                SameLine(spacing: 6)
                                PlatinumPhaseTag(
                                    label: "Phase 1",
                                    tooltip: "Non-extended AppleTalk Phase 1 port (single network, 3-byte RTMP tuples, single-zone ZIP)"
                                )
                            } else if port.phase1TransitionEnabled {
                                SameLine(spacing: 6)
                                PlatinumPhaseTag(
                                    label: "Phase 1/2",
                                    tooltip: "EtherTalk Phase 1 (0x809B / 0x80F3) & Phase 2 transition routing active"
                                )
                            }

                            TableNextColumn()
                            Text(port.kind.displayName)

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
                            let zonesDisplay = port.zones.isEmpty ? "—" : port.zones.joined(separator: ", ")
                            Text(zonesDisplay).tooltip(zonesDisplay)

                            TableNextColumn()
                            Text("\(port.rxPackets) / \(port.txPackets)")

                            TableNextColumn()
                            Text("\(port.forwardedPackets) / \(port.droppedPackets)")
                        }
                    }
                    .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
                    .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), UI.platinumTableRowBgColor)
                    .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), UI.platinumTableRowAltBgColor)
                }
            }

            Spacing()
            Caption("Forwarded: \(stats.totalForwarded) · Dropped: \(stats.totalDropped) · Local: \(stats.totalLocalDelivered)")
        }
    }

    // MARK: - Tab 1: Routing Table

    @UIBuilder private func renderRoutingTableTab() -> Void {
        let stats = router.snapshot.stats
        GenevaScope {
            Text("Forwarded: \(stats.totalForwarded)   ·   Dropped: \(stats.totalDropped)   ·   Hop Limit: \(stats.hopLimitDrops)   ·   No Route: \(stats.noRouteDrops)   ·   Local: \(stats.totalLocalDelivered)")
        }
        Spacing()

        let routes = router.snapshot.routes
        if routes.isEmpty {
            Child("##router_act_routes_empty", size: ImVec2(-1, -4),
                  childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)) {
                TextDisabled(router.isRunning ? "No routes learned yet." : "Start the router to view live routing table entries.")
            }
            .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
        } else {
            ListFontScope {
                Table(
                    "##router_act_routes_table",
                    columns: 6,
                    flags: PlatinumForm.tableFlags,
                    outerSize: ImVec2(-1, -4)
                ) {
                    TableSetupColumn("Network", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 128)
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
                        if !r.isExtended {
                            SameLine(spacing: 6)
                            PlatinumPhaseTag(
                                label: "Phase 1",
                                tooltip: "Non-extended AppleTalk Phase 1 route (single network number)"
                            )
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
                .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
                .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), UI.platinumTableRowBgColor)
                .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), UI.platinumTableRowAltBgColor)
            }
        }
    }

    // MARK: - Tab 2: Zones

    @UIBuilder private func renderZonesTab() -> Void {
        let zones = router.snapshot.zones
        if zones.isEmpty {
            Child("##router_act_zones_empty", size: ImVec2(-1, -4),
                  childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)) {
                TextDisabled(router.isRunning ? "No zones learned yet." : "Start the router to view active AppleTalk zones.")
            }
            .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
        } else {
            ListFontScope {
                Table(
                    "##router_act_zones_table",
                    columns: 3,
                    flags: PlatinumForm.tableFlags,
                    outerSize: ImVec2(-1, -4)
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
                .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
                .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), UI.platinumTableRowBgColor)
                .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), UI.platinumTableRowAltBgColor)
            }
        }
    }

    // MARK: - Tab 3: Log

    @UIBuilder private func renderLogTab() -> Void {
        ContentRegion { [self] avail in
            let tableW = max(240, avail.x)
            let footerReserve: Float = 30
            let tableH = max(120, avail.y - footerReserve)

            ListFontScope { [self] in
                Table(
                    "##router_act_log_table",
                    columns: 4,
                    flags: PlatinumForm.tableFlags,
                    outerSize: ImVec2(tableW, tableH)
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
                            if entry.category == "Error" {
                                Text(entry.category)
                                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), UI.platinumErrorTextColor)
                            } else {
                                Text(entry.category)
                            }
                            TableNextColumn()
                            Text(entry.source)
                            TableNextColumn()
                            Text(entry.message).tooltip(entry.message)
                        }
                    }
                }
                .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
                .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), UI.platinumTableRowBgColor)
                .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), UI.platinumTableRowAltBgColor)
            }

            Spacing()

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
}
