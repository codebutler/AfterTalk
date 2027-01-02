// SettingsMCPTab.swift
// AfterTalkGUI
//
// Settings Tab 10: Model Context Protocol (MCP) Server configuration & client access control.
// Follows the unified Classic Mac OS 8/9 Platinum Services layout:
// - Bridge & Access configuration (auto-start, read-only mode, Unix socket)
// - Clients list (Pending Approval Requests with Approve/Deny + Approved Clients with Revoke)
// - "Agent Instructions…" button opening the per-agent Agent Setup Instructions window
// Live recent tool call logs live in MCPActivityScreen.

import Foundation
import SwiftImGui
import CImGui
import AfterTalkMCP

extension SettingsScreen {
    private static let mcpTimeFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss"
        return df
    }()

    private static let mcpDateTimeFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "MMM d, HH:mm"
        return df
    }()

    // MARK: - Pane 10: MCP Server

    @UIBuilder func renderMCPHeader(width: Float) -> Void {
        let mcp = appState.mcpService
        let title: String
        let subtitle: String
        let control: SettingsServiceControl

        let pendingCount = mcp.pendingApprovals.count
        let approvedCount = mcp.approvedClients.count

        if mcp.isListening {
            title = "MCP Server is on."
            let pendingPart = pendingCount > 0 ? ", \(PlatinumForm.plural(pendingCount, "pending approval"))" : ""
            subtitle = "\(mcp.statusMessage), \(PlatinumForm.plural(approvedCount, "approved client"))\(pendingPart)"
            control = .running { mcp.stop() }
        } else {
            title = "MCP Server is off."
            subtitle = "Lets AI assistants (Claude Desktop, Cursor, Claude Code) control AfterTalk & vintage Macs."
            control = .stopped(canStart: true) { [self] in
                mcp.start(appState: appState)
            }
        }

        renderPaneHeader(
            id: "mcp",
            icon: SystemIconTextures.shared.mcp32,
            title: title,
            subtitle: subtitle,
            width: width,
            monitor: SettingsMonitorAction("Activity...", tooltip: "Open MCP Activity") { [self] in
                appState.openMCPActivityWindow()
            },
            serviceControl: control
        )
    }

    @UIBuilder func renderMCPBody(width: Float) -> Void {
        let mcp = appState.mcpService
        let boxInnerWidth: Float = width - 20
        let labelColX = PlatinumForm.labelColumnX(
            labels: ["Socket Path:"],
            startX: 0,
            gap: 10
        )
        let fieldWidth = max(160, boxInnerWidth - labelColX)

        // Group 1: Bridge & Access
        PlatinumGroupBox("MCP Bridge & Access", width: width) { [self] in
            let enableOnLaunchBinding = Binding<Bool>(
                get: { mcp.isEnabled },
                set: { newValue in
                    guard newValue != mcp.isEnabled else { return }
                    mcp.isEnabled = newValue
                    mcp.persistConfig()
                    if newValue && !mcp.isListening {
                        mcp.start(appState: appState)
                    } else if !newValue && mcp.isListening {
                        mcp.stop()
                    }
                }
            )
            Checkbox("Start MCP Server automatically when AfterTalk launches", value: enableOnLaunchBinding)

            let readOnlyBinding = Binding<Bool>(
                get: { mcp.readOnly },
                set: { newValue in
                    guard newValue != mcp.readOnly else { return }
                    mcp.readOnly = newValue
                    mcp.persistConfig()
                    mcp.restartIfRunning()
                }
            )
            Checkbox("Read-only mode (disable file writes, deletes, printing, and remote Apple Events)", value: readOnlyBinding)

            Spacing()

            let copyBtnW: Float = 86
            let socketFieldW = max(140, fieldWidth - copyBtnW - 8)
            Text("Socket Path:").alignTextToFramePadding()
            SameLine(offsetFromStartX: labelColX)
            SetNextItemWidth(socketFieldW)
            let readOnlyPath = Binding<String>(get: { mcp.socketPath }, set: { _ in })
            InputText(
                "##mcp_socket_path",
                text: readOnlyPath,
                flags: ImGuiInputTextFlags(ImGuiInputTextFlags_ReadOnly.rawValue)
            )
            SameLine(spacing: 8)
            let copyPathLabel = mcp.socketPathCopied ? "Copied!###copy_mcp_socket" : "Copy Path###copy_mcp_socket"
            Button(copyPathLabel, size: ImVec2(copyBtnW, 0)) {
                mcp.copySocketPath()
            }
        }

        Spacing()

        // Group 2: Approved Clients & Pending Approvals
        let hasPendingSelection = mcp.selectedPending != nil
        let hasApprovedSelection = !hasPendingSelection && mcp.selectedApproved != nil

        BottomDockedLayout("##mcp_pane", spacing: 8, minContentHeight: 170) { [self] boxAvailH in
            PlatinumGroupBox("Clients", width: width, height: boxAvailH) { [self] in
                BottomDockedLayout(
                    "##mcp_clients_box",
                    spacing: 8,
                    minContentHeight: 130,
                    anchorFooterToBottom: false
                ) { clientsTableH in
                    ListTable(
                        "##mcp_clients_table",
                        columns: 4,
                        size: ImVec2(boxInnerWidth, clientsTableH)
                    ) {
                        TableSetupColumn("Client", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.34)
                        TableSetupColumn("Status", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 78)
                        TableSetupColumn("Details", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.42)
                        TableSetupColumn("Last Activity", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 102)
                        TableSetupScrollFreeze(cols: 0, rows: 1)
                        TableHeadersRow()

                        let pending = mcp.pendingApprovals
                        let approved = mcp.approvedClients
                        if pending.isEmpty && approved.isEmpty {
                            TableNextRow()
                            TableNextColumn()
                            TextDisabled("No MCP clients yet. Click Agent Instructions\u{2026} to connect an AI assistant.")
                            TableNextColumn()
                            TableNextColumn()
                            TableNextColumn()
                        } else {
                            // Pending approval requests first so new connection prompts stand out immediately
                            ForEachIndex(0..<pending.count) { i in
                                let row = pending[i]
                                let isSelected = (mcp.selectedPendingID == row.id)
                                let textCol = UI.platinumRowTextColor(selected: isSelected)
                                let statusCol = isSelected ? textCol : UI.platinumWarningTextColor
                                ListTableRow(selected: isSelected)

                                TableNextColumn()
                                let label = row.version.isEmpty ? row.displayName : "\(row.displayName) \(row.version)"
                                Selectable(
                                    "\(label)##mcp_pend_\(row.id)",
                                    selected: .constant(isSelected),
                                    flags: ImGuiSelectableFlags(
                                        ImGuiSelectableFlags_SpanAllColumns.rawValue |
                                        ImGuiSelectableFlags_AllowOverlap.rawValue
                                    )
                                ) {
                                    mcp.selectedPendingID = row.id
                                    mcp.selectedApprovedID = nil
                                }
                                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)
                                .styleColor(ImGuiCol(ImGuiCol_Header.rawValue), ImVec4(0, 0, 0, 0))
                                .styleColor(ImGuiCol(ImGuiCol_HeaderHovered.rawValue), ImVec4(0, 0, 0, 0))
                                .styleColor(ImGuiCol(ImGuiCol_HeaderActive.rawValue), ImVec4(0, 0, 0, 0))
                                .contextMenu {
                                    let _ = {
                                        mcp.selectedPendingID = row.id
                                        mcp.selectedApprovedID = nil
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
                                Text(Self.mcpTimeFormatter.string(from: row.requestedAt))
                                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)
                            }

                            // Approved clients
                            ForEachIndex(0..<approved.count) { i in
                                let row = approved[i]
                                let isSelected = (!hasPendingSelection && mcp.selectedApprovedID == row.id)
                                let textCol = UI.platinumRowTextColor(selected: isSelected)
                                ListTableRow(selected: isSelected)

                                TableNextColumn()
                                let label = row.version.isEmpty ? row.displayName : "\(row.displayName) \(row.version)"
                                Selectable(
                                    "\(label)##mcp_appr_\(row.id)",
                                    selected: .constant(isSelected),
                                    flags: ImGuiSelectableFlags(
                                        ImGuiSelectableFlags_SpanAllColumns.rawValue |
                                        ImGuiSelectableFlags_AllowOverlap.rawValue
                                    )
                                ) {
                                    mcp.selectedApprovedID = row.id
                                    mcp.selectedPendingID = nil
                                }
                                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)
                                .styleColor(ImGuiCol(ImGuiCol_Header.rawValue), ImVec4(0, 0, 0, 0))
                                .styleColor(ImGuiCol(ImGuiCol_HeaderHovered.rawValue), ImVec4(0, 0, 0, 0))
                                .styleColor(ImGuiCol(ImGuiCol_HeaderActive.rawValue), ImVec4(0, 0, 0, 0))
                                .contextMenu {
                                    let _ = {
                                        mcp.selectedApprovedID = row.id
                                        mcp.selectedPendingID = nil
                                    }()
                                    MenuItem("Revoke") { mcp.revokeSelectedApproved() }
                                }

                                TableNextColumn()
                                Text("Approved")
                                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)

                                TableNextColumn()
                                Text("Approved \(Self.mcpDateTimeFormatter.string(from: row.approvedAt))")
                                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)

                                TableNextColumn()
                                Text(Self.mcpDateTimeFormatter.string(from: row.lastSeenAt))
                                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)
                            }
                        }
                    }

                } footer: { [self] in
                    let footerOriginX = UI.cursorPos.x
                    let approveW: Float = 80
                    let denyW: Float = 68
                    let revokeW: Float = 74
                    let buttonsW = approveW + denyW + revokeW + 16

                    let agentLabel = "Agent Instructions\u{2026}"
                    let agentBtnW = max(150, ceil(UI.calcTextSize(agentLabel).x + 24))
                    Button("\(agentLabel)##mcp_agent_instructions", size: ImVec2(agentBtnW, 0)) { [self] in
                        appState.openMCPAgentInstructions()
                    }
                    .tooltip("Step-by-step setup for Claude, Codex, Cursor, VS Code, and other AI assistants")

                    SameLine(spacing: 0)
                    SetCursorPosX(max(UI.cursorPos.x + 8, footerOriginX + boxInnerWidth - buttonsW))
                    BeginDisabled(!hasPendingSelection) {
                        Button("Approve##mcp_approve", size: ImVec2(approveW, 0)) {
                            mcp.approveSelectedPending()
                        }
                        SameLine(spacing: 8)
                        Button("Deny##mcp_deny", size: ImVec2(denyW, 0)) {
                            mcp.denySelectedPending()
                        }
                    }
                    SameLine(spacing: 8)
                    BeginDisabled(!hasApprovedSelection) {
                        Button("Revoke##mcp_revoke", size: ImVec2(revokeW, 0)) {
                            mcp.revokeSelectedApproved()
                        }
                    }
                }
            }
        } footer: { [self] in
            renderPaneFooter(error: mcp.errorMessage)
        }
    }
}
