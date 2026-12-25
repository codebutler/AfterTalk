// RetroProxyLogScreen.swift
// AfterTalkGUI
//
// Dedicated Classic Mac OS 9 Platinum live connection log window for the
// Retro HTTP Proxy and Retro TLS Bridge (mini stunnel).

import Foundation
import CImGui
import SwiftImGui
import RetroProxy

@MainActor
struct RetroProxyLogScreen: Screen {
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
        Window("Retro Proxy Log\(AfterTalkWindowID.retroProxyLog)",
               open: appState.$showRetroProxyLog,
               size: ImVec2(760, 360),
               sizeCondition: .firstUseEver,
               minSize: ImVec2(540, 240),
               maxSize: ImVec2(1400, 1000),
               flags: windowFlags) { [self] in
            OnWindowFocused { [self] in appState._focusedWindow = .retroProxyLog }

            // Header bar: live service summary on left, filter + Clear + Settings on right
            ContentRegion { avail in
                let originX = UI.cursorPos.x
                let filterW: Float = 72
                let clearW: Float = 62
                let settingsW: Float = 86
                let controlsW = filterW + clearW + settingsW + 16

                Group {
                    let httpPart = proxy.isHTTPRunning
                        ? "HTTP Proxy :\(proxy.httpBoundPort)"
                        : "HTTP Proxy Off"
                    let tlsPart = proxy.isTLSRunning
                        ? "TLS Bridge (\(PlatinumForm.plural(proxy.tlsActiveListeners, "port")))"
                        : "TLS Bridge Off"
                    Text("\(httpPart) · \(tlsPart)")

                    let totalBytes = Int64(min(proxy.httpTotalBytes &+ proxy.tlsTotalBytes, UInt64(Int64.max)))
                    let httpReqStr = PlatinumForm.plural(Int(proxy.httpTotalRequests), "request")
                    let tlsSessStr = PlatinumForm.plural(Int(proxy.tlsTotalSessions), "TLS session")
                    Caption("\(httpReqStr) · \(tlsSessStr) · \(Formatters.formatSize(totalBytes))")
                }

                SameLine(spacing: 0)
                SetCursorPosX(max(originX + 260, originX + avail.x - controlsW))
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

                SameLine(spacing: 8)
                Button("Settings...", size: ImVec2(settingsW, 0)) { [self] in
                    appState.openRetroProxySettingsWindow()
                }
            }

            Spacing()

            let entries = filteredEntries

            // Main scrollable Platinum data-browser table leaving room for footer caption + grow gutter
            ContentRegion { avail in
                let footerReserve: Float = 24 + PlatinumForm.resizableBottomGutter
                let tableH = max(100, avail.y - footerReserve)

                ListFontScope { [self] in
                    Table(
                        "##proxy_live_log_table",
                        columns: 6,
                        flags: PlatinumForm.tableFlags,
                        outerSize: ImVec2(avail.x, tableH)
                    ) { [self] in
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
                                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), ImVec4(0.75, 0.12, 0.12, 1.0))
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
                    .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
                    .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
                    .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), ImVec4(0.96, 0.96, 0.96, 1.0))
                }
            }

            Spacing()
            if proxy.logEntries.isEmpty {
                Caption("No proxy or TLS bridge activity yet.")
            } else if entries.count == proxy.logEntries.count {
                Caption("Showing \(PlatinumForm.plural(entries.count, "recent event")) (ring buffer).")
            } else {
                Caption("Showing \(entries.count) of \(PlatinumForm.plural(proxy.logEntries.count, "recent event")) (filtered).")
            }
        }
    }
}
