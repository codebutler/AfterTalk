// ScreenshotCapture+MCP.swift
// AfterTalkGUI
//
// Automated Retina Metal screenshot capture sequence for Settings -> MCP,
// the Agent Setup Instructions window (all 6 agent tabs in Light & Dark Platinum),
// and the dedicated MCP Activity window, triggered via AFTERTALK_MCP_CAPTURE=1.

import Foundation
import AfterTalkClient
import SwiftImGui

extension ScreenshotCapture {
    static func runMCPCaptureSequence(appState: AppState, outputDir: URL) async {
        appState.showMainWindow = false
        let initialAppearance = appState.appearance.modeOverride
        appState.appearance.selectScheme(10, persist: false)
        appState.appearance.modeOverride = .light
        appState.appearance.applyMode()
        await waitFrames(250)

        // 1. Settings -> MCP (Light Platinum, running)
        appState.mcpService.seedDemo(active: true)
        appState.selectedSettingsPane = .mcp
        appState.showSettings = true
        SetWindowFocus.now(AfterTalkWindowID.settings)
        await waitFrames(400)
        await snap("mcp-settings-light.png", in: outputDir, focusedOnly: true)

        // 2. Agent Setup Instructions window (Light Platinum — all 6 tabs)
        appState.showSettings = false
        appState.openMCPAgentInstructions(
            commandPath: "/Applications/AfterTalk.app/Contents/MacOS/aft"
        )
        let lightTabs: [(Int32, String)] = [
            (0, "mcp-agent-instructions-claude-code-light.png"),
            (1, "mcp-agent-instructions-claude-desktop-light.png"),
            (2, "mcp-agent-instructions-codex-light.png"),
            (3, "mcp-agent-instructions-cursor-light.png"),
            (4, "mcp-agent-instructions-vscode-light.png"),
            (5, "mcp-agent-instructions-other-light.png"),
        ]
        for (tabIndex, filename) in lightTabs {
            appState.mcpAgentInstructions.selectTab(tabIndex)
            SetWindowFocus.now(AfterTalkWindowID.mcpAgentInstructions)
            await waitFrames(300)
            await snap(filename, in: outputDir, focusedOnly: true)
        }

        // 3. Agent Setup Instructions window (Dark Platinum — representative tabs)
        appState.appearance.modeOverride = .dark
        appState.appearance.applyMode()
        let darkTabs: [(Int32, String)] = [
            (0, "mcp-agent-instructions-claude-code-dark.png"),
            (2, "mcp-agent-instructions-codex-dark.png"),
            (4, "mcp-agent-instructions-vscode-dark.png"),
            (5, "mcp-agent-instructions-other-dark.png"),
        ]
        for (tabIndex, filename) in darkTabs {
            appState.mcpAgentInstructions.selectTab(tabIndex)
            SetWindowFocus.now(AfterTalkWindowID.mcpAgentInstructions)
            await waitFrames(300)
            await snap(filename, in: outputDir, focusedOnly: true)
        }

        // 4. Settings -> MCP (Dark Platinum)
        appState.closeMCPAgentInstructions()
        appState.selectedSettingsPane = .mcp
        appState.showSettings = true
        SetWindowFocus.now(AfterTalkWindowID.settings)
        await waitFrames(350)
        await snap("mcp-settings-dark.png", in: outputDir, focusedOnly: true)

        // 5. MCP Activity window (Dark Platinum, then Light Platinum)
        appState.showSettings = false
        appState.mcpService.activityWindow.isOpen = true
        SetWindowFocus.now(appState.mcpService.activityWindow.id)
        await waitFrames(350)
        await snap("mcp-activity-dark.png", in: outputDir, focusedOnly: true)

        appState.appearance.modeOverride = .light
        appState.appearance.applyMode()
        SetWindowFocus.now(appState.mcpService.activityWindow.id)
        await waitFrames(350)
        await snap("mcp-activity-light.png", in: outputDir, focusedOnly: true)

        appState.mcpService.clearDemo()
        appState.mcpService.activityWindow.isOpen = false
        appState.appearance.modeOverride = initialAppearance
        appState.appearance.applyMode()
        await waitFrames(150)
        Application.quit()
    }
}
