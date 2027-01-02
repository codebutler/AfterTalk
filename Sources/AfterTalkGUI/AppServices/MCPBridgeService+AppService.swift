// MCPBridgeService+AppService.swift
// AfterTalkGUI

import AfterTalkClient
import SwiftImGui

extension ToolbarServiceButton {
    static let mcp = Self(id: "mcp", toolbarLabel: "MCP", menuTitle: "MCP Server")
}

extension MCPBridgeService: ToolbarService {
    var button: ToolbarServiceButton { .mcp }
    var icon: ServiceIcon { ServiceIcon(small: \.mcp16, large: \.mcp32, largeOff: \.mcp32Disabled) }
    /// Assistants connect again by themselves, so quitting doesn't ask.
    var nameInQuitAlert: String? { nil }
    var isRunning: Bool { isListening }
    var isStarting: Bool { false }
    var pendingCount: Int { pendingApprovals.count }
    var hasError: Bool { !errorMessage.isEmpty }

    func canStart(in app: AppState) -> Bool { canStart }
    func start(in app: AppState) { start(appState: app) }
    func startAtLaunch(in app: AppState) { startIfEnabled(appState: app) }
    func isOn(in draft: SetupWizardDraft) -> Bool { draft.enableMCP }

    @UIBuilder func menuItems(in app: AppState) -> Void {
        MenuItem("MCP Activity...") {
            app.openMCPActivityWindow()
        }
        if pendingCount > 0 {
            MenuItem("Pending Approvals (\(pendingCount))...") {
                app.openMCPSettingsWindow()
            }
        }
        Separator()
        MenuItem("MCP Settings...") {
            app.openMCPSettingsWindow()
        }
    }
}
