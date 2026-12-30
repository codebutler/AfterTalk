// NetworkMapInspectorDialog.swift
// AfterTalkGUI
//
// Unified Classic Mac OS 9 Platinum Remote Computer / Printer "Get Info" (Cmd+I)
// floating dialog reachable from BOTH Network Map and Chooser (AppleShare,
// Printers, and Remote Control).
//
// Strictly follows Mac OS 8/9 Appearance Manager / Platinum HIG:
// - `NoResize`, fixed-width calm Classic Mac layout
// - Crisp 32×32 header icon (custom AFP `volumeIconAndMask` `ICN#` when probed,
//   falling back to era-appropriate Classic Mac / Printer icon) + title & meaningful
//   subtitle only (zero filler subtitles)
// - Grouped **Identity & Network**, **Services & Capabilities** (multi-column Geneva
//   list), and **System & Software** progressive sections
// - Live **Refresh**, on-demand **Deep Probe…** (ANA / Program Linking Finder AE),
//   in-place fixed-width **Copy Info** confirmation (zero layout shift), and
//   100% action parity via **Actions ▾** + primary quick action.

import Foundation
import SwiftImGui
import CImGui
import AfterTalkClient

@MainActor
struct NetworkMapInspectorDialog: Screen {
    static let iconPickerModalName = "Choose Icon###nm_choose_icon_modal"

    let state: AppState

    private let contentWidth: Float = 476

    private struct ActionItem: Sendable {
        let label: String
        let shortcut: String?
        let startsGroup: Bool
        let action: @MainActor @Sendable () -> Void

        init(
            label: String,
            shortcut: String? = nil,
            startsGroup: Bool = false,
            action: @escaping @MainActor @Sendable () -> Void
        ) {
            self.label = label
            self.shortcut = shortcut
            self.startsGroup = startsGroup
            self.action = action
        }
    }

    private struct ServiceDisplayRow {
        let icon: ImTextureID
        let title: String
        let details: String
        let fullTooltip: String
    }

