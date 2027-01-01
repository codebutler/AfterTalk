// MCPBridgeService+Demo.swift
// AfterTalkGUI
//
// Deterministic QA screenshot demo seeding for the MCP Settings tab and MCP Activity window.

import Foundation
import AfterTalkMCP

extension MCPBridgeService {

    // MARK: - QA Screenshot Demo Seeding

    func seedDemo(active: Bool) {
        isDemoSeeded = true
        isEnabled = true
        isListening = active
        readOnly = false
        errorMessage = ""
        socketPathCopied = false
        updateStatusLine()

        if active {
            let now = Date()
            pendingApprovals = [
                PendingMCPApproval(
                    clientID: "cursor",
                    displayName: "Cursor",
                    version: "0.49.0",
                    transportDescription: "Unix socket (aft mcp)",
                    requestedAt: now.addingTimeInterval(-14),
                    program: "/Applications/Cursor.app/Contents/MacOS/Cursor"
                ),
            ]
            approvedClients = [
                ApprovedMCPClient(
                    id: "claude-desktop",
                    displayName: "Claude Desktop",
                    version: "1.2.0",
                    approvedAt: now.addingTimeInterval(-86400 * 3),
                    lastSeenAt: now.addingTimeInterval(-42),
                    approvalKey: "/Applications/Claude.app/Contents/MacOS/Claude\naft",
                    program: "/Applications/Claude.app/Contents/MacOS/Claude"
                ),
                ApprovedMCPClient(
                    id: "claude-code",
                    displayName: "Claude Code",
                    version: "1.0.24",
                    approvedAt: now.addingTimeInterval(-3600 * 5),
                    lastSeenAt: now.addingTimeInterval(-5),
                    approvalKey: "/usr/local/bin/claude\naft",
                    program: "/usr/local/bin/claude"
                ),
            ]
            recentActivity = [
                MCPActivityEntry(
                    timestamp: now.addingTimeInterval(-5),
                    clientName: "Claude Code",
                    operation: "afp_transfer",
                    detail: "SimpleText.bin -> Mac9:Applications",
                    succeeded: true
                ),
                MCPActivityEntry(
                    timestamp: now.addingTimeInterval(-18),
                    clientName: "Claude Code",
                    operation: "talk_packets",
                    detail: "protocol=AFP,ASP, 24 packets",
                    succeeded: true
                ),
                MCPActivityEntry(
                    timestamp: now.addingTimeInterval(-42),
                    clientName: "Claude Desktop",
                    operation: "ppc_send_event",
                    detail: "Finder (Mac9), aevt/oapp",
                    succeeded: true
                ),
                MCPActivityEntry(
                    timestamp: now.addingTimeInterval(-95),
                    clientName: "Claude Desktop",
                    operation: "gui_get_state",
                    detail: "path=/windows",
                    succeeded: true
                ),
            ]
            selectedPendingID = pendingApprovals.first?.id
            selectedApprovedID = nil
        } else {
            pendingApprovals = []
            approvedClients = []
            recentActivity = []
            selectedPendingID = nil
            selectedApprovedID = nil
        }
    }

    func clearDemo() {
        isDemoSeeded = false
        pendingApprovals = []
        approvedClients = []
        recentActivity = []
        selectedPendingID = nil
        selectedApprovedID = nil
        isListening = false
        loadPersistedConfig()
        updateStatusLine()
    }
}
