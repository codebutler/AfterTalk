#if !os(WASI)
// ScreenshotCapture+SetupWizard.swift
// AfterTalkGUI
//
// Automated Retina Metal visual QA captures for all pages of the
// Classic Mac OS 9–style AfterTalk Setup Assistant.

import Foundation
import AfterTalkClient
import SwiftImGui

extension ScreenshotCapture {
    static func runSetupWizardCaptureSequence(appState: AppState, outputDir: URL) async {
        appState.selectScheme(10) // Classic Mac OS 9 Lavender
        appState.appearanceOverride = .light
        appState.applyCurrentAppearance()
        appState.stopDiscovery()
        appState.showMainWindow = false
        appState.showSettings = false

        appState.availableInterfaces = ["en0", "vmenet0", "ltoudp://239.192.76.84:1954"]
        appState.interfaceItems = NetworkInterfaceDisplay.items(for: appState.availableInterfaces)
        appState.fskitService.helperStatus = .notRegistered
        appState.fskitService.extensionStatus = .disabled
        appState.fskitService.cliSymlinkStatus = .notInstalled
        appState.setupWizard.seedForQA(platform: .macOS)
        appState.showSetupWizard = true
        SetWindowFocus.now(AfterTalkWindowID.setupWizard)

        let steps: [(SetupWizardStep, String)] = [
            (.welcome, "01-wizard-welcome.png"),
            (.systemNetwork, "02-wizard-system-network.png"),
            (.router, "03-wizard-router-off.png"),
            (.fileSharing, "04-wizard-file-sharing.png"),
            (.printing, "05-wizard-printing.png"),
            (.retroProxy, "06-wizard-retro-proxy.png"),
            (.p2p, "07-wizard-p2p.png"),
            (.mcp, "08-wizard-mcp.png"),
            (.extras, "09-wizard-extras.png"),
            (.summary, "10-wizard-summary.png"),
        ]

        for (step, filename) in steps {
            appState.setupWizard.currentStep = step
            SetWindowFocus.now(AfterTalkWindowID.setupWizard)
            await waitFrames(300)
            await snap(filename, in: outputDir, focusedOnly: true)
        }

        // Also capture the AppleTalk Router step with "Yes — real vintage Mac hardware" enabled
        appState.setupWizard.draft.enableRouter = true
        appState.setupWizard.currentStep = .router
        SetWindowFocus.now(AfterTalkWindowID.setupWizard)
        await waitFrames(300)
        await snap("03b-wizard-router-on.png", in: outputDir, focusedOnly: true)

        // Also capture Welcome and AI Assistants (MCP) in Dark Platinum mode to verify dark theme parity
        appState.appearanceOverride = .dark
        appState.applyCurrentAppearance()
        appState.setupWizard.currentStep = .welcome
        await waitFrames(300)
        await snap("11-wizard-welcome-dark.png", in: outputDir, focusedOnly: true)

        appState.setupWizard.currentStep = .mcp
        SetWindowFocus.now(AfterTalkWindowID.setupWizard)
        await waitFrames(300)
        await snap("08b-wizard-mcp-dark.png", in: outputDir, focusedOnly: true)

        Application.quit()
    }
}
#endif
