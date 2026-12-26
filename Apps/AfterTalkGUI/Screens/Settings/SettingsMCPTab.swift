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
            let pendingPart = pendingCount > 0 ? " · \(PlatinumForm.plural(pendingCount, "pending approval"))" : ""
            subtitle = "\(mcp.statusMessage) · \(PlatinumForm.plural(approvedCount, "approved client"))\(pendingPart)"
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
            labels: ["Socket Path:", "HTTP Port:"],
            startX: 0,
            gap: 10
        )
        let fieldWidth = max(160, boxInnerWidth - labelColX)

        // Group 1: Bridge & Access
        PlatinumGroupBox("MCP Bridge & Access", width: width) { [self] in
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

            BeginDisabled(!mcp.enableLocalHTTP) {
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
        PlatinumGroupBox("Client Setup", width: width) {
            Caption("Point Claude Desktop, Cursor, or any MCP client at \"aft mcp\". When AfterTalk is running, \"aft mcp\" attaches automatically and asks for one-time approval in MCP Activity.", wrapped: true)
            Spacing()
            Button("Copy MCP Config JSON", size: ImVec2(174, 0)) {
                mcp.copyClientConfigJSON()
            }
            if !mcp.copyFeedback.isEmpty {
                SameLine(spacing: 12)
                Caption(mcp.copyFeedback).alignTextToFramePadding()
            }
        }

        renderPaneError(mcp.errorMessage)
    }
}
