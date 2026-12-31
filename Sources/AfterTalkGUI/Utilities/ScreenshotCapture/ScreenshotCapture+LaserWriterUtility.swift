// ScreenshotCapture+LaserWriterUtility.swift
// AfterTalkGUI
//
// Automated Retina offscreen Metal screenshot capture for the Platinum
// LaserWriter Utility window (Light & Dark, Installed Fonts & PostScript Console tabs).
//
// Triggered via:
//   AFTERTALK_CAPTURE_DIR=/tmp/lw-shots AFTERTALK_FORCE_ACTIVE=1 AFTERTALK_LASERWRITER_UTILITY_CAPTURE=1

import Foundation
import SwiftImGui

extension ScreenshotCapture {
    static func runLaserWriterUtilityCaptureSequence(appState: AppState, outputDir: URL) async {
        appState.showMainWindow = false
        let initialAppearance = appState.appearance.modeOverride
        let savedPrinters = appState.chooserPrinters.printers

        // Seed realistic discovered AppleTalk PostScript printers for the picker bar
        appState.chooserPrinters.printers = [
            DiscoveredServer(
                object: "LaserWriter 16/600 PS",
                type: "LaserWriter",
                zone: "Design",
                network: 65280,
                node: 128,
                socket: 251,
                interface: "vmenet0"
            ),
            DiscoveredServer(
                object: "LaserWriter IIg",
                type: "LaserWriter",
                zone: "Lab",
                network: 65280,
                node: 142,
                socket: 252,
                interface: "vmenet0"
            ),
        ]

        let lw = appState.laserWriterUtility
        lw.selectedPrinterIndex = 0
        lw.selectedPrinterID = nil
        lw.seedDemoState(printerName: "LaserWriter 16/600 PS", address: "65280.128.251")
        lw.selectedFontIndex = 8 // Courier (visible in viewport)

        func capturePair(_ suffix: String, mode: AppearanceMode) async {
            appState.appearance.modeOverride = mode
            appState.appearance.applyMode()
            await waitFrames(250)

            // 1. Installed Fonts tab
            lw.selectedTab = 0
            appState.showLaserWriterUtility = true
            SetWindowPosition.now(AfterTalkWindowID.laserWriterUtility, x: 80, y: 60)
            SetWindowFocus.now(AfterTalkWindowID.laserWriterUtility)
            await waitFrames(350)
            await snap("laserwriter-utility-fonts-\(suffix).png", in: outputDir, focusedOnly: true)

            // 2. PostScript Console tab
            lw.selectedTab = 1
            SetWindowFocus.now(AfterTalkWindowID.laserWriterUtility)
            await waitFrames(300)
            await snap("laserwriter-utility-console-\(suffix).png", in: outputDir, focusedOnly: true)
        }

        await capturePair("light", mode: .light)
        await capturePair("dark", mode: .dark)

        // Restore state cleanly
        appState.showLaserWriterUtility = false
        appState.chooserPrinters.printers = savedPrinters
        appState.appearance.modeOverride = initialAppearance
        appState.appearance.applyMode()
        await waitFrames(150)
        Application.quit()
    }
}
