// ProxyActivityScreen.swift
// AfterTalkGUI
//
// Dedicated Classic Mac OS 9 Platinum live Proxy Activity window for the
// Retro HTTP Proxy and Retro TLS Bridge (mini stunnel).

import Foundation
import CImGui
import SwiftImGui
import RetroProxy

@MainActor
struct ProxyActivityScreen: Screen {
    let appState: AppState

    private var proxy: RetroProxyService { appState.retroProxyService }

    private static let timeFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss"
        return df
    }()

    private static let filterLabels = ["All", "HTTP", "TLS"]

    private let windowFlags = ImGuiWindowFlags(
        ImGuiWindowFlags_NoScrollbar.rawValue |
        ImGuiWindowFlags_NoScrollWithMouse.rawValue
    )

    private var filteredEntries: [RetroProxyLogEntry] {
        switch proxy.logFilterIndex {
        case 1:
            return proxy.logEntries.filter { $0.kind == .httpProxy }
        case 2:
            return proxy.logEntries.filter { $0.kind == .tlsBridge }
        default:
            return proxy.logEntries
        }
    }

    @UIBuilder var body: Void {
        Window("Proxy Activity\(AfterTalkWindowID.retroProxyLog)",
               open: appState.$showRetroProxyLog,
               size: ImVec2(760, 380),
               sizeCondition: .firstUseEver,
               minSize: ImVec2(560, 260),
               maxSize: ImVec2(1400, 1000),
               flags: windowFlags) { [self] in
            OnWindowFocused { [self] in appState._focusedWindow = .retroProxyLog }

            // Consistent Activity window header: icon + status + Settings... + Start/Stop
            ContentRegion { [self] avail in
                let headerTitle: String
                let headerSubtitle: String
                let headerControl: ServiceHeaderControl

                if proxy.isAnyRunning {
                    headerTitle = "Retro Proxy is on."
                    var parts: [String] = []
                    if proxy.isHTTPRunning {
                        parts.append("HTTP :\(proxy.httpBoundPort) (\(PlatinumForm.plural(Int(proxy.httpTotalRequests), "request")))")
                    }
                    if proxy.isTLSRunning {
                        parts.append("TLS (\(PlatinumForm.plural(proxy.tlsActiveListeners, "port")), \(PlatinumForm.plural(Int(proxy.tlsTotalSessions), "session")))")
                    }
                    let totalBytes = Int64(min(proxy.httpTotalBytes &+ proxy.tlsTotalBytes, UInt64(Int64.max)))
                    parts.append(Formatters.formatSize(totalBytes))
                    headerSubtitle = parts.joined(separator: " · ")
                    headerControl = .running { [self] in proxy.stopAll() }
                } else if proxy.isAnyStarting {
                    headerTitle = "Starting Retro Proxy..."
                    headerSubtitle = "Starting Retro HTTP Proxy and/or TLS Bridge..."
                    headerControl = .starting { [self] in proxy.stopAll() }
                } else {
                    headerTitle = "Retro Proxy is off."
                    headerSubtitle = "Start Retro Proxy here or in Settings → Proxy."
                    headerControl = .stopped(canStart: proxy.canStartAny) { [self] in
                        proxy.startEnabled()
                    }
                }

                ServiceHeaderBar(
                    id: "proxy_act",
                    icon: SystemIconTextures.shared.proxy32,
                    title: headerTitle,
                    subtitle: headerSubtitle,
                    width: avail.x,
                    secondaryAction: ServiceHeaderAction("Settings...", tooltip: "Open Proxy Settings") { [self] in
                        appState.openRetroProxySettingsWindow()
                    },
                    serviceControl: headerControl
                )
            }

            let entries = filteredEntries

            // Main scrollable Platinum data-browser table leaving room for footer bar
            // (`avail.y` already excludes the 15pt Platinum grow gutter via `DecoOuterSizeY2`).
            ContentRegion { avail in
                let footerReserve: Float = 30
                let tableH = max(100, avail.y - footerReserve)

                ListFontScope {
                    Table(
                        "##proxy_live_log_table",
                        columns: 6,
                        flags: PlatinumForm.tableFlags,
                        outerSize: ImVec2(avail.x, tableH)
                    ) {
                        TableSetupColumn("Time", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 60)
                        TableSetupColumn("Type", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 40)
                        TableSetupColumn("Client", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 96)
                        TableSetupColumn("Request / Session", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 1.0)
                        TableSetupColumn("Status", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 118)
                        TableSetupColumn("Size", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 60)
                        TableSetupScrollFreeze(cols: 0, rows: 1)
                        TableHeadersRow()

                        ForEachIndex(0..<entries.count) { i in
                            let entry = entries[i]
                            TableNextRow()

                            TableNextColumn()
                            Text(Self.timeFormatter.string(from: entry.timestamp))

                            TableNextColumn()
                            Text(entry.kind.rawValue)

                            TableNextColumn()
                            Text(entry.clientAddress)

                            TableNextColumn()
                            Text(entry.summary).tooltip(entry.summary)

                            TableNextColumn()
                            if entry.isError {
                                Text(entry.status)
                                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), UI.platinumErrorTextColor)
                            } else {
                                Text(entry.status)
                            }

                            TableNextColumn()
                            if entry.bytesTransferred > 0 {
                                let clamped = Int64(min(entry.bytesTransferred, UInt64(Int64.max)))
                                Text(Formatters.formatSize(clamped))
                            } else {
                                Text("—")
                            }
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
                let filterW: Float = 78
                let clearW: Float = 68
                let controlsW = filterW + clearW + 8

                let footerSummary: String = {
                    if proxy.logEntries.isEmpty {
                        return "No proxy or TLS bridge activity yet."
                    } else if entries.count == proxy.logEntries.count {
                        return "Showing \(PlatinumForm.plural(entries.count, "recent event"))."
                    } else {
                        return "Showing \(entries.count) of \(PlatinumForm.plural(proxy.logEntries.count, "recent event")) (filtered)."
                    }
                }()
                Caption(footerSummary).alignTextToFramePadding()

                SameLine(spacing: 0)
                SetCursorPosX(max(originX + 240, originX + avail.x - controlsW))
                Combo(
                    "##proxy_log_filter",
                    currentItem: proxy.$logFilterIndex,
                    items: Self.filterLabels
                )
                .itemWidth(filterW)

                SameLine(spacing: 8)
                BeginDisabled(proxy.logEntries.isEmpty) { [self] in
                    Button("Clear##proxy_win_clear", size: ImVec2(clearW, 0)) { [self] in
                        proxy.clearLog()
                    }
                }
            }
        }
    }
}
