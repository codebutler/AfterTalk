// MCPActivityScreen.swift
// AfterTalkGUI
//
// Dedicated Classic Mac OS 9 Platinum live MCP Activity window showing
// recent MCP tool calls and errors (matching ProxyActivityScreen).
// Client approvals and revocations live in Settings → MCP (SettingsMCPTab).

#if !os(WASI)
import Foundation
import CImGui
import SwiftImGui
import AfterTalkMCP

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
        Window("MCP Activity\(AfterTalkWindowID.mcpActivity)",
               open: appState.$showMCPActivity,
               size: ImVec2(760, 400),
               sizeCondition: .firstUseEver,
               minSize: ImVec2(560, 280),
               maxSize: ImVec2(1400, 1000),
               flags: windowFlags) { [self] in
            OnWindowFocused { [self] in appState._focusedWindow = .mcpActivity }

            // Consistent Activity window header: icon + status + Settings... + Start/Stop
            ContentRegion { [self] avail in
                let headerTitle: String
                let headerSubtitle: String
                let headerControl: ServiceHeaderControl

                if mcp.isListening {
                    headerTitle = "MCP Server is on."
                    let pendingPart = mcp.pendingApprovals.isEmpty
                        ? ""
                        : " · \(PlatinumForm.plural(mcp.pendingApprovals.count, "pending approval"))"
                    headerSubtitle = "\(mcp.statusMessage) · \(PlatinumForm.plural(mcp.approvedClients.count, "approved client"))\(pendingPart)"
                    headerControl = .running { [self] in mcp.stop() }
                } else {
                    headerTitle = "MCP Server is off."
                    headerSubtitle = "Start the MCP server here or in Settings → MCP."
                    headerControl = .stopped(canStart: true) { [self] in
                        mcp.start(appState: appState)
                    }
                }

                ServiceHeaderBar(
                    id: "mcp_act",
                    icon: SystemIconTextures.shared.mcp32,
                    title: headerTitle,
                    subtitle: headerSubtitle,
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
                        TableSetupColumn("Time", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 62)
                        TableSetupColumn("Client", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 120)
                        TableSetupColumn("Tool", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 148)
                        TableSetupColumn("Details", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 1.0)
                        TableSetupScrollFreeze(cols: 0, rows: 1)
                        TableHeadersRow()

                        let entries = mcp.recentActivity
                        if entries.isEmpty {
                            TableNextRow()
                            TableNextColumn()
                            TextDisabled("No MCP tool calls recorded yet.")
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
                    ? "No MCP tool calls recorded yet."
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
#else
import Foundation
import CImGui
import SwiftImGui

@MainActor
struct MCPActivityScreen: Screen {
    let appState: AppState

    @UIBuilder var body: Void {
        Window("MCP Activity\(AfterTalkWindowID.mcpActivity)",
               open: appState.$showMCPActivity,
               size: ImVec2(520, 220),
               sizeCondition: .firstUseEver) { [self] in
            OnWindowFocused { [self] in appState._focusedWindow = .mcpActivity }
            Text("Model Context Protocol (MCP) Server")
            Spacing()
            TextWrapped("The local Unix socket and HTTP MCP server requires the native macOS or Linux AfterTalk desktop app.")
        }
    }
}
#endif
