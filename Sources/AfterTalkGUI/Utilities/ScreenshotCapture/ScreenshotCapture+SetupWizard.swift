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
        appState.appearance.selectScheme(10, persist: false) // Classic Mac OS 9 Lavender
        appState.appearance.modeOverride = .light
        appState.appearance.applyMode()
        appState.discovery.stop()
        appState.showMainWindow = false
        appState.showSettings = false

        appState.links.interfaces = ["en0", "vmenet0", "ltoudp://239.192.76.84:1954"]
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
            (.chat, "07b-wizard-chat.png"),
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

        await snapSetupWizardHelp("04b-wizard-help.png", appState: appState, outputDir: outputDir)

        // Also capture the AppleTalk Router step with "Yes — real vintage Mac hardware" enabled
        appState.setupWizard.draft.enableRouter = true
        appState.setupWizard.currentStep = .router
        SetWindowFocus.now(AfterTalkWindowID.setupWizard)
        await waitFrames(300)
        await snap("03b-wizard-router-on.png", in: outputDir, focusedOnly: true)

        // Also capture the Remote Host setup choice & 3-line key pairing step (Light & Dark)
        appState.setupWizard.setupMode = .remote
        appState.setupWizard.currentStep = .welcome
        SetWindowFocus.now(AfterTalkWindowID.setupWizard)
        await waitFrames(300)
        await snap("01b-wizard-welcome-remote.png", in: outputDir, focusedOnly: true)

        appState.setupWizard.currentStep = .remoteHost
        appState.remoteHost.keyDraft = "aftadmin1qyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgp8v4k9m"
        appState.remoteHost.showAdvancedLAN = false
        SetWindowFocus.now(AfterTalkWindowID.setupWizard)
        await waitFrames(300)
        await snap("12-wizard-remote-host-light.png", in: outputDir, focusedOnly: true)

        // Expanded Direct LAN Connection (Advanced) in Setup Wizard (Light)
        appState.remoteHost.showAdvancedLAN = true
        appState.remoteHost.lanURLDraft = "wss://192.168.1.50:8749/ws"
        SetWindowFocus.now(AfterTalkWindowID.setupWizard)
        await waitFrames(300)
        await snap("12b-wizard-remote-host-advanced-light.png", in: outputDir, focusedOnly: true)
        appState.remoteHost.showAdvancedLAN = false

        // Also capture Welcome and Remote Host in Dark Platinum mode to verify dark theme parity
        appState.appearance.modeOverride = .dark
        appState.appearance.applyMode()
        appState.setupWizard.setupMode = .local
        appState.setupWizard.currentStep = .welcome
        await waitFrames(300)
        await snap("11-wizard-welcome-dark.png", in: outputDir, focusedOnly: true)

        appState.setupWizard.setupMode = .remote
        appState.setupWizard.currentStep = .remoteHost
        appState.remoteHost.showAdvancedLAN = false
        SetWindowFocus.now(AfterTalkWindowID.setupWizard)
        await waitFrames(300)
        await snap("12-wizard-remote-host-dark.png", in: outputDir, focusedOnly: true)

        // Expanded Direct LAN Connection (Advanced) in Setup Wizard (Dark)
        appState.remoteHost.showAdvancedLAN = true
        SetWindowFocus.now(AfterTalkWindowID.setupWizard)
        await waitFrames(300)
        await snap("12b-wizard-remote-host-advanced-dark.png", in: outputDir, focusedOnly: true)
        appState.remoteHost.showAdvancedLAN = false

        appState.setupWizard.setupMode = .local
        let darkSteps: [(SetupWizardStep, String)] = [
            (.p2p, "07-wizard-p2p-dark.png"), (.chat, "07b-wizard-chat-dark.png"), (.mcp, "08b-wizard-mcp-dark.png"),
        ]
        for (step, filename) in darkSteps {
            appState.setupWizard.currentStep = step
            SetWindowFocus.now(AfterTalkWindowID.setupWizard)
            await waitFrames(300)
            await snap(filename, in: outputDir, focusedOnly: true)
        }

        await snapSetupWizardHelp("04b-wizard-help-dark.png", appState: appState, outputDir: outputDir)

        Application.quit()
    }

    /// Captures the pop-up that the `?` button opens, on the File Sharing step.
    private static func snapSetupWizardHelp(_ filename: String, appState: AppState, outputDir: URL) async {
        appState.setupWizard.currentStep = .fileSharing
        SetWindowFocus.now(AfterTalkWindowID.setupWizard)
        await waitFrames(300)
        appState.setupWizard.showHelpPopover = true
        await waitFrames(300)
        await snap(filename, in: outputDir, focusedOnly: false)
        NativeWindowManager.shared.dismissAllPopups()
        await waitFrames(100)
    }
}
