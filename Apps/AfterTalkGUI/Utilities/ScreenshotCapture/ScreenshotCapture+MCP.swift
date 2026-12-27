// ScreenshotCapture+MCP.swift
// AfterTalkGUI
//
// Automated Retina Metal screenshot capture sequence for Settings -> MCP
// and the dedicated MCP Activity window (Light & Dark Platinum modes),
// triggered via AFTERTALK_MCP_CAPTURE=1.

import Foundation
import SwiftImGui

extension ScreenshotCapture {
    static func runMCPCaptureSequence(appState: AppState, outputDir: URL) async {
        appState.showChooser = false
        appState.showToolbar = false
        let initialAppearance = appState.appearanceOverride
        appState.selectScheme(10)
        appState.appearanceOverride = .light
        appState.applyCurrentAppearance()
        await waitFrames(250)

        // 1. Settings -> MCP (Light Platinum, running)
        appState.mcpService.seedDemo(active: true)
        appState.selectedSettingsTab = 10
        appState.showSettings = true
        SetWindowFocus.now(AfterTalkWindowID.settings)
        await waitFrames(400)
        await snap("mcp-settings-light.png", in: outputDir, focusedOnly: true)

        // 2. MCP Activity window (Light Platinum, pending approval + approved clients + recent tool calls)
        appState.showSettings = false
        appState.showMCPActivity = true
        SetWindowFocus.now(AfterTalkWindowID.mcpActivity)
        await waitFrames(400)
        await snap("mcp-activity-light.png", in: outputDir, focusedOnly: true)

        // 3. MCP Activity window (Dark Platinum)
        appState.appearanceOverride = .dark
        appState.applyCurrentAppearance()
        await waitFrames(300)
        await snap("mcp-activity-dark.png", in: outputDir, focusedOnly: true)

        // 4. Settings -> MCP (Dark Platinum)
        appState.showMCPActivity = false
        appState.selectedSettingsTab = 10
        appState.showSettings = true
        SetWindowFocus.now(AfterTalkWindowID.settings)
        await waitFrames(350)
        await snap("mcp-settings-dark.png", in: outputDir, focusedOnly: true)

        appState.mcpService.clearDemo()
        appState.showSettings = false
        appState.appearanceOverride = initialAppearance
        appState.applyCurrentAppearance()
        await waitFrames(150)
        Application.quit()
    }
}
