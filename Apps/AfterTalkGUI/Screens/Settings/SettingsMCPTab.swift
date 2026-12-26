// SettingsMCPTab.swift
// AfterTalkGUI
//
// Settings Tab 10: Model Context Protocol (MCP) Server configuration.
// Strictly follows Classic Mac OS 8/9 Appearance Manager / Platinum HIG conventions:
// configuration controls only (+ 1-line live summary + "Show MCP Activity...").
// Live pending approvals, approved clients, and tool call logs live in MCPActivityScreen.

import Foundation
import SwiftImGui
import CImGui
import AfterTalkMCP

extension SettingsScreen {
    // MARK: - Tab 10: MCP Server

    @UIBuilder func renderMCPTab() -> Void {
        let mcp = appState.mcpService
        let boxInnerWidth: Float = tabInnerWidth - 20
        let labelColX = PlatinumForm.labelColumnX(
            labels: ["Socket Path:", "HTTP Port:"],
            startX: 0,
            gap: 10
        )
        let fieldWidth = max(160, boxInnerWidth - labelColX)

        // Header row: Classic Mac 32x32 AppleTalk icon, status summary, and Start/Stop button
        Image(textureID: SystemIconTextures.shared.appleTalk32, size: ImVec2(32, 32))
        SameLine(spacing: 12)
        Group {
            if mcp.isListening {
                Text("MCP Server is on.")
                Caption(mcp.statusMessage)
            } else {
                Text("MCP Server is off.")
                Caption("Lets AI agents (Claude Desktop, Cursor, Claude Code) control AfterTalk & Classic Macs.")
            }
        }

        let startBtnW: Float = 84
        SameLine(offsetFromStartX: tabInnerWidth - startBtnW)
        if mcp.isListening {
            Button("Stop", size: ImVec2(startBtnW, 0)) { [self] in
                mcp.stop()
            }
        } else {
            Button("Start", size: ImVec2(startBtnW, 0)) { [self] in
                mcp.start(appState: appState)
            }
        }

        Spacing()

        // Group 1: Bridge & Access
        PlatinumGroupBox("MCP Bridge & Access", width: tabInnerWidth) { [self] in
            let enableOnLaunchBinding = Binding<Bool>(
                get: { mcp.isEnabled },
                set: {
                    mcp.isEnabled = $0
                    mcp.persistConfig()
                    if $0 && !mcp.isListening {
                        mcp.start(appState: appState)
                    } else if !$0 && mcp.isListening {
                        mcp.stop()
                    }
                }
            )
            Checkbox("Start MCP Server automatically when AfterTalk launches", value: enableOnLaunchBinding)

            let readOnlyBinding = Binding<Bool>(
                get: { mcp.readOnly },
                set: {
                    mcp.readOnly = $0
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
            Button("Copy Path", size: ImVec2(copyBtnW, 0)) {
                mcp.copySocketPath()
            }

            Spacing()
            Separator()
            Spacing()

            let httpEnableBinding = Binding<Bool>(
                get: { mcp.enableLocalHTTP },
                set: {
                    mcp.enableLocalHTTP = $0
                    mcp.persistConfig()
                    mcp.restartIfRunning()
                }
            )
            Checkbox("Enable Local Streamable HTTP Endpoint (127.0.0.1 only)", value: httpEnableBinding)

            BeginDisabled(!mcp.enableLocalHTTP) { [self] in
                let portBinding = Binding<String>(
                    get: { mcp.httpPort },
                    set: {
                        mcp.httpPort = $0
                        mcp.persistConfig()
                    }
                )
                Text("HTTP Port:").alignTextToFramePadding()
                SameLine(offsetFromStartX: labelColX)
                SetNextItemWidth(92)
                InputText("##mcp_http_port", text: portBinding)
                SameLine(spacing: 10)
                Caption("Endpoint: http://127.0.0.1:\(mcp.httpPort.isEmpty ? "8748" : mcp.httpPort)/mcp").alignTextToFramePadding()
            }
        }

        Spacing()

        // Group 2: Client Setup
        PlatinumGroupBox("Client Setup", width: tabInnerWidth) { [self] in
            Caption("Point Claude Desktop, Cursor, or any MCP client at \"aft mcp\". When AfterTalk is running, \"aft mcp\" attaches automatically and asks for one-time approval in MCP Activity.")
            Spacing()
            Button("Copy MCP Config JSON", size: ImVec2(174, 0)) {
                mcp.copyClientConfigJSON()
            }
            if !mcp.copyFeedback.isEmpty {
                SameLine(spacing: 12)
                Caption(mcp.copyFeedback).alignTextToFramePadding()
            }
        }

        if !mcp.errorMessage.isEmpty {
            Spacing()
            Text(mcp.errorMessage)
                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), UI.platinumErrorTextColor)
        }

        Spacing()

        // Bottom summary + Monitor button (strict Platinum HIG Settings <-> Monitor separation)
        let pendingCount = mcp.pendingApprovals.count
        let approvedCount = mcp.approvedClients.count
        let summaryText = "\(PlatinumForm.plural(approvedCount, "approved client")) · \(PlatinumForm.plural(pendingCount, "pending approval"))"
        Caption(summaryText).alignTextToFramePadding()

        let activityBtnW: Float = 152
        SameLine(offsetFromStartX: tabInnerWidth - activityBtnW)
        Button("Show MCP Activity...", size: ImVec2(activityBtnW, 0)) { [self] in
            appState.openMCPActivityWindow()
        }
    }
}
