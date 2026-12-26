// ScreenshotCapture+ANA.swift
// AfterTalkGUI
//
// Automated Retina screenshot capture sequence for the redesigned resizable Classic Mac OS 9
// Platinum Chooser (AppleShare with single-zone hidden, Network Assistant integrated tile,
// multi-zone split left column, Computer Info sheet, and live Remote Screen Control window).
// Activated via: AFTERTALK_CAPTURE_DIR=/tmp/ana-shots AFTERTALK_ANA_CAPTURE=1

import Foundation
import SwiftImGui
import AppleTalkCore
import AppleNetworkAssistant

extension ScreenshotCapture {
    static func runANACaptureSequence(appState: AppState, outputDir: URL) async {
        appState.showToolbar = false
        appState.stopDiscovery()
        appState.bonjourBrowser.clearResults()
        appState.slpBrowser.clearResults()
        appState.discoveryError = ""
        appState.selectScheme(10) // Classic Mac OS 9 Lavender
        await waitFrames(250)

        let ana = appState.anaService
        ana.seedDemoLab()

        // 1. Chooser with AppleShare selected + single zone (verifies AppleTalk Zones list is hidden when zones.count <= 1)
        appState.appleTalkBrowsingMode = 1
        appState.browseScope = .automatic
        appState.selectedChooserService = .appleShare
        appState.nbpBrowser.seedDemo(
            entries: [
                DiscoveredServer(object: "PowerMac G4", type: "AFPServer", zone: "Home", network: 65280, node: 142, socket: 254, interface: "vmenet0"),
                DiscoveredServer(object: "Macintosh SE/30", type: "AFPServer", zone: "Home", network: 65280, node: 88, socket: 254, interface: "vmenet0"),
                DiscoveredServer(object: "Quadra 840AV", type: "AFPServer", zone: "Home", network: 65280, node: 201, socket: 254, interface: "en0"),
            ],
            statuses: [
                InterfaceBrowseStatus(interface: "vmenet0", state: .browsing),
                InterfaceBrowseStatus(interface: "en0", state: .browsing),
            ],
            zones: ["Home"],
            selectedZone: "Home"
        )
        if let firstSelectable = appState.chooserRows.firstIndex(where: \.isSelectable) {
            appState.selectedChooserIndex = Int32(firstSelectable)
        }
        appState.syncChooserSelectionIDFromIndex()
        appState.showChooser = true
        SetWindowFocus.now(AfterTalkWindowID.chooser)
        await waitFrames(350)
        await snap("chooser-appleshare-single-zone.png", in: outputDir, focusedOnly: true)

        // 2. Chooser with Network Assistant selected (integrated tile + multi-interface machines + footer actions)
        appState.selectChooserService(.networkAssistant)
        await waitFrames(350)
        await snap("chooser-network-assistant.png", in: outputDir, focusedOnly: true)

        // 3. Chooser with 2+ AppleTalk Zones (verifies split left column with AppleTalk Zones list)
        appState.nbpBrowser.seedDemo(
            entries: [
                DiscoveredServer(object: "Macintosh SE/30", type: "AFPServer", zone: "Engineering", network: 200, node: 88, socket: 254, interface: "en0"),
                DiscoveredServer(object: "Quadra 840AV", type: "AFPServer", zone: "Engineering", network: 200, node: 201, socket: 254, interface: "en0"),
            ],
            statuses: [
                InterfaceBrowseStatus(interface: "en0", state: .browsing),
            ],
            zones: ["Accounting", "Engineering", "Media Lab", "Twilight"],
            selectedZone: "Engineering"
        )
        appState.selectChooserService(.appleShare)
        if let firstSelectable = appState.chooserRows.firstIndex(where: \.isSelectable) {
            appState.selectedChooserIndex = Int32(firstSelectable)
        }
        appState.syncChooserSelectionIDFromIndex()
        await waitFrames(350)
        await snap("chooser-zones.png", in: outputDir, focusedOnly: true)

        // 4. Hardware & Software Inventory sheet over Chooser (Network Assistant selected)
        appState.selectChooserService(.networkAssistant)
        await waitFrames(200)
        if let first = ana.machines.first {
            ana.requestInventory(for: first, useHelper: false)
        }
        await waitFrames(350)
        await snap("ana-inventory.png", in: outputDir, focusedOnly: true)
        ana.showInventoryModal = false
        await waitFrames(200)

        // 5. Dedicated Remote Screen Control window (640x480 Classic Mac OS 9 desktop)
        appState.showChooser = false
        if let first = ana.machines.first {
            ana.openRemoteScreen(for: first, controlMode: true, useHelper: false)
        }
        await waitFrames(400)
        await snap("ana-remote-control.png", in: outputDir, focusedOnly: true)

        ana.remoteWindows.removeAll()
        ana.stopAll()
        await waitFrames(150)
        Application.quit()
    }
}
