// AppleTalkRouterScreen.swift
// AfterTalkGUI
//
// Classic Mac OS 9 Platinum AppleTalk Internet Router control & monitoring window:
// - One-click Start / Stop toggle with live forwarded & dropped packet summary
// - Ports tab: per-port configuration (EtherTalk, LocalTalk over UDP, AURP, seed mode, range, zones)
// - Routing Table tab: live RTMP/AURP routes with hops, next hop, state, and packet counters
// - Zones tab: live ZIP Zone Information Table mapped to networks and ports

import Foundation
import CImGui
import SwiftImGui
import AppleTalkCore
import AppleTalkRouter

@MainActor
struct AppleTalkRouterScreen: Screen {
    let appState: AppState

    private var router: AppleTalkRouterService { appState.routerService }

    private let windowFlags = ImGuiWindowFlags(
        ImGuiWindowFlags_NoScrollbar.rawValue |
        ImGuiWindowFlags_NoScrollWithMouse.rawValue
    )

    @UIBuilder var body: Void {
        Window("AppleTalk Router\(AfterTalkWindowID.appleTalkRouter)",
               open: appState.$showAppleTalkRouter,
               size: ImVec2(800, 560),
               sizeCondition: .firstUseEver,
               minSize: ImVec2(660, 460),
               maxSize: ImVec2(1400, 1000),
               flags: windowFlags) { [self] in
            OnWindowFocused { [self] in appState._focusedWindow = .appleTalkRouter }

            renderHeader()
            Spacing()

            if !router.errorMessage.isEmpty {
                Text(router.errorMessage)
                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), UI.platinumErrorTextColor)
                Spacing()
            }

