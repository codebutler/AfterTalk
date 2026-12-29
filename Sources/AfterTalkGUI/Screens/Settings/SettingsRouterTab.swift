// SettingsRouterTab.swift
// AfterTalkGUI
//
// Settings Tab 12: AppleTalk Internet Router configuration with Classic Mac OS 9 CDEF 8 tabs:
// - Ports:        Local EtherTalk, LocalTalk over UDP, and TashTalk port configuration
// - AURP Tunnels: Remote GlobalTalk / Apple Internet Router / jrouter AURP peers
// Live port counters, RTMP Routing Table, ZIP Zones, and Router Log live in RouterActivityScreen.

import Foundation
import SwiftImGui
import CImGui
import AppleTalkCore
import AppleTalkP2P
import AppleTalkRouter

extension SettingsScreen {
    // MARK: - Pane 12: AppleTalk Router

    @UIBuilder func renderRouterHeader(width: Float) -> Void {
        let title: String
        let subtitle: String
        let control: SettingsServiceControl

        if router.isRunning {
            let snap = router.snapshot
            title = "AppleTalk Router is on."
            subtitle = "\(PlatinumForm.plural(snap.ports.count, "port")), \(PlatinumForm.plural(snap.routes.count, "route")), \(PlatinumForm.plural(snap.zones.count, "zone")), Forwarded: \(snap.stats.totalForwarded), Dropped: \(snap.stats.totalDropped)"
            control = .running { [self] in router.stop() }
        } else if router.isStarting {
            title = "Starting AppleTalk Router..."
            subtitle = "Opening ports and acquiring AppleTalk addresses..."
            control = .starting { [self] in router.stop() }
        } else {
            let autoBridge = p2p.snapshot.autoLANBridgeStatus
            title = "AppleTalk Router is off."
            if autoBridge.state == .active {
                let ifaces = autoBridge.bridgedInterfaces.isEmpty
                    ? "local LAN"
                    : autoBridge.bridgedInterfaces.joined(separator: ", ")
                let modeLabel = autoBridge.joinedExistingRouter ? "non-seed" : "soft-seed"
                subtitle = "Auto-bridging \(ifaces) for Peer Sharing (\(modeLabel)), click Start to use custom ports."
            } else {
                subtitle = "Bridge EtherTalk, UDP Ethernet, LocalTalk, TashTalk, and AURP into one AppleTalk internet."
            }
            control = .stopped(canStart: !router.ports.isEmpty) { [self] in
                router.ensureDefaultPorts(defaultInterface: appState.selectedInterfaceName)
                router.start()
            }
        }

        renderPaneHeader(
            id: "router",
            icon: SystemIconTextures.shared.router32,
            title: title,
            subtitle: subtitle,
            width: width,
            monitor: SettingsMonitorAction("Activity...", tooltip: "Open Router Activity") { [self] in
                appState.openRouterActivityWindow()
            },
            serviceControl: control
        )
    }

    @UIBuilder func renderRouterBody(width: Float) -> Void {
        let tabInnerWidth = max(320, width - 24)

        PlatinumTabView(
            "##settings_router_tabs",
            tabs: ["Ports", "AURP Tunnels"],
            selection: router.$selectedSettingsTab,
            width: width,
            height: -2
        ) { [self] in
            switch router.selectedSettingsTab {
            case 0:
                renderRouterPortsTab(innerWidth: tabInnerWidth)
            default:
                renderRouterAURPTunnelsTab(innerWidth: tabInnerWidth)
            }
        }
    }

    // MARK: - Tab 0: Local Ports

