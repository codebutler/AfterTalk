// ScreenshotCapture+HelperUI.swift
// AfterTalkGUI
//
// Automated 2x Retina headless Metal QA captures for macOS SMAppService Helper
// UI states across Setup Assistant, Settings > Finder, and Helper Monitor in
// both Light and Dark Platinum.
// Triggered via: AFTERTALK_CAPTURE_DIR=/tmp/shots AFTERTALK_FORCE_ACTIVE=1 AFTERTALK_HELPER_UI_CAPTURE=1

import Foundation
import AfterTalkClient
import SwiftImGui

extension ScreenshotCapture {
    static func runHelperUICaptureSequence(appState: AppState, outputDir: URL) async {
        appState.appearance.selectScheme(10, persist: false) // Classic Mac OS 9 Lavender
        appState.discovery.stop()
        appState.discovery.bonjour.clearResults()
        appState.discovery.slp.clearResults()
        appState.showMainWindow = false
        appState.showSettings = false
        appState.showHelperMonitor = false
        appState.showSetupWizard = false

        appState.fskitService.isRunningFromApplicationsOverride = true
        appState.fskitService.cliSymlinkStatus = .notInstalled

        let modes: [(AppearanceMode, String)] = [(.light, "light"), (.dark, "dark")]
        for (mode, suffix) in modes {
            appState.appearance.selectMode(mode, persist: false)
            appState.appearance.selectScheme(10, persist: false)
            await waitFrames(250)

            // 1. Setup Assistant: System Integration step across helper states
            appState.setupWizard.seedForQA(platform: .macOS)
            appState.setupWizard.currentStep = .systemNetwork
            appState.showSetupWizard = true
            SetWindowFocus.now(AfterTalkWindowID.setupWizard)

            // Fresh install (.notRegistered)
            appState.fskitService.helperStatus = .notRegistered
            appState.fskitService.extensionStatus = .disabled
            appState.fskitService.helperErrorMessage = nil
            await waitFrames(250)
            await snap("wizard-not-registered-\(suffix).png", in: outputDir, focusedOnly: true)

            // Requires Approval (after clicking Install Helper on fresh macOS install)
            appState.fskitService.helperStatus = .requiresApproval
            appState.fskitService.extensionStatus = .disabled
            appState.fskitService.helperErrorMessage = nil
            await waitFrames(250)
            await snap("wizard-requires-approval-\(suffix).png", in: outputDir, focusedOnly: true)

            // Error state (long error text + button)
            appState.fskitService.helperStatus = .error("The operation couldn't be completed. (SMAppServiceErrorDomain error 1: Operation not permitted)")
            appState.fskitService.extensionStatus = .disabled
            appState.fskitService.helperErrorMessage = "Operation not permitted. Enable AfterTalk Helper in System Settings > Login Items & Extensions."
            await waitFrames(250)
            await snap("wizard-error-\(suffix).png", in: outputDir, focusedOnly: true)

            // Enabled state
            appState.fskitService.helperStatus = .enabled
            appState.fskitService.extensionStatus = .enabled
            appState.fskitService.helperErrorMessage = nil
            await waitFrames(250)
            await snap("wizard-enabled-\(suffix).png", in: outputDir, focusedOnly: true)

            appState.showSetupWizard = false
            await waitFrames(150)

            // 2. Settings > Finder across helper states
            appState.selectedSettingsPane = .finder
            appState.showSettings = true
            SetWindowFocus.now(AfterTalkWindowID.settings)

            // Fresh install (.notRegistered)
            appState.fskitService.helperStatus = .notRegistered
            appState.fskitService.extensionStatus = .disabled
            appState.fskitService.helperErrorMessage = nil
            await waitFrames(250)
            await snap("finder-not-registered-\(suffix).png", in: outputDir, focusedOnly: true)

            // Requires Approval
            appState.fskitService.helperStatus = .requiresApproval
            appState.fskitService.extensionStatus = .disabled
            appState.fskitService.helperErrorMessage = nil
            await waitFrames(250)
            await snap("finder-requires-approval-\(suffix).png", in: outputDir, focusedOnly: true)

            // Error state
            appState.fskitService.helperStatus = .error("Operation not permitted")
            appState.fskitService.extensionStatus = .disabled
            appState.fskitService.helperErrorMessage = "Operation not permitted"
            await waitFrames(250)
            await snap("finder-error-\(suffix).png", in: outputDir, focusedOnly: true)

            // Missing plist (.notFound inside /Applications)
            appState.fskitService.helperStatus = .notFound
            appState.fskitService.extensionStatus = .disabled
            appState.fskitService.helperErrorMessage = nil
            await waitFrames(250)
            await snap("finder-not-found-\(suffix).png", in: outputDir, focusedOnly: true)

            appState.showSettings = false
            await waitFrames(150)

            // 3. Helper Monitor (disconnected states)
            appState.helperMonitor.isConnected = false
            appState.helperMonitor.activeConnections = []
            appState.helperMonitor.logs = []
            appState.helperMonitor.errorMessage = ""
            appState.fskitService.helperStatus = .requiresApproval
            appState.showHelperMonitor = true
            SetWindowFocus.now(AfterTalkWindowID.helperMonitor)
            await waitFrames(250)
            await snap("helper-monitor-requires-approval-\(suffix).png", in: outputDir, focusedOnly: true)

            appState.fskitService.helperStatus = .notRegistered
            await waitFrames(250)
            await snap("helper-monitor-not-registered-\(suffix).png", in: outputDir, focusedOnly: true)

            appState.showHelperMonitor = false
            await waitFrames(150)
        }

        appState.fskitService.isRunningFromApplicationsOverride = nil
        Application.quit()
    }
}
