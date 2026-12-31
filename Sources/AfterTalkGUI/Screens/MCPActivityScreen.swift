// MCPActivityScreen.swift
// AfterTalkGUI
//
// Dedicated Classic Mac OS 9 Platinum live MCP Activity window showing
// recent MCP tool calls and errors (matching ProxyActivityScreen).
// Client approvals and revocations live in Settings → MCP (SettingsMCPTab).

import Foundation
import CImGui
import SwiftImGui
#if !os(WASI)
import AfterTalkMCP
#endif

/// The parts of the MCP Activity window that differ between the desktop app's MCP server and
/// the browser demo's WebMCP bridge. Each `MCPBridgeService` supplies its own.
struct MCPActivityPresentation {
    let title: String
    let subtitle: String
    let emptyMessage: String
    let size: ImVec2
    let position: ImVec2?
    let minSize: ImVec2
    let columnWidths: (time: Float, client: Float, tool: Float)
}

@MainActor
struct MCPActivityScreen: Screen {
    let appState: AppState

    private var mcp: MCPBridgeService { appState.mcpService }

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
        let presentation = mcp.activityPresentation
        Window("MCP Activity\(AfterTalkWindowID.mcpActivity)",
               open: appState.$showMCPActivity,
               size: presentation.size,
               sizeCondition: .firstUseEver,
               position: presentation.position,
               positionCondition: .firstUseEver,
               minSize: presentation.minSize,
               maxSize: ImVec2(1400, 1000),
               flags: windowFlags) { [self] in
            OnWindowFocused { [self] in appState._focusedWindow = .mcpActivity }

            // Consistent Activity window header: icon + status + Settings... + Start/Stop
            ContentRegion { [self] avail in
                let headerControl: ServiceHeaderControl = mcp.isListening
                    ? .running { [self] in mcp.stop() }
                    : .stopped(canStart: true) { [self] in mcp.start(appState: appState) }

                ServiceHeaderBar(
                    id: "mcp_act",
                    icon: SystemIconTextures.shared.mcp32,
                    title: presentation.title,
                    subtitle: presentation.subtitle,
                    width: avail.x,
                    secondaryAction: ServiceHeaderAction("Settings...", tooltip: "Open MCP Settings") { [self] in
                        appState.openMCPSettingsWindow()
                    },
                    serviceControl: headerControl
                )
            }

            // Full-height Platinum tool call log table + footer bar (matching ProxyActivityScreen;
            // `avail.y` already excludes the 15pt Platinum grow gutter via `DecoOuterSizeY2`).
            ContentRegion { [self] avail in
                let tableW = max(240, avail.x)
                let clearW: Float = 68
                let footerReserve: Float = 30
                let tableH = max(100, avail.y - footerReserve)

                ListFontScope {
                    Table(
                        "##mcp_activity_log",
                        columns: 4,
                        flags: PlatinumForm.tableFlags,
                        outerSize: ImVec2(tableW, tableH)
                    ) {
                        TableSetupColumn("Time", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: presentation.columnWidths.time)
                        TableSetupColumn("Client", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: presentation.columnWidths.client)
                        TableSetupColumn("Tool", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: presentation.columnWidths.tool)
                        TableSetupColumn("Details", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 1.0)
                        TableSetupScrollFreeze(cols: 0, rows: 1)
                        TableHeadersRow()

                        let entries = mcp.recentActivity
                        if entries.isEmpty {
                            TableNextRow()
                            TableNextColumn()
                            TextDisabled(presentation.emptyMessage)
                            TableNextColumn()
                            TableNextColumn()
                            TableNextColumn()
                        } else {
                            ForEachIndex(0..<entries.count) { i in
                                let entry = entries[i]
                                TableNextRow()

                                TableNextColumn()
                                Text(Self.timeFormatter.string(from: entry.timestamp))

                                TableNextColumn()
                                Text(entry.clientName)

                                TableNextColumn()
                                if entry.succeeded {
                                    Text(entry.operation)
                                } else {
                                    Text(entry.operation)
                                        .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), UI.platinumErrorTextColor)
                                }

                                TableNextColumn()
                                Text(entry.detail).tooltip(entry.detail)
                            }
                        }
                    }
                    .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
                    .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), UI.platinumTableRowBgColor)
                    .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), UI.platinumTableRowAltBgColor)
                }

                Spacing()
                let footerOriginX = UI.cursorPos.x
                let summaryText = mcp.recentActivity.isEmpty
                    ? presentation.emptyMessage
                    : "Showing \(PlatinumForm.plural(mcp.recentActivity.count, "recent tool call"))."
                Caption(summaryText).alignTextToFramePadding()
                SameLine(spacing: 0)
                SetCursorPosX(max(footerOriginX + 200, footerOriginX + tableW - clearW))
                BeginDisabled(mcp.recentActivity.isEmpty) { [self] in
                    Button("Clear##mcp_log_clear", size: ImVec2(clearW, 0)) {
                        mcp.clearActivity()
                    }
                }
            }
        }
    }
}