            PlatinumTabView(
                "##at_router_tabs",
                tabs: ["Ports", "Routing Table", "Zones"],
                selection: router.$selectedTabIndex,
                width: 0,
                height: -2
            ) { [self] in
                switch router.selectedTabIndex {
                case 0:
                    renderPortsTab()
                case 1:
                    renderRoutingTableTab()
                default:
                    renderZonesTab()
                }
            }
        }
    }

    // MARK: - Header Bar

    @UIBuilder private func renderHeader() -> Void {
        ContentRegion { [self] avail in
            let startX = UI.cursorPos.x
            let btnW: Float = 88

            Image(textureID: SystemIconTextures.shared.appleTalk32, size: ImVec2(32, 32))
            SameLine(spacing: 12)
            Group { [self] in
                if router.isRunning {
                    let snap = router.snapshot
                    Text("AppleTalk Router is on.")
                    let summary = "\(PlatinumForm.plural(snap.ports.count, "port")) · \(PlatinumForm.plural(snap.routes.count, "route")) · \(PlatinumForm.plural(snap.zones.count, "zone")) · Forwarded: \(snap.stats.totalForwarded) · Dropped: \(snap.stats.totalDropped)"
                    Caption(summary)
                } else if router.isStarting {
                    Text("Starting AppleTalk Router...")
                    Caption("Opening ports and acquiring AppleTalk addresses...")
                } else {
                    Text("AppleTalk Router is off.")
                    Caption("Bridge EtherTalk, LocalTalk over UDP, TashTalk, and AURP networks into one AppleTalk internet.")
                }
            }

            SameLine(spacing: 0)
            SetCursorPosX(max(startX + 260, startX + avail.x - btnW))
            if router.isRunning {
                Button("Stop", size: ImVec2(btnW, 0)) { [self] in
                    router.stop()
                }
            } else if router.isStarting {
                Button("Cancel", size: ImVec2(btnW, 0)) { [self] in
                    router.stop()
                }
            } else {
                BeginDisabled(router.ports.isEmpty) { [self] in
                    Button("Start", size: ImVec2(btnW, 0)) { [self] in
                        router.start()
                    }
                    .isDefault(!router.ports.isEmpty)
                }
            }
        }
    }

    // MARK: - Tab 0: Ports

    @UIBuilder private func renderPortsTab() -> Void {
        ContentRegion { [self] avail in
            let selIdx = Int(router.selectedPortIndex)
            let selectedIsTashTalk = selIdx >= 0 && selIdx < router.ports.count && router.ports[selIdx].kind == .tashTalk
            let tableHeight = max(130, avail.y - (selectedIsTashTalk ? 210 : 166))
            let snapPorts = router.snapshot.ports

            ListFontScope { [self] in
                Table(
                    "##router_ports_table",
                    columns: 7,
                    flags: PlatinumForm.tableFlags,
                    outerSize: ImVec2(-1, tableHeight)
                ) { [self] in
                    TableSetupColumn("Port", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.30)
                    TableSetupColumn("Type", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 112)
                    TableSetupColumn("Mode", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 62)
                    TableSetupColumn("Address", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 68)
                    TableSetupColumn("Network", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 68)
                    TableSetupColumn("Zones", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.24)
                    TableSetupColumn("Fwd / Drop", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 74)
                    TableSetupScrollFreeze(cols: 0, rows: 1)
                    TableHeadersRow()

                    ForEachIndex(0..<router.ports.count) { [self] i in
                        let draft = router.ports[i]
                        let live: RouterPortSnapshot? = i < snapPorts.count ? snapPorts[i] : nil
                        let isSelected = router.selectedPortIndex == Int32(i)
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
                            set: { if $0 { router.selectedPortIndex = Int32(i) } }
                        )
                        Selectable("\(draft.displayPortName)##rport_\(i)", selected: selBinding, flags: selFlags)
                            .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)

                        TableNextColumn()
                        Text(draft.kind.displayName).styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)

                        TableNextColumn()
                        Text(draft.kind.isExterior ? "Peer" : draft.seedMode.displayName)
                            .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)

                        TableNextColumn()
                        let addrText = live?.address.map { "\($0.network).\($0.node)" } ?? "—"
                        Text(addrText).styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)

                        TableNextColumn()
                        let netText: String = {
                            if let r = live?.networkRange {
                                return r.start == r.end ? "\(r.start)" : "\(r.start)–\(r.end)"
                            }
                            return draft.displayRange
                        }()
                        Text(netText).styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)

                        TableNextColumn()
                        let zoneText: String = {
                            if let zs = live?.zones, !zs.isEmpty {
                                return zs.joined(separator: ", ")
                            }
                            return draft.zones.isEmpty ? "—" : draft.zones
                        }()
                        Text(zoneText).styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)

                        TableNextColumn()
                        let countersText = live.map { "\($0.forwardedPackets) / \($0.droppedPackets)" } ?? "—"
                        Text(countersText).styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)
                    }
                }
                .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
                .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), UI.platinumTableRowBgColor)
                .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), UI.platinumTableRowAltBgColor)
            }

            Spacing()

            // Add / Remove port row
            let canEdit = !router.isRunning && !router.isStarting
            BeginDisabled(!canEdit) { [self] in
                Button("Add Port", size: ImVec2(88, 0)) { [self] in
                    router.addPort(defaultInterface: appState.selectedInterfaceName)
                }
                SameLine(spacing: 8)
                let canRemove = router.selectedPortIndex >= 0 && Int(router.selectedPortIndex) < router.ports.count
                BeginDisabled(!canRemove) { [self] in
                    Button("Remove Port", size: ImVec2(96, 0)) { [self] in
                        router.removeSelectedPort()
                    }
                }
            }
            if !canEdit {
                SameLine(spacing: 12)
                Caption("Stop the router to modify port settings.").alignTextToFramePadding()
            }

            Spacing()

            // Selected Port Configuration Editor
            if selIdx >= 0 && selIdx < router.ports.count {
                renderPortEditor(index: selIdx, width: avail.x, editable: canEdit)
            }
        }
    }

    @UIBuilder private func renderPortEditor(index: Int, width: Float, editable: Bool) -> Void {
        let draft = router.ports[index]
        let boxWidth = max(320, width)
        let innerWidth = boxWidth - 20
        let labelColX = PlatinumForm.labelColumnX(
            labels: ["Type:", "Interface:", "Multicast:", "USB Device:", "Device Path:", "Peer:", "Mode:", "Network:", "Zones:"],
            startX: 0,
            gap: 10
        )

        PlatinumGroupBox("Port Settings", width: boxWidth) { [self] in
            BeginDisabled(!editable) { [self] in
                // Row 1: Type + Mode (P2P ports are managed dynamically by Trusted Peers)
                let editableKinds: [RouterPortKind] = [.etherTalk, .ltoUDP, .tashTalk, .aurp]
                let kindIndex = Binding<Int32>(
                    get: { Int32(editableKinds.firstIndex(of: router.ports[index].kind) ?? 0) },
                    set: { newVal in
                        let picked = editableKinds[max(0, min(Int(newVal), editableKinds.count - 1))]
                        router.updatePort(at: index) { p in
                            p.kind = picked
                            switch picked {
                            case .etherTalk:
                                if p.interface.isEmpty || p.interface.contains(":") || p.interface.hasPrefix("/") {
                                    p.interface = appState.selectedInterfaceName
                                }
                            case .ltoUDP:
                                p.interface = "\(LToUDPConstants.defaultMulticastGroup):\(LToUDPConstants.defaultPort)"
                                p.rangeEnd = p.rangeStart
                                // Non-extended LocalTalk supports exactly 1 zone (Inside AppleTalk Ch. 8 p. 8-4).
                                let firstZone = p.zones
                                    .split(separator: ",")
                                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                                    .first { !$0.isEmpty }
                                p.zones = firstZone ?? RouterPortConfig.defaultZoneName
                            case .tashTalk:
                                appState.refreshSerialDevices()
                                if !p.interface.hasPrefix("/") {
                                    p.interface = appState.availableSerialDevices.first?.path
                                        ?? appState.tashTalkDevicePath
                                }
                                p.rangeEnd = p.rangeStart
                                // Non-extended LocalTalk supports exactly 1 zone (Inside AppleTalk Ch. 8 p. 8-4).
                                let firstZone = p.zones
                                    .split(separator: ",")
                                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                                    .first { !$0.isEmpty }
                                p.zones = firstZone ?? RouterPortConfig.defaultZoneName
                            case .aurp:
                                if !p.interface.contains(".") || p.interface.hasPrefix("/") {
                                    p.interface = ""
                                }
                                p.seedMode = .nonSeed
                            case .p2p:
                                p.seedMode = .nonSeed
                            case .arap:
                                p.seedMode = .seed
                            }
                        }
                    }
                )
                Text("Type:").alignTextToFramePadding()
                SameLine(offsetFromStartX: labelColX)
                if draft.kind == .p2p || draft.kind == .arap {
                    Text(draft.kind.displayName).alignTextToFramePadding()
                } else {
                    Combo(
                        "##rport_kind",
                        currentItem: kindIndex,
                        items: editableKinds.map(\.displayName)
                    )
                    .itemWidth(176)
                }

                if !draft.kind.isExterior {
                    SameLine(spacing: 16)
                    Text("Mode:").alignTextToFramePadding()
                    SameLine(spacing: 8)
                    let modeIndex = Binding<Int32>(
                        get: { Int32(RouterSeedMode.allCases.firstIndex(of: router.ports[index].seedMode) ?? 0) },
                        set: { newVal in
                            let all = RouterSeedMode.allCases
                            let picked = all[max(0, min(Int(newVal), all.count - 1))]
                            router.updatePort(at: index) { $0.seedMode = picked }
                        }
                    )
                    Combo(
                        "##rport_mode",
                        currentItem: modeIndex,
                        items: RouterSeedMode.allCases.map(\.displayName)
                    )
                    .itemWidth(116)
                }

                // Row 2: Interface / Multicast / Peer
                let ifaceBinding = Binding<String>(
                    get: { router.ports[index].interface },
                    set: { val in router.updatePort(at: index) { $0.interface = val } }
                )
                let endpointWidth = max(160, innerWidth - labelColX)
                switch draft.kind {
                case .etherTalk:
                    Text("Interface:").alignTextToFramePadding()
                    SameLine(offsetFromStartX: labelColX)
                    if !appState.interfaceItems.isEmpty {
                        NetworkInterfacePicker(
                            "##rport_iface",
                            items: appState.interfaceItems,
                            selectedBSDName: ifaceBinding,
                            width: min(260, endpointWidth)
                        )
                    } else {
                        SetNextItemWidth(min(260, endpointWidth))
                        InputTextWithHint("##rport_iface_txt", hint: "en0", text: ifaceBinding)
                    }

                case .ltoUDP:
                    Text("Multicast:").alignTextToFramePadding()
                    SameLine(offsetFromStartX: labelColX)
                    SetNextItemWidth(min(260, endpointWidth))
                    InputTextWithHint("##rport_ltoudp", hint: "239.192.76.84:1954", text: ifaceBinding)

                case .tashTalk:
                    let devices = appState.availableSerialDevices
                    let refreshW: Float = 72
                    let pickerW = max(160, min(320, endpointWidth - refreshW - 8))
                    let preview: String = {
                        if let match = devices.first(where: { $0.path == draft.interface }) {
                            return match.displayLabel
                        }
                        if devices.isEmpty {
                            return "No USB serial devices detected"
                        }
                        return draft.interface.isEmpty ? "Select USB serial device..." : draft.interface
                    }()
                    Text("USB Device:").alignTextToFramePadding()
                    SameLine(offsetFromStartX: labelColX)
                    SetNextItemWidth(pickerW)
                    Combo("##rport_tashtalk_dev", previewValue: preview) { [self] in
                        if devices.isEmpty {
                            Selectable(
                                "No USB serial devices detected",
                                selected: .constant(false),
                                flags: ImGuiSelectableFlags(ImGuiSelectableFlags_Disabled.rawValue)
                            ) {}
                        } else {
                            ForEachIndex(devices.indices) { dIdx in
                                let dev = devices[dIdx]
                                let isSel = (dev.path == draft.interface)
                                Selectable(dev.displayLabel, selected: .constant(isSel)) {
                                    router.updatePort(at: index) { $0.interface = dev.path }
                                }
                            }
                        }
                    }
                    SameLine(spacing: 8)
                    Button("Refresh", size: ImVec2(refreshW, 0)) { [self] in
                        appState.refreshSerialDevices()
                    }

                    let pathHint: String = {
                        #if os(Linux)
                        return "/dev/ttyUSB0"
                        #else
                        return "/dev/cu.usbserial-..."
                        #endif
                    }()
                    Text("Device Path:").alignTextToFramePadding()
                    SameLine(offsetFromStartX: labelColX)
                    SetNextItemWidth(min(280, endpointWidth - 180))
                    InputTextWithHint("##rport_tashtalk_path", hint: pathHint, text: ifaceBinding)
                    SameLine(spacing: 10)
                    Caption("1 Mbps · 8N1 · RTS/CTS").alignTextToFramePadding()

                case .aurp:
                    Text("Peer:").alignTextToFramePadding()
                    SameLine(offsetFromStartX: labelColX)
                    SetNextItemWidth(min(240, endpointWidth - 110))
                    InputTextWithHint("##rport_aurp_peer", hint: "host or IP:387", text: ifaceBinding)
                    SameLine(spacing: 12)
                    Text("Local Port:").alignTextToFramePadding()
                    SameLine(spacing: 6)
                    let localPortBinding = Binding<String>(
                        get: { router.ports[index].localPort },
                        set: { val in
                            let digits = String(val.filter(\.isNumber).prefix(5))
                            router.updatePort(at: index) { $0.localPort = digits }
                        }
                    )
                    SetNextItemWidth(64)
                    InputText("##rport_aurp_lport", text: localPortBinding)

                case .p2p:
                    Text("Peer:").alignTextToFramePadding()
                    SameLine(offsetFromStartX: labelColX)
                    Text("Managed automatically by Trusted Peers.").alignTextToFramePadding()

                case .arap:
                    Text("Dial-In:").alignTextToFramePadding()
                    SameLine(offsetFromStartX: labelColX)
                    Text("Managed automatically by ARAP Dial-In Server.").alignTextToFramePadding()
                }

                // Row 3 & 4: Network Range + Zones (only when seeding/soft-seeding EtherTalk, LToUDP, or TashTalk)
                if !draft.kind.isExterior && draft.seedMode != .nonSeed {
                    let startBinding = Binding<String>(
                        get: { router.ports[index].rangeStart },
                        set: { val in
                            let digits = String(val.filter(\.isNumber).prefix(5))
                            router.updatePort(at: index) { p in
                                p.rangeStart = digits
                                if p.kind == .ltoUDP || p.kind == .tashTalk { p.rangeEnd = digits }
                            }
                        }
                    )
                    let endBinding = Binding<String>(
                        get: { router.ports[index].rangeEnd },
                        set: { val in
                            let digits = String(val.filter(\.isNumber).prefix(5))
                            router.updatePort(at: index) { $0.rangeEnd = digits }
                        }
                    )
                    let zonesBinding = Binding<String>(
                        get: { router.ports[index].zones },
                        set: { val in router.updatePort(at: index) { $0.zones = val } }
                    )

                    Text("Network:").alignTextToFramePadding()
                    SameLine(offsetFromStartX: labelColX)
                    SetNextItemWidth(68)
                    InputText("##rport_start", text: startBinding)
                    if draft.kind == .etherTalk {
                        SameLine(spacing: 6)
                        Text("to").alignTextToFramePadding()
                        SameLine(spacing: 6)
                        SetNextItemWidth(68)
                        InputText("##rport_end", text: endBinding)
                    }

                    SameLine(spacing: 16)
                    let isNonExtended = (draft.kind == .ltoUDP || draft.kind == .tashTalk)
                    Text(isNonExtended ? "Zone:" : "Zones:").alignTextToFramePadding()
                    SameLine(spacing: 8)
                    let zonesW = max(120, innerWidth - labelColX - (draft.kind == .etherTalk ? 228 : 132))
                    SetNextItemWidth(zonesW)
                    InputTextWithHint(
                        "##rport_zones",
                        hint: isNonExtended ? RouterPortConfig.defaultZoneName : "\(RouterPortConfig.defaultZoneName), Media Lab",
                        text: zonesBinding
                    )
                }
            }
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
            Child("##router_routes_empty", size: ImVec2(-1, -4),
                  childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)) {
                TextDisabled(router.isRunning ? "No routes learned yet." : "Start the router to view live routing table entries.")
            }
            .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
        } else {
            ListFontScope {
                Table(
                    "##router_routes_table",
                    columns: 6,
                    flags: PlatinumForm.tableFlags,
                    outerSize: ImVec2(-1, -4)
                ) {
                    TableSetupColumn("Network", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 88)
                    TableSetupColumn("Port", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.36)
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
            Child("##router_zones_empty", size: ImVec2(-1, -4),
                  childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)) {
                TextDisabled(router.isRunning ? "No zones learned yet." : "Start the router to view active AppleTalk zones.")
            }
            .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
        } else {
            ListFontScope {
                Table(
                    "##router_zones_table",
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
}
