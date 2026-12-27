// ARAPActivityScreen.swift
// AfterTalkGUI
//
// Dedicated Classic Mac OS 9 Platinum live Dial-In Activity monitor window
// covering both ARAP 1.0/2.0 (AppleTalk) and PPP (RFC 1661/1662/1332 IPv4) sessions:
// - Live Connected Dial-In Clients multi-column Geneva table (User, Protocol,
//   Address, Link, Traffic in/out)
// - Live timestamped Dial-In Session Log (carrier, auto-detect, MNP4/LCP/IPCP, auth)
// - Start/Stop, Clear Log, and Settings... controls

import Foundation
import CImGui
import SwiftImGui
import ARAPServer

@MainActor
struct ARAPActivityScreen: Screen {
    let appState: AppState

    private var arap: ARAPSharingService { appState.arapService }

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
        Window("Dial-In Activity\(AfterTalkWindowID.arapActivity)",
               open: appState.$showARAPActivity,
               size: ImVec2(780, 440),
               sizeCondition: .firstUseEver,
               minSize: ImVec2(560, 320),
               maxSize: ImVec2(1400, 1000),
               flags: windowFlags) { [self] in
            OnWindowFocused { [self] in appState._focusedWindow = .arapActivity }

            // Consistent Activity window header: icon + status + Settings... + Start/Stop
            ContentRegion { [self] avail in
                let headerTitle: String
                let headerSubtitle: String
                let headerControl: ServiceHeaderControl

                if arap.isRunning {
                    headerTitle = "Dial-In Server is on."
                    headerSubtitle = "\(arap.statusMessage) · \(PlatinumForm.plural(arap.snapshot.clients.count, "client"))"
                    headerControl = .running { [self] in arap.stop() }
                } else if arap.isStarting {
                    headerTitle = "Starting Dial-In Server..."
                    headerSubtitle = "Opening serial / TCP dial-in listeners..."
                    headerControl = .starting { [self] in arap.stop() }
                } else {
                    headerTitle = "Dial-In Server is off."
                    headerSubtitle = "Start the Dial-In server here or in Settings → Dial-In."
                    headerControl = .stopped(canStart: arap.canStart) { [self] in
                        arap.start(attachedRouter: appState.routerService.activeRouter)
                    }
                }

                ServiceHeaderBar(
                    id: "arap_act",
                    icon: SystemIconTextures.shared.modem32,
                    title: headerTitle,
                    subtitle: headerSubtitle,
                    width: avail.x,
                    secondaryAction: ServiceHeaderAction("Settings...", tooltip: "Open Dial-In Settings") { [self] in
                        appState.openARAPSettingsWindow()
                    },
                    serviceControl: headerControl
                )
            }

            ContentRegion { avail in
                let boxWidth = avail.x
                let boxInnerWidth = max(200, boxWidth - 20)

                // Group 1: Live Connected Dial-In Clients (ARAP & PPP)
                PlatinumGroupBox("Connected Dial-In Clients", width: boxWidth) { [self] in
                    ListFontScope { [self] in
                        Table(
                            "##arap_activity_clients",
                            columns: 5,
                            flags: PlatinumForm.tableFlags,
                            outerSize: ImVec2(boxInnerWidth, 108)
                        ) { [self] in
                            TableSetupColumn("User", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.16)
                            TableSetupColumn("Protocol", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 70)
                            TableSetupColumn("Address", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 108)
                            TableSetupColumn("Link", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.36)
                            TableSetupColumn("Traffic", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.28)
                            TableSetupScrollFreeze(cols: 0, rows: 1)
                            TableHeadersRow()

                            let rows = arap.snapshot.clients
                            ForEachIndex(0..<rows.count) { i in
                                let row = rows[i]
                                TableNextRow()

                                TableNextColumn()
                                let rowIcon = (row.dialInProtocol == .ppp)
                                    ? SystemIconTextures.shared.macip16
                                    : SystemIconTextures.shared.finder16
                                Image(textureID: rowIcon, size: ImVec2(14, 14))
                                SameLine(spacing: 5)
                                Text(row.userDisplay)

                                TableNextColumn()
                                Text(row.protocolDisplay)

                                TableNextColumn()
                                Text(row.addressDisplay)

                                TableNextColumn()
                                Text(row.transportDescription).tooltip(row.transportDescription)

                                TableNextColumn()
                                let rxStr = Formatters.formatSize(Int64(min(row.rxBytes, UInt64(Int64.max))))
                                let txStr = Formatters.formatSize(Int64(min(row.txBytes, UInt64(Int64.max))))
                                Text("\(rxStr) in / \(txStr) out")
                                    .tooltip("\(row.rxPackets) rx pkts (\(rxStr)) · \(row.txPackets) tx pkts (\(txStr))")
                            }
                        }
                        .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
                        .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), UI.platinumTableRowBgColor)
                        .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), UI.platinumTableRowAltBgColor)
                    }
                }

                Spacing()

                // Group 2: Live Dial-In Session Log filling the remaining window height cleanly
                // (`rem.y` already excludes the 15pt Platinum grow gutter via `DecoOuterSizeY2`).
                ContentRegion { rem in
                    let logChromeReserve: Float = 63
                    let logTableH = max(84, rem.y - logChromeReserve)
                    let clearW: Float = 66

                    PlatinumGroupBox("Session Log", width: boxWidth) { [self] in
                        ListFontScope { [self] in
                            Table(
                                "##arap_activity_log",
                                columns: 4,
                                flags: PlatinumForm.tableFlags,
                                outerSize: ImVec2(boxInnerWidth, logTableH)
                            ) { [self] in
                                TableSetupColumn("Time", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 58)
                                TableSetupColumn("Event", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 102)
                                TableSetupColumn("Client / Link", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 148)
                                TableSetupColumn("Details", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 1.0)
                                TableSetupScrollFreeze(cols: 0, rows: 1)
                                TableHeadersRow()

                                let entries = arap.logEntries
                                ForEachIndex(0..<entries.count) { i in
                                    let entry = entries[i]
                                    TableNextRow()

                                    TableNextColumn()
                                    Text(Self.timeFormatter.string(from: entry.timestamp))

                                    TableNextColumn()
                                    if entry.isError {
                                        Text(entry.event)
                                            .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), UI.platinumErrorTextColor)
                                    } else {
                                        Text(entry.event)
                                    }

                                    TableNextColumn()
                                    Text(entry.clientLabel).tooltip(entry.clientLabel)

                                    TableNextColumn()
                                    Text(entry.detail).tooltip(entry.detail)
                                }
                            }
                            .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
                            .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), UI.platinumTableRowBgColor)
                            .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), UI.platinumTableRowAltBgColor)
                        }

                        Spacing()
                        let footerOriginX = UI.cursorPos.x
                        Caption("Total sessions served: \(arap.snapshot.totalSessionsServed) · ARAP routed via AppleTalk Router · PPP via Userspace NAT.")
                            .alignTextToFramePadding()
                        SameLine(spacing: 0)
                        SetCursorPosX(max(footerOriginX + 220, footerOriginX + boxInnerWidth - clearW))
                        BeginDisabled(arap.logEntries.isEmpty) { [self] in
                            Button("Clear##arap_log_clear", size: ImVec2(clearW, 0)) { [self] in
                                arap.clearLog()
                            }
                        }
                    }
                }
            }
        }
    }
}
