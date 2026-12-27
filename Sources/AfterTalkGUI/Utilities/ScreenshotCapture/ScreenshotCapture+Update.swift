#if !os(WASI)
// ScreenshotCapture+Update.swift
// AfterTalkGUI
//
// Automated Retina Metal visual QA captures for the Software Update UI:
// 1. Settings → Application → General (Light & Dark Platinum) showing the
//    "Software Update" group box with "Check for updates automatically" and "Check Now...".
// 2. Classic Mac OS 9 Platinum "Software Update" dialog (Light & Dark Platinum)
//    showing an available update, version comparison, release notes, and channel
//    upgrade command with Copy Command + Open Releases actions.

import Foundation
import AfterTalkClient
import SwiftImGui

extension ScreenshotCapture {
    static func runUpdateCaptureSequence(appState: AppState, outputDir: URL) async {
        appState.selectScheme(10) // Classic Mac OS 9 Lavender
        appState.stopDiscovery()
        appState.showMainWindow = false
        appState.showSetupWizard = false
        appState.showAbout = false

        // 1. Settings → Application → General (Light Platinum)
        appState.appearanceOverride = .light
        appState.applyCurrentAppearance()
        appState.selectedApplicationSettingsTab = 0
        appState.openSettingsWindow(tab: 9)
        await waitFrames(300)
        await snap("settings-application-general-light.png", in: outputDir, focusedOnly: true)

        // 2. Settings → Application → General (Dark Platinum)
        appState.appearanceOverride = .dark
        appState.applyCurrentAppearance()
        SetWindowFocus.now(AfterTalkWindowID.settings)
        await waitFrames(300)
        await snap("settings-application-general-dark.png", in: outputDir, focusedOnly: true)

        // 3. Platinum Software Update Dialog (Light Platinum)
        appState.showSettings = false
        appState.updateService.seedDemoUpdateAvailable(
            channel: .debianAPT,
            currentVersion: "1.2.0",
            latestVersion: "1.3.0"
        )
        appState.appearanceOverride = .light
        appState.applyCurrentAppearance()
        appState.openUpdateDialog()
        await waitFrames(300)
        await snap("update-dialog-light.png", in: outputDir, focusedOnly: true)

        // 4. Platinum Software Update Dialog (Dark Platinum)
        appState.appearanceOverride = .dark
        appState.applyCurrentAppearance()
        SetWindowFocus.now(AfterTalkWindowID.updateDialog)
        await waitFrames(300)
        await snap("update-dialog-dark.png", in: outputDir, focusedOnly: true)

        Application.quit()
    }
}
#endif
