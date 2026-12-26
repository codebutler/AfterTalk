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

    private static let filterLabels = ["All", "BSDP", "TFTP", "NetBoot 1.0"]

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

            // Header bar: classic icon + live status summary on left, filter + Clear + Settings + Start/Stop on right
            ContentRegion { avail in
                let originX = UI.cursorPos.x
                let filterW: Float = 92
                let clearW: Float = 56
                let settingsW: Float = 82
                let actionW: Float = 66
                let controlsW = filterW + clearW + settingsW + actionW + 24

                Image(textureID: SystemIconTextures.shared.devices32, size: ImVec2(32, 32))
                SameLine(spacing: 10)
                Group {
                    if netBoot.isRunning {
                        Text("NetBoot Server is on (\(netBoot.statusMessage)).")
                        let sentText = Formatters.formatSize(Int64(min(netBoot.tftpBytesSent, UInt64(Int64.max))))
                        Caption(
                            "BSDP: \(netBoot.bsdpListCount) LIST, \(netBoot.bsdpSelectCount) SELECT · TFTP: \(PlatinumForm.plural(Int(min(netBoot.tftpTransfersCompleted, UInt64(Int.max))), "transfer")) (\(sentText)) · AFP: \(PlatinumForm.plural(netBoot.afpConnectedClients, "session"))"
                        )
                    } else if netBoot.isStarting {
                        Text("Starting NetBoot Server...")
                        Caption("Binding BSDP/BOOTP, TFTP, and AFP-over-TCP...")
                    } else {
                        Text("NetBoot Server is off.")
                        Caption("Start the NetBoot server here or in Settings → NetBoot.")
                    }
                }

                SameLine(spacing: 0)
                SetCursorPosX(max(originX + 340, originX + avail.x - controlsW))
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

                SameLine(spacing: 8)
                Button("Settings...##netboot_act_settings", size: ImVec2(settingsW, 0)) { [self] in
                    appState.openNetBootSettingsWindow()
                }

                SameLine(spacing: 8)
                if netBoot.isRunning {
                    Button("Stop##netboot_act_stop", size: ImVec2(actionW, 0)) { [self] in
                        netBoot.stop()
                    }
                } else if netBoot.isStarting {
                    Button("Cancel##netboot_act_cancel", size: ImVec2(actionW, 0)) { [self] in
                        netBoot.stop()
                    }
                } else {
                    BeginDisabled(!netBoot.canStart) { [self] in
                        Button("Start##netboot_act_start", size: ImVec2(actionW, 0)) { [self] in
                            netBoot.start()
                        }
                    }
                }
            }

            Spacing()

            let rows = filteredRows

            // Main scrollable Platinum data-browser table leaving room for footer caption + grow gutter
            ContentRegion { avail in
                let footerReserve: Float = 24 + PlatinumForm.resizableBottomGutter
                let tableH = max(110, avail.y - footerReserve)

                ListFontScope {
                    Table(
                        "##netboot_live_activity_table",
                        columns: 5,
                        flags: PlatinumForm.tableFlags,
                        outerSize: ImVec2(avail.x, tableH)
                    ) {
                        TableSetupColumn("Time", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 62)
                        TableSetupColumn("Protocol", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 86)
                        TableSetupColumn("Client", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 146)
                        TableSetupColumn("Hardware / Transfer", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.44)
                        TableSetupColumn("Details", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.56)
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
            if rows.isEmpty {
                Caption("No NetBoot client activity recorded yet. Hold 'N' at startup on a New World PowerPC Mac.")
            } else {
                Caption("Showing \(PlatinumForm.plural(rows.count, "event")) · \(PlatinumForm.plural(netBoot.discoveredImages.count, "NetBoot image")) ready on \(netBoot.serverIPText)")
            }
        }
    }
}
