// ScreenshotCapture+ANA.swift
// AfterTalkGUI
//
// Automated Retina screenshot capture sequence for the Classic Mac OS 9 Platinum
// Apple Network Assistant (ANA) Lab List, Observe Thumbnail Grid, and Remote Screen Control window.
// Activated via: AFTERTALK_CAPTURE_DIR=/tmp/ana-shots AFTERTALK_ANA_CAPTURE=1

import Foundation
import SwiftImGui
import AppleNetworkAssistant

extension ScreenshotCapture {
    static func runANACaptureSequence(appState: AppState, outputDir: URL) async {
        appState.showChooser = false
        appState.showToolbar = false
        appState.selectScheme(10) // Classic Mac OS 9 Lavender
        await waitFrames(250)

        let ana = appState.anaService
        ana.seedDemoLab()
        ana.selectedViewTab = 0
        appState.showNetworkAssistant = true
        SetWindowFocus.now(AfterTalkWindowID.networkAssistant)
        await waitFrames(350)

        // 1. Network Assistant Lab List view
        await snap("ana-lab-list.png", in: outputDir, focusedOnly: true)

        // 2. Network Assistant Observe Thumbnail Grid view
        ana.selectedViewTab = 1
        await waitFrames(350)
        await snap("ana-observe-grid.png", in: outputDir, focusedOnly: true)

        // 3. Hardware & Software Inventory sheet over Lab List
        ana.selectedViewTab = 0
        if let first = ana.machines.first {
            ana.requestInventory(for: first, useHelper: false)
        }
        await waitFrames(350)
        await snap("ana-inventory.png", in: outputDir, focusedOnly: true)
        ana.showInventoryModal = false
        await waitFrames(200)

        // 4. Remote Screen Control window (640x480 Classic Mac OS 9 desktop)
        appState.showNetworkAssistant = false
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
