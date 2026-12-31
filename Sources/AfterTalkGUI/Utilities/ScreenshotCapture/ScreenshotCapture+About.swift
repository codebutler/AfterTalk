// ScreenshotCapture+About.swift
// AfterTalkGUI
//
// Automated Retina Metal visual QA captures for the Classic Mac OS 9 Platinum
// "About AfterTalk" dialog in both Light and Dark Platinum themes.

import Foundation
import AfterTalkClient
import SwiftImGui

extension ScreenshotCapture {
    static func runAboutCaptureSequence(appState: AppState, outputDir: URL) async {
        appState.appearance.selectScheme(10, persist: false) // Classic Mac OS 9 Lavender
        appState.discovery.stop()
        appState.showMainWindow = false
        appState.showSettings = false
        appState.showSetupWizard = false

        // 1. Light Platinum About AfterTalk
        appState.appearance.modeOverride = .light
        appState.appearance.applyMode()
        appState.openAboutDialog()
        await waitFrames(300)
        await snap("about-light.png", in: outputDir, focusedOnly: true)

        // 2. Dark Platinum About AfterTalk
        appState.appearance.modeOverride = .dark
        appState.appearance.applyMode()
        SetWindowFocus.now(AfterTalkWindowID.about)
        await waitFrames(300)
        await snap("about-dark.png", in: outputDir, focusedOnly: true)

        Application.quit()
    }
}
