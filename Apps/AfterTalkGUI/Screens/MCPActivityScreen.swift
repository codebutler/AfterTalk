// MCPActivityScreen.swift
// AfterTalkGUI
//
// Dedicated Classic Mac OS 9 Platinum MCP Activity window with two CDEF 8 tabs:
// - Clients: Pending Approval Requests (Approve / Deny) + Approved Clients (Revoke)
// - Log:     Recent Tool Activity table + Clear button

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

    private static let dateTimeFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "MMM d, HH:mm"
        return df
    }()

    private let windowFlags = ImGuiWindowFlags(
        ImGuiWindowFlags_NoScrollbar.rawValue |
        ImGuiWindowFlags_NoScrollWithMouse.rawValue
    )

    @UIBuilder var body: Void {
        Window("MCP Activity\(AfterTalkWindowID.mcpActivity)",
               open: appState.$showMCPActivity,
               size: ImVec2(760, 440),
               sizeCondition: .firstUseEver,
               minSize: ImVec2(560, 360),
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

            let tabBottomMargin = -(PlatinumForm.resizableBottomGutter + 2)
            PlatinumTabView(
                "##mcp_activity_tabs",
                tabs: ["Clients", "Log"],
                selection: mcp.$selectedActivityTab,
                width: 0,
                height: tabBottomMargin
            ) { [self] in
                switch mcp.selectedActivityTab {
                case 0:
                    renderClientsTab()
                default:
                    renderLogTab()
                }
            }
        }
    }

    // MARK: - Tab 0: Clients (Unified Pending Approvals + Approved Clients)

    @UIBuilder private func renderClientsTab() -> Void {
        ContentRegion { [self] avail in
            let tableW = max(240, avail.x)
            let footerReserve: Float = 30
            let tableH = max(120, avail.y - footerReserve)

            let hasPendingSelection = mcp.selectedPendingIndex >= 0 && Int(mcp.selectedPendingIndex) < mcp.pendingApprovals.count
            let hasApprovedSelection = !hasPendingSelection && mcp.selectedApprovedIndex >= 0 && Int(mcp.selectedApprovedIndex) < mcp.approvedClients.count

            ListFontScope { [self] in
                Table(
                    "##mcp_clients_table",
                    columns: 4,
                    flags: PlatinumForm.tableFlags,
                    outerSize: ImVec2(tableW, tableH)
                ) { [self] in
                    TableSetupColumn("Client", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.34)
                    TableSetupColumn("Status", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 84)
                    TableSetupColumn("Details", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.42)
                    TableSetupColumn("Last Activity", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 108)
                    TableSetupScrollFreeze(cols: 0, rows: 1)
                    TableHeadersRow()

                    // Pending approval requests first so new connection prompts stand out immediately
                    let pending = mcp.pendingApprovals
                    ForEachIndex(0..<pending.count) { i in
                        let row = pending[i]
                        let isSelected = (mcp.selectedPendingIndex == Int32(i))
                        let textCol = UI.platinumRowTextColor(selected: isSelected)
                        let statusCol = isSelected ? textCol : UI.platinumWarningTextColor
                        TableNextRow()
                        if isSelected {
                            TableSetBgColor(
                                target: ImGuiTableBgTarget(ImGuiTableBgTarget_RowBg0.rawValue),
                                color: UI.platinumRowHighlightU32()
                            )
                        }

                        TableNextColumn()
                        let label = row.version.isEmpty ? row.displayName : "\(row.displayName) \(row.version)"
                        Selectable(
                            "\(label)##mcp_pend_\(i)",
                            selected: .constant(isSelected),
                            flags: ImGuiSelectableFlags(
                                ImGuiSelectableFlags_SpanAllColumns.rawValue |
                                ImGuiSelectableFlags_AllowOverlap.rawValue
                            )
                        ) {
                            mcp.selectedPendingIndex = Int32(i)
                            mcp.selectedApprovedIndex = -1
                        }
                        .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)
                        .styleColor(ImGuiCol(ImGuiCol_Header.rawValue), ImVec4(0, 0, 0, 0))
                        .styleColor(ImGuiCol(ImGuiCol_HeaderHovered.rawValue), ImVec4(0, 0, 0, 0))
                        .styleColor(ImGuiCol(ImGuiCol_HeaderActive.rawValue), ImVec4(0, 0, 0, 0))
                        .contextMenu {
                            let _ = {
                                mcp.selectedPendingIndex = Int32(i)
                                mcp.selectedApprovedIndex = -1
                            }()
                            MenuItem("Approve") { mcp.approveSelectedPending() }
                            MenuItem("Deny") { mcp.denySelectedPending() }
                        }

                        TableNextColumn()
                        Text("Pending")
                            .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), statusCol)

                        TableNextColumn()
                        Text(row.transportDescription)
                            .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)

                        TableNextColumn()
                        Text(Self.timeFormatter.string(from: row.requestedAt))
                            .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)
                    }

                    // Approved clients
                    let approved = mcp.approvedClients
                    ForEachIndex(0..<approved.count) { i in
                        let row = approved[i]
                        let isSelected = (!hasPendingSelection && mcp.selectedApprovedIndex == Int32(i))
                        let textCol = UI.platinumRowTextColor(selected: isSelected)
                        TableNextRow()
                        if isSelected {
                            TableSetBgColor(
                                target: ImGuiTableBgTarget(ImGuiTableBgTarget_RowBg0.rawValue),
                                color: UI.platinumRowHighlightU32()
                            )
                        }

                        TableNextColumn()
                        let label = row.version.isEmpty ? row.displayName : "\(row.displayName) \(row.version)"
                        Selectable(
                            "\(label)##mcp_appr_\(i)",
                            selected: .constant(isSelected),
                            flags: ImGuiSelectableFlags(
                                ImGuiSelectableFlags_SpanAllColumns.rawValue |
                                ImGuiSelectableFlags_AllowOverlap.rawValue
                            )
                        ) {
                            mcp.selectedApprovedIndex = Int32(i)
                            mcp.selectedPendingIndex = -1
                        }
                        .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)
                        .styleColor(ImGuiCol(ImGuiCol_Header.rawValue), ImVec4(0, 0, 0, 0))
                        .styleColor(ImGuiCol(ImGuiCol_HeaderHovered.rawValue), ImVec4(0, 0, 0, 0))
                        .styleColor(ImGuiCol(ImGuiCol_HeaderActive.rawValue), ImVec4(0, 0, 0, 0))
                        .contextMenu {
                            let _ = {
                                mcp.selectedApprovedIndex = Int32(i)
                                mcp.selectedPendingIndex = -1
                            }()
                            MenuItem("Revoke") { mcp.revokeSelectedApproved() }
                        }

                        TableNextColumn()
                        Text("Approved")
                            .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)

                        TableNextColumn()
                        Text("Approved \(Self.dateTimeFormatter.string(from: row.approvedAt))")
                            .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)

                        TableNextColumn()
                        Text(Self.dateTimeFormatter.string(from: row.lastSeenAt))
                            .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)
                    }
                }
                .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
                .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), UI.platinumTableRowBgColor)
                .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), UI.platinumTableRowAltBgColor)
            }

            Spacing()
            let footerOriginX = UI.cursorPos.x
            let approveW: Float = 84
            let denyW: Float = 74
            let revokeW: Float = 78
            let buttonsW = approveW + denyW + revokeW + 16

            let footerHint: String = {
                if hasPendingSelection {
                    return "Approve to trust this client for enabled MCP tools."
                }
                if hasApprovedSelection {
                    return "Revoking a client immediately disconnects its active sessions."
                }
                if mcp.pendingApprovals.isEmpty && mcp.approvedClients.isEmpty {
                    return "No MCP clients connected yet."
                }
                return "\(PlatinumForm.plural(mcp.pendingApprovals.count, "pending")) · \(PlatinumForm.plural(mcp.approvedClients.count, "approved"))"
            }()
            Caption(footerHint).alignTextToFramePadding()

            SameLine(spacing: 0)
            SetCursorPosX(max(footerOriginX + 240, footerOriginX + tableW - buttonsW))
            BeginDisabled(!hasPendingSelection) { [self] in
                Button("Approve##mcp_approve", size: ImVec2(approveW, 0)) {
                    mcp.approveSelectedPending()
                }
                SameLine(spacing: 8)
                Button("Deny##mcp_deny", size: ImVec2(denyW, 0)) {
                    mcp.denySelectedPending()
                }
            }
            SameLine(spacing: 8)
            BeginDisabled(!hasApprovedSelection) { [self] in
                Button("Revoke##mcp_revoke", size: ImVec2(revokeW, 0)) {
                    mcp.revokeSelectedApproved()
                }
            }
        }
    }

    // MARK: - Tab 1: Log (Recent Tool Activity)

    @UIBuilder private func renderLogTab() -> Void {
        ContentRegion { [self] avail in
            let tableW = max(240, avail.x)
            let clearW: Float = 68
            let footerReserve: Float = 30
            let tableH = max(120, avail.y - footerReserve)

            ListFontScope { [self] in
                Table(
                    "##mcp_activity_log",
                    columns: 4,
                    flags: PlatinumForm.tableFlags,
                    outerSize: ImVec2(tableW, tableH)
                ) { [self] in
                    TableSetupColumn("Time", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 62)
                    TableSetupColumn("Client", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 120)
                    TableSetupColumn("Tool", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 148)
                    TableSetupColumn("Details", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 1.0)
                    TableSetupScrollFreeze(cols: 0, rows: 1)
                    TableHeadersRow()

                    let entries = mcp.recentActivity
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
