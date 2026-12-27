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
        enableLocalHTTP = active
        isHTTPListening = active
        boundHTTPPort = active ? 8748 : 0
        httpPort = "8748"
        readOnly = false
        errorMessage = ""
        configCopied = false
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
                    requestedAt: now.addingTimeInterval(-14)
                ),
            ]
            approvedClients = [
                ApprovedMCPClient(
                    id: "claude-desktop",
                    displayName: "Claude Desktop",
                    version: "1.2.0",
                    approvedAt: now.addingTimeInterval(-86400 * 3),
                    lastSeenAt: now.addingTimeInterval(-42)
                ),
                ApprovedMCPClient(
                    id: "claude-code",
                    displayName: "Claude Code",
                    version: "1.0.24",
                    approvedAt: now.addingTimeInterval(-3600 * 5),
                    lastSeenAt: now.addingTimeInterval(-5)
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
                    detail: "protocol=AFP,ASP · 24 packets",
                    succeeded: true
                ),
                MCPActivityEntry(
                    timestamp: now.addingTimeInterval(-42),
                    clientName: "Claude Desktop",
                    operation: "ppc_send_event",
                    detail: "Finder (Mac9) · aevt/oapp",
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
            selectedPendingIndex = 0
            selectedApprovedIndex = -1
        } else {
            pendingApprovals = []
            approvedClients = []
            recentActivity = []
            selectedPendingIndex = -1
            selectedApprovedIndex = -1
        }
    }

    func clearDemo() {
        isDemoSeeded = false
        pendingApprovals = []
        approvedClients = []
        recentActivity = []
        selectedPendingIndex = -1
        selectedApprovedIndex = -1
        isListening = false
        isHTTPListening = false
        boundHTTPPort = 0
        loadPersistedConfig()
        updateStatusLine()
    }
}
