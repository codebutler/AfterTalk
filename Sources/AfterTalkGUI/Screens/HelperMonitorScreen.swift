// HelperMonitorScreen.swift
// AfterTalkGUI
//
// Live XPC monitor for AfterTalkHelper daemon: automatically polls active
// connections and helper log entries while open (disconnects on close).

import Foundation
import CImGui
import SwiftImGui

@MainActor
struct HelperMonitorScreen: Screen {
    let appState: AppState

    private var monitor: HelperMonitorService { appState.helperMonitor }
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
        Window("Helper Monitor\(AfterTalkWindowID.helperMonitor)",
               open: appState.$showHelperMonitor,
               size: ImVec2(560, 360),
               sizeCondition: .firstUseEver,
               minSize: ImVec2(460, 280),
               maxSize: ImVec2(1400, 1000),
               flags: windowFlags) { [self] in
            OnWindowFocused { [self] in appState._focusedWindow = .helperMonitor }

            ContentRegion { avail in
                let originX = UI.cursorPos.x
                if monitor.isConnected {
                    let clientsStr = PlatinumForm.plural(monitor.connectionCount, "client")
                    let sessionsStr = PlatinumForm.plural(monitor.activeConnections.count, "active session")
                    Text("AfterTalk Helper: Connected")
                    SameLine(spacing: 10)
                    Caption("\(clientsStr), \(sessionsStr)")
                } else {
                    Text("AfterTalk Helper: Not Connected").alignTextToFramePadding()
                    if appState.fskitService.helperStatus == .notRegistered {
                        let btnW: Float = 128
                        SameLine(spacing: 0)
                        SetCursorPosX(max(originX + 220, originX + avail.x - btnW))
                        BeginDisabled(!PlatformBridge.supportsPrivilegedHelper) { [self] in
                            Button("Enable Helper", size: ImVec2(btnW, 0)) { [self] in
                                appState.fskitService.registerHelperDaemon()
                            }
                        }
                    } else {
                        let btnW: Float = 132
                        SameLine(spacing: 0)
                        SetCursorPosX(max(originX + 220, originX + avail.x - btnW))
                        Button("Finder Settings...", size: ImVec2(btnW, 0)) { [self] in
                            appState.openFinderIntegrationWindow()
                        }
                    }
                }
            }

            if !PlatformBridge.supportsPrivilegedHelper {
                Caption("Not available in the browser demo.", wrapped: true)
            } else if !monitor.errorMessage.isEmpty {
                Caption(monitor.errorMessage, wrapped: true)
            }

            Spacing()

            let connTabTitle = monitor.activeConnections.isEmpty
                ? "Connections"
                : "Connections (\(monitor.activeConnections.count))"
            let logTabTitle = monitor.logs.isEmpty
                ? "Log"
                : "Log (\(monitor.logs.count))"

            PlatinumTabView(
                "##helper_monitor_tabs",
                tabs: [connTabTitle, logTabTitle],
                selection: monitor.$selectedTabIndex,
                width: 0,
                height: -2
            ) { [self] in
                if monitor.selectedTabIndex == 0 {
                    if monitor.activeConnections.isEmpty {
                        Child("##helper_conns_empty", size: ImVec2(-1, -1),
                              childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)) {
                            TextDisabled("No active network sessions in AfterTalk Helper.")
                        }
                        .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
                    } else {
                        ListFontScope { [self] in
                            Table(
                                "##helper_conns_table",
                                columns: 4,
                                flags: PlatinumForm.tableFlags,
                                outerSize: ImVec2(-1, -1)
                            ) { [self] in
                                TableSetupColumn("Protocol", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 84)
                                TableSetupColumn("Server", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.44)
                                TableSetupColumn("Started", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 78)
                                TableSetupColumn("Session", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.28)
                                TableSetupScrollFreeze(cols: 0, rows: 1)
                                TableHeadersRow()

                                ForEachIndex(monitor.activeConnections.indices) { i in
                                    let conn = monitor.activeConnections[i]
                                    TableNextRow()
                                    TableNextColumn()
                                    Text(friendlyProtocolName(conn.transportType))
                                    TableNextColumn()
                                    Text(conn.serverAddress)
                                    TableNextColumn()
                                    Text(Self.timeFormatter.string(from: conn.connectedAt))
                                    TableNextColumn()
                                    Text(conn.id)
                                }
                            }
                            .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
                            .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), UI.platinumTableRowBgColor)
                            .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), UI.platinumTableRowAltBgColor)
                        }
                    }
                } else {
                    Child("##helper_log_scroll", size: ImVec2(-1, -34),
                          childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)) { [self] in
                        if monitor.logs.isEmpty {
                            TextDisabled(monitor.isConnected
                                ? "No helper log entries yet."
                                : "Waiting for AfterTalk Helper connection...")
                        } else {
                            MonospaceScope { [self] in
                                ForEachIndex(monitor.logs.indices) { i in
                                    let entry = monitor.logs[i]
                                    let ts = Self.timeFormatter.string(from: entry.timestamp)
                                    Text("[\(ts)] [\(entry.level.uppercased())] [\(entry.category)] \(entry.message)")
                                        .wrapped()
                                }
                            }
                        }
                    }
                    .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)

                    Spacing()
                    BeginDisabled(monitor.logs.isEmpty) { [self] in
                        Button("Copy Log", size: ImVec2(90, 0)) { [self] in
                            let text = monitor.logs.map { entry in
                                let ts = Self.timeFormatter.string(from: entry.timestamp)
                                return "[\(ts)] [\(entry.level.uppercased())] [\(entry.category)] \(entry.message)"
                            }.joined(separator: "\n")
                            PlatformBridge.copyToClipboard(text)
                        }
                    }
                    SameLine(spacing: 8)
                    Button("Clear Log", size: ImVec2(90, 0)) { [self] in
                        monitor.clearLogs()
                    }
                }
            }
        }
    }

    private func friendlyProtocolName(_ raw: String) -> String {
        switch raw.lowercased() {
        case "dsi": return "TCP/IP"
        case "ddp": return "AppleTalk"
        default: return raw.uppercased()
        }
    }
}
