// NetworkMapInspectorDialog.swift
// AfterTalkGUI
//
// Unified Classic Mac OS 9 Platinum "Get Info" inspector floating dialog for
// any Network Map node (Local Hub, Port/Router/ARAP Gateway, P2P Peer, Mac/Device,
// or Dedicated Printer). Opened via double-click, Cmd+I, footer "Get Info...",
// or right-click -> Get Info, with 100% action parity with the context menu.

import Foundation
import SwiftImGui
import CImGui
import AfterTalkClient
import AppleTalkP2P

@MainActor
struct NetworkMapInspectorDialog: Screen {
    let state: AppState

    private let contentWidth: Float = 456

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

    @UIBuilder var body: Void {
        let snapshot = state.buildNetworkMapSnapshot()
        let node = state.networkMapState.inspectorNodeID.flatMap { snapshot.node(withID: $0) }

        if let node {
            let layout = NetworkMapLayoutEngine.layout(
                snapshot: snapshot,
                orientation: state.networkMapState.orientation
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
                    state.closeNetworkMapInspector()
                }
                KeyboardShortcut(ImGuiKey(ImGuiKey_O.rawValue), modifiers: .command) { [self] in
                    state.networkMapState.firePulse(toNodeID: node.id, layout: layout, roundTrip: true)
                    state.closeNetworkMapInspector()
                    state.triggerPrimaryActionForNetworkMapNode(node)
                }

                Dummy(size: ImVec2(0, 2))

                // 1. Classic Mac OS 9 Get Info header: 32x32 node icon + title & optional meaningful role/OS
                SetCursorPosX(PlatinumForm.windowPadX + 4)
                let iconTex = NetworkMapView.iconTexture(for: node.icon, dark: isDark)
                let subtitle = headerSubtitle(for: node, snapshot: snapshot)
                if iconTex != ImTextureID_Invalid {
                    Image(textureID: iconTex, size: ImVec2(32, 32))
                    SameLine(spacing: 12)
                }
                Group {
                    if let subtitle, !subtitle.isEmpty {
                        Text(node.title)
                        Caption(subtitle)
                    } else {
                        Dummy(size: ImVec2(0, 7))
                        Text(node.title)
                    }
                }

                Dummy(size: ImVec2(0, 6))

                // 2. Identity & Network metadata group box
                let netRows = identityNetworkRows(for: node, snapshot: snapshot)
                let widestLabel = netRows.map { UI.calcTextSize($0.0, font: labelFont).x }.max() ?? 88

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
                let serviceItems = inspectorServices(for: node)
                if !serviceItems.isEmpty {
                    Dummy(size: ImVec2(0, 4))
                    PlatinumGroupBox("Services & Capabilities", width: contentWidth - 4) {
                        let tableW = contentWidth - 28
                        let rowH: Float = 21
                        let tableH = min(132, max(62, 22 + Float(serviceItems.count) * rowH + 4))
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
                                    initWidthOrWeight: 164
                                )
                                TableSetupColumn(
                                    "Details",
                                    flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue),
                                    initWidthOrWeight: 1.0
                                )
                                TableSetupScrollFreeze(cols: 0, rows: 1)
                                TableHeadersRow()

                                ForEachIndex(serviceItems.indices) { i in
                                    let cap = serviceItems[i]
                                    let detail = NetworkMapView.serviceTooltipDetail(for: node, capability: cap, snapshot: snapshot)
                                    let tex = NetworkMapView.serviceIconTexture(for: cap, node: node)
                                    TableNextRow()
                                    TableSetColumnIndex(0)
                                    if tex != ImTextureID_Invalid {
                                        Image(textureID: tex, size: ImVec2(16, 16))
                                        SameLine(spacing: 6)
                                    }
                                    Text(cap == .game ? "LAN Game Lobby" : detail.title)
                                    TableSetColumnIndex(1)
                                    Text(detail.subtitle.isEmpty ? "Enabled" : detail.subtitle)
                                }
                            }
                        }
                    }
                }

                // 3b. Active LAN Game Lobbies table (when this host or gateway carries active AppleTalk games)
                let activeLobbies = (node.kind == .p2pPeer || node.kind == .routerGateway)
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

                // 4. Clean Classic Mac OS 9 Get Info bottom bar:
                //    Left: compact `Actions ▾` dropdown button (100% context-menu parity + Copy Info)
                //    Right: optional concise primary action button + `Done` (default)
                let actions = parityActions(for: node, layout: layout)
                let primary = primaryQuickAction(for: node, layout: layout)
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
                    if !actions.isEmpty {
                        Separator()
                    }
                    MenuItem("Copy Info") {
                        state.copyNetworkMapNodeInfo(node)
                    }
                }

                let doneW: Float = 76
                let primaryW: Float = primary.map { max(88, UI.calcTextSize($0.label).x.rounded(.up) + 22) } ?? 0
                let rightButtonsW = doneW + (primary != nil ? (primaryW + 8) : 0)
                let rightStartX = max(barStartX + actionsW + 12, barRightX - rightButtonsW - 3)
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
            }
        } else {
            // Node went offline / removed while inspector was open -> close cleanly
            let _ = { state.closeNetworkMapInspector() }()
        }
    }

    // MARK: - Section Builders

    private func headerSubtitle(for node: NetworkMapNode, snapshot: NetworkMapSnapshot) -> String? {
        switch node.kind {
        case .hub:
            return "Local AfterTalk Host · This Computer"
        case .localPort:
            return "\(node.fabric.displayName) Interface"
        case .p2pPeer:
            return node.isRelayed
                ? "AfterTalk P2P Peer (Relayed)"
                : "AfterTalk P2P Peer (Direct)"
        case .routerGateway:
            return "AppleTalk Router / AURP Gateway"
        case .arapGateway:
            return "ARAP / PPP Dial-In Gateway"
        case .arapClient:
            return "\(node.connectionStateLabel ?? "ARAP") Dial-In Client"
        case .localDevice, .remoteDevice:
            if node.isDedicatedPrinter {
                return "AppleTalk Printer"
            }
            if let os = node.osVersion, !os.isEmpty {
                if let model = node.machineType, !model.isEmpty {
                    return "\(model) · \(os)"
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
                let risk = gl.isLockstepStallRisk ? " · Caution: Lockstep stall risk" : ""
                rows.append(("AEP Game RTT:", "\(gl.compactSummary)\(risk)"))
            }
            let gmLabel: String = {
                if state.p2pService.gameModeEnabled { return "On (Low-Latency DDP Priority)" }
                if state.p2pService.snapshot.gameModeAutoEngaged { return "Auto-Active (Game Lobby Detected)" }
                return "Off"
            }()
            rows.append(("Game Mode:", gmLabel))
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
            let childCount = snapshot.nodes.filter { $0.parentID == node.id }.count
            rows.append(("Status:", "Active · \(PlatinumForm.plural(childCount, "device"))"))

        case .localDevice, .remoteDevice, .arapClient:
            rows.append(("Transport:", node.fabric.displayName))
            if let addr = node.appleTalkAddress, !addr.isEmpty {
                rows.append(("AppleTalk:", addr))
            }
            if let host = node.tcpHost, !host.isEmpty {
                let portStr = (node.tcpPort != nil && node.tcpPort != 548) ? ":\(node.tcpPort!)" : ":548"
                rows.append(("TCP/IP:", "\(host)\(portStr)"))
            }
            if !node.zone.isEmpty {
                rows.append(("Zone:", node.zone))
            }
            if let iface = node.interfaceName, !iface.isEmpty, node.fabric != .tcpIP {
                rows.append(("Interface:", iface))
            }
            if let ip = node.macIPAddress, !ip.isEmpty {
                rows.append(("MacIP Lease:", "\(ip) (Active)"))
            }
            if let gl = node.gameLatency {
                let risk = gl.isLockstepStallRisk ? " · Caution: Lockstep stall risk" : ""
                rows.append(("AEP Latency:", "\(gl.compactSummary)\(risk)"))
            }
            if let hops = node.hopCount {
                rows.append(("Distance:", hops == 1 ? "1 hop" : "\(hops) hops"))
            }
            if let os = node.osVersion, !os.isEmpty {
                rows.append(("OS Version:", os))
            }
            if let mt = node.machineType, !mt.isEmpty {
                rows.append(("Machine:", mt))
            }
            if !node.afpVersions.isEmpty {
                rows.append(("AFP Versions:", node.afpVersions.joined(separator: ", ")))
            }
            if !node.supportedUAMs.isEmpty {
                rows.append(("Auth (UAMs):", node.supportedUAMs.joined(separator: ", ")))
            }
        }

        return rows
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

    /// Builds the exact action list matching 100% of this node's right-click context menu!
    private func parityActions(for node: NetworkMapNode, layout: NetworkMapLayout) -> [ActionItem] {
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
            let gmActionLabel = state.p2pService.gameModeEnabled
                ? "Disable P2P Game Mode"
                : "Enable P2P Game Mode"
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
                ActionItem(label: gmActionLabel) {
                    state.toggleP2PGameModeFromNetworkMap()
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
            return [
                ActionItem(label: "Rescan Network") {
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
            ]

        case .localDevice, .remoteDevice, .arapClient:
            var items: [ActionItem] = []
            if node.isDedicatedPrinter {
                items.append(ActionItem(label: "Print Document...") {
                    state.networkMapState.firePulse(toNodeID: node.id, layout: layout, roundTrip: true)
                    state.closeNetworkMapInspector()
                    state.printToNetworkMapNode(node)
                })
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
                    let gmActionLabel = state.p2pService.gameModeEnabled
                        ? "Disable P2P Game Mode"
                        : "Enable P2P Game Mode"
                    items.append(ActionItem(label: gmActionLabel) {
                        state.toggleP2PGameModeFromNetworkMap()
                    })
                }
            }
            return items
        }
    }

    /// Returns a single concise primary quick action for the Get Info bottom bar, or `nil` if none applies.
    private func primaryQuickAction(for node: NetworkMapNode, layout: NetworkMapLayout) -> ActionItem? {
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
        case .localDevice, .remoteDevice, .arapClient:
            if node.isDedicatedPrinter {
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
            Text(value)
        }
    }
}
