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
    let state: AppState

    private let contentWidth: Float = 456

    private struct ActionItem: Sendable {
        let label: String
        let action: @MainActor @Sendable () -> Void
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

                Dummy(size: ImVec2(0, 2))

                // 1. Classic Mac OS 9 Get Info header: 32x32 node icon + title & descriptive role
                SetCursorPosX(PlatinumForm.windowPadX + 4)
                let iconTex = NetworkMapView.iconTexture(for: node.icon, dark: isDark)
                if iconTex != ImTextureID_Invalid {
                    Image(textureID: iconTex, size: ImVec2(32, 32))
                    SameLine(spacing: 12)
                }
                Group {
                    Text(node.title)
                    Caption(headerSubtitle(for: node, snapshot: snapshot))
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

                // 3. Services & Capabilities group box (16x16 Platinum icons + descriptions)
                let serviceItems = inspectorServices(for: node)
                if !serviceItems.isEmpty {
                    Dummy(size: ImVec2(0, 4))
                    PlatinumGroupBox("Services & Capabilities", width: contentWidth - 4) {
                        ForEachIndex(serviceItems.indices) { i in
                            let cap = serviceItems[i]
                            let detail = NetworkMapView.serviceTooltipDetail(for: node, capability: cap, snapshot: snapshot)
                            let tex = NetworkMapView.serviceIconTexture(for: cap, node: node)
                            if tex != ImTextureID_Invalid {
                                Image(textureID: tex, size: ImVec2(16, 16))
                                SameLine(spacing: 8)
                            }
                            WithFont(labelFont) {
                                Text(detail.title)
                            }
                            if !detail.subtitle.isEmpty {
                                SameLine(spacing: 6)
                                WithFont(valueFont) {
                                    TextDisabled("— \(detail.subtitle)")
                                }
                            }
                        }
                    }
                }

                // 4. Actions group box — 100% action parity with every right-click context menu item!
                let actions = parityActions(for: node, layout: layout)
                if !actions.isEmpty {
                    Dummy(size: ImVec2(0, 4))
                    PlatinumGroupBox("Actions", width: contentWidth - 4) { [self] in
                        renderWrappedActionButtons(actions, maxRowWidth: contentWidth - 32)
                        if !state.networkMapState.clipboardStatusText.isEmpty {
                            Dummy(size: ImVec2(0, 2))
                            Caption(state.networkMapState.clipboardStatusText)
                        }
                    }
                }

                Dummy(size: ImVec2(0, 6))
                Separator()
                Dummy(size: ImVec2(0, 4))

                // 5. Classic Platinum dialog bottom bar: Copy Info on left, Done (default) aligned to right edge
                let barStartX = UI.cursorPos.x
                Button("Copy Info", size: ImVec2(88, 0)) { [self] in
                    state.copyNetworkMapNodeInfo(node)
                }
                let doneW: Float = 76
                SameLine(offsetFromStartX: max(barStartX + 104, barStartX + (contentWidth - 4) - doneW - 3))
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

    private func headerSubtitle(for node: NetworkMapNode, snapshot: NetworkMapSnapshot) -> String {
        switch node.kind {
        case .hub:
            return "Local AfterTalk Host · This Computer"
        case .localPort:
            return "\(node.fabric.displayName) Interface Gateway"
        case .p2pPeer:
            return node.isRelayed
                ? "AfterTalk P2P Peer (Relayed via TURN)"
                : "AfterTalk P2P Peer (Direct WebRTC)"
        case .routerGateway:
            return "AppleTalk Router / AURP Gateway"
        case .arapGateway:
            return "ARAP / PPP Dial-In Gateway"
        case .arapClient:
            return "\(node.connectionStateLabel ?? "ARAP") Dial-In Client"
        case .localDevice, .remoteDevice:
            if node.isDedicatedPrinter {
                return "AppleTalk Network Printer (\(node.fabric.displayName))"
            }
            if let os = node.osVersion, !os.isEmpty {
                if let model = node.machineType, !model.isEmpty {
                    return "\(model) · \(os)"
                }
                return "\(os) · \(node.fabric.displayName)"
            }
            if let model = node.machineType, !model.isEmpty {
                return "\(model) · \(node.fabric.displayName)"
            }
            return "Network Device · \(node.fabric.displayName)"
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
                    items.append(ActionItem(label: "Browse Files (AFP)") {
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
                if clipCaps.canPull {
                    items.append(ActionItem(label: "Pull Clipboard from Mac") {
                        state.networkMapState.firePulse(toNodeID: node.id, layout: layout, roundTrip: true)
                        state.pullClipboardFromNetworkMapNode(node)
                    })
                }
                if clipCaps.canPush {
                    items.append(ActionItem(label: "Push Clipboard to Mac") {
                        state.networkMapState.firePulse(toNodeID: node.id, layout: layout, roundTrip: true)
                        state.pushClipboardToNetworkMapNode(node)
                    })
                }
                if clipCaps.canTypeKeystrokes {
                    items.append(ActionItem(label: "Type Clipboard as Keystrokes") {
                        state.networkMapState.firePulse(toNodeID: node.id, layout: layout, roundTrip: true)
                        state.typeClipboardToNetworkMapNode(node)
                    })
                }
                if node.supportsPrinting {
                    items.append(ActionItem(label: "Print Document...") {
                        state.networkMapState.firePulse(toNodeID: node.id, layout: layout, roundTrip: true)
                        state.closeNetworkMapInspector()
                        state.printToNetworkMapNode(node)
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
            }
            return items
        }
    }

    @UIBuilder private func renderWrappedActionButtons(
        _ actions: [ActionItem],
        maxRowWidth: Float
    ) -> Void {
        let gap: Float = 8
        let widths = actions.map { item -> Float in
            max(84, UI.calcTextSize(item.label).x.rounded(.up) + 22)
        }
        // Pre-partition into tidy horizontal rows
        var rows: [[Int]] = []
        var curRow: [Int] = []
        var curW: Float = 0
        for idx in actions.indices {
            let w = widths[idx]
            let needed = curRow.isEmpty ? w : (curW + gap + w)
            if !curRow.isEmpty && needed > maxRowWidth {
                rows.append(curRow)
                curRow = [idx]
                curW = w
            } else {
                curRow.append(idx)
                curW = needed
            }
        }
        if !curRow.isEmpty {
            rows.append(curRow)
        }

        ForEachIndex(rows.indices) { r in
            let rowIndices = rows[r]
            ForEachIndex(rowIndices.indices) { c in
                let idx = rowIndices[c]
                if c > 0 { SameLine(spacing: gap) }
                Button("\(actions[idx].label)##nm_insp_act_\(idx)", size: ImVec2(widths[idx], 0)) {
                    actions[idx].action()
                }
            }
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
