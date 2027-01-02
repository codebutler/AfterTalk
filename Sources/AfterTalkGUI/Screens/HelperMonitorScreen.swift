// HelperMonitorScreen.swift
// AfterTalkGUI
//
// Live XPC monitor for AfterTalkHelper daemon: automatically polls active
// connections and helper log entries while open (disconnects on close).

import Foundation
import CImGui
import SwiftImGui

/// The Helper Monitor window: the connections and the log of AfterTalk Helper.
@MainActor
struct HelperMonitorScreen: Screen {
    let appState: AppState

    private var monitor: HelperMonitorService { appState.helperMonitor }
    private static let timeFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss"
        return df
    }()

    @UIBuilder var body: Void {
        Window("Helper Monitor\(AfterTalkWindowID.helperMonitor)",
               style: .utility,
               open: appState.$showHelperMonitor,
               size: ImVec2(560, 360),
               sizeCondition: .firstUseEver,
               minSize: ImVec2(460, 280),
               maxSize: ImVec2(1400, 1000)) { [self] in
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
                    let helperStatus = appState.fskitService.helperStatus
                    let statusTitle = helperStatus == .requiresApproval
                        ? "AfterTalk Helper: Approval Required"
                        : "AfterTalk Helper: Not Connected"
                    let buttonLabel: String = {
                        switch helperStatus {
                        case .notRegistered: return "Enable Helper"
                        case .requiresApproval: return "Open System Settings..."
                        default: return "Finder Settings..."
                        }
                    }()
                    let btnW = max(128, ceil(UI.calcTextSize(buttonLabel).x + 24))
                    let titleW = UI.calcTextSize(statusTitle).x
                    Text(statusTitle).alignTextToFramePadding()
                    SameLine(spacing: 0)
                    SetCursorPosX(max(originX + titleW + 12, originX + avail.x - btnW))
                    switch helperStatus {
                    case .notRegistered:
                        BeginDisabled(!PlatformBridge.supportsPrivilegedHelper) { [self] in
                            Button(buttonLabel, size: ImVec2(btnW, 0)) { [self] in
                                appState.fskitService.registerHelperDaemon()
                            }
                        }
                    case .requiresApproval:
                        BeginDisabled(!PlatformBridge.supportsPrivilegedHelper) { [self] in
                            Button(buttonLabel, size: ImVec2(btnW, 0)) { [self] in
                                appState.fskitService.openSystemExtensionSettings()
                            }
                        }
                    default:
                        Button(buttonLabel, size: ImVec2(btnW, 0)) { [self] in
                            appState.openFinderIntegrationWindow()
                        }
                    }
                }
            }

            if !PlatformBridge.supportsPrivilegedHelper {
                Caption("Not available in the browser demo.", wrapped: true)
            } else if let helperError = appState.fskitService.helperErrorMessage, !helperError.isEmpty {
                ErrorText(helperError)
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
                        ListWell("##helper_conns_empty", size: ImVec2(-1, -1)) {
                            TextDisabled("No active network sessions in AfterTalk Helper.")
                        }
                    } else {
                        ListTable(
                            "##helper_conns_table",
                            columns: 4,
                            size: ImVec2(-1, -1)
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
                    }
                } else {
                    BottomDockedLayout("##helper_log_layout", spacing: 8, minContentHeight: 100) { [self] logH in
                        ListWell("##helper_log_scroll", size: ImVec2(-1, logH)) { [self] in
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
                    } footer: { [self] in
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
    }

    private func friendlyProtocolName(_ raw: String) -> String {
        switch raw.lowercased() {
            case "dsi": return "TCP/IP"
            case "ddp": return "AppleTalk"
            default: return raw.uppercased()
        }
    }
}
