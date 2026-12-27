// ScreenshotCapture+Toolbar.swift
// AfterTalkGUI
//
// Automated Retina Metal screenshot capture sequence verifying the 1:1
// customizable floating Platinum Toolbar palette, raised/pressed bevel states,
// 50% checkerboard disabled icons, 1:1 popup menus, and Customize Toolbar UI.
// Triggered via AFTERTALK_TOOLBAR_CAPTURE=1.

import Foundation
import AfterTalkClient
import SwiftImGui
import AFPServer
import AppleTalkCore

extension ScreenshotCapture {
    static func runToolbarCaptureSequence(appState: AppState, outputDir: URL) async {
        let initialAppearance = appState.appearanceOverride ?? .light
        appState.selectScheme(10) // Classic Mac OS 9 Lavender
        appState.appearanceOverride = initialAppearance
        appState.applyCurrentAppearance()
        appState.stopDiscovery()
        appState.bonjourBrowser.clearResults()
        appState.slpBrowser.clearResults()
        appState.showSettings = false

        let savedPinned = appState.pinnedToolbarServices

        // Seed realistic active/stopped mix:
        // - Chooser open (verifies toolbar button is NEVER stuck pressed!)
        // - Default pinned set: AppleShare (running -> full color), Printing (stopped -> 50% checkerboard),
        //   Peers (running + 2 pending badge -> full color)
        // - Unpinned Proxy (running -> auto-shown in full color!)
        // - Unpinned MCP (running + 1 pending badge -> auto-shown in full color!)
        appState.pinnedToolbarServices = ToolbarServiceButton.defaultPinned
        appState.showChooser = true
        appState.fileSharingService.serverName = "Eric's Mac"
        appState.fileSharingService.volumes = [
            SharedVolumeConfig(name: "Public", path: "/Users/eric/Public"),
        ]
        appState.fileSharingService.isRunning = true
        appState.printSharingService.isRunning = false
        appState.p2pService.seedDemo()
        appState.retroProxyService.seedDemo(mode: .retro)
        appState.mcpService.seedDemo(active: true)

        appState.showToolbar = true
        SetWindowPosition.now(AfterTalkWindowID.toolbar, x: 140, y: 120)
        SetWindowFocus.now(AfterTalkWindowID.toolbar)
        await waitFrames(350)
        await snap("toolbar-state.png", in: outputDir, focusedOnly: true)

        // Also verify crisp 50% checkerboard disabled icon in Dark Platinum mode
        appState.appearanceOverride = .dark
        appState.applyCurrentAppearance()
        await waitFrames(300)
        await snap("toolbar-state-dark.png", in: outputDir, focusedOnly: true)
        appState.appearanceOverride = initialAppearance
        appState.applyCurrentAppearance()
        await waitFrames(250)

        // Open AppleShare 1:1 popup menu so pressed bevel + clean 1:1 menu are both visible
        appState.showChooser = false
        await waitFrames(200)
        SetWindowFocus.now(AfterTalkWindowID.toolbar)
        appState.demoOpenToolbarPopupID = "##bevel_menu_tb_appleShare"
        await waitFrames(350)
        await snap("toolbar-menu.png", in: outputDir, focusedOnly: false)

        // Open Utilities popup menu (no Network Assistant..., includes Customize Toolbar...)
        appState.demoOpenToolbarPopupID = "##bevel_menu_tb_utilities"
        await waitFrames(350)
        await snap("toolbar-utilities-menu.png", in: outputDir, focusedOnly: false)

        // Dismiss popup & capture Customize Toolbar dialog
        NativeWindowManager.shared.dismissAllPopups()
        appState.showToolbar = false
        appState.pinnedToolbarServices = [.appleShare, .printing, .peers, .proxy, .mcp]
        appState.openCustomizeToolbarDialog()
        await waitFrames(350)
        await snap("customize-toolbar.png", in: outputDir, focusedOnly: true)
        appState.showCustomizeToolbar = false

        // Cleanup
        appState.pinnedToolbarServices = savedPinned
        appState.fileSharingService.isRunning = false
        appState.retroProxyService.clearDemo()
        appState.mcpService.clearDemo()
        appState.showToolbar = false
        await waitFrames(150)
        Application.quit()
    }
}
