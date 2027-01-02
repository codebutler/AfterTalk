// ScreenshotCapture+ARAP.swift
// AfterTalkGUI
//
// Automated Retina Metal screenshot capture sequence for Settings -> ARAP
// (active dial-in clients + idle/off states) triggered via AFTERTALK_ARAP_CAPTURE=1.

import Foundation
import SwiftImGui
import AppleTalkCore
import RetroProxy

extension ScreenshotCapture {
    static func runARAPCaptureSequence(appState: AppState, outputDir: URL) async {
        appState.showMainWindow = false
        appState.appearance.selectScheme(10, persist: false)
        await waitFrames(250)

        let savedSerialDevices = appState.links.serialDevices
        let savedProxyPort = appState.retroProxyService.httpPort
        appState.retroProxyService.httpPort = "\(RetroProxyDefaults.httpPort)"
        appState.links.serialDevices = [
            SerialPortDevice(path: "/dev/cu.usbserial-FT232R", name: "cu.usbserial-FT232R", kind: .usbSerial),
            SerialPortDevice(path: "/dev/cu.usbmodem14201", name: "cu.usbmodem14201", kind: .usbModem),
        ]

        // 1. Settings -> Dial-In (Config-only, Running state with compact status + Show Dial-In Activity...)
        appState.arapService.seedDemo(active: true)
        appState.selectedSettingsPane = .dialIn
        appState.showSettings = true
        SetWindowFocus.now(AfterTalkWindowID.settings)
        await waitFrames(400)
        await snap("arap-settings-active.png", in: outputDir, focusedOnly: true)

        // The adapter is not plugged in.
        appState.arapService.seedDemo(
            active: true,
            serialProblem: "Failed to open serial port '/dev/cu.usbserial-FT232R' (errno 2: No such file or directory)"
        )
        await waitFrames(250)
        await snap("arap-settings-serial-problem.png", in: outputDir, focusedOnly: true)
        appState.arapService.seedDemo(active: true)

        // 2. Dedicated ARAP Activity monitor window (live connected dial-in clients + session log)
        appState.showSettings = false
        appState.arapService.activityWindow.isOpen = true
        SetWindowFocus.now(appState.arapService.activityWindow.id)
        await waitFrames(400)
        await snap("arap-activity.png", in: outputDir, focusedOnly: true)
        appState.arapService.activityWindow.isOpen = false

        // 3. Settings -> Dial-In (Idle / Off configuration state, detected port -> Device Path hidden)
        appState.arapService.seedDemo(active: false)
        appState.selectedSettingsPane = .dialIn
        appState.showSettings = true
        SetWindowFocus.now(AfterTalkWindowID.settings)
        await waitFrames(300)
        await snap("arap-settings-off.png", in: outputDir, focusedOnly: true)

        // 4. Settings -> Dial-In (Custom Path... selected -> Device Path revealed)
        appState.arapService.serialDevicePath = "/dev/pts/4"
        appState.arapService.useCustomSerialPath = true
        await waitFrames(250)
        await snap("arap-settings-custom-path.png", in: outputDir, focusedOnly: true)

        appState.arapService.clearDemo()
        appState.retroProxyService.httpPort = savedProxyPort
        appState.links.serialDevices = savedSerialDevices
        appState.showSettings = false
        await waitFrames(150)
        Application.quit()
    }
}
