// ARAPActivityScreen.swift
// AfterTalkGUI
//
// Dedicated Classic Mac OS 9 Platinum live ARAP Dial-In Activity monitor window:
// - Live Connected Dial-In Clients multi-column Geneva table
// - Live timestamped ARAP Session Log (carrier, MNP4, DES auth, connect/disconnect)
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
        Window("ARAP Activity\(AfterTalkWindowID.arapActivity)",
               open: appState.$showARAPActivity,
               size: ImVec2(780, 440),
               sizeCondition: .firstUseEver,
               minSize: ImVec2(560, 320),
               maxSize: ImVec2(1400, 1000),
               flags: windowFlags) { [self] in
            OnWindowFocused { [self] in appState._focusedWindow = .arapActivity }

            // Header bar: AppleTalk icon, live status summary, Start/Stop + Settings buttons
            ContentRegion { avail in
                let originX = UI.cursorPos.x
                let actionW: Float = 84
                let settingsW: Float = 88
                let controlsW = actionW + settingsW + 8

                Image(textureID: SystemIconTextures.shared.appleTalk32, size: ImVec2(32, 32))
                SameLine(spacing: 12)
                Group {
                    if arap.isRunning {
                        Text("ARAP Dial-In Server is on.")
                        Caption("\(arap.statusMessage) · \(PlatinumForm.plural(arap.snapshot.clients.count, "client"))")
                    } else if arap.isStarting {
                        Text("Starting ARAP Dial-In Server...")
                        Caption("Opening serial / TCP dial-in listeners...")
                    } else {
                        Text("ARAP Dial-In Server is off.")
                        Caption("Start the ARAP server here or in Settings → ARAP.")
                    }
                }

                SameLine(spacing: 0)
                SetCursorPosX(max(originX + 320, originX + avail.x - controlsW))
                if arap.isRunning {
                    Button("Stop", size: ImVec2(actionW, 0)) { [self] in
                        arap.stop()
                    }
                } else if arap.isStarting {
                    Button("Cancel", size: ImVec2(actionW, 0)) { [self] in
                        arap.stop()
                    }
                } else {
                    BeginDisabled(!arap.canStart) { [self] in
                        Button("Start", size: ImVec2(actionW, 0)) { [self] in
                            arap.start(attachedRouter: appState.routerService.activeRouter)
                        }
                    }
                }

                SameLine(spacing: 8)
                Button("Settings...", size: ImVec2(settingsW, 0)) { [self] in
                    appState.openARAPSettingsWindow()
                }
            }

            Spacing()

            ContentRegion { avail in
                let boxWidth = avail.x
                let boxInnerWidth = max(200, boxWidth - 20)

                // Group 1: Live Connected Dial-In Clients
                PlatinumGroupBox("Connected Dial-In Clients", width: boxWidth) { [self] in
                    ListFontScope { [self] in
                        Table(
                            "##arap_activity_clients",
                            columns: 5,
                            flags: PlatinumForm.tableFlags,
                            outerSize: ImVec2(boxInnerWidth, 108)
                        ) { [self] in
                            TableSetupColumn("User", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.18)
                            TableSetupColumn("Protocol", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 72)
                            TableSetupColumn("Address", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 68)
                            TableSetupColumn("Link", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.42)
                            TableSetupColumn("Traffic", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.24)
                            TableSetupScrollFreeze(cols: 0, rows: 1)
                            TableHeadersRow()

                            let rows = arap.snapshot.clients
                            ForEachIndex(0..<rows.count) { i in
                                let row = rows[i]
                                TableNextRow()

                                TableNextColumn()
                                Image(textureID: SystemIconTextures.shared.finder16, size: ImVec2(14, 14))
                                SameLine(spacing: 5)
                                Text(row.userDisplay)

                                TableNextColumn()
                                Text(row.arapVersion?.displayName ?? row.phase.rawValue)

                                TableNextColumn()
                                Text(row.addressDisplay)

                                TableNextColumn()
                                Text(row.transportDescription).tooltip(row.transportDescription)

                                TableNextColumn()
                                Text("\(row.rxPackets) rx / \(row.txPackets) tx")
                            }
                        }
                        .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
                        .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
                        .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), ImVec4(0.96, 0.96, 0.96, 1.0))
                    }
                }

                Spacing()

                // Group 2: Live ARAP Session Log filling the remaining window height cleanly
                ContentRegion { rem in
                    let logChromeReserve: Float = 56 + PlatinumForm.resizableBottomGutter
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
                                            .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), ImVec4(0.75, 0.12, 0.12, 1.0))
                                    } else {
                                        Text(entry.event)
                                    }

                                    TableNextColumn()
                                    Text(entry.clientLabel).tooltip(entry.clientLabel)

                                    TableNextColumn()
                                    Text(entry.detail).tooltip(entry.detail)
                                }
                            }
                            .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
                            .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
                            .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), ImVec4(0.96, 0.96, 0.96, 1.0))
                        }

                        Spacing()
                        let footerOriginX = UI.cursorPos.x
                        Caption("Total sessions served: \(arap.snapshot.totalSessionsServed) · Routed into AppleTalk Router when active.")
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