    @UIBuilder var body: Void {
        let snapshot = state.buildNetworkMapSnapshot()
        let node = state.activeInspectorNode(in: snapshot)
        let inspector = state.networkMapState.remoteHostInspector
        let liveInfo = inspector.info

        if let node {
            let layout = NetworkMapLayoutEngine.layout(
                snapshot: snapshot,
                orientation: state.networkMapState.orientation,
                collapsedNodeIDs: state.networkMapState.resolvedCollapsedNodeIDs(for: snapshot)
            )
            let isDark = UI.isDarkMode
            let labelFont = AppFonts.charcoalSmall ?? AppFonts.charcoal
            let valueFont = AppFonts.genevaList ?? AppFonts.geneva
            let openBinding = Binding<Bool>(
                get: { state.networkMapState.isInspectorOpen },
                set: { newValue in
                    if !newValue {
                        state.closeNetworkMapInspector()
                    }
                }
            )

            Window(
                "\(node.title) Info\(AfterTalkWindowID.networkMapInspector)",
                open: openBinding,
                contentSize: ImVec2(contentWidth, 0),
                flags: ImGuiWindowFlags(
                    ImGuiWindowFlags_AlwaysAutoResize.rawValue
                    | ImGuiWindowFlags_NoScrollbar.rawValue
                    | ImGuiWindowFlags_NoResize.rawValue
                )
            ) { [self] in
                OnWindowFocused { [self] in
                    state._focusedWindow = .networkMapInspector
                }
                KeyboardShortcut(ImGuiKey(ImGuiKey_Escape.rawValue), allowInTextInput: true) { [self] in
                    if !inspector.showDeepProbeModal {
                        state.closeNetworkMapInspector()
                    }
                }
                KeyboardShortcut(ImGuiKey(ImGuiKey_O.rawValue), modifiers: .command) { [self] in
                    state.networkMapState.firePulse(toNodeID: node.id, layout: layout, roundTrip: true)
                    state.closeNetworkMapInspector()
                    state.triggerPrimaryActionForNetworkMapNode(node)
                }
                KeyboardShortcut(ImGuiKey(ImGuiKey_R.rawValue), modifiers: .command) { [self] in
                    state.refreshRemoteHostInspector()
                }

                Dummy(size: ImVec2(0, 2))

                // 1. Classic Mac OS 9 Get Info header: 32x32 host icon (clickable for devices!) + title + subtitle
                let headerStartX = PlatinumForm.windowPadX + 4
                let headerRightX = PlatinumForm.windowPadX + (contentWidth - 4)
                SetCursorPosX(headerStartX)
                let customTex = inspector.customIconTextureID
                let iconTex = (!node.isManualIconOverride && customTex != ImTextureID_Invalid)
                    ? customTex
                    : NetworkMapView.iconTexture(for: node.icon, dark: isDark)
                let subtitle = headerSubtitle(for: node, info: liveInfo)
                if iconTex != ImTextureID_Invalid {
                    if node.supportsCustomHardwareIcon {
                        Group {
                            renderClickableHostIcon(iconTex: iconTex, node: node, isDark: isDark)
                        }
                    } else {
                        Image(textureID: iconTex, size: ImVec2(32, 32))
                    }
                    SameLine(spacing: 12)
                }
                Group {
                    if let subtitle, !subtitle.isEmpty {
                        Dummy(size: ImVec2(0, node.supportsCustomHardwareIcon ? 4 : 0))
                        Text(node.title)
                        Caption(subtitle)
                    } else {
                        Dummy(size: ImVec2(0, node.supportsCustomHardwareIcon ? 12 : 7))
                        Text(node.title)
                    }
                }

                // Right-aligned fixed-width Refresh button in header (no layout shift while probing)
                if node.kind.isDevice {
                    let isProbing = liveInfo?.isProbing == true
                    let refreshW: Float = 82
                    SameLine(offsetFromStartX: max(headerStartX + 260, headerRightX - refreshW))
                    CursorOffsetY(4)
                    BeginDisabled(isProbing) {
                        Button(isProbing ? "Probing...###nm_refresh" : "Refresh###nm_refresh", size: ImVec2(refreshW, 0)) { [self] in
                            state.refreshRemoteHostInspector()
                        }
                    }
                }

                // Classic Mac Platinum "Choose Icon" modal triggered when clicking the 32x32 host icon
                if node.supportsCustomHardwareIcon {
                    OpenPopupTrigger(Self.iconPickerModalName, trigger: state.networkMapState.$pendingOpenIconPicker)
                    renderChooseIconModal(for: node, isDark: isDark)
                }
                Dummy(size: ImVec2(0, 6))

                // 2. Identity & Network metadata group box
                let netRows = identityNetworkRows(for: node, info: liveInfo, snapshot: snapshot)
                let sysRows = systemSoftwareRows(for: node, info: liveInfo)
                let allLabels = netRows.map(\.0) + sysRows.map(\.0)
                let widestLabel = allLabels.map { UI.calcTextSize($0, font: labelFont).x }.max() ?? 96

                PlatinumGroupBox("Identity & Network", width: contentWidth - 4) { [self] in
                    let innerLeftX = UI.cursorPos.x
                    let labelRightX = innerLeftX + widestLabel + 4
                    let valueX = labelRightX + 8
                    ForEachIndex(netRows.indices) { i in
                        let row = netRows[i]
                        infoRow(
                            row.0,
                            row.1,
                            minLeftX: innerLeftX,
                            labelRightX: labelRightX,
                            valueX: valueX,
                            labelFont: labelFont,
                            valueFont: valueFont
                        )
                    }
                }

                // 3. Services & Capabilities — authentic Classic Mac OS 9 multi-column Geneva list
                let serviceRows = buildServiceRows(for: node, info: liveInfo, snapshot: snapshot)
                if !serviceRows.isEmpty {
                    Dummy(size: ImVec2(0, 4))
                    PlatinumGroupBox("Services & Capabilities", width: contentWidth - 4) {
                        let tableW = contentWidth - 28
                        let detailsColW = max(160, tableW - 156 - 16)
                        let estimatedContentH: Float = serviceRows.reduce(26) { acc, row in
                            let textW = UI.calcTextSize(row.details, font: valueFont).x
                            let lines = max(1, Int((textW / detailsColW).rounded(.up)))
                            return acc + Float(lines) * 18 + 6
                        }
                        let tableH = min(148, max(64, estimatedContentH))
                        ListFontScope {
                            Table(
                                "##nm_inspector_services_table",
                                columns: 2,
                                flags: PlatinumForm.tableFlags,
                                outerSize: ImVec2(tableW, tableH)
                            ) {
                                TableSetupColumn(
                                    "Service",
                                    flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue),
                                    initWidthOrWeight: 156
                                )
                                TableSetupColumn(
                                    "Details",
                                    flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue),
                                    initWidthOrWeight: 1.0
                                )
                                TableSetupScrollFreeze(cols: 0, rows: 1)
                                TableHeadersRow()

                                ForEachIndex(serviceRows.indices) { i in
                                    let row = serviceRows[i]
                                    TableNextRow()
                                    TableSetColumnIndex(0)
                                    if row.icon != ImTextureID_Invalid {
                                        Image(textureID: row.icon, size: ImVec2(16, 16))
                                        SameLine(spacing: 6)
                                    }
                                    Text(row.title)
                                    TableSetColumnIndex(1)
                                    if row.fullTooltip != row.details && !row.fullTooltip.isEmpty {
                                        TextWrapped(row.details).tooltip(row.fullTooltip)
                                    } else {
                                        TextWrapped(row.details)
                                    }
                                }
                            }
                            .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
                            .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), UI.platinumTableRowBgColor)
                            .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), UI.platinumTableRowAltBgColor)
                        }
                    }
                }

                // 4. System & Software progressive group box (Mac/workstation devices)
                let showDeepProbeButton = shouldOfferDeepProbe(for: node, info: liveInfo)
                if node.kind.isDevice && !node.isDedicatedPrinter && (!sysRows.isEmpty || showDeepProbeButton) {
                    Dummy(size: ImVec2(0, 4))
                    PlatinumGroupBox("System & Software", width: contentWidth - 4) { [self] in
                        let innerLeftX = UI.cursorPos.x
                        let labelRightX = innerLeftX + widestLabel + 4
                        let valueX = labelRightX + 8
                        if !sysRows.isEmpty {
                            ForEachIndex(sysRows.indices) { i in
                                let row = sysRows[i]
                                infoRow(
                                    row.0,
                                    row.1,
                                    minLeftX: innerLeftX,
                                    labelRightX: labelRightX,
                                    valueX: valueX,
                                    labelFont: labelFont,
                                    valueFont: valueFont
                                )
                            }
                        } else {
                            WithFont(valueFont) {
                                TextDisabled("Authenticate with ANA or Program Linking to inspect OS, hardware, volumes, and running apps.")
                            }
                        }
                        if showDeepProbeButton {
                            Dummy(size: ImVec2(0, 4))
                            SetCursorPosX(valueX)
                            let isDeepBusy = liveInfo?.stage == .probingDeep
                            BeginDisabled(isDeepBusy) {
                                Button(
                                    isDeepBusy ? "Probing System...###nm_deep_probe" : "Deep Probe...###nm_deep_probe",
                                    size: ImVec2(126, 0)
                                ) { [self] in
                                    state.promptOrRunDeepProbeForInspector(for: node)
                                }
                            }
                            if !inspector.deepError.isEmpty {
                                SameLine(spacing: 8)
                                WithFont(valueFont) {
                                    TextDisabled(inspector.deepError).alignTextToFramePadding()
                                }
                            }
                        }
                    }
                }

                // 4b. Active LAN Game Lobbies table (when this host or gateway/zone carries active AppleTalk games)
                let activeLobbies = (node.kind == .p2pPeer || node.kind == .routerGateway || node.kind == .zoneGroup)
                    ? snapshot.activeGameLobbies(forGatewayID: node.id)
                    : node.gameLobbies
                if !activeLobbies.isEmpty {
                    Dummy(size: ImVec2(0, 4))
                    PlatinumGroupBox("Active Game Lobbies", width: contentWidth - 4) {
                        let tableW = contentWidth - 28
                        let rowH: Float = 21
                        let tableH = min(116, max(58, 22 + Float(activeLobbies.count) * rowH + 4))
                        ListFontScope {
                            Table(
                                "##nm_inspector_game_lobbies_table",
                                columns: 3,
                                flags: PlatinumForm.tableFlags,
                                outerSize: ImVec2(tableW, tableH)
                            ) {
                                TableSetupColumn(
                                    "Game",
                                    flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue),
                                    initWidthOrWeight: 152
                                )
                                TableSetupColumn(
                                    "Zone / Address",
                                    flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue),
                                    initWidthOrWeight: 118
                                )
                                TableSetupColumn(
                                    "AEP Latency",
                                    flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue),
                                    initWidthOrWeight: 1.0
                                )
                                TableSetupScrollFreeze(cols: 0, rows: 1)
                                TableHeadersRow()

                                ForEachIndex(activeLobbies.indices) { i in
                                    let lobby = activeLobbies[i]
                                    let gameTex = SystemIconTextures.shared.gameLobby16
                                    let effectiveLat = lobby.latency ?? node.gameLatency
                                    TableNextRow()
                                    TableSetColumnIndex(0)
                                    if gameTex != ImTextureID_Invalid {
                                        Image(textureID: gameTex, size: ImVec2(16, 16))
                                        SameLine(spacing: 6)
                                    }
                                    Text(lobby.gameTitle)
                                    TableSetColumnIndex(1)
                                    let zLabel = lobby.zone == "*" ? lobby.nodeAddressKey : "\(lobby.zone) (\(lobby.nodeAddressKey))"
                                    Text(zLabel)
                                    TableSetColumnIndex(2)
                                    if let lat = effectiveLat {
                                        let risk = lat.isLockstepStallRisk ? " (Caution: Stall risk)" : ""
                                        Text("\(lat.compactSummary)\(risk)")
                                    } else {
                                        Text("Measuring...")
                                    }
                                }
                            }
                            .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
                            .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), UI.platinumTableRowBgColor)
                            .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), UI.platinumTableRowAltBgColor)
                        }
                    }
                }

                if !state.networkMapState.clipboardStatusText.isEmpty {
                    Dummy(size: ImVec2(0, 4))
                    SetCursorPosX(PlatinumForm.windowPadX + 4)
                    Caption(state.networkMapState.clipboardStatusText)
                }
                Dummy(size: ImVec2(0, 6))
                Separator()
                Dummy(size: ImVec2(0, 4))

                // 5. Classic Mac OS 9 Get Info bottom bar:
                //    Left: `Actions ▾` dropdown (100% context-menu parity) + fixed-width `Copy Info`
                //    Right: optional concise primary action button + `Done` (default)
                let actions = parityActions(for: node, info: liveInfo, layout: layout)
                let primary = primaryQuickAction(for: node, info: liveInfo, layout: layout)
                let barStartX = UI.cursorPos.x
                let barRightX = barStartX + (contentWidth - 4)
                let actionBtnFont = AppFonts.charcoalToolbar ?? AppFonts.charcoal
                let actionsW = PlatinumBevelButton.compactWidth(
                    label: "Actions",
                    iconSize: 16,
                    font: actionBtnFont
                )
                PlatinumBevelButton(
                    "nm_insp_actions_menu",
                    label: "Actions",
                    labelFont: actionBtnFont,
                    icon: SystemIconTextures.shared.tools16,
                    iconSize: 16,
                    size: ImVec2(actionsW, max(24, UI.frameHeight))
                ) { [self] in
                    ForEachIndex(actions.indices) { i in
                        let item = actions[i]
                        if item.startsGroup && i > 0 {
                            Separator()
                        }
                        MenuItem(item.label, shortcut: item.shortcut) {
                            item.action()
                        }
                    }
                    if node.kind.isDevice {
                        if !actions.isEmpty { Separator() }
                        MenuItem("Refresh Info", shortcut: "Cmd+R") {
                            state.refreshRemoteHostInspector()
                        }
                        if showDeepProbeButton {
                            MenuItem("Deep Probe...") {
                                state.promptOrRunDeepProbeForInspector(for: node)
                            }
                        }
                    }
                    Separator()
                    MenuItem("Copy Info") {
                        state.copyNetworkMapNodeInfo(node)
                    }
                }

                let copyW: Float = 84
                SameLine(spacing: 8)
                Button(
                    inspector.isCopiedFeedbackActive ? "Copied!###nm_copy_info" : "Copy Info###nm_copy_info",
                    size: ImVec2(copyW, 0)
                ) { [self] in
                    state.copyNetworkMapNodeInfo(node)
                }

                let doneW: Float = 76
                let primaryW: Float = primary.map { max(88, UI.calcTextSize($0.label).x.rounded(.up) + 22) } ?? 0
                let rightButtonsW = doneW + (primary != nil ? (primaryW + 8) : 0)
                let rightStartX = max(barStartX + actionsW + copyW + 20, barRightX - rightButtonsW - 3)
                SameLine(offsetFromStartX: rightStartX)
                if let primary {
                    Button(primary.label, size: ImVec2(primaryW, 0)) {
                        primary.action()
                    }
                    SameLine(spacing: 8)
                }
                Button("Done", size: ImVec2(doneW, 0)) { [self] in
                    state.closeNetworkMapInspector()
                }
                .isDefault(true)

                Dummy(size: ImVec2(0, 2))

                // On-demand Deep Probe credential modal
                renderDeepProbeModal(for: node, inspector: inspector, info: liveInfo)
            }
        } else {
            // Node went offline / removed while inspector was open -> close cleanly
            let _ = { state.closeNetworkMapInspector() }()
        }
    }

    // MARK: - On-Demand Deep Probe Credential Modal

    @UIBuilder private func renderDeepProbeModal(
        for node: NetworkMapNode,
        inspector: RemoteHostInspectorController,
        info: RemoteHostInfo?
    ) -> Void {
        let popupID = "Deep System Probe###nm_deep_probe_modal"
        OpenPopupTrigger(popupID, trigger: inspector.$showDeepProbeModal)
        let modalFlags = ImGuiWindowFlags(
            ImGuiWindowFlags_NoResize.rawValue |
            ImGuiWindowFlags_AlwaysAutoResize.rawValue
        )
        PopupModal(popupID, flags: modalFlags) { [self] in
            let modalW: Float = 388
            let hasANA = node.services.contains(.ana)
                || info?.ana != nil
                || info?.nbpEntities.contains(where: { $0.type.lowercased() == "mls 2.0" }) == true
            let hasPPC = node.services.contains(.ppc)
                || info?.ppcPorts.isEmpty == false
                || info?.nbpEntities.contains(where: { $0.type.lowercased() == "ppctoolbox" }) == true

            Text("Authenticate to query deep system info on \"\(node.title)\":")
            Dummy(size: ImVec2(0, 4))

            let fieldLabelW: Float = 112
            let fieldW = modalW - fieldLabelW - 8

            if hasPPC || hasANA {
                Text("User Name:").alignTextToFramePadding()
                SameLine(offsetFromStartX: fieldLabelW)
                SetNextItemWidth(fieldW)
                InputText("##deep_user", text: inspector.$deepUsername)

                Text(hasPPC ? "Password:" : "ARD Password:").alignTextToFramePadding()
                SameLine(offsetFromStartX: fieldLabelW)
                SetNextItemWidth(fieldW)
                InputText(
                    "##deep_pass",
                    text: inspector.$deepPassword,
                    flags: ImGuiInputTextFlags(ImGuiInputTextFlags_Password.rawValue)
                )
            }
            if hasANA && hasPPC {
                Text("ANA Password:").alignTextToFramePadding()
                SameLine(offsetFromStartX: fieldLabelW)
                SetNextItemWidth(fieldW)
                InputText(
                    "##deep_ana_pass",
                    text: inspector.$deepANAPassword,
                    flags: ImGuiInputTextFlags(ImGuiInputTextFlags_Password.rawValue)
                )
            }

            Dummy(size: ImVec2(0, 4))
            WithFont(AppFonts.genevaList ?? AppFonts.geneva) {
                TextDisabled(
                    hasPPC && !hasANA
                        ? "Leave blank to try Guest Program Linking (AppleTalk ADSP)."
                        : "Leave blank to try default Classic ANA / Guest Program Linking."
                )
            }

            Dummy(size: ImVec2(0, 8))
            Separator()
            Dummy(size: ImVec2(0, 4))

            let cancelW: Float = 76
            let probeW: Float = 96
            SetCursorPosX(max(8, modalW - cancelW - probeW - 8))
            Button("Cancel", size: ImVec2(cancelW, 0)) {
                inspector.showDeepProbeModal = false
                CloseCurrentPopup.now()
            }
            SameLine(spacing: 8)
            Button("Probe", size: ImVec2(probeW, 0)) { [self] in
                let creds = RemoteHostDeepProbeCredentials(
                    username: inspector.deepUsername,
                    password: inspector.deepPassword,
                    anaPassword: inspector.deepANAPassword.isEmpty ? nil : inspector.deepANAPassword,
                    tryGuestPPC: true
                )
                CloseCurrentPopup.now()
                state.runDeepProbeForInspector(credentials: creds)
            }
            .isDefault(true)
        }
    }

    // MARK: - Section Builders

    private func headerSubtitle(for node: NetworkMapNode, info: RemoteHostInfo?) -> String? {
        switch node.kind {
        case .hub:
            return "Local AfterTalk Host, This Computer"
        case .localPort:
            return "\(node.fabric.displayName) Interface"
        case .p2pPeer:
            return node.isRelayed
                ? "AfterTalk P2P Peer (Relayed)"
                : "AfterTalk P2P Peer (Direct)"
        case .routerGateway:
            return node.isHardwareBridge
                ? "Hardware AppleTalk Bridge"
                : "AppleTalk Router / AURP Gateway"
        case .zoneGroup:
            return node.fabric == .p2p
                ? "Remote P2P Fabric / Zone"
                : "AppleTalk Network Zone"
        case .arapGateway:
            return "ARAP / PPP Dial-In Gateway"
        case .arapClient:
            return "\(node.connectionStateLabel ?? "ARAP") Dial-In Client"
        case .localDevice, .remoteDevice:
            if let liveSub = info?.meaningfulHeaderSubtitle, !liveSub.isEmpty {
                return liveSub
            }
            if node.isDedicatedPrinter {
                return "AppleTalk Printer"
            }
            if let os = node.osVersion, !os.isEmpty {
                if let model = node.machineType, !model.isEmpty {
                    return "\(model), \(os)"
                }
                return os
            }
            if let model = node.machineType, !model.isEmpty {
                return model
            }
            return nil
        }
    }

    private func identityNetworkRows(
        for node: NetworkMapNode,
        info: RemoteHostInfo?,
        snapshot: NetworkMapSnapshot
    ) -> [(String, String)] {
        var rows: [(String, String)] = []

        switch node.kind {
        case .hub:
            rows.append(("Host Name:", node.title))
            if let addr = node.appleTalkAddress, !addr.isEmpty {
                rows.append(("AppleTalk:", addr))
            }
            let localIP = PlatformBridge.primaryLocalIPv4Address()
            if !localIP.isEmpty {
                rows.append(("IPv4 Address:", localIP))
            }
            let devText = PlatinumForm.plural(snapshot.deviceCount, "device")
            let fabText = PlatinumForm.plural(snapshot.activeFabrics.count, "fabric")
            rows.append(("Topology:", "\(devText) across \(fabText)"))
            if !node.rawServiceNames.isEmpty {
                rows.append(("Active:", node.rawServiceNames.joined(separator: ", ")))
            }

        case .p2pPeer:
            rows.append(("Transport:", node.fabric.displayName))
            rows.append(("Connection:", node.isRelayed ? "Relayed (TURN — dotted trunk link)" : "Direct UDP (WebRTC)"))
            if let ms = node.latencyMs {
                rows.append(("Latency:", "\(ms) ms"))
            }
            if let gl = snapshot.activeGameLobbyLatency(forGatewayID: node.id) {
                let risk = gl.isLockstepStallRisk ? ", Caution: Lockstep stall risk" : ""
                rows.append(("AEP Game RTT:", "\(gl.compactSummary)\(risk)"))
            }
            if !node.zone.isEmpty {
                rows.append(("Remote Zone:", node.zone))
            }
            let childCount = snapshot.nodes.filter { $0.parentID == node.id }.count
            rows.append(("Devices:", "\(childCount)"))

        case .localPort, .routerGateway, .arapGateway:
            rows.append(("Fabric:", node.fabric.displayName))
            if let iface = node.interfaceName, !iface.isEmpty {
                rows.append(("Interface:", iface))
            }
            if let addr = node.appleTalkAddress, !addr.isEmpty {
                rows.append(("Next Hop:", addr))
            }
            if let hops = node.hopCount {
                rows.append(("Distance:", hops == 1 ? "1 hop" : "\(hops) hops"))
            }
            if !node.zone.isEmpty && node.zone != "*" {
                rows.append(("Zone:", node.zone))
            }
            let summaryText = node.collapsedSummary
                ?? PlatinumForm.plural(node.descendantDeviceCount, "device")
            rows.append(("Status:", "Active, \(summaryText)"))

        case .zoneGroup:
            rows.append(("Fabric:", (node.downstreamFabric ?? node.fabric).displayName))
            if !node.zone.isEmpty && node.zone != "*" {
                rows.append(("Zone:", node.zone))
            }
            if let iface = node.interfaceName, !iface.isEmpty {
                rows.append(("Gateway:", iface))
            }
            if let hops = node.hopCount {
                rows.append(("Distance:", hops == 1 ? "1 hop" : "\(hops) hops"))
            }
            rows.append(("Hosts:", PlatinumForm.plural(node.descendantDeviceCount, "host")))

        case .localDevice, .remoteDevice, .arapClient:
            rows.append(("Transport:", node.fabric.displayName))
            if let addr = info?.appleTalkAddressString ?? node.appleTalkAddress, !addr.isEmpty {
                rows.append(("AppleTalk:", addr))
            }
            if let macText = info?.formattedMACWithVendor, !macText.isEmpty {
                rows.append(("Ethernet MAC:", macText))
            }
            if let host = node.tcpHost, !host.isEmpty {
                let portStr = (node.tcpPort != nil && node.tcpPort != 548) ? ":\(node.tcpPort!)" : ":548"
                rows.append(("TCP/IP:", "\(host)\(portStr)"))
            } else if let afpIPs = info?.afp?.tcpAddresses, !afpIPs.isEmpty {
                rows.append(("Advertised IP:", afpIPs.joined(separator: ", ")))
            }
            if let ip = node.macIPAddress ?? info?.macIPAddress, !ip.isEmpty {
                rows.append(("MacIP Lease:", "\(ip) (Active)"))
            }
            let zoneStr = info?.zone ?? node.zone
            if !zoneStr.isEmpty {
                rows.append(("Zone:", zoneStr))
            }
            if let iface = node.interfaceName, !iface.isEmpty, node.fabric != .tcpIP {
                rows.append(("Interface:", iface))
            }
            if let gl = node.gameLatency {
                let risk = gl.isLockstepStallRisk ? ", Caution: Lockstep stall risk" : ""
                rows.append(("AEP Latency:", "\(gl.compactSummary)\(risk)"))
            }
            if let hops = node.hopCount {
                rows.append(("Distance:", hops == 1 ? "1 hop" : "\(hops) hops"))
            }
            if let devModel = node.bonjourDeviceModel, !devModel.isEmpty {
                rows.append(("Model ID:", devModel))
            }
            if let prod = node.papProduct, !prod.isEmpty {
                rows.append(("Printer Model:", prod))
            }
            if let ping = info?.ping {
                rows.append(("Ping (AEP):", ping.summaryText))
            }
        }

        return rows
    }

    private func systemSoftwareRows(
        for node: NetworkMapNode,
        info: RemoteHostInfo?
    ) -> [(String, String)] {
        guard node.kind.isDevice && !node.isDedicatedPrinter else { return [] }
        var rows: [(String, String)] = []

        if let os = info?.bestOSVersion ?? node.osVersion, !os.isEmpty {
            rows.append(("OS Version:", os))
        }
        if let model = info?.bestMachineType ?? node.machineType, !model.isEmpty {
            rows.append(("Machine:", model))
        } else if let machID = node.gestaltMachineID,
                  let machName = VintageHardwareIconCatalog.machineName(forGestaltMachineID: machID) {
            rows.append(("Machine:", machName))
        }
        if let cpu = info?.ana?.cpuDescription, !cpu.isEmpty {
            rows.append(("Processor:", cpu))
        }
        if let ram = info?.ana?.ramMegabytes, ram > 0 {
            rows.append(("Memory:", "\(ram) MB"))
        }
        if let disp = info?.ana?.displaySummary, !disp.isEmpty {
            rows.append(("Display:", disp))
        }
        if let user = info?.ana?.currentUser, !user.isEmpty {
            rows.append(("Current User:", user))
        }
        if let front = info?.ana?.frontmostApp, !front.isEmpty {
            rows.append(("Frontmost App:", front))
        }
        if let ana = info?.ana {
            if ana.isScreenLocked {
                let curtain = (ana.curtainMessage?.isEmpty == false) ? " (\(ana.curtainMessage!))" : ""
                rows.append(("Screen Lock:", "Locked\(curtain)"))
            } else if let act = ana.activityLabel, !act.isEmpty {
                if let idle = ana.idleSeconds, idle >= 5 {
                    rows.append(("Activity:", "\(act) (idle \(RemoteHostFormatting.formatDuration(seconds: idle)))"))
                } else {
                    rows.append(("Activity:", act))
                }
            } else if let idle = ana.idleSeconds {
                rows.append(("Idle Time:", RemoteHostFormatting.formatDuration(seconds: idle)))
            }
        }
        if let startup = info?.finder?.startupDisk, !startup.isEmpty {
            rows.append(("Startup Disk:", startup))
        }
        if let vols = info?.bestMountedVolumes, !vols.isEmpty {
            rows.append(("Volumes:", vols.map(\.displaySummary).joined(separator: ", ")))
        }
        if let apps = info?.bestRunningApps, !apps.isEmpty {
            let preview = apps.prefix(8).joined(separator: ", ")
            let suffix = apps.count > 8 ? " (+\(apps.count - 8) more)" : ""
            rows.append(("Running Apps:", preview + suffix))
        }

        return rows
    }

    private func buildServiceRows(
        for node: NetworkMapNode,
        info: RemoteHostInfo?,
        snapshot: NetworkMapSnapshot
    ) -> [ServiceDisplayRow] {
        var caps = inspectorServices(for: node)
        if info?.afp != nil && !caps.contains(.afp) { caps.append(.afp) }
        if info?.ana != nil && !caps.contains(.ana) { caps.append(.ana) }
        if info?.timbuktu != nil && !caps.contains(.timbuktu) { caps.append(.timbuktu) }
        if info?.ppcPorts.isEmpty == false && !caps.contains(.ppc) { caps.append(.ppc) }
        if info?.pap != nil && !caps.contains(.pap) { caps.append(.pap) }
        caps.sort { $0.sortRank < $1.sortRank }

        var rows: [ServiceDisplayRow] = []
        for cap in caps {
            let tex = NetworkMapView.serviceIconTexture(for: cap, node: node)
            let base = NetworkMapView.serviceTooltipDetail(for: node, capability: cap, snapshot: snapshot)
            let details: String
            var fullTooltip = ""
            switch cap {
            case .afp:
                if let afp = info?.afp {
                    var compactParts: [String] = []
                    var fullParts: [String] = []
                    if !afp.afpVersions.isEmpty {
                        let compactVers = afp.afpVersions.map { Self.shortAFPVersion($0) }.joined(separator: ", ")
                        compactParts.append(compactVers)
                        fullParts.append("Versions: \(afp.afpVersions.joined(separator: ", "))")
                    }
                    if !afp.supportedUAMs.isEmpty {
                        let compactUAMs = afp.supportedUAMs.map { Self.shortUAMName($0) }.joined(separator: ", ")
                        compactParts.append(compactUAMs)
                        fullParts.append("UAMs: \(afp.supportedUAMs.joined(separator: ", "))")
                    }
                    var flags: [String] = []
                    if afp.supportsTCP { flags.append("TCP") }
                    if afp.supportsUTF8ServerName { flags.append("UTF-8") }
                    if afp.supportsReconnect { flags.append("Reconnect") }
                    if !flags.isEmpty {
                        compactParts.append(flags.joined(separator: "/"))
                        fullParts.append("Capabilities: \(flags.joined(separator: ", "))")
                    }
                    details = compactParts.isEmpty ? "Enabled" : compactParts.joined(separator: ", ")
                    fullTooltip = fullParts.joined(separator: "\n")
                } else {
                    details = base.subtitle.isEmpty ? "Enabled" : base.subtitle
                }
            case .ana:
                if let ana = info?.ana {
                    var parts: [String] = []
                    if let ver = ana.clientVersion, !ver.isEmpty { parts.append("Client \(ver)") }
                    if ana.isScreenLocked {
                        parts.append("Screen Locked")
                    } else if let act = ana.activityLabel, !act.isEmpty {
                        parts.append(act)
                    }
                    details = parts.isEmpty ? "Available" : parts.joined(separator: ", ")
                } else {
                    details = base.subtitle.isEmpty ? "Available" : base.subtitle
                }
            case .timbuktu:
                if let tb = info?.timbuktu {
                    var parts: [String] = []
                    if !tb.machineInfo.isEmpty { parts.append(tb.machineInfo) }
                    parts.append(tb.guestAllowed ? "Guest Allowed" : tb.authMethod)
                    details = parts.joined(separator: ", ")
                } else {
                    details = base.subtitle.isEmpty ? "Available" : base.subtitle
                }
            case .ppc:
                if let ports = info?.ppcPorts, !ports.isEmpty {
                    let names = ports.prefix(4).map(\.name).joined(separator: ", ")
                    let more = ports.count > 4 ? " (+\(ports.count - 4))" : ""
                    details = "\(ports.count) linkable: \(names)\(more)"
                    fullTooltip = ports.map(\.name).joined(separator: ", ")
                } else {
                    details = base.subtitle.isEmpty ? "Program Linking" : base.subtitle
                }
            case .pap:
                if let pap = info?.pap {
                    details = pap.statusText
                } else {
                    details = base.subtitle.isEmpty ? "AppleTalk Printer" : base.subtitle
                }
            default:
                details = base.subtitle.isEmpty ? "Enabled" : base.subtitle
            }
            rows.append(ServiceDisplayRow(
                icon: tex,
                title: cap == .game ? "LAN Game Lobby" : base.title,
                details: details,
                fullTooltip: fullTooltip
            ))
        }

        // Surface any extra NBP services not already shown in `Active Game Lobbies`
        if let nbpList = info?.nbpEntities {
            let knownTypes: Set<String> = [
                "afpserver", "mls 2.0", "mls 1.0", "ppctoolbox", "workstation",
                "laserwriter", "imagewriter", "lq", "deskwriter", "timelord",
                "ipgateway", "ipaddress", "timbuktu host", "timbuktu host windows", "timbuktu",
            ]
            let gameTypes = Set(node.gameLobbies.map { $0.nbpType.lowercased() })
            for ent in nbpList {
                let lower = ent.type.lowercased()
                guard !knownTypes.contains(lower), !gameTypes.contains(lower) else { continue }
                rows.append(ServiceDisplayRow(
                    icon: SystemIconTextures.shared.tools16,
                    title: ent.type,
                    details: "\(ent.object) (\(ent.addressString))",
                    fullTooltip: ""
                ))
            }
        }

        return rows
    }

    private static func shortAFPVersion(_ raw: String) -> String {
        if raw.hasPrefix("AFPVersion ") {
            return "AFP " + raw.dropFirst("AFPVersion ".count)
        }
        return raw
    }

    private static func shortUAMName(_ raw: String) -> String {
        switch raw.lowercased() {
        case "no user authent": return "Guest"
        case "cleartxt passwrd": return "Cleartext"
        case "randnum exchange": return "Randnum"
        case "2-way randnum exchange": return "2-Way Randnum"
        default: return raw
        }
    }

    private func shouldOfferDeepProbe(for node: NetworkMapNode, info: RemoteHostInfo?) -> Bool {
        guard node.kind.isDevice && !node.isDedicatedPrinter else { return false }
        if info?.ana?.isDeepInventory == true && info?.finder != nil {
            return false
        }
        return node.services.contains(.ana)
            || node.services.contains(.ppc)
            || info?.canRunDeepProbe == true
    }

    private func isLaserWriterPrinter(node: NetworkMapNode, info: RemoteHostInfo?) -> Bool {
        if info?.pap?.isLaserWriter == true { return true }
        if let id = node.printerID,
           let p = state.discoveredPrinters.first(where: { $0.id == id }) {
            return p.type.caseInsensitiveCompare("LaserWriter") == .orderedSame
        }
        return node.isDedicatedPrinter && node.icon == .printer
    }

    private func inspectorServices(for node: NetworkMapNode) -> [NetworkMapServiceCapability] {
        var result: [NetworkMapServiceCapability] = []
        for svc in node.services.sorted(by: { $0.sortRank < $1.sortRank }) {
            switch svc {
            case .afp, .pap, .ana, .timbuktu, .game, .ppc, .macIP, .time, .router, .p2p:
                if !result.contains(svc) {
                    result.append(svc)
                }
            case .workstation, .other:
                continue
            }
        }
        if let ip = node.macIPAddress, !ip.isEmpty, !result.contains(.macIP) {
            result.append(.macIP)
        }
        return result
    }

    /// Builds the exact action list matching 100% of this node's right-click context menu.
    private func parityActions(
        for node: NetworkMapNode,
        info: RemoteHostInfo?,
        layout: NetworkMapLayout
    ) -> [ActionItem] {
        switch node.kind {
        case .hub:
            return [
                ActionItem(label: "File Sharing Settings...") {
                    state.closeNetworkMapInspector()
                    state.openAppleShareSettingsWindow()
                },
                ActionItem(label: "Print Server...") {
                    state.closeNetworkMapInspector()
                    state.openPrintersWindow()
                },
                ActionItem(label: "Router Settings...") {
                    state.closeNetworkMapInspector()
                    state.openRouterSettingsWindow()
                },
                ActionItem(label: "MacIP Gateway...") {
                    state.closeNetworkMapInspector()
                    state.openMacIPSettingsWindow()
                },
                ActionItem(label: "P2P Peering...") {
                    state.closeNetworkMapInspector()
                    state.openP2PSettingsWindow()
                },
                ActionItem(label: "Rescan All Networks") {
                    state.refreshNetworkMapDiscovery()
                },
            ]

        case .p2pPeer:
            return [
                ActionItem(label: "Rescan Remote Zones") {
                    state.networkMapState.firePulse(toNodeID: node.id, layout: layout, roundTrip: true)
                    state.rescanP2PPeerZonesFromNetworkMap(node)
                },
                ActionItem(label: "Ping Peer") {
                    state.networkMapState.firePulse(toNodeID: node.id, layout: layout, roundTrip: true)
                    state.closeNetworkMapInspector()
                    state.pingP2PPeerFromNetworkMap(node)
                },
                ActionItem(label: "Invite Peer...") {
                    state.closeNetworkMapInspector()
                    state.invitePeerFromNetworkMap()
                },
                ActionItem(label: "Peer Settings...") {
                    state.closeNetworkMapInspector()
                    state.openSettingsForNetworkMapGateway(node)
                },
                ActionItem(label: "Disconnect Peer") {
                    state.disconnectP2PPeerFromNetworkMap(node)
                },
            ]

        case .localPort, .routerGateway, .arapGateway:
            let settingsLabel: String = switch node.kind {
            case .routerGateway: "Router Settings..."
            case .arapGateway: "Dial-In Settings..."
            default: "Interface Settings..."
            }
            var items: [ActionItem] = []
            if node.isCollapsible {
                let isCollapsed = layout.isNodeCollapsed(node.id)
                items.append(ActionItem(label: isCollapsed ? "Expand Branch" : "Collapse Branch") {
                    let snap = state.buildNetworkMapSnapshot()
                    state.networkMapState.toggleCollapsed(for: node, in: snap)
                })
            }
            items.append(contentsOf: [
                ActionItem(label: "Rescan Network", startsGroup: node.isCollapsible) {
                    state.refreshNetworkMapDiscovery()
                },
                ActionItem(label: "Open Packet Monitor") {
                    state.closeNetworkMapInspector()
                    state.showNetworkMapNodeInPacketMonitor(node)
                },
                ActionItem(label: settingsLabel) {
                    state.closeNetworkMapInspector()
                    state.openSettingsForNetworkMapGateway(node)
                },
            ])
            return items

        case .zoneGroup:
            var items: [ActionItem] = []
            if node.isCollapsible {
                let isCollapsed = layout.isNodeCollapsed(node.id)
                items.append(ActionItem(label: isCollapsed ? "Expand Zone" : "Collapse Zone") {
                    let snap = state.buildNetworkMapSnapshot()
                    state.networkMapState.toggleCollapsed(for: node, in: snap)
                })
            }
            items.append(contentsOf: [
                ActionItem(label: "Rescan Network", startsGroup: node.isCollapsible) {
                    state.refreshNetworkMapDiscovery()
                },
                ActionItem(label: "Open Packet Monitor") {
                    state.closeNetworkMapInspector()
                    state.showNetworkMapNodeInPacketMonitor(node)
                },
            ])
            return items

        case .localDevice, .remoteDevice, .arapClient:
            var items: [ActionItem] = []
            if node.isDedicatedPrinter {
                items.append(ActionItem(label: "Print Document...") {
                    state.networkMapState.firePulse(toNodeID: node.id, layout: layout, roundTrip: true)
                    state.closeNetworkMapInspector()
                    state.printToNetworkMapNode(node)
                })
                if isLaserWriterPrinter(node: node, info: info) {
                    items.append(ActionItem(label: "LaserWriter Utility...") {
                        state.closeNetworkMapInspector()
                        state.openLaserWriterUtilityForNetworkMapNode(node)
                    })
                }
                if node.supportsPing {
                    items.append(ActionItem(label: "Ping (AEP Echo)...") {
                        state.networkMapState.firePulse(toNodeID: node.id, layout: layout, roundTrip: true)
                        state.closeNetworkMapInspector()
                        state.pingNetworkMapNode(node)
                    })
                }
                items.append(ActionItem(label: "Show in Packet Monitor") {
                    state.closeNetworkMapInspector()
                    state.showNetworkMapNodeInPacketMonitor(node)
                })
            } else {
                if node.supportsAFP {
                    items.append(ActionItem(label: "Browse Files (AFP)", shortcut: "Cmd+O") {
                        state.networkMapState.firePulse(toNodeID: node.id, layout: layout, roundTrip: true)
                        state.closeNetworkMapInspector()
                        state.connectNetworkMapNodeAFP(node)
                    })
                }
                if node.supportsRemoteControl {
                    items.append(ActionItem(label: "Remote Control") {
                        state.networkMapState.firePulse(toNodeID: node.id, layout: layout, roundTrip: true)
                        state.closeNetworkMapInspector()
                        state.openRemoteControlForNetworkMapNode(node)
                    })
                }
                if node.services.contains(.ppc) || info?.ppcPorts.isEmpty == false {
                    items.append(ActionItem(label: "Program Linking...") {
                        state.closeNetworkMapInspector()
                        state.openProgramLinkingForNetworkMapNode(node)
                    })
                }
                let clipCaps = state.networkMapClipboardCapabilities(for: node)
                var startedClipGroup = false
                if clipCaps.canPull {
                    items.append(ActionItem(label: "Pull Clipboard from Mac", startsGroup: !startedClipGroup) {
                        state.networkMapState.firePulse(toNodeID: node.id, layout: layout, roundTrip: true)
                        state.pullClipboardFromNetworkMapNode(node)
                    })
                    startedClipGroup = true
                }
                if clipCaps.canPush {
                    items.append(ActionItem(label: "Push Clipboard to Mac", startsGroup: !startedClipGroup) {
                        state.networkMapState.firePulse(toNodeID: node.id, layout: layout, roundTrip: true)
                        state.pushClipboardToNetworkMapNode(node)
                    })
                    startedClipGroup = true
                }
                if clipCaps.canTypeKeystrokes {
                    items.append(ActionItem(label: "Type Clipboard as Keystrokes", startsGroup: !startedClipGroup) {
                        state.networkMapState.firePulse(toNodeID: node.id, layout: layout, roundTrip: true)
                        state.typeClipboardToNetworkMapNode(node)
                    })
                    startedClipGroup = true
                }
                var startedDiagGroup = false
                if node.supportsPrinting {
                    items.append(ActionItem(label: "Print Document...", startsGroup: startedClipGroup) {
                        state.networkMapState.firePulse(toNodeID: node.id, layout: layout, roundTrip: true)
                        state.closeNetworkMapInspector()
                        state.printToNetworkMapNode(node)
                    })
                    startedDiagGroup = true
                }
                if node.supportsPing {
                    let pingLabel = node.hasActiveGameLobby ? "Ping Host (AEP)..." : "Ping (AEP Echo)..."
                    items.append(ActionItem(label: pingLabel, startsGroup: startedClipGroup && !startedDiagGroup) {
                        state.networkMapState.firePulse(toNodeID: node.id, layout: layout, roundTrip: true)
                        state.closeNetworkMapInspector()
                        state.pingNetworkMapNode(node)
                    })
                    startedDiagGroup = true
                }
                let monitorLabel = node.hasActiveGameLobby ? "Filter in Packet Monitor" : "Show in Packet Monitor"
                items.append(ActionItem(label: monitorLabel, startsGroup: startedClipGroup && !startedDiagGroup) {
                    state.closeNetworkMapInspector()
                    state.showNetworkMapNodeInPacketMonitor(node)
                })
                if node.hasActiveGameLobby {
                    items.append(ActionItem(label: "Invite Peer...", startsGroup: true) {
                        state.closeNetworkMapInspector()
                        state.invitePeerFromNetworkMap()
                    })
                }
            }
            return items
        }
    }

    /// Returns a single concise primary quick action for the Get Info bottom bar, or `nil` if none applies.
    private func primaryQuickAction(
        for node: NetworkMapNode,
        info: RemoteHostInfo?,
        layout: NetworkMapLayout
    ) -> ActionItem? {
        switch node.kind {
        case .hub:
            return ActionItem(label: "Settings...") {
                state.closeNetworkMapInspector()
                state.openSettingsWindow()
            }
        case .p2pPeer:
            return ActionItem(label: "Ping Peer") {
                state.networkMapState.firePulse(toNodeID: node.id, layout: layout, roundTrip: true)
                state.closeNetworkMapInspector()
                state.pingP2PPeerFromNetworkMap(node)
            }
        case .localPort, .routerGateway, .arapGateway:
            return ActionItem(label: "Settings...") {
                state.closeNetworkMapInspector()
                state.openSettingsForNetworkMapGateway(node)
            }
        case .zoneGroup:
            guard node.isCollapsible else { return nil }
            let isCollapsed = layout.isNodeCollapsed(node.id)
            return ActionItem(label: isCollapsed ? "Expand Zone" : "Collapse Zone") {
                let snap = state.buildNetworkMapSnapshot()
                state.networkMapState.toggleCollapsed(for: node, in: snap)
            }
        case .localDevice, .remoteDevice, .arapClient:
            if node.isDedicatedPrinter {
                if isLaserWriterPrinter(node: node, info: info) {
                    return ActionItem(label: "LaserWriter Utility") {
                        state.closeNetworkMapInspector()
                        state.openLaserWriterUtilityForNetworkMapNode(node)
                    }
                }
                return ActionItem(label: "Print...") {
                    state.networkMapState.firePulse(toNodeID: node.id, layout: layout, roundTrip: true)
                    state.closeNetworkMapInspector()
                    state.printToNetworkMapNode(node)
                }
            }
            if node.supportsAFP {
                return ActionItem(label: "Browse Files") {
                    state.networkMapState.firePulse(toNodeID: node.id, layout: layout, roundTrip: true)
                    state.closeNetworkMapInspector()
                    state.connectNetworkMapNodeAFP(node)
                }
            }
            if node.supportsRemoteControl {
                return ActionItem(label: "Remote Control") {
                    state.networkMapState.firePulse(toNodeID: node.id, layout: layout, roundTrip: true)
                    state.closeNetworkMapInspector()
                    state.openRemoteControlForNetworkMapNode(node)
                }
            }
            return nil
        }
    }

    // MARK: - Clickable 32x32 Host Icon & Classic Mac Platinum "Choose Icon" Popover

    @UIBuilder private func renderClickableHostIcon(
        iconTex: ImTextureID,
        node: NetworkMapNode,
        isDark: Bool
    ) -> Void {
        let tileDim: Float = 40
        let winActive = UI.isWindowActive
        let tip = node.isManualIconOverride
            ? "Custom icon — Click to change icon..."
            : "Click to change icon..."

        TapArea("##nm_inspector_icon_btn", size: ImVec2(tileDim, tileDim)) {
            Canvas(width: tileDim, height: tileDim) { dl, rect in
                let mp = UI.mousePos
                let hovered = mp.x >= rect.minX && mp.x <= rect.maxX && mp.y >= rect.minY && mp.y <= rect.maxY
                let l = Int32(rect.minX.rounded())
                let t = Int32(rect.minY.rounded())
                let r = Int32(rect.maxX.rounded())
                let b = Int32(rect.maxY.rounded())

                if hovered {
                    // Authentic Mac OS 9 Appearance Manager raised Platinum bevel button on hover
                    platinum_draw_bevel_button(dl, l, t, r, b, winActive, false, false, 0)
                } else {
                    // Subtle Classic Mac Get Info icon well outline so users spot it is interactive
                    let borderCol: ImU32 = isDark
                        ? IM_COL32(0x5A, 0x5E, 0x70, 0xAA)
                        : IM_COL32(0xAA, 0xAA, 0xB2, 0xCC)
                    let hiCol: ImU32 = isDark
                        ? IM_COL32(0x46, 0x4A, 0x5A, 0x88)
                        : IM_COL32(0xFF, 0xFF, 0xFF, 0xCC)
                    CImGui_DrawListAddRectFilled(dl, rect.minX, rect.minY, rect.maxX, rect.minY + 1, borderCol)
                    CImGui_DrawListAddRectFilled(dl, rect.minX, rect.minY, rect.minX + 1, rect.maxY, borderCol)
                    CImGui_DrawListAddRectFilled(dl, rect.minX, rect.maxY - 1, rect.maxX, rect.maxY, hiCol)
                    CImGui_DrawListAddRectFilled(dl, rect.maxX - 1, rect.minY, rect.maxX, rect.maxY, hiCol)
                }

                let ix = rect.minX + 4
                let iy = rect.minY + 4
                CImGui_DrawListAddImage(dl, iconTex, ix, iy, ix + 32, iy + 32, IM_COL32(0xFF, 0xFF, 0xFF, 0xFF))
            }
        }
        .onTap { [self] in
            state.networkMapState.pendingOpenIconPicker = true
        }
        .tooltip(tip)
    }

    @UIBuilder private func renderChooseIconModal(for node: NetworkMapNode, isDark: Bool) -> Void {
        let modalWidth: Float = 382
        let wellWidth: Float = 368
        let tileW: Float = 86
        let tileH: Float = 58
        let colGap: Float = 4
        let rowGap: Float = 4
        let cols = 4
        let computers = VintageHardwareIcon.computerCases
        let printers = VintageHardwareIcon.printerCases
        let isAutomatic = !node.isManualIconOverride
        let activeHardwareOverride: VintageHardwareIcon? = node.isManualIconOverride ? node.icon.vintageHardwareIcon : nil

        PopupModal(
            Self.iconPickerModalName,
            contentSize: ImVec2(modalWidth, 0),
            flags: ImGuiWindowFlags(
                ImGuiWindowFlags_AlwaysAutoResize.rawValue
                | ImGuiWindowFlags_NoScrollbar.rawValue
                | ImGuiWindowFlags_NoResize.rawValue
            ),
            dismissOnEscape: true
        ) { [self] in
            Dummy(size: ImVec2(0, 2))
            SetCursorPosX(PlatinumForm.windowPadX)
            Caption("Select a hardware icon for \"\(node.title)\", or reset to Automatic:")
            Dummy(size: ImVec2(0, 4))

            // Classic Mac OS 9 beveled Platinum icon well (`#FFFFFF` light / `#22242D` dark)
            let computerRows = (computers.count + cols - 1) / cols
            let printerRows = (printers.count + cols - 1) / cols
            let wellH: Float = 16
                + 20 + Float(computerRows) * (tileH + rowGap)
                + 12
                + 20 + Float(printerRows) * (tileH + rowGap)
                + 8

            SetCursorPosX(PlatinumForm.windowPadX)
            Child(
                "##nm_choose_icon_well",
                size: ImVec2(wellWidth, wellH),
                childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)
            ) { [self] in
                renderIconPickerSection(
                    title: "Vintage Computers",
                    icons: computers,
                    selected: activeHardwareOverride,
                    cols: cols,
                    tileW: tileW,
                    tileH: tileH,
                    colGap: colGap,
                    rowGap: rowGap,
                    isDark: isDark
                ) { chosen in
                    state.setHardwareIconOverride(chosen, for: node)
                    CloseCurrentPopup.now()
                }

                Dummy(size: ImVec2(0, 2))
                Separator()
                Dummy(size: ImVec2(0, 2))

                renderIconPickerSection(
                    title: "Printers",
                    icons: printers,
                    selected: activeHardwareOverride,
                    cols: cols,
                    tileW: tileW,
                    tileH: tileH,
                    colGap: colGap,
                    rowGap: rowGap,
                    isDark: isDark
                ) { chosen in
                    state.setHardwareIconOverride(chosen, for: node)
                    CloseCurrentPopup.now()
                }
            }
            .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
            .styleVar(ImGuiStyleVar(ImGuiStyleVar_WindowPadding.rawValue), ImVec2(6, 6))

            Dummy(size: ImVec2(0, 6))
            Separator()
            Dummy(size: ImVec2(0, 4))

            // Classic Mac Platinum dialog button bar: "Automatic" reset on left, "Close" on right
            let barStartX = PlatinumForm.windowPadX
            SetCursorPosX(barStartX)
            let autoLabel = isAutomatic ? "Automatic (Active)" : "Reset to Automatic"
            let autoBtnW = max(124, UI.calcTextSize(autoLabel).x.rounded(.up) + 22)
            BeginDisabled(isAutomatic) { [self] in
                Button("\(autoLabel)##nm_icon_auto_reset", size: ImVec2(autoBtnW, 0)) { [self] in
                    state.setHardwareIconOverride(nil, for: node)
                    CloseCurrentPopup.now()
                }
            }
            .tooltip("Reset to automatic hardware and OS-era detection.")

            let closeW: Float = 76
            SameLine(offsetFromStartX: barStartX + wellWidth - closeW - 3)
            Button("Close##nm_icon_close", size: ImVec2(closeW, 0)) {
                CloseCurrentPopup.now()
            }
            .isDefault(true)

            Dummy(size: ImVec2(0, 2))
        }
    }

    @UIBuilder private func renderIconPickerSection(
        title: String,
        icons: [VintageHardwareIcon],
        selected: VintageHardwareIcon?,
        cols: Int,
        tileW: Float,
        tileH: Float,
        colGap: Float,
        rowGap: Float,
        isDark: Bool,
        onPick: @escaping (VintageHardwareIcon) -> Void
    ) -> Void {
        let rowCount = (icons.count + cols - 1) / cols
        Caption(title)
        Dummy(size: ImVec2(0, 2))
        let baseX = UI.cursorPos.x
        let baseY = UI.cursorPos.y

        ForEachIndex(0..<rowCount) { row in
            ForEachIndex(0..<cols) { col in
                let idx = row * cols + col
                if idx < icons.count {
                    let hwIcon = icons[idx]
                    let tx = baseX + Float(col) * (tileW + colGap)
                    let ty = baseY + Float(row) * (tileH + rowGap)
                    SetCursorPos(ImVec2(tx, ty))
                    renderIconPickerTile(
                        hwIcon: hwIcon,
                        isSelected: selected == hwIcon,
                        width: tileW,
                        height: tileH,
                        isDark: isDark
                    ) {
                        onPick(hwIcon)
                    }
                }
            }
        }
        SetCursorPos(ImVec2(baseX, baseY + Float(rowCount) * (tileH + rowGap)))
    }

    @UIBuilder private func renderIconPickerTile(
        hwIcon: VintageHardwareIcon,
        isSelected: Bool,
        width: Float,
        height: Float,
        isDark: Bool,
        onTap: @escaping () -> Void
    ) -> Void {
        let tex = SystemIconTextures.shared.vintageHardwareIcon32(for: hwIcon)
        let labelFont = AppFonts.geneva ?? AppFonts.genevaList
        let winActive = UI.isWindowActive

        TapArea("##nm_icon_tile_\(hwIcon.rawValue)", size: ImVec2(width, height)) {
            Canvas(width: width, height: height) { dl, rect in
                let mp = UI.mousePos
                let hovered = mp.x >= rect.minX && mp.x <= rect.maxX && mp.y >= rect.minY && mp.y <= rect.maxY
                if isSelected {
                    let hiU32 = UI.colorU32(UI.platinumHighlightColor)
                    CImGui_DrawListAddRectFilled(dl, rect.minX, rect.minY, rect.maxX, rect.maxY, hiU32)
                } else if hovered {
                    let l = Int32(rect.minX.rounded())
                    let t = Int32(rect.minY.rounded())
                    let r = Int32(rect.maxX.rounded())
                    let b = Int32(rect.maxY.rounded())
                    platinum_draw_bevel_button(dl, l, t, r, b, winActive, false, false, 0)
                }

                // Centered 32x32 hardware icon
                if tex != ImTextureID_Invalid {
                    let ix = (rect.minX + (width - 32) * 0.5).rounded()
                    let iy = (rect.minY + 5).rounded()
                    let tint: ImU32 = isSelected
                        ? UI.colorU32(UI.platinumSelectedIconTintColor(selected: true, active: winActive))
                        : IM_COL32(0xFF, 0xFF, 0xFF, 0xFF)
                    CImGui_DrawListAddImage(dl, tex, ix, iy, ix + 32, iy + 32, tint)
                }

                // Centered crisp Geneva caption underneath
                let labelSize: Float = 11.0
                let rawSz = UI.calcTextSize(hwIcon.displayName, font: labelFont)
                let scaledW = rawSz.x * (labelSize / 12.0)
                let lx = (rect.minX + max(2, (width - scaledW) * 0.5)).rounded()
                let ly = (rect.minY + 42).rounded()
                let textCol: ImU32 = isSelected
                    ? UI.colorU32(UI.platinumRowTextColor(selected: true))
                    : (isDark ? IM_COL32(0xEC, 0xEE, 0xF4, 0xFF) : IM_COL32(0x11, 0x11, 0x11, 0xFF))
                hwIcon.displayName.withCString { cstr in
                    CImGui_DrawListAddText(dl, labelFont, labelSize, lx, ly, textCol, cstr)
                }
            }
        }
        .onTap { onTap() }
        .tooltip("\(hwIcon.displayName)\n\(hwIcon.exampleModels)")
    }

    @UIBuilder private func infoRow(
        _ label: String,
        _ value: String,
        minLeftX: Float,
        labelRightX: Float,
        valueX: Float,
        labelFont: UnsafeMutablePointer<ImFont>?,
        valueFont: UnsafeMutablePointer<ImFont>?
    ) -> Void {
        let labelW = UI.calcTextSize(label, font: labelFont).x
        SetCursorPosX(max(minLeftX, labelRightX - labelW))
        WithFont(labelFont) {
            Text(label)
        }
        SameLine(offsetFromStartX: valueX)
        WithFont(valueFont) {
            TextWrapped(value)
        }
    }
}
