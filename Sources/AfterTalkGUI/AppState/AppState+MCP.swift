// AppState+MCP.swift
// AfterTalkGUI
//
// Opening the MCP windows.

import Foundation
import AfterTalkClient
import SwiftImGui

extension AppState {
    func openMCPSettingsWindow() {
        openSettingsWindow(tab: 10)
    }

    func openMCPActivityWindow() {
        showMCPActivity = true
        Task { await mcpService.refreshApprovalSnapshot() }
        SetWindowFocus.now(AfterTalkWindowID.mcpActivity)
    }

    /// Show (or bring to front) the Platinum "Agent Setup Instructions" window.
    /// - Parameter commandPath: Full path to `aft` shown in every snippet (resolved automatically when `nil`).
    func openMCPAgentInstructions(commandPath: String? = nil) {
        let resolved: MCPLaunchCommand
        if let commandPath, !commandPath.isEmpty {
            resolved = MCPLaunchCommand(path: commandPath)
        } else {
            resolved = fskitService.resolvedMCPCommand(platform: mountUIPlatform)
        }
        mcpAgentInstructions.prepare(command: resolved)
        showMCPAgentInstructions = true
        SetWindowFocus.now(AfterTalkWindowID.mcpAgentInstructions)
    }

    /// Close the Agent Setup Instructions window and reset any in-place "Copied!" confirmation.
    func closeMCPAgentInstructions() {
        showMCPAgentInstructions = false
        mcpAgentInstructions.clearCopied()
        if case .mcpAgentInstructions = _focusedWindow {
            _focusedWindow = nil
        }
    }
}
