#if !os(WASI)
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
        appState.selectScheme(10) // Classic Mac OS 9 Lavender
        appState.stopDiscovery()
        appState.showMainWindow = false
        appState.showSettings = false
        appState.showSetupWizard = false

        // 1. Light Platinum About AfterTalk
        appState.appearanceOverride = .light
        appState.applyCurrentAppearance()
        appState.openAboutDialog()
        await waitFrames(300)
        await snap("about-light.png", in: outputDir, focusedOnly: true)

        // 2. Dark Platinum About AfterTalk
        appState.appearanceOverride = .dark
        appState.applyCurrentAppearance()
        SetWindowFocus.now(AfterTalkWindowID.about)
        await waitFrames(300)
        await snap("about-dark.png", in: outputDir, focusedOnly: true)

        Application.quit()
    }
}
#endif