    @UIBuilder private func renderRouterPortsTab(innerWidth: Float) -> Void {
        let snapPorts = router.snapshot.ports
        let canEdit = !router.isRunning && !router.isStarting
        let localIndices = router.localPortIndices
        let selIdx: Int = {
            let raw = Int(router.selectedPortIndex)
            if localIndices.contains(raw) { return raw }
            return localIndices.first ?? -1
        }()

        let portEditorHeight: Float = {
            guard selIdx >= 0 && selIdx < router.ports.count else { return 49 }
            let draft = router.ports[selIdx]
            let hasNetRow = !draft.kind.isExterior && draft.seedMode != .nonSeed
            switch draft.kind {
            case .tashTalk:
                let customOpen = SerialDevicePicker.isCustomPathActive(
                    path: draft.interface,
                    devices: appState.availableSerialDevices,
                    useCustomPath: router.customSerialPathPortIDs.contains(draft.id)
                )
                if customOpen {
                    return hasNetRow ? 133 : 107
                }
                return hasNetRow ? 107 : 81
            case .etherTalk, .udpEthernet, .ltoUDP:
                return hasNetRow ? 107 : 81
            case .aurp, .p2p, .arap:
                return 81
            }
        }()
        let errorReserve: Float = router.errorMessage.isEmpty ? 0 : 24
        // Add/Remove row (~30) + Phase 1 transition checkbox row (~24) + spacing (12) + Port Settings box
        let tableHeight = max(100, (UI.contentRegionAvail.y - 66 - portEditorHeight - errorReserve).rounded(.down))

        ListFontScope { [self] in
            Table(
                "##settings_router_ports_table",
                columns: 5,
                flags: PlatinumForm.tableFlags,
                outerSize: ImVec2(innerWidth, tableHeight)
            ) { [self] in
                TableSetupColumn("Port", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.34)
                TableSetupColumn("Type", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 136)
                TableSetupColumn("Mode", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 68)
                TableSetupColumn("Network", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 78)
                TableSetupColumn("Zones", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.28)
                TableSetupScrollFreeze(cols: 0, rows: 1)
                TableHeadersRow()

                if localIndices.isEmpty {
                    TableNextRow()
                    TableNextColumn()
                    TextDisabled("No local ports configured. Click Add Port to begin.")
                    TableNextColumn()
                    TableNextColumn()
                    TableNextColumn()
                    TableNextColumn()
                } else {
                    ForEachIndex(0..<localIndices.count) { [self] rowIdx in
                        let portIdx = localIndices[rowIdx]
                        let draft = router.ports[portIdx]
                        let live: RouterPortSnapshot? = portIdx < snapPorts.count ? snapPorts[portIdx] : nil
                        let isSelected = selIdx == portIdx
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
                            set: { if $0 { router.selectedPortIndex = Int32(portIdx) } }
                        )
                        Selectable("\(draft.displayPortName)##srport_\(portIdx)", selected: selBinding, flags: selFlags)
                            .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)

                        TableNextColumn()
                        Text(draft.kind.displayName).styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)

                        TableNextColumn()
                        Text(draft.kind.isExterior ? "Peer" : draft.seedMode.displayName)
                            .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)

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
                    }
                }
            }
            .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
            .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), UI.platinumTableRowBgColor)
            .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), UI.platinumTableRowAltBgColor)
        }

        Spacing()

        BeginDisabled(!canEdit) { [self] in
            Button("Add Port", size: ImVec2(88, 0)) { [self] in
                router.addPort(defaultInterface: appState.selectedInterfaceName)
            }
            SameLine(spacing: 8)
            let canRemove = selIdx >= 0 && selIdx < router.ports.count
            BeginDisabled(!canRemove) { [self] in
                Button("Remove Port", size: ImVec2(96, 0)) { [self] in
                    router.selectedPortIndex = Int32(selIdx)
                    router.removeSelectedPort()
                }
            }
        }
        if !canEdit {
            SameLine(spacing: 12)
            Caption("Stop the router to modify port settings.").alignTextToFramePadding()
        }

        Spacing()

        BeginDisabled(!canEdit) { [self] in
            let phase1Binding = Binding<Bool>(
                get: { router.phase1TransitionRouting },
                set: { router.setPhase1TransitionRouting($0) }
            )
            Checkbox("Phase 1 transition routing", value: phase1Binding)
                .tooltip("Serve EtherTalk Phase 1 (Ethernet II 0x809B / 0x80F3) alongside Phase 2 on Ethernet ports. LocalTalk, TashTalk, and LToUDP ports serve Phase 1 automatically.")
        }

        Spacing()

        if selIdx >= 0 && selIdx < router.ports.count {
            renderRouterPortEditor(index: selIdx, width: innerWidth, editable: canEdit)
        } else {
            PlatinumGroupBox("Port Settings", width: innerWidth) {
                TextDisabled("Select a port above to edit its configuration.")
            }
        }

        renderPaneError(router.errorMessage)
    }

    // MARK: - Tab 1: AURP Tunnels

    @UIBuilder private func renderRouterAURPTunnelsTab(innerWidth: Float) -> Void {
        let snapPorts = router.snapshot.ports
        let canEdit = !router.isRunning && !router.isStarting
        let aurpIndices = router.aurpPortIndices

        Caption("Connect to remote Apple Internet Router, jrouter, or GlobalTalk peers over UDP (port 387).", wrapped: true)
        Spacing()

        ContentRegion { [self] rem in
            let statusReserve: Float = canEdit ? 0 : 17
            let errorReserve: Float = router.errorMessage.isEmpty ? 0 : 24
            // Spacing (8) + Input row (26) + Classic Mac software footer (Spacing 4 + Geneva 13 = 17)
            let tableH = max(120, (rem.y - 51 - statusReserve - errorReserve).rounded(.down))

            ListFontScope { [self] in
                Table(
                    "##settings_router_aurp_table",
                    columns: 3,
                    flags: PlatinumForm.tableFlags,
                    outerSize: ImVec2(innerWidth, tableH)
                ) { [self] in
                    TableSetupColumn("Remote Peer", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.48)
                    TableSetupColumn("Local Port", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 78)
                    TableSetupColumn("Zones", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.36)
                    TableSetupScrollFreeze(cols: 0, rows: 1)
                    TableHeadersRow()

                    if aurpIndices.isEmpty {
                        TableNextRow()
                        TableNextColumn()
                        TextDisabled("No AURP tunnels configured.")
                        TableNextColumn()
                        TableNextColumn()
                    } else {
                        ForEachIndex(0..<aurpIndices.count) { [self] rowIdx in
                            let portIdx = aurpIndices[rowIdx]
                            let draft = router.ports[portIdx]
                            let live: RouterPortSnapshot? = portIdx < snapPorts.count ? snapPorts[portIdx] : nil
                            let isSelected = router.selectedAURPIndex == Int32(rowIdx)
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
                                set: { if $0 { router.selectedAURPIndex = Int32(rowIdx) } }
                            )
                            Selectable("\(draft.displayPortName)##raurp_\(rowIdx)", selected: selBinding, flags: selFlags)
                                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)

                            TableNextColumn()
                            let portStr = draft.localPort.isEmpty ? "\(AURPConstants.defaultPort)" : draft.localPort
                            Text("UDP \(portStr)").styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)

                            TableNextColumn()
                            let zonesStr: String = {
                                if let zs = live?.zones, !zs.isEmpty {
                                    return zs.joined(separator: ", ")
                                }
                                return router.isRunning ? "Connecting..." : "—"
                            }()
                            Text(zonesStr).styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)
                        }
                    }
                }
                .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
                .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), UI.platinumTableRowBgColor)
                .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), UI.platinumTableRowAltBgColor)
            }

            Spacing()

            BeginDisabled(!canEdit) { [self] in
                let addBtnW: Float = 64
                let remBtnW: Float = 72
                let localPortW: Float = 56
                let portLblW = UI.calcTextSize("Local:").x
                let peerInputW = max(120, innerWidth - portLblW - localPortW - addBtnW - remBtnW - 34)

                SetNextItemWidth(peerInputW)
                InputTextWithHint("##router_aurp_peer_draft", hint: "host or IP[:387]", text: router.$aurpPeerDraft)
                    .onSubmit { [self] in
                        router.addAURPTunnel(peer: router.aurpPeerDraft, localPort: router.aurpLocalPortDraft)
                    }
                SameLine(spacing: 8)
                Text("Local:").alignTextToFramePadding()
                SameLine(spacing: 4)
                let localPortBinding = Binding<String>(
                    get: { router.aurpLocalPortDraft },
                    set: { router.aurpLocalPortDraft = String($0.filter(\.isNumber).prefix(5)) }
                )
                SetNextItemWidth(localPortW)
                InputText("##router_aurp_local_port", text: localPortBinding)
                SameLine(spacing: 8)
                let canAdd = !router.aurpPeerDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                BeginDisabled(!canAdd) { [self] in
                    Button("Add", size: ImVec2(addBtnW, 0)) { [self] in
                        router.addAURPTunnel(peer: router.aurpPeerDraft, localPort: router.aurpLocalPortDraft)
                    }
                }
                SameLine(spacing: 8)
                let canRemove = router.selectedAURPIndex >= 0 && Int(router.selectedAURPIndex) < aurpIndices.count
                BeginDisabled(!canRemove) { [self] in
                    Button("Remove", size: ImVec2(remBtnW, 0)) { [self] in
                        router.removeSelectedAURPTunnel()
                    }
                }
            }

            if !canEdit {
                Caption("Stop the router to add or remove AURP tunnels.")
            }

            renderPaneError(router.errorMessage)

            renderBottomSoftwareLinks(
                prefix: "Classic Mac software:",
                links: [
                    ExternalLinkItem(label: "Apple Internet Router 3", url: "https://macintoshgarden.org/apps/apple-internet-router"),
                ]
            )
        }
    }

    @UIBuilder private func renderRouterPortEditor(index: Int, width: Float, editable: Bool) -> Void {
        let draft = router.ports[index]
        let boxWidth = max(320, width)
        let innerWidth = boxWidth - 20
        let labelColX = PlatinumForm.labelColumnX(
            labels: ["Type:", "Interface:", "UDP Endpoint:", "Multicast:", "USB Device:", "Device Path:", "Mode:", "Network:", "Zones:"],
            startX: 0,
            gap: 10
        )

        PlatinumGroupBox("Port Settings", width: boxWidth) { [self] in
            BeginDisabled(!editable) { [self] in
                // Row 1: Type + Mode (AURP tunnels live in the AURP Tunnels tab; P2P / ARAP are dynamic)
                let editableKinds: [RouterPortKind] = [.etherTalk, .udpEthernet, .ltoUDP, .tashTalk]
                let kindIndex = Binding<Int32>(
                    get: { Int32(editableKinds.firstIndex(of: router.ports[index].kind) ?? 0) },
                    set: { newVal in
                        let picked = editableKinds[max(0, min(Int(newVal), editableKinds.count - 1))]
                        guard picked != router.ports[index].kind else { return }
                        router.updatePort(at: index) { p in
                            p.kind = picked
                            switch picked {
                            case .etherTalk:
                                if p.interface.isEmpty || p.interface.contains(":") || p.interface.hasPrefix("/") {
                                    p.interface = appState.selectedInterfaceName
                                }
                            case .udpEthernet:
                                if !UDPEthernetSpec.isUDPEthernetInterface(p.interface) {
                                    p.interface = "udp://127.0.0.1:15000"
                                }
                                if p.rangeEnd.trimmingCharacters(in: .whitespaces).isEmpty || p.rangeEnd == p.rangeStart,
                                   let startNum = Int(p.rangeStart), startNum >= 1, startNum <= 65274 {
                                    p.rangeEnd = "\(startNum + 5)"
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
                                router.customSerialPathPortIDs.remove(p.id)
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
                            case .aurp, .p2p:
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
                        "##srport_kind",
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
                            guard picked != router.ports[index].seedMode else { return }
                            router.updatePort(at: index) { $0.seedMode = picked }
                        }
                    )
                    Combo(
                        "##srport_mode",
                        currentItem: modeIndex,
                        items: RouterSeedMode.allCases.map(\.displayName)
                    )
                    .itemWidth(116)
                }

                // Row 2: Interface / Multicast / USB Device
                let ifaceBinding = Binding<String>(
                    get: { router.ports[index].interface },
                    set: { val in
                        guard val != router.ports[index].interface else { return }
                        router.updatePort(at: index) { $0.interface = val }
                    }
                )
                let endpointWidth = max(160, innerWidth - labelColX)
                switch draft.kind {
                case .etherTalk:
                    Text("Interface:").alignTextToFramePadding()
                    SameLine(offsetFromStartX: labelColX)
                    if !appState.interfaceItems.isEmpty {
                        NetworkInterfacePicker(
                            "##srport_iface",
                            items: appState.interfaceItems,
                            selectedBSDName: ifaceBinding,
                            width: min(260, endpointWidth)
                        )
                    } else {
                        SetNextItemWidth(min(260, endpointWidth))
                        InputTextWithHint("##srport_iface_txt", hint: "en0", text: ifaceBinding)
                    }

                case .udpEthernet:
                    Text("UDP Endpoint:").alignTextToFramePadding()
                    SameLine(offsetFromStartX: labelColX)
                    SetNextItemWidth(min(300, endpointWidth))
                    InputTextWithHint("##srport_udpeth", hint: "udp://127.0.0.1:15000", text: ifaceBinding)
                        .tooltip("Zero-root QEMU -netdev dgram / l2_hub.py endpoint: udp://<host>:<port> or udp://<localHost>:<localPort>@<remoteHost>:<remotePort>.")

                case .ltoUDP:
                    Text("Multicast:").alignTextToFramePadding()
                    SameLine(offsetFromStartX: labelColX)
                    SetNextItemWidth(min(260, endpointWidth))
                    InputTextWithHint("##srport_ltoudp", hint: "239.192.76.84:1954", text: ifaceBinding)

                case .tashTalk:
                    let portID = draft.id
                    let useCustomPathBinding = Binding<Bool>(
                        get: { router.customSerialPathPortIDs.contains(portID) },
                        set: { enabled in
                            if enabled {
                                router.customSerialPathPortIDs.insert(portID)
                            } else {
                                router.customSerialPathPortIDs.remove(portID)
                            }
                        }
                    )
                    let refreshW: Float = 72
                    let pickerW = max(160, min(280, endpointWidth - refreshW - 8 - 150))
                    SerialDevicePicker(
                        id: "srport_tashtalk",
                        fieldLabel: "USB Device:",
                        emptyPlaceholder: "No USB serial devices detected",
                        unselectedPlaceholder: "Select USB serial device...",
                        devices: appState.availableSerialDevices,
                        devicePath: ifaceBinding,
                        useCustomPath: useCustomPathBinding,
                        labelColX: labelColX,
                        fieldWidth: endpointWidth,
                        pickerWidth: pickerW,
                        pathFieldWidth: min(pickerW + 8 + refreshW, endpointWidth),
                        refreshWidth: refreshW,
                        trailingCaption: "1 Mbps, 8N1, RTS/CTS",
                        onRefresh: { [self] in
                            appState.refreshSerialDevices()
                            return appState.availableSerialDevices
                        }
                    )

                case .aurp:
                    Text("Peer:").alignTextToFramePadding()
                    SameLine(offsetFromStartX: labelColX)
                    Text("Managed in the AURP Tunnels tab.").alignTextToFramePadding()

                case .p2p:
                    Text("Peer:").alignTextToFramePadding()
                    SameLine(offsetFromStartX: labelColX)
                    Text("Managed automatically by Trusted Peers.").alignTextToFramePadding()

                case .arap:
                    Text("Dial-In:").alignTextToFramePadding()
                    SameLine(offsetFromStartX: labelColX)
                    Text("Managed automatically by ARAP Dial-In Server.").alignTextToFramePadding()
                }

                // Row 3: Network Range + Zones (when seeding/soft-seeding EtherTalk, LToUDP, or TashTalk)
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

                    let isExtendedPort = (draft.kind == .etherTalk || draft.kind == .udpEthernet)
                    Text("Network:").alignTextToFramePadding()
                    SameLine(offsetFromStartX: labelColX)
                    SetNextItemWidth(68)
                    InputText("##srport_start", text: startBinding)
                    if isExtendedPort {
                        SameLine(spacing: 6)
                        Text("to").alignTextToFramePadding()
                        SameLine(spacing: 6)
                        SetNextItemWidth(68)
                        InputText("##srport_end", text: endBinding)
                    }

                    SameLine(spacing: 16)
                    let isNonExtended = !isExtendedPort
                    Text(isNonExtended ? "Zone:" : "Zones:").alignTextToFramePadding()
                    SameLine(spacing: 8)
                    let zonesW = max(120, innerWidth - labelColX - (isExtendedPort ? 228 : 132))
                    SetNextItemWidth(zonesW)
                    InputTextWithHint(
                        "##srport_zones",
                        hint: isNonExtended ? RouterPortConfig.defaultZoneName : "\(RouterPortConfig.defaultZoneName), Media Lab",
                        text: zonesBinding
                    )
                }
            }
        }
    }
}
