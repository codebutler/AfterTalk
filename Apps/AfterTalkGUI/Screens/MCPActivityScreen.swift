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

    // MARK: - Tab 0: Clients (Pending Approvals + Approved Clients)

    @UIBuilder private func renderClientsTab() -> Void {
        ContentRegion { [self] avail in
            let boxWidth = max(240, avail.x)
            let boxInnerWidth = max(200, boxWidth - 20)
            // Split available tab height cleanly between Pending (~45%) and Approved (~55%)
            let groupOverhead: Float = 66 // group box chrome + spacing + bottom caption/button row
            let usableTableTotal = max(120, avail.y - groupOverhead * 2 - 8)
            let pendingTableH = max(56, (usableTableTotal * 0.44).rounded(.down))
            let approvedTableH = max(64, usableTableTotal - pendingTableH)

            // Group 1: Pending Approval Requests
            PlatinumGroupBox("Pending Approval Requests (\(mcp.pendingApprovals.count))", width: boxWidth) { [self] in
                ListFontScope { [self] in
                    Table(
                        "##mcp_pending_table",
                        columns: 3,
                        flags: PlatinumForm.tableFlags,
                        outerSize: ImVec2(boxInnerWidth, pendingTableH)
                    ) { [self] in
                        TableSetupColumn("Client", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.34)
                        TableSetupColumn("Transport", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.44)
                        TableSetupColumn("Requested", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 82)
                        TableSetupScrollFreeze(cols: 0, rows: 1)
                        TableHeadersRow()

                        let rows = mcp.pendingApprovals
                        ForEachIndex(0..<rows.count) { i in
                            let row = rows[i]
                            let isSelected = (mcp.selectedPendingIndex == Int32(i))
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
                                "\(label)##mcp_pend_\(i)",
                                selected: .constant(isSelected),
                                flags: ImGuiSelectableFlags(ImGuiSelectableFlags_SpanAllColumns.rawValue)
                            ) {
                                mcp.selectedPendingIndex = Int32(i)
                            }
                            .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)
                            .styleColor(ImGuiCol(ImGuiCol_Header.rawValue), ImVec4(0, 0, 0, 0))
                            .styleColor(ImGuiCol(ImGuiCol_HeaderHovered.rawValue), ImVec4(0, 0, 0, 0))
                            .styleColor(ImGuiCol(ImGuiCol_HeaderActive.rawValue), ImVec4(0, 0, 0, 0))

                            TableNextColumn()
                            Text(row.transportDescription)
                                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)

                            TableNextColumn()
                            Text(Self.timeFormatter.string(from: row.requestedAt))
                                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)
                        }
                    }
                    .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
                    .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), UI.platinumTableRowBgColor)
                    .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), UI.platinumTableRowAltBgColor)
                }

                Spacing()
                let hasPendingSelection = mcp.selectedPendingIndex >= 0 && Int(mcp.selectedPendingIndex) < mcp.pendingApprovals.count
                let denyW: Float = 76
                let approveW: Float = 88
                Caption("Approved clients are trusted for all enabled MCP tools until revoked.").alignTextToFramePadding()
                SameLine(offsetFromStartX: max(12, boxInnerWidth - denyW - approveW - 8))
                BeginDisabled(!hasPendingSelection) { [self] in
                    Button("Deny", size: ImVec2(denyW, 0)) {
                        mcp.denySelectedPending()
                    }
                    SameLine(spacing: 8)
                    Button("Approve", size: ImVec2(approveW, 0)) {
                        mcp.approveSelectedPending()
                    }
                }
            }

            Spacing()

            // Group 2: Approved Clients
            PlatinumGroupBox("Approved Clients (\(mcp.approvedClients.count))", width: boxWidth) { [self] in
                ListFontScope { [self] in
                    Table(
                        "##mcp_approved_table",
                        columns: 3,
                        flags: PlatinumForm.tableFlags,
                        outerSize: ImVec2(boxInnerWidth, approvedTableH)
                    ) { [self] in
                        TableSetupColumn("Client", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.44)
                        TableSetupColumn("Approved", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.28)
                        TableSetupColumn("Last Seen", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.28)
                        TableSetupScrollFreeze(cols: 0, rows: 1)
                        TableHeadersRow()

                        let rows = mcp.approvedClients
                        ForEachIndex(0..<rows.count) { i in
                            let row = rows[i]
                            let isSelected = (mcp.selectedApprovedIndex == Int32(i))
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
                                flags: ImGuiSelectableFlags(ImGuiSelectableFlags_SpanAllColumns.rawValue)
                            ) {
                                mcp.selectedApprovedIndex = Int32(i)
                            }
                            .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)
                            .styleColor(ImGuiCol(ImGuiCol_Header.rawValue), ImVec4(0, 0, 0, 0))
                            .styleColor(ImGuiCol(ImGuiCol_HeaderHovered.rawValue), ImVec4(0, 0, 0, 0))
                            .styleColor(ImGuiCol(ImGuiCol_HeaderActive.rawValue), ImVec4(0, 0, 0, 0))

                            TableNextColumn()
                            Text(Self.dateTimeFormatter.string(from: row.approvedAt))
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
                let hasApprovedSelection = mcp.selectedApprovedIndex >= 0 && Int(mcp.selectedApprovedIndex) < mcp.approvedClients.count
                let revokeW: Float = 82
                Caption("Revoking a client immediately disconnects its active sessions.").alignTextToFramePadding()
                SameLine(offsetFromStartX: max(12, boxInnerWidth - revokeW))
                BeginDisabled(!hasApprovedSelection) { [self] in
                    Button("Revoke", size: ImVec2(revokeW, 0)) {
                        mcp.revokeSelectedApproved()
                    }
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
