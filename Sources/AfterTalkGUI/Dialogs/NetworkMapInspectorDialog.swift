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

@MainActor
struct NetworkMapInspectorDialog: Screen {
    static let iconPickerModalName = "Choose Icon###nm_choose_icon_modal"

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

                // 1. Classic Mac OS 9 Get Info header: 32x32 node icon (clickable for devices!) + title & role/OS
                SetCursorPosX(PlatinumForm.windowPadX + 4)
                let iconTex = NetworkMapView.iconTexture(for: node.icon, dark: isDark)
                let subtitle = headerSubtitle(for: node, snapshot: snapshot)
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

                // Classic Mac Platinum "Choose Icon" modal triggered when clicking the 32x32 host icon
                if node.supportsCustomHardwareIcon {
                    OpenPopupTrigger(Self.iconPickerModalName, trigger: state.networkMapState.$pendingOpenIconPicker)
                    renderChooseIconModal(for: node, isDark: isDark)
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
                                    Text(detail.title)
                                    TableSetColumnIndex(1)
                                    Text(detail.subtitle.isEmpty ? "Enabled" : detail.subtitle)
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
            if let hops = node.hopCount {
                rows.append(("Distance:", hops == 1 ? "1 hop" : "\(hops) hops"))
            }
            if let os = node.osVersion, !os.isEmpty {
                rows.append(("OS Version:", os))
            }
            if let mt = node.machineType, !mt.isEmpty {
                rows.append(("Machine:", mt))
            } else if let machID = node.gestaltMachineID,
                      let machName = VintageHardwareIconCatalog.machineName(forGestaltMachineID: machID) {
                rows.append(("Machine:", machName))
            }
            if let devModel = node.bonjourDeviceModel, !devModel.isEmpty {
                rows.append(("Model ID:", devModel))
            }
            if let prod = node.papProduct, !prod.isEmpty {
                rows.append(("Printer Model:", prod))
            }
            if let mac = node.macAddress, !mac.isEmpty {
                rows.append(("Ethernet MAC:", mac))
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
            case .afp, .pap, .ana, .timbuktu, .ppc, .macIP, .time, .router, .p2p:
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
                    items.append(ActionItem(label: "Ping (AEP Echo)...", startsGroup: startedClipGroup && !startedDiagGroup) {
                        state.networkMapState.firePulse(toNodeID: node.id, layout: layout, roundTrip: true)
                        state.closeNetworkMapInspector()
                        state.pingNetworkMapNode(node)
                    })
                    startedDiagGroup = true
                }
                items.append(ActionItem(label: "Show in Packet Monitor", startsGroup: startedClipGroup && !startedDiagGroup) {
                    state.closeNetworkMapInspector()
                    state.showNetworkMapNodeInPacketMonitor(node)
                })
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
            Text(value)
        }
    }
}
