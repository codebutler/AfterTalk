// SettingsRouterTab.swift
// AfterTalkGUI
//
// Settings Tab 12: AppleTalk Internet Router configuration with Classic Mac OS 9 CDEF 8 tabs:
// - Ports:        Local EtherTalk, LocalTalk over UDP, and TashTalk port configuration
// - AURP Tunnels: Remote GlobalTalk / Apple Internet Router / jrouter AURP peers
// - Advanced:     Phase 1 transition routing and advanced compatibility options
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
                router.ensureDefaultPorts(defaultInterface: appState.links.defaultInterface)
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
            tabs: ["Ports", "AURP Tunnels", "Advanced"],
            selection: router.$selectedSettingsTab,
            width: width,
            height: -2
        ) { [self] in
            switch router.selectedSettingsTab {
            case 0:
                renderRouterPortsTab(innerWidth: tabInnerWidth)
            case 1:
                renderRouterAURPTunnelsTab(innerWidth: tabInnerWidth)
            default:
                renderRouterAdvancedTab(innerWidth: tabInnerWidth)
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

        let errorReserve: Float = router.errorMessage.isEmpty ? 0 : 24
        // Add/Edit/Remove row (~26) + Spacing (8)
        let tableHeight = max(140, (UI.contentRegionAvail.y - 34 - errorReserve).rounded(.down))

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
                    TextDisabled("No local ports configured. Click Add Port... to begin.")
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
                            ImGuiSelectableFlags_AllowOverlap.rawValue |
                            ImGuiSelectableFlags_AllowDoubleClick.rawValue
                        )
                        let selBinding = Binding<Bool>(
                            get: { isSelected },
                            set: { if $0 { router.selectedPortIndex = Int32(portIdx) } }
                        )
                        Selectable("\(draft.displayPortName)##srport_\(portIdx)", selected: selBinding, flags: selFlags)
                            .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)
                            .styleColor(ImGuiCol(ImGuiCol_Header.rawValue), ImVec4(0, 0, 0, 0))
                            .styleColor(ImGuiCol(ImGuiCol_HeaderHovered.rawValue), ImVec4(0, 0, 0, 0))
                            .styleColor(ImGuiCol(ImGuiCol_HeaderActive.rawValue), ImVec4(0, 0, 0, 0))
                            .onDoubleClicked { [self] in
                                guard canEdit else { return }
                                router.openEditPortModal(at: portIdx)
                            }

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

        let hasSelection = selIdx >= 0 && selIdx < router.ports.count
        BeginDisabled(!canEdit) { [self] in
            Button("Add Port...##srport_add", size: ImVec2(94, 0)) { [self] in
                router.openAddPortModal(defaultInterface: appState.links.defaultInterface)
            }
            SameLine(spacing: 8)
            BeginDisabled(!hasSelection) { [self] in
                Button("Edit...##srport_edit", size: ImVec2(68, 0)) { [self] in
                    router.openEditPortModal(at: selIdx)
                }
                SameLine(spacing: 8)
                Button("Remove Port##srport_rm", size: ImVec2(96, 0)) { [self] in
                    router.selectedPortIndex = Int32(selIdx)
                    router.removeSelectedPort()
                }
            }
        }

        renderRouterPortModal()
        renderPaneError(router.errorMessage)
    }

    // MARK: - Tab 2: Advanced

    @UIBuilder private func renderRouterAdvancedTab(innerWidth: Float) -> Void {
        let canEdit = !router.isRunning && !router.isStarting

        PlatinumGroupBox("EtherTalk Compatibility", width: innerWidth) { [self] in
            BeginDisabled(!canEdit) { [self] in
                let phase1Binding = Binding<Bool>(
                    get: { router.phase1TransitionRouting },
                    set: { router.setPhase1TransitionRouting($0) }
                )
                Checkbox("Phase 1 transition routing", value: phase1Binding)
            }
            Caption(
                "Serve EtherTalk Phase 1 (Ethernet II 0x809B / 0x80F3) alongside Phase 2 on Ethernet ports for System 6 and early Mac OS clients. LocalTalk, TashTalk, and LToUDP ports serve Phase 1 automatically.",
                wrapped: true
            )
        }

        renderPaneError(router.errorMessage)
    }

    // MARK: - Tab 1: AURP Tunnels

    @UIBuilder private func renderRouterAURPTunnelsTab(innerWidth: Float) -> Void {
        let snapPorts = router.snapshot.ports
        let canEdit = !router.isRunning && !router.isStarting
        let aurpIndices = router.aurpPortIndices

        ContentRegion { [self] rem in
            let errorReserve: Float = router.errorMessage.isEmpty ? 0 : 24
            // Spacing (8) + Button row (26) + peer links footer (Spacing 4 + Geneva 13 = 17)
            let tableH = max(140, (rem.y - 51 - errorReserve).rounded(.down))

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
                                ImGuiSelectableFlags_AllowOverlap.rawValue |
                                ImGuiSelectableFlags_AllowDoubleClick.rawValue
                            )
                            let selBinding = Binding<Bool>(
                                get: { isSelected },
                                set: { if $0 { router.selectedAURPIndex = Int32(rowIdx) } }
                            )
                            Selectable("\(draft.displayPortName)##raurp_\(rowIdx)", selected: selBinding, flags: selFlags)
                                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)
                                .styleColor(ImGuiCol(ImGuiCol_Header.rawValue), ImVec4(0, 0, 0, 0))
                                .styleColor(ImGuiCol(ImGuiCol_HeaderHovered.rawValue), ImVec4(0, 0, 0, 0))
                                .styleColor(ImGuiCol(ImGuiCol_HeaderActive.rawValue), ImVec4(0, 0, 0, 0))
                                .onDoubleClicked { [self] in
                                    guard canEdit else { return }
                                    router.openEditAURPModal(rowIndex: rowIdx)
                                }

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

            let hasSelection = router.selectedAURPIndex >= 0 && Int(router.selectedAURPIndex) < aurpIndices.count
            BeginDisabled(!canEdit) { [self] in
                Button("Add Tunnel...##raurp_add", size: ImVec2(106, 0)) { [self] in
                    router.openAddAURPModal()
                }
                SameLine(spacing: 8)
                BeginDisabled(!hasSelection) { [self] in
                    Button("Edit...##raurp_edit", size: ImVec2(68, 0)) { [self] in
                        router.openEditAURPModal(rowIndex: Int(router.selectedAURPIndex))
                    }
                    SameLine(spacing: 8)
                    Button("Remove##raurp_rm", size: ImVec2(74, 0)) { [self] in
                        router.removeSelectedAURPTunnel()
                    }
                }
            }

            renderRouterAURPModal()
            renderPaneError(router.errorMessage)

            renderBottomSoftwareLinks(
                prefix: "Connect to remote",
                links: [
                    ExternalLinkItem(label: "Apple Internet Router 3", url: "https://macintoshgarden.org/apps/apple-internet-router"),
                    ExternalLinkItem(label: "jrouter", url: "https://gitea.drjosh.dev/josh/jrouter"),
                    ExternalLinkItem(label: "GlobalTalk", url: "https://marchintosh.com/globaltalk.html"),
                ],
                conjunction: "or",
                suffix: "peers."
            )
        }
    }

    // MARK: - Add / Edit Router Port Modal

    @UIBuilder private func renderRouterPortModal() -> Void {
        let isEditing = router.editingPortIndex != nil
        let modalTitle = isEditing ? "Edit Router Port###router_port_modal" : "Add Router Port###router_port_modal"
        OpenPopupTrigger(modalTitle, trigger: router.$showPortModal)
        let modalFlags = ImGuiWindowFlags(
            ImGuiWindowFlags_NoResize.rawValue |
            ImGuiWindowFlags_AlwaysAutoResize.rawValue
        )
        PopupModal(modalTitle, flags: modalFlags) { [self] in
            let startX = UI.cursorPos.x
            let modalW: Float = 456
            let labelColX = PlatinumForm.labelColumnX(
                labels: ["Type:", "Mode:", "Interface:", "UDP Endpoint:", "Multicast:", "USB Device:", "Device Path:", "Network:", "Zones:"],
                startX: startX,
                gap: 10
            )
            let fieldW = max(180, startX + modalW - labelColX)
            let draft = router.portModalDraft

            // Row 1: Type + Mode
            let editableKinds = router.platformLabels.routerPortKinds
            let kindIndex = Binding<Int32>(
                get: { Int32(editableKinds.firstIndex(of: router.portModalDraft.kind) ?? 0) },
                set: { newVal in
                    let picked = editableKinds[max(0, min(Int(newVal), editableKinds.count - 1))]
                    guard picked != router.portModalDraft.kind else { return }
                    var p = router.portModalDraft
                    p.kind = picked
                    switch picked {
                    case .etherTalk:
                        if p.interface.isEmpty || p.interface.contains(":") || p.interface.hasPrefix("/") {
                            p.interface = appState.links.defaultInterface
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
                        let firstZone = p.zones
                            .split(separator: ",")
                            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                            .first { !$0.isEmpty }
                        p.zones = firstZone ?? RouterPortConfig.defaultZoneName
                    case .tashTalk:
                        appState.refreshSerialDevices()
                        router.portModalUseCustomSerialPath = false
                        if !p.interface.hasPrefix("/") {
                            p.interface = appState.links.serialDevices.first?.path
                                ?? appState.links.tashTalkDevice
                        }
                        p.rangeEnd = p.rangeStart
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
                    router.portModalDraft = p
                }
            )
            Text("Type:").alignTextToFramePadding()
            SameLine(offsetFromStartX: labelColX)
            if !editableKinds.contains(draft.kind) {
                Text(draft.kind.displayName).alignTextToFramePadding()
            } else {
                Combo(
                    "##srport_modal_kind",
                    currentItem: kindIndex,
                    items: editableKinds.map(\.displayName)
                )
                .itemWidth(fieldW)
            }

            if !draft.kind.isExterior {
                Text("Mode:").alignTextToFramePadding()
                SameLine(offsetFromStartX: labelColX)
                let modeIndex = Binding<Int32>(
                    get: { Int32(RouterSeedMode.allCases.firstIndex(of: router.portModalDraft.seedMode) ?? 0) },
                    set: { newVal in
                        let all = RouterSeedMode.allCases
                        let picked = all[max(0, min(Int(newVal), all.count - 1))]
                        router.portModalDraft.seedMode = picked
                    }
                )
                Combo(
                    "##srport_modal_mode",
                    currentItem: modeIndex,
                    items: RouterSeedMode.allCases.map(\.displayName)
                )
                .itemWidth(148)
            }

            // Endpoint / Interface row
            let ifaceBinding = Binding<String>(
                get: { router.portModalDraft.interface },
                set: { router.portModalDraft.interface = $0 }
            )
            switch draft.kind {
            case .etherTalk:
                Text("Interface:").alignTextToFramePadding()
                SameLine(offsetFromStartX: labelColX)
                if !appState.links.interfaceItems.isEmpty {
                    NetworkInterfacePicker(
                        "##srport_modal_iface",
                        items: appState.links.interfaceItems,
                        selectedBSDName: ifaceBinding,
                        width: fieldW
                    )
                } else {
                    SetNextItemWidth(fieldW)
                    InputTextWithHint("##srport_modal_iface_txt", hint: "en0", text: ifaceBinding)
                }

            case .udpEthernet:
                Text("UDP Endpoint:").alignTextToFramePadding()
                SameLine(offsetFromStartX: labelColX)
                SetNextItemWidth(fieldW)
                InputTextWithHint("##srport_modal_udpeth", hint: "udp://127.0.0.1:15000", text: ifaceBinding)
                    .tooltip("Zero-root QEMU -netdev dgram / l2_hub.py endpoint: udp://<host>:<port> or udp://<localHost>:<localPort>@<remoteHost>:<remotePort>.")

            case .ltoUDP:
                Text("Multicast:").alignTextToFramePadding()
                SameLine(offsetFromStartX: labelColX)
                SetNextItemWidth(fieldW)
                InputTextWithHint("##srport_modal_ltoudp", hint: "239.192.76.84:1954", text: ifaceBinding)

            case .tashTalk:
                let refreshW: Float = 72
                let pickerW = max(140, fieldW - refreshW - 8)
                SerialDevicePicker(
                    id: "srport_modal_tashtalk",
                    fieldLabel: "USB Device:",
                    emptyPlaceholder: "No USB serial devices detected",
                    unselectedPlaceholder: "Select USB serial device...",
                    devices: appState.links.serialDevices,
                    devicePath: ifaceBinding,
                    useCustomPath: router.$portModalUseCustomSerialPath,
                    labelColX: labelColX,
                    fieldWidth: fieldW,
                    pickerWidth: pickerW,
                    pathFieldWidth: fieldW,
                    refreshWidth: refreshW,
                    onRefresh: { [self] in
                        appState.refreshSerialDevices()
                        return appState.links.serialDevices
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

            // Network Range & Zones (when seeding/soft-seeding)
            if !draft.kind.isExterior && draft.seedMode != .nonSeed {
                let startBinding = Binding<String>(
                    get: { router.portModalDraft.rangeStart },
                    set: { val in
                        let digits = String(val.filter(\.isNumber).prefix(5))
                        router.portModalDraft.rangeStart = digits
                        if router.portModalDraft.kind == .ltoUDP || router.portModalDraft.kind == .tashTalk {
                            router.portModalDraft.rangeEnd = digits
                        }
                    }
                )
                let endBinding = Binding<String>(
                    get: { router.portModalDraft.rangeEnd },
                    set: { router.portModalDraft.rangeEnd = String($0.filter(\.isNumber).prefix(5)) }
                )
                let zonesBinding = Binding<String>(
                    get: { router.portModalDraft.zones },
                    set: { router.portModalDraft.zones = $0 }
                )

                let isExtendedPort = (draft.kind == .etherTalk || draft.kind == .udpEthernet)
                Text("Network:").alignTextToFramePadding()
                SameLine(offsetFromStartX: labelColX)
                SetNextItemWidth(76)
                InputText("##srport_modal_start", text: startBinding)
                if isExtendedPort {
                    SameLine(spacing: 8)
                    Text("to").alignTextToFramePadding()
                    SameLine(spacing: 8)
                    SetNextItemWidth(76)
                    InputText("##srport_modal_end", text: endBinding)
                }

                let isNonExtended = !isExtendedPort
                Text(isNonExtended ? "Zone:" : "Zones:").alignTextToFramePadding()
                SameLine(offsetFromStartX: labelColX)
                SetNextItemWidth(fieldW)
                InputTextWithHint(
                    "##srport_modal_zones",
                    hint: isNonExtended ? RouterPortConfig.defaultZoneName : "\(RouterPortConfig.defaultZoneName), Media Lab",
                    text: zonesBinding
                )
            }

            if !router.portModalError.isEmpty {
                Spacing()
                Text(router.portModalError)
                    .wrapped()
                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), UI.platinumErrorTextColor)
            }

            DialogButtonBar(
                trailing: [
                    DialogButton("Cancel", minWidth: 80) { [self] in
                        router.showPortModal = false
                        router.portModalError = ""
                        CloseCurrentPopup.now()
                    },
                    DialogButton(isEditing ? "Save" : "Add", minWidth: 80, isDefault: true) { [self] in
                        if router.savePortModal() {
                            CloseCurrentPopup.now()
                        }
                    },
                ],
                width: modalW
            )
        }
    }

    // MARK: - Add / Edit AURP Tunnel Modal

    @UIBuilder private func renderRouterAURPModal() -> Void {
        let isEditing = router.editingAURPPortIndex != nil
        let modalTitle = isEditing ? "Edit AURP Tunnel###router_aurp_modal" : "Add AURP Tunnel###router_aurp_modal"
        OpenPopupTrigger(modalTitle, trigger: router.$showAURPModal)
        let modalFlags = ImGuiWindowFlags(
            ImGuiWindowFlags_NoResize.rawValue |
            ImGuiWindowFlags_AlwaysAutoResize.rawValue
        )
        PopupModal(modalTitle, flags: modalFlags) { [self] in
            let startX = UI.cursorPos.x
            let modalW: Float = 416
            let lblX = PlatinumForm.labelColumnX(
                labels: ["Remote Peer:", "Local Port:"],
                startX: startX,
                gap: 10
            )
            let fldW = max(180, startX + modalW - lblX)

            Text("Remote Peer:").alignTextToFramePadding()
            SameLine(offsetFromStartX: lblX)
            SetNextItemWidth(fldW)
            InputTextWithHint("##router_aurp_modal_peer", hint: "host or IP[:387]", text: router.$aurpModalPeer)

            let localPortBinding = Binding<String>(
                get: { router.aurpModalLocalPort },
                set: { router.aurpModalLocalPort = String($0.filter(\.isNumber).prefix(5)) }
            )
            Text("Local Port:").alignTextToFramePadding()
            SameLine(offsetFromStartX: lblX)
            SetNextItemWidth(76)
            InputText("##router_aurp_modal_port", text: localPortBinding)
            SameLine(spacing: 8)
            Caption("UDP (default 387)").alignTextToFramePadding()

            if !router.aurpModalError.isEmpty {
                Spacing()
                Text(router.aurpModalError)
                    .wrapped()
                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), UI.platinumErrorTextColor)
            }

            let canSubmit = !router.aurpModalPeer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            DialogButtonBar(
                trailing: [
                    DialogButton("Cancel", minWidth: 80) { [self] in
                        router.showAURPModal = false
                        router.aurpModalError = ""
                        CloseCurrentPopup.now()
                    },
                    DialogButton(isEditing ? "Save" : "Add", minWidth: 80, enabled: canSubmit, isDefault: true) { [self] in
                        if router.saveAURPModal() {
                            CloseCurrentPopup.now()
                        }
                    },
                ],
                width: modalW
            )
        }
    }
}
