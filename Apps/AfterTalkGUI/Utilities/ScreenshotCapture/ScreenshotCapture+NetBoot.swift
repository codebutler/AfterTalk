// ScreenshotCapture+NetBoot.swift
// AfterTalkGUI
//
// Automated Retina Metal screenshot capture sequence for Classic Mac NetBoot settings
// (active ProxyDHCP BSDP + TFTP + AFP state, NetBoot 1.0 BOOTP enabled state, and idle state).

import Foundation
import SwiftImGui

extension ScreenshotCapture {
    static func runNetBootCaptureSequence(appState: AppState, outputDir: URL) async {
        appState.showChooser = false
        appState.showToolbar = false
        appState.selectScheme(10)
        await waitFrames(250)

        let nb = appState.netBootService
        let savedDir = nb.imagesDirectory
        let savedIP = nb.serverIPText
        let savedName = nb.serverName
        let savedTFTP = nb.tftpPortText
        let savedBSDP = nb.bsdpPortText
        let savedAFP = nb.afpPortText
        let savedStartAFP = nb.startAFPServer
        let savedNB1 = nb.enableNetBoot1
        let savedRange = nb.netBoot1RangeText
        let savedMask = nb.netBoot1MaskText
        let savedRes = nb.netBoot1ReservationsText
        let savedImages = nb.discoveredImages

        // 1. Settings -> NetBoot (Active ProxyDHCP BSDP + TFTP + AFP)
        nb.seedDemo(withNetBoot1: false)
        appState.selectedSettingsTab = 7
        appState.showSettings = true
        SetWindowFocus.now(AfterTalkWindowID.settings)
        await waitFrames(450)
        await snap("netboot-settings-active.png", in: outputDir, focusedOnly: true)

        // 2. Settings -> NetBoot (Active with optional filtered NetBoot 1.0 BOOTP expanded)
        nb.seedDemo(withNetBoot1: true)
        await waitFrames(300)
        await snap("netboot-settings-netboot1.png", in: outputDir, focusedOnly: true)

        // 3. Dedicated NetBoot Activity monitor window (live BSDP/NetBoot 1.0/TFTP boot activity)
        appState.showSettings = false
        nb.seedDemo(withNetBoot1: true)
        nb.activityFilterIndex = 0
        appState.showNetBootActivity = true
        SetWindowFocus.now(AfterTalkWindowID.netBootActivity)
        await waitFrames(400)
        await snap("netboot-activity.png", in: outputDir, focusedOnly: true)
        appState.showNetBootActivity = false

        // 4. Settings -> NetBoot (Idle / Stopped state)
        nb.clearDemo()
        nb.enableNetBoot1 = false
        nb.netBoot1RangeText = ""
        nb.netBoot1ReservationsText = ""
        appState.showSettings = true
        SetWindowFocus.now(AfterTalkWindowID.settings)
        await waitFrames(300)
        await snap("netboot-settings-off.png", in: outputDir, focusedOnly: true)

        // Restore persisted user settings
        nb.clearDemo()
        nb.imagesDirectory = savedDir
        nb.serverIPText = savedIP
        nb.serverName = savedName
        nb.tftpPortText = savedTFTP
        nb.bsdpPortText = savedBSDP
        nb.afpPortText = savedAFP
        nb.startAFPServer = savedStartAFP
        nb.enableNetBoot1 = savedNB1
        nb.netBoot1RangeText = savedRange
        nb.netBoot1MaskText = savedMask
        nb.netBoot1ReservationsText = savedRes
        nb.discoveredImages = savedImages
        appState.showSettings = false
        await waitFrames(150)
        Application.quit()
    }
}
