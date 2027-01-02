// MCPBridgeService+AppService.swift
// AfterTalkGUI

import AfterTalkClient
import SwiftImGui

extension ToolbarServiceButton {
    static let mcp = Self(id: "mcp", toolbarLabel: "MCP", menuTitle: "MCP Server")
}

extension SettingsPane {
    static let mcp = Self(rawValue: 10)
}

extension MCPBridgeService: ToolbarService, ActivityService {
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
            app.openActivityWindow(of: self)
        }
        if pendingCount > 0 {
            MenuItem("Pending Approvals (\(pendingCount))...") {
                app.openSettingsWindow(.mcp)
            }
        }
        Separator()
        MenuItem("MCP Settings...") {
            app.openSettingsWindow(.mcp)
        }
    }

    func prepareActivityWindow(in app: AppState) {
        Task { await refreshApprovalSnapshot() }
    }

    func activityScreen(in app: AppState) -> any Screen { MCPActivityScreen(appState: app) }

    var settingsPane: SettingsPane { .mcp }
    var settingsTitle: String { "MCP" }

    func prepareSettings(in app: AppState) {
        Task { await refreshApprovalSnapshot() }
    }

    @UIBuilder func settingsHeader(in screen: SettingsScreen, width: Float) -> Void {
        screen.renderMCPHeader(width: width)
    }

    @UIBuilder func settingsBody(in screen: SettingsScreen, width: Float) -> Void {
        screen.renderMCPBody(width: width)
    }
}
