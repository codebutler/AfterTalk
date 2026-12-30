// SettingsMCPTab.swift
// AfterTalkGUI
//
// Settings Tab 10: Model Context Protocol (MCP) Server configuration & client access control.
// Follows the unified Classic Mac OS 8/9 Platinum Services layout:
// - Bridge & Access configuration (auto-start, read-only mode, Unix socket, local HTTP endpoint)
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
            subtitle = "Lets AI agents (Claude Desktop, Cursor, Claude Code) control AfterTalk & Classic Macs."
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
            labels: ["Socket Path:", "HTTP Port:", "HTTP Token:"],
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
            Checkbox("Read-Only Mode (disable file writes, deletes, printing, and remote Apple Events)", value: readOnlyBinding)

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

            Spacing()

            let httpEnableBinding = Binding<Bool>(
                get: { mcp.enableLocalHTTP },
                set: { newValue in
                    guard newValue != mcp.enableLocalHTTP else { return }
                    mcp.enableLocalHTTP = newValue
                    mcp.persistConfig()
                    mcp.restartIfRunning()
                }
            )
            Checkbox("Enable Local Streamable HTTP Endpoint", value: httpEnableBinding)

            BeginDisabled(!mcp.enableLocalHTTP) {
                let portBinding = Binding<String>(
                    get: { mcp.httpPort },
                    set: { newValue in
                        guard newValue != mcp.httpPort else { return }
                        mcp.httpPort = newValue
                        mcp.persistConfig()
                    }
                )
                Text("HTTP Port:").alignTextToFramePadding()
                SameLine(offsetFromStartX: labelColX)
                SetNextItemWidth(92)
                InputText("##mcp_http_port", text: portBinding)
                SameLine(spacing: 10)
                Caption("http://127.0.0.1:\(mcp.httpPort.isEmpty ? "8748" : mcp.httpPort)/mcp").alignTextToFramePadding()

                let regenerateW: Float = 104
                Text("HTTP Token:").alignTextToFramePadding()
                SameLine(offsetFromStartX: labelColX)
                SetNextItemWidth(max(140, fieldWidth - copyBtnW - regenerateW - 16))
                let maskedToken = Binding<String>(
                    get: { mcp.enableLocalHTTP ? mcp.currentHTTPToken() : "" },
                    set: { _ in }
                )
                InputText(
                    "##mcp_http_token",
                    text: maskedToken,
                    flags: ImGuiInputTextFlags(
                        ImGuiInputTextFlags_ReadOnly.rawValue | ImGuiInputTextFlags_Password.rawValue
                    )
                )
                SameLine(spacing: 8)
                let copyTokenLabel = mcp.httpTokenCopied ? "Copied!###copy_mcp_token" : "Copy###copy_mcp_token"
                Button(copyTokenLabel, size: ImVec2(copyBtnW, 0)) {
                    mcp.copyHTTPToken()
                }
                .tooltip("HTTP clients must send this token in the header \u{201C}Authorization: Bearer\u{201D}")
                SameLine(spacing: 8)
                Button("Regenerate##mcp_token", size: ImVec2(regenerateW, 0)) {
                    mcp.regenerateHTTPToken()
                }
                .tooltip("Create a new token. Clients that use the old one can no longer connect.")
            }
        }

        Spacing()

        // Group 2: Approved Clients & Pending Approvals
        let hasPendingSelection = mcp.selectedPendingIndex >= 0 && Int(mcp.selectedPendingIndex) < mcp.pendingApprovals.count
        let hasApprovedSelection = !hasPendingSelection && mcp.selectedApprovedIndex >= 0 && Int(mcp.selectedApprovedIndex) < mcp.approvedClients.count
        let mcpErrorReserve: Float = mcp.errorMessage.isEmpty ? 0 : 24
        let clientsTableH = max(130, (UI.contentRegionAvail.y - 68 - mcpErrorReserve).rounded(.down))

        PlatinumGroupBox("Clients", width: width) {
            ListFontScope {
                Table(
                    "##mcp_clients_table",
                    columns: 4,
                    flags: PlatinumForm.tableFlags,
                    outerSize: ImVec2(boxInnerWidth, clientsTableH)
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
                            Text(Self.mcpTimeFormatter.string(from: row.requestedAt))
                                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)
                        }

                        // Approved clients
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
                            Text("Approved \(Self.mcpDateTimeFormatter.string(from: row.approvedAt))")
                                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)

                            TableNextColumn()
                            Text(Self.mcpDateTimeFormatter.string(from: row.lastSeenAt))
                                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)
                        }
                    }
                }
                .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
                .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), UI.platinumTableRowBgColor)
                .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), UI.platinumTableRowAltBgColor)
            }

            Spacing()

            let footerOriginX = UI.cursorPos.x
            let approveW: Float = 80
            let denyW: Float = 68
            let revokeW: Float = 74
            let buttonsW = approveW + denyW + revokeW + 16

            let agentLabel = "Agent Instructions\u{2026}"
            let agentBtnW = max(150, ceil(UI.calcTextSize(agentLabel).x + 24))
            Button("\(agentLabel)##mcp_agent_instructions", size: ImVec2(agentBtnW, 0)) { [self] in
                appState.openMCPAgentInstructions(source: .settings)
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

        renderPaneError(mcp.errorMessage)
    }
}
