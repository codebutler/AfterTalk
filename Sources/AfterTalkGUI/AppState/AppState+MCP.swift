// AppState+MCP.swift
// AfterTalkGUI
//
// Opening the MCP windows.

import Foundation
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
    /// - Parameters:
    ///   - source: Whether live HTTP endpoint settings come from Settings → MCP or the Setup Assistant draft.
    ///   - commandPath: Full path to `aft` shown in every snippet (resolved automatically when `nil`).
    func openMCPAgentInstructions(source: MCPAgentInstructionsSource = .settings, commandPath: String? = nil) {
        let resolved: String
        if let commandPath, !commandPath.isEmpty {
            resolved = commandPath
        } else if source == .setupWizard {
            resolved = setupWizard.mcpCommandPath(appState: self)
        } else {
            resolved = fskitService.resolvedMCPCommandPath(platform: mountUIPlatform)
        }
        mcpAgentInstructions.prepare(source: source, commandPath: resolved)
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
