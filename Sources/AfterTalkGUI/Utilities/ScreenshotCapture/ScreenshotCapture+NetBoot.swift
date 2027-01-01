// ScreenshotCapture+NetBoot.swift
// AfterTalkGUI
//
// Automated 2× Retina headless Metal screenshot capture sequence for Classic Mac & Apple II
// NetBoot settings and activity monitor in both Light and Dark Platinum (`light/` & `dark/`):
//   - netboot.png          — Settings -> NetBoot -> PowerPC Macs tab (BSDP + TFTP + AFP)
//   - netboot-apple2.png   — Settings -> NetBoot -> Apple IIgs / IIe tab (a2boot ATP + AFP 1.1/2.0)
//   - netboot-netboot1.png — Settings -> NetBoot -> PowerPC Macs tab with NetBoot 1.0 BOOTP expanded
//   - netboot-activity.png — Dedicated NetBoot Activity monitor (BSDP, TFTP, NetBoot 1.0 & a2boot)
//   - netboot-off.png      — Settings -> NetBoot idle state

import Foundation
import SwiftImGui

extension ScreenshotCapture {
    static func runNetBootCaptureSequence(appState: AppState, outputDir: URL) async {
        let initialMode = appState.appearance.currentMode
        appState.showMainWindow = false
        appState.appearance.selectScheme(10, persist: false)
        await waitFrames(200)

        let nb = appState.netBootService
        let savedTab = nb.selectedModeTab
        let savedPPC = nb.enablePowerPCNetBoot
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
        let savedA2 = nb.enableApple2
        let savedA2Dir = nb.apple2BootDirectory
        let savedA2Iface = nb.apple2Interface
        let savedA2Zone = nb.apple2Zone
        let savedA2Sock = nb.apple2SocketText
        let savedA2AFP = nb.apple2EnableAFP
        let savedA2VolDir = nb.apple2AFPVolumeDirectory
        let savedA2VolName = nb.apple2AFPVolumeName
        let savedA2Guest = nb.apple2AFPAllowGuest
        let savedA2User = nb.apple2AFPUsername
        let savedA2Pass = nb.apple2AFPPassword
        let savedA2Files = nb.apple2BootFiles

        let fm = FileManager.default
        let lightDir = outputDir.appendingPathComponent("light", isDirectory: true)
        let darkDir = outputDir.appendingPathComponent("dark", isDirectory: true)
        try? fm.createDirectory(at: lightDir, withIntermediateDirectories: true)
        try? fm.createDirectory(at: darkDir, withIntermediateDirectories: true)

        func captureSuite(in themeDir: URL, mode: AppearanceMode) async {
            appState.appearance.selectMode(mode, persist: false)
            appState.appearance.selectScheme(10, persist: false)
            await waitFrames(250)

            // 1. Settings -> NetBoot -> PowerPC Macs tab (Active ProxyDHCP BSDP + TFTP + AFP)
            nb.seedDemo(withNetBoot1: false, withApple2: true)
            nb.selectedModeTab = 0
            appState.selectedSettingsTab = 7
            appState.showSettings = true
            SetWindowFocus.now(AfterTalkWindowID.settings)
            await waitFrames(350)
            await snap("netboot.png", in: themeDir, focusedOnly: true)

            // 2. Settings -> NetBoot -> Apple IIgs / IIe tab (Active a2boot ATP + AFP 1.1/2.0, Guest enabled)
            nb.selectedModeTab = 1
            await waitFrames(300)
            await snap("netboot-apple2.png", in: themeDir, focusedOnly: true)

            // 2b. Settings -> NetBoot -> Apple IIgs / IIe tab (Stopped, Allow Guest unchecked showing required credentials & inline validation)
            nb.isRunning = false
            nb.apple2AFPAllowGuest = false
            nb.apple2AFPUsername = ""
            nb.apple2AFPPassword = ""
            await waitFrames(300)
            await snap("netboot-apple2-auth-validation.png", in: themeDir, focusedOnly: true)

            // 2c. Settings -> NetBoot -> Apple IIgs / IIe tab (Stopped, Allow Guest unchecked with custom non-default credentials entered)
            nb.apple2AFPUsername = "iigsuser"
            nb.apple2AFPPassword = "secret12"
            await waitFrames(300)
            await snap("netboot-apple2-auth.png", in: themeDir, focusedOnly: true)

            // 3. Settings -> NetBoot -> PowerPC Macs tab with optional filtered NetBoot 1.0 BOOTP expanded
            nb.seedDemo(withNetBoot1: true, withApple2: true)
            nb.selectedModeTab = 0
            await waitFrames(300)
            await snap("netboot-netboot1.png", in: themeDir, focusedOnly: true)

            // 3b. NetBoot 1.0 Static Reservations modal editor (editable state with populated table)
            nb.isRunning = false
            nb.netBoot1ReservationsText = "00:05:02:8a:14:c2=172.29.84.201, 00:0a:95:42:18:f0=172.29.84.202"
            nb.openReservationsModal()
            await waitFrames(300)
            await snap("netboot-reservations-modal.png", in: themeDir, focusedOnly: true)
            nb.showReservationsModal = false
            NativeWindowManager.shared.dismissAllPopups()
            await waitFrames(150)

            // 4. Dedicated NetBoot Activity monitor window (live BSDP/NetBoot 1.0/TFTP + Apple II a2boot activity)
            appState.showSettings = false
            nb.seedDemo(withNetBoot1: true, withApple2: true)
            nb.activityFilterIndex = 0
            appState.showNetBootActivity = true
            SetWindowFocus.now(AfterTalkWindowID.netBootActivity)
            await waitFrames(350)
            await snap("netboot-activity.png", in: themeDir, focusedOnly: true)
            appState.showNetBootActivity = false

            // 5. Settings -> NetBoot (Idle / Stopped state)
            nb.clearDemo()
            nb.selectedModeTab = 0
            nb.enableNetBoot1 = false
            nb.netBoot1RangeText = ""
            nb.netBoot1ReservationsText = ""
            appState.showSettings = true
            SetWindowFocus.now(AfterTalkWindowID.settings)
            await waitFrames(300)
            await snap("netboot-off.png", in: themeDir, focusedOnly: true)
            appState.showSettings = false
            await waitFrames(150)
        }

        await captureSuite(in: lightDir, mode: .light)
        await captureSuite(in: darkDir, mode: .dark)

        // Restore persisted user settings & appearance
        appState.appearance.selectMode(initialMode, persist: false)
        nb.clearDemo()
        nb.selectedModeTab = savedTab
        nb.enablePowerPCNetBoot = savedPPC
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
        nb.enableApple2 = savedA2
        nb.apple2BootDirectory = savedA2Dir
        nb.apple2Interface = savedA2Iface
        nb.apple2Zone = savedA2Zone
        nb.apple2SocketText = savedA2Sock
        nb.apple2EnableAFP = savedA2AFP
        nb.apple2AFPVolumeDirectory = savedA2VolDir
        nb.apple2AFPVolumeName = savedA2VolName
        nb.apple2AFPAllowGuest = savedA2Guest
        nb.apple2AFPUsername = savedA2User
        nb.apple2AFPPassword = savedA2Pass
        nb.apple2BootFiles = savedA2Files
        appState.showSettings = false
        await waitFrames(150)
        Application.quit()
    }
}
