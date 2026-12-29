// NetBootActivityScreen.swift
// AfterTalkGUI
//
// Dedicated Classic Mac OS 9 Platinum live NetBoot Activity monitor window showing
// live BSDP ProxyDHCP (`LIST`/`SELECT`), Classic NetBoot 1.0 BOOTP (`macnc`), and
// TFTP (`Mac OS ROM`) boot client activity (matching RetroProxyLogScreen & AppleShareActivityScreen).

import Foundation
import CImGui
import SwiftImGui
import NetBootServer

@MainActor
struct NetBootActivityScreen: Screen {
    let appState: AppState

    private var netBoot: NetBootSharingService { appState.netBootService }

    private static let timeFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss"
        return df
    }()

    private static let filterLabels = ["All", "BSDP", "TFTP", "NetBoot 1.0", "Apple II"]

    private let windowFlags = ImGuiWindowFlags(
        ImGuiWindowFlags_NoScrollbar.rawValue |
        ImGuiWindowFlags_NoScrollWithMouse.rawValue
    )

    private var filteredRows: [NetBootActivityRow] {
        switch netBoot.activityFilterIndex {
        case 1:
            return netBoot.recentActivity.filter { $0.protocolLabel.hasPrefix("BSDP") }
        case 2:
            return netBoot.recentActivity.filter { $0.protocolLabel == "TFTP" }
        case 3:
            return netBoot.recentActivity.filter { $0.protocolLabel.hasPrefix("NetBoot") }
        case 4:
            return netBoot.recentActivity.filter { $0.protocolLabel == "a2boot" }
        default:
            return netBoot.recentActivity
        }
    }

    @UIBuilder var body: Void {
        Window("NetBoot Activity\(AfterTalkWindowID.netBootActivity)",
               open: appState.$showNetBootActivity,
               size: ImVec2(760, 360),
               sizeCondition: .firstUseEver,
               minSize: ImVec2(560, 250),
               maxSize: ImVec2(1400, 1000),
               flags: windowFlags) { [self] in
            OnWindowFocused { [self] in appState._focusedWindow = .netBootActivity }

            // Consistent Activity window header: icon + status + Settings... + Start/Stop
            ContentRegion { [self] avail in
                let headerTitle: String
                let headerSubtitle: String
                let headerControl: ServiceHeaderControl

                if netBoot.isRunning {
                    headerTitle = "NetBoot Server is on."
                    var metrics: [String] = []
                    if netBoot.enablePowerPCNetBoot {
                        let sentText = Formatters.formatSize(Int64(min(netBoot.tftpBytesSent, UInt64(Int64.max))))
                        metrics.append("BSDP \(netBoot.bsdpListCount)/\(netBoot.bsdpSelectCount)")
                        metrics.append("TFTP \(netBoot.tftpTransfersCompleted) (\(sentText))")
                    }
                    if netBoot.apple2Running {
                        let a2Sent = Formatters.formatSize(Int64(min(netBoot.apple2BytesServed, UInt64(Int64.max))))
                        metrics.append("a2boot \(netBoot.apple2BlocksServed) blk (\(a2Sent))")
                    }
                    let totalAFP = netBoot.afpConnectedClients + netBoot.apple2AFPConnectedClients
                    metrics.append("AFP \(PlatinumForm.plural(totalAFP, "session"))")
                    headerSubtitle = metrics.joined(separator: " · ")
                    headerControl = .running { [self] in netBoot.stop() }
                } else if netBoot.isStarting {
                    headerTitle = "Starting NetBoot Server..."
                    headerSubtitle = "Binding enabled PowerPC BSDP/TFTP and/or Apple II a2boot responders..."
                    headerControl = .starting { [self] in netBoot.stop() }
                } else {
                    headerTitle = "NetBoot Server is off."
                    headerSubtitle = "Start the NetBoot server here or in Settings → NetBoot."
                    headerControl = .stopped(canStart: netBoot.canStart) { [self] in
                        let interfaces = appState.printSharingInterfaces
                        let iface = netBoot.apple2Interface.isEmpty ? appState.selectedInterfaceName : netBoot.apple2Interface
                        netBoot.start(
                            availableInterfaces: interfaces,
                            useXPC: appState.shouldUseHelper(forInterface: iface)
                        )
                    }
                }

                ServiceHeaderBar(
                    id: "netboot_act",
                    icon: SystemIconTextures.shared.volume32,
                    title: headerTitle,
                    subtitle: headerSubtitle,
                    width: avail.x,
                    secondaryAction: ServiceHeaderAction("Settings...", tooltip: "Open NetBoot Settings") { [self] in
                        appState.openNetBootSettingsWindow()
                    },
                    serviceControl: headerControl
                )
            }

            let rows = filteredRows

            // Main scrollable Platinum data-browser table leaving room for footer bar
            // (`avail.y` already excludes the 15pt Platinum grow gutter via `DecoOuterSizeY2`).
            ContentRegion { avail in
                let footerReserve: Float = 30
                let tableH = max(110, avail.y - footerReserve)

                ListFontScope {
                    Table(
                        "##netboot_live_activity_table",
                        columns: 5,
                        flags: PlatinumForm.tableFlags,
                        outerSize: ImVec2(avail.x, tableH)
                    ) {
                        TableSetupColumn("Time", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 62)
                        TableSetupColumn("Protocol", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 82)
                        TableSetupColumn("Client", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 136)
                        TableSetupColumn("Hardware / Transfer", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.43)
                        TableSetupColumn("Details", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.57)
                        TableSetupScrollFreeze(cols: 0, rows: 1)
                        TableHeadersRow()

                        ForEachIndex(0..<rows.count) { i in
                            let row = rows[i]
                            TableNextRow()

                            TableNextColumn()
                            Text(Self.timeFormatter.string(from: row.timestamp))

                            TableNextColumn()
                            Text(row.protocolLabel)

                            TableNextColumn()
                            Image(textureID: SystemIconTextures.shared.finder16, size: ImVec2(14, 14))
                            SameLine(spacing: 4)
                            Text(row.clientLabel)

                            TableNextColumn()
                            Text(row.hardwareOrIPLabel).tooltip(row.hardwareOrIPLabel)

                            TableNextColumn()
                            Text(row.detailLabel).tooltip(row.detailLabel)
                        }
                    }
                    .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
                    .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), UI.platinumTableRowBgColor)
                    .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), UI.platinumTableRowAltBgColor)
                }
            }

            Spacing()
            ContentRegion { [self] avail in
                let originX = UI.cursorPos.x
                let filterW: Float = 96
                let clearW: Float = 68
                let controlsW = filterW + clearW + 8

                let footerSummary: String = {
                    if rows.isEmpty {
                        return "No NetBoot client activity recorded yet. Hold 'N' on a PowerPC Mac or boot AppleTalk on an Apple IIgs/IIe."
                    }
                    var parts: [String] = ["Showing \(PlatinumForm.plural(rows.count, "event"))"]
                    if netBoot.enablePowerPCNetBoot {
                        parts.append("\(PlatinumForm.plural(netBoot.discoveredImages.count, "PowerPC image")) on \(netBoot.serverIPText)")
                    }
                    if netBoot.apple2Running {
                        parts.append("\(PlatinumForm.plural(netBoot.apple2BootFiles.count, "Apple II file")) on \(netBoot.apple2BoundAddress)")
                    }
                    return parts.joined(separator: " · ")
                }()
                Caption(footerSummary).alignTextToFramePadding()

                SameLine(spacing: 0)
                SetCursorPosX(max(originX + 260, originX + avail.x - controlsW))
                Combo(
                    "##netboot_act_filter",
                    currentItem: netBoot.$activityFilterIndex,
                    items: Self.filterLabels
                )
                .itemWidth(filterW)

                SameLine(spacing: 8)
                BeginDisabled(netBoot.recentActivity.isEmpty) { [self] in
                    Button("Clear##netboot_act_clear", size: ImVec2(clearW, 0)) { [self] in
                        netBoot.clearActivityLog()
                    }
                }
            }
        }
    }
}
