// MCPActivityScreen.swift
// AfterTalkGUI
//
// Dedicated Classic Mac OS 9 Platinum MCP Activity & Client Approval monitor window:
// - Pending Approval Requests multi-column Geneva table + Approve / Deny buttons
// - Approved Clients multi-column Geneva table + Revoke button
// - Recent Tool Activity multi-column Geneva table + Clear button
// Follows Mac OS 9 Monitor/Activity window conventions (ARAPActivityScreen / AppleShareActivityScreen).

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
               size: ImVec2(780, 580),
               sizeCondition: .firstUseEver,
               minSize: ImVec2(580, 480),
               maxSize: ImVec2(1400, 1000),
               flags: windowFlags) { [self] in
            OnWindowFocused { [self] in appState._focusedWindow = .mcpActivity }

            // Header bar: AppleTalk icon, live status summary, Start/Stop + Settings... buttons
            ContentRegion { avail in
                let originX = UI.cursorPos.x
                let actionW: Float = 84
                let settingsW: Float = 88
                let controlsW = actionW + settingsW + 8

                Image(textureID: SystemIconTextures.shared.appleTalk32, size: ImVec2(32, 32))
                SameLine(spacing: 12)
                Group {
                    if mcp.isListening {
                        Text("MCP Server is on.")
                        Caption("\(mcp.statusMessage) · \(PlatinumForm.plural(mcp.approvedClients.count, "approved client"))")
                    } else {
                        Text("MCP Server is off.")
                        Caption("Start the MCP server here or in Settings -> MCP.")
                    }
                }

                SameLine(spacing: 0)
                SetCursorPosX(max(originX + 320, originX + avail.x - controlsW))
                if mcp.isListening {
                    Button("Stop", size: ImVec2(actionW, 0)) { [self] in
                        mcp.stop()
                    }
                } else {
                    Button("Start", size: ImVec2(actionW, 0)) { [self] in
                        mcp.start(appState: appState)
                    }
                }

                SameLine(spacing: 8)
                Button("Settings...", size: ImVec2(settingsW, 0)) { [self] in
                    appState.openMCPSettingsWindow()
                }
            }

            Spacing()

            ContentRegion { avail in
                let boxWidth = avail.x
                let boxInnerWidth = max(200, boxWidth - 20)

                // Group 1: Pending Approval Requests
                PlatinumGroupBox("Pending Approval Requests (\(mcp.pendingApprovals.count))", width: boxWidth) { [self] in
                    ListFontScope { [self] in
                        Table(
                            "##mcp_pending_table",
                            columns: 3,
                            flags: PlatinumForm.tableFlags,
                            outerSize: ImVec2(boxInnerWidth, 86)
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
                            outerSize: ImVec2(boxInnerWidth, 92)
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

                Spacing()

                // Group 3: Recent Tool Activity filling remaining height cleanly
                ContentRegion { rem in
                    let logChromeReserve: Float = 86 + PlatinumForm.resizableBottomGutter
                    let logTableH = max(72, rem.y - logChromeReserve)
                    let clearW: Float = 66

                    PlatinumGroupBox("Recent Tool Activity", width: boxWidth) { [self] in
                        ListFontScope { [self] in
                            Table(
                                "##mcp_activity_log",
                                columns: 4,
                                flags: PlatinumForm.tableFlags,
                                outerSize: ImVec2(boxInnerWidth, logTableH)
                            ) { [self] in
                                TableSetupColumn("Time", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 62)
                                TableSetupColumn("Client", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 120)
                                TableSetupColumn("Tool", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 140)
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
                        Caption("\(PlatinumForm.plural(mcp.recentActivity.count, "event"))").alignTextToFramePadding()
                        SameLine(offsetFromStartX: max(12, boxInnerWidth - clearW))
                        BeginDisabled(mcp.recentActivity.isEmpty) { [self] in
                            Button("Clear", size: ImVec2(clearW, 0)) {
                                mcp.clearActivity()
                            }
                        }
                    }
                }
            }
        }
    }
}
