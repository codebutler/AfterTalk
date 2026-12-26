// ScreenshotCapture+ARAP.swift
// AfterTalkGUI
//
// Automated Retina Metal screenshot capture sequence for Settings -> ARAP
// (active dial-in clients + idle/off states) triggered via AFTERTALK_ARAP_CAPTURE=1.

import Foundation
import SwiftImGui
import AppleTalkCore

extension ScreenshotCapture {
    static func runARAPCaptureSequence(appState: AppState, outputDir: URL) async {
        appState.showChooser = false
        appState.showToolbar = false
        appState.selectScheme(10)
        await waitFrames(250)

        let savedSerialDevices = appState.availableSerialDevices
        appState.availableSerialDevices = [
            SerialPortDevice(path: "/dev/cu.usbserial-FT232R", name: "cu.usbserial-FT232R", kind: .usbSerial),
            SerialPortDevice(path: "/dev/cu.usbmodem14201", name: "cu.usbmodem14201", kind: .usbModem),
        ]

        // 1. Settings -> ARAP (Active with connected PowerBook & WiModem232 clients)
        appState.arapService.seedDemo(active: true)
        appState.selectedSettingsTab = 7
        appState.showSettings = true
        SetWindowFocus.now(AfterTalkWindowID.settings)
        await waitFrames(400)
        await snap("arap-settings-active.png", in: outputDir, focusedOnly: true)

        // 2. Settings -> ARAP (Idle / Off state)
        appState.arapService.seedDemo(active: false)
        await waitFrames(300)
        await snap("arap-settings-off.png", in: outputDir, focusedOnly: true)

        appState.arapService.clearDemo()
        appState.availableSerialDevices = savedSerialDevices
        appState.showSettings = false
        await waitFrames(150)
        Application.quit()
    }
}
