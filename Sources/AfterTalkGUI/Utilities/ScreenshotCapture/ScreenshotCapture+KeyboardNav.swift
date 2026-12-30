// ScreenshotCapture+KeyboardNav.swift
// AfterTalkGUI
//
// Automated Retina Metal screenshot capture sequence verifying Classic Mac OS 8/9
// Appearance Manager 2px Platinum keyboard focus rings across Chooser, Settings,
// and Setup Assistant in both Light & Dark Platinum (plus Bondi variation).
// Triggered via AFTERTALK_KEYBOARD_NAV_CAPTURE=1.

import Foundation
import AfterTalkClient
import SwiftImGui
import CImGui
import AppleTalkCore

extension ScreenshotCapture {
    static func runKeyboardNavCaptureSequence(appState: AppState, outputDir: URL) async {
        appState.stopDiscovery()
        appState.bonjourBrowser.clearResults()
        appState.slpBrowser.clearResults()
        appState.savedServerStore.seedDemo([
            SavedServer(
                name: "AppleShare IP 6.3",
                transportType: "tcp",
                host: "192.168.1.50",
                port: 548,
                interface: nil,
                isGuest: false,
                username: "macuser",
                lastVolume: "Macintosh HD"
            ),
            SavedServer(
                name: "Quadra 800",
                transportType: "ethertalk",
                host: "200.42.250",
                port: 548,
                interface: "en0",
                isGuest: true,
                username: "",
                lastVolume: "System 7.5"
            ),
        ])
        appState.discoveryError = ""
        appState.showMainWindow = false
        appState.showSettings = false
        appState.showSetupWizard = false

        // Seed realistic Chooser & Settings demo state
        appState.appleTalkBrowsingMode = 1
        appState.browseScope = .automatic
        appState.availableInterfaces = ["en0", "vmenet0"]
        appState.interfaceItems = NetworkInterfaceDisplay.items(for: appState.availableInterfaces)
        appState.nbpBrowser.seedDemo(
            entries: [
                DiscoveredServer(object: "PowerMac G4", type: "AFPServer", zone: "*", network: 65280, node: 142, socket: 254, interface: "vmenet0"),
                DiscoveredServer(object: "Macintosh SE/30", type: "AFPServer", zone: "*", network: 65280, node: 88, socket: 254, interface: "vmenet0"),
                DiscoveredServer(object: "Quadra 840AV", type: "AFPServer", zone: "*", network: 65280, node: 201, socket: 254, interface: "en0"),
            ],
            statuses: [
                InterfaceBrowseStatus(interface: "vmenet0", state: .browsing),
                InterfaceBrowseStatus(interface: "en0", state: .browsing),
            ]
        )
        if let firstSelectable = appState.chooserRows.firstIndex(where: \.isSelectable) {
            appState.selectedChooserIndex = Int32(firstSelectable)
        }
        appState.syncChooserSelectionIDFromIndex()

        // Helper to send N synthetic Tab presses to the focused window
        func sendTabs(_ count: Int) async {
            for _ in 0..<count {
                UI.injectKeyPressInFocusedWindow(ImGuiKey_Tab)
                await waitFrames(80)
            }
            await waitFrames(150)
        }

        // --- 1. Unified Main Window (Light Lavender) — Tab onto Server Address... button ---
        appState.selectScheme(10, persist: false) // Classic Mac OS 9 Lavender
        appState.selectAppearanceMode(.light, persist: false)
        appState.setMainWindowViewMode(.chooser, persist: false)
        appState.setMainWindowCompact(false, persist: false)
        appState.showMainWindow = true
        SetWindowFocus.now(AfterTalkWindowID.main)
        await waitFrames(350)
        // Tab through toolbar strip + Chooser tiles + Server list -> Server Address...
        await sendTabs(10)
        await snap("01-chooser-focus-light.png", in: outputDir, focusedOnly: true)

        // --- 2. Unified Main Window (Dark Lavender) — Tab onto OK default button ---
        appState.selectAppearanceMode(.dark, persist: false)
        SetWindowFocus.now(AfterTalkWindowID.main)
        await waitFrames(250)
        await sendTabs(1)
        await snap("02-chooser-focus-dark.png", in: outputDir, focusedOnly: true)
        appState.showMainWindow = false

        // --- 3. Settings (Light Lavender) — Tab onto controls in Application / Network ---
        appState.selectScheme(10, persist: false)
        appState.selectAppearanceMode(.light, persist: false)
        appState.selectedSettingsTab = 0 // Network
        appState.selectedNetworkSettingsTab = 0
        appState.showSettings = true
        SetWindowFocus.now(AfterTalkWindowID.settings)
        await waitFrames(350)
        // Tab: Left Nav list -> Open AppleTalk Tools... -> Interfaces tab
        await sendTabs(3)
        await snap("03-settings-tab-focus-light.png", in: outputDir, focusedOnly: true)

        // Tab into controls inside the pane (Radio / Checkbox)
        await sendTabs(2)
        await snap("04-settings-control-focus-light.png", in: outputDir, focusedOnly: true)

        // --- 4. Settings (Dark Lavender) ---
        appState.selectAppearanceMode(.dark, persist: false)
        SetWindowFocus.now(AfterTalkWindowID.settings)
        await waitFrames(250)
        await snap("05-settings-control-focus-dark.png", in: outputDir, focusedOnly: true)

        // --- 5. Settings (Light Bondi variation — verifies Platinum Variation accent focus ring) ---
        appState.selectAppearanceMode(.light, persist: false)
        appState.selectScheme(1, persist: false) // Bondi
        SetWindowFocus.now(AfterTalkWindowID.settings)
        await waitFrames(250)
        await snap("06-settings-focus-bondi.png", in: outputDir, focusedOnly: true)
        appState.showSettings = false

        // --- 6. Setup Assistant (Light & Dark Lavender) ---
        appState.selectScheme(10, persist: false)
        appState.selectAppearanceMode(.light, persist: false)
        appState.setupWizard.seedForQA(platform: .macOS)
        appState.setupWizard.draft.sharedFolderPath = "/Users/Shared/Public"
        appState.setupWizard.currentStep = .fileSharing
        appState.showSetupWizard = true
        SetWindowFocus.now(AfterTalkWindowID.setupWizard)
        await waitFrames(350)
        // Tab: [?] Help -> Enable File Sharing checkbox
        await sendTabs(2)
        await snap("07-wizard-focus-light.png", in: outputDir, focusedOnly: true)

        appState.selectAppearanceMode(.dark, persist: false)
        SetWindowFocus.now(AfterTalkWindowID.setupWizard)
        await waitFrames(250)
        await snap("08-wizard-focus-dark.png", in: outputDir, focusedOnly: true)

        Application.quit()
    }
}
