// ScreenshotCapture+ANA.swift
// AfterTalkGUI
//
// Automated Retina screenshot capture sequence for the redesigned resizable Classic Mac OS 9
// Platinum Chooser (AppleShare with single-zone hidden, Printers tile, unified Remote Control
// tile with TV remote icon + ANA/ARD & Program Linking hosts, multi-zone split left column,
// Computer Info sheet, and live Remote Screen Control window).
// Activated via: AFTERTALK_CAPTURE_DIR=/tmp/ana-shots AFTERTALK_ANA_CAPTURE=1

import Foundation
import SwiftImGui
import AppleTalkCore
import AppleNetworkAssistant
import TimbuktuProtocol
import PPCToolbox
import AfterTalkClient

extension ScreenshotCapture {
    static func runANACaptureSequence(appState: AppState, outputDir: URL) async {
        appState.setMainWindowCompact(false, persist: false)
        appState.discovery.stop()
        appState.discovery.bonjour.clearResults()
        appState.discovery.slp.clearResults()
        appState.discovery.errorMessage = ""
        appState.appearance.selectScheme(10, persist: false) // Classic Mac OS 9 Lavender
        await waitFrames(250)

        let ana = appState.anaService
        ana.seedDemoLab()
        let tb = appState.timbuktuService
        tb.seedDemoHosts()

        // Seed realistic Program Linking (PPCToolBox) hosts alongside ANA/ARD demo machines
        // to exercise dual-protocol deduplication (Lab PowerMac G3, iMac DV 400) plus a
        // standalone Program Linking-only Classic Mac (Quadra 800).
        let ppc = appState.ppcService
        seedProgramLinkingBesideANA(ppc)

        await captureRemoteControlChooser(appState: appState, outputDir: outputDir)

        await captureANADialogs(ana: ana, appState: appState, outputDir: outputDir)
        await captureANASessionWindows(ana: ana, appState: appState, outputDir: outputDir)

        ana.chatWindows.removeAll()
        ana.remoteWindows.removeAll()
        ana.stopAll()

        await captureTimbuktuScreen(tb: tb, appState: appState, outputDir: outputDir)
        tb.remoteWindows.removeAll()
        tb.stopAll()
        tb.isDemoMode = false
        tb.hosts = []
        ppc.isDemoMode = false
        ppc.hosts = []
        await waitFrames(150)
        Application.quit()
    }

    /// Macs with Program Linking, three of which Remote Control also finds another way.
    private static func seedProgramLinkingBesideANA(_ ppc: PPCService) {
        ppc.isDemoMode = true
        ppc.hosts = [
            PPCHostEntry(
                host: PPCHost(
                    name: "Lab PowerMac G3",
                    zone: "Computer Lab",
                    address: AppleTalkAddress(network: 100, node: 21, socket: 249)
                ),
                interface: "en0"
            ),
            PPCHostEntry(
                host: PPCHost(
                    name: "iMac DV 400",
                    zone: "Computer Lab",
                    address: AppleTalkAddress(network: 100, node: 34, socket: 249)
                ),
                interface: "en0"
            ),
            PPCHostEntry(
                host: PPCHost(
                    name: "Quadra 700",
                    zone: "Computer Lab",
                    address: AppleTalkAddress(network: 100, node: 68, socket: 249)
                ),
                interface: "vmenet0"
            ),
            PPCHostEntry(
                host: PPCHost(
                    name: "Quadra 800",
                    zone: "Computer Lab",
                    address: AppleTalkAddress(network: 100, node: 61, socket: 251)
                ),
                interface: "vmenet0"
            ),
        ]
        ppc.manualEPPCHosts = []
    }

    /// The Chooser with Remote Control beside AppleShare, printers and zones.
    private static func captureRemoteControlChooser(appState: AppState, outputDir: URL) async {
        // 1. Chooser with AppleShare selected + single zone (shows AppleShare, Printers, Remote Control TV icon)
        appState.links.offInterfaces = []
        appState.selectedChooserService = .appleShare
        appState.discovery.nbp.seedDemo(
            entries: [
                DiscoveredServer(object: "PowerMac G4", type: "AFPServer", zone: "Home", network: 65280, node: 142, socket: 254, interface: "vmenet0"),
                DiscoveredServer(object: "Macintosh SE/30", type: "AFPServer", zone: "Home", network: 65280, node: 88, socket: 254, interface: "vmenet0"),
                DiscoveredServer(object: "Quadra 840AV", type: "AFPServer", zone: "Home", network: 65280, node: 201, socket: 254, interface: "en0"),
                DiscoveredServer(object: "LaserWriter 16/600 PS", type: "LaserWriter", zone: "Home", network: 65280, node: 40, socket: 251, interface: "en0"),
                DiscoveredServer(object: "ImageWriter II", type: "ImageWriter", zone: "Home", network: 65280, node: 41, socket: 251, interface: "en0"),
                DiscoveredServer(object: "DeskWriter 560C", type: "DeskWriter", zone: "Home", network: 65280, node: 42, socket: 251, interface: "en0"),
            ],
            statuses: [
                InterfaceBrowseStatus(interface: "vmenet0", state: .browsing),
                InterfaceBrowseStatus(interface: "en0", state: .browsing),
            ],
            zones: ["Home"],
            selectedZone: "Home"
        )
        if let firstSelectable = appState.chooserServers.rows.firstIndex(where: \.isSelectable) {
            appState.chooserServers.selectedIndex = Int32(firstSelectable)
        }
        appState.setMainWindowViewMode(.chooser, persist: false)
        appState.showMainWindow = true
        SetWindowFocus.now(AfterTalkWindowID.main)
        await waitFrames(350)
        await snap("chooser-appleshare-single-zone.png", in: outputDir, focusedOnly: true)

        // 2. Chooser with Printers selected (multi-type Classic printers)
        appState.selectChooserService(.printers)
        appState.chooserPrinters.selectedIndex = 0
        appState.chooserPrinters.selectedID = appState.chooserPrinters.printers.first?.id
        appState.chooserPrinters.status = "Ready (Idle)"
        await waitFrames(350)
        await snap("chooser-printers.png", in: outputDir, focusedOnly: true)

        // 3. Chooser with Remote Control selected (unified ANA/ARD + Program Linking list, dual-protocol selected)
        appState.selectChooserService(.remoteControl)
        if let dualHost = appState.remoteControlHosts.first(where: { $0.name == "iMac DV 400" }) {
            appState.selectRemoteControlHost(dualHost)
        }
        await waitFrames(350)
        await snap("chooser-remote-control.png", in: outputDir, focusedOnly: true)

        // 3b. Chooser with Remote Control selected and Program Linking-only host highlighted
        if let ppcOnly = appState.remoteControlHosts.first(where: \.isProgramLinkingOnly) {
            appState.selectRemoteControlHost(ppcOnly)
        }
        await waitFrames(350)
        await snap("chooser-remote-control-ppc-only.png", in: outputDir, focusedOnly: true)

        // 4. Chooser with 2+ AppleTalk Zones (verifies split left column with AppleTalk Zones list)
        appState.discovery.nbp.seedDemo(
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
        if let firstSelectable = appState.chooserServers.rows.firstIndex(where: \.isSelectable) {
            appState.chooserServers.selectedIndex = Int32(firstSelectable)
        }
        await waitFrames(350)
        await snap("chooser-zones.png", in: outputDir, focusedOnly: true)
    }

    /// Inventory, Send Message, Share Screen, Copy Items and Quit Applications.
    private static func captureANADialogs(ana: ANAService, appState: AppState, outputDir: URL) async {
        // 5. Hardware & Software Inventory sheet over Chooser (Remote Control selected)
        appState.selectChooserService(.remoteControl)
        if let firstHost = appState.remoteControlHosts.first(where: \.supportsANA) {
            appState.selectRemoteControlHost(firstHost)
        }
        await waitFrames(200)
        if let first = ana.machines.first {
            ana.requestInventory(for: first, useHelper: false)
        }
        await waitFrames(350)
        await snap("ana-inventory.png", in: outputDir, focusedOnly: true)
        ana.showInventoryModal = false
        NativeWindowManager.shared.dismissAllModals()
        await waitFrames(200)

        // 5a. Send Message dialog over Chooser
        if let first = ana.machines.first {
            ana.openMessageDialog(for: first, draft: "Please save your work before 3:00 PM.")
        }
        await waitFrames(350)
        await snap("ana-send-message.png", in: outputDir, focusedOnly: true)
        ana.showSendMessageModal = false
        NativeWindowManager.shared.dismissAllModals()
        await waitFrames(200)

        // 5b. Classic Mac OS 9 Platinum Share Screen dialog over Chooser (Light + Dark Platinum, Display + Window modes)
        if let first = ana.machines.first {
            let prevAppearance = appState.appearance.effectiveMode
            appState.appearance.selectMode(.light, persist: false)
            ana.openShareScreenDialog(for: first)
            ana.shareScreen.sourceKindRaw = ANAShareScreenSourceKind.hostDisplay.rawValue
            await waitFrames(350)
            await snap("ana-share-screen-light.png", in: outputDir, focusedOnly: true)

            ana.shareScreen.sourceKindRaw = ANAShareScreenSourceKind.hostWindow.rawValue
            await waitFrames(250)
            await snap("ana-share-screen-window-light.png", in: outputDir, focusedOnly: true)

            appState.appearance.selectMode(.dark, persist: false)
            ana.shareScreen.sourceKindRaw = ANAShareScreenSourceKind.hostWindow.rawValue
            await waitFrames(350)
            await snap("ana-share-screen-dark.png", in: outputDir, focusedOnly: true)

            ana.shareScreen.sourceKindRaw = ANAShareScreenSourceKind.hostDisplay.rawValue
            await waitFrames(250)
            await snap("ana-share-screen-display-dark.png", in: outputDir, focusedOnly: true)

            NativeWindowManager.shared.dismissAllModals()
            ana.shareScreen.showModal = false
            appState.appearance.selectMode(prevAppearance, persist: false)
            await waitFrames(200)
        }

        // 5c. Copy Items & Quit Applications Platinum dialogs (Light + Dark Platinum)
        if let first = ana.machines.first {
            let prevAppearance = appState.appearance.effectiveMode
            appState.setMainWindowCompact(false, persist: false)
            appState.setMainWindowViewMode(.chooser, persist: false)
            appState.selectChooserService(.remoteControl)
            appState.showMainWindow = true
            SetWindowFocus.now(AfterTalkWindowID.main)
            await waitFrames(200)

            appState.appearance.selectMode(.light, persist: false)
            ana.copyItemsSourcePathDraft = "/Users/Shared/MacLab/SimpleText_1.4.bin"
            ana.copyItemsDestIndex = 0 // Desktop Folder
            ana.copyItemsConflictMode = 1 // Replace existing item
            ana.openCopyItemsModal(for: first)
            await waitFrames(350)
            await snap("ana-copy-items-light.png", in: outputDir, focusedOnly: true)

            appState.appearance.selectMode(.dark, persist: false)
            await waitFrames(300)
            await snap("ana-copy-items-dark.png", in: outputDir, focusedOnly: true)
            NativeWindowManager.shared.dismissAllModals()
            ana.showCopyItemsModal = false
            await waitFrames(200)

            appState.appearance.selectMode(.light, persist: false)
            SetWindowFocus.now(AfterTalkWindowID.main)
            await waitFrames(150)
            ana.openQuitAppsModal(for: first)
            await waitFrames(350)
            await snap("ana-quit-apps-light.png", in: outputDir, focusedOnly: true)

            appState.appearance.selectMode(.dark, persist: false)
            await waitFrames(300)
            await snap("ana-quit-apps-dark.png", in: outputDir, focusedOnly: true)
            NativeWindowManager.shared.dismissAllModals()
            ana.showQuitAppsModal = false
            appState.appearance.selectMode(prevAppearance, persist: false)
            await waitFrames(200)
        }
    }

    /// Remote Control, audio and chat windows.
    private static func captureANASessionWindows(ana: ANAService, appState: AppState, outputDir: URL) async {
        // 6. Dedicated Remote Screen Control window displaying genuine Mac OS 9.2.2 capture
        appState.showMainWindow = false
        if let first = ana.machines.first {
            ana.openRemoteScreen(for: first, controlMode: true, useHelper: false)
            if let anaWin = ana.remoteWindows.last,
               let decoded = TimbuktuService.loadRealCapturePNG(
                   envKey: "AFTERTALK_ANA_CAPTURE_PNG",
                   fallbackRelativePath: "website/public/classic/remote-macos9-desktop.png"
               ) ?? TimbuktuService.loadRealCapturePNG(
                   envKey: "AFTERTALK_ANA_CAPTURE_PNG",
                   fallbackRelativePath: "website/public/classic/hero-macos9-finder.png"
               ),
               var fb = try? ANAFramebuffer(width: decoded.width, height: decoded.height) {
                try? fb.replaceRGBA(decoded.rgba, width: decoded.width, height: decoded.height)
                anaWin.uploadFramebuffer(fb)
                anaWin.frameCount = 1
            }
        }
        await waitFrames(400)
        await snap("ana-remote-control.png", in: outputDir, focusedOnly: true)

        // 6b. Classic Mac OS 9 Platinum Audio Announce / Talk window (Light & Dark Platinum)
        if let first = ana.machines.first {
            let prevAppearance = appState.appearance.effectiveMode
            ana.remoteWindows.removeAll()
            appState.appearance.selectMode(.light, persist: false)
            ana.audioController.seedForScreenshot(machine: first)
            SetWindowFocus.now(ANAAudioDialog.windowID)
            await waitFrames(350)
            await snap("ana-audio-dialog-light.png", in: outputDir, focusedOnly: true)

            appState.appearance.selectMode(.dark, persist: false)
            SetWindowFocus.now(ANAAudioDialog.windowID)
            await waitFrames(350)
            await snap("ana-audio-dialog-dark.png", in: outputDir, focusedOnly: true)

            ana.audioController.stop()
            ana.audioController.isOpen = false
            appState.appearance.selectMode(prevAppearance, persist: false)
        }

        // 6c. Dedicated Platinum Text Chat window (Light & Dark Platinum)
        if let first = ana.machines.first {
            let prevAppearance = appState.appearance.effectiveMode
            ana.remoteWindows.removeAll()
            appState.appearance.selectMode(.light, persist: false)
            ana.openDemoTextChat(for: first)
            await waitFrames(400)
            await snap("ana-text-chat-light.png", in: outputDir, focusedOnly: true)

            appState.appearance.selectMode(.dark, persist: false)
            await waitFrames(350)
            await snap("ana-text-chat-dark.png", in: outputDir, focusedOnly: true)
            appState.appearance.selectMode(prevAppearance, persist: false)
        }
    }

    /// A Timbuktu window that shows a real System 7.5.5 screen.
    private static func captureTimbuktuScreen(tb: TimbuktuService, appState: AppState, outputDir: URL) async {
        // 7. Dedicated Platinum Timbuktu Remote Screen Control window displaying genuine System 7.5.5 pixels
        //    (captured in both Light and Dark Platinum modes)
        if let q700 = tb.hosts.first(where: { $0.endpoint.name == "Quadra 700" }) {
            let prevAppearance = appState.appearance.effectiveMode
            appState.appearance.selectMode(.light, persist: false)
            tb.openDemoRemoteScreen(for: q700, controlMode: true)
            await waitFrames(400)
            await snap("timbuktu-remote-control-light.png", in: outputDir, focusedOnly: true)

            appState.appearance.selectMode(.dark, persist: false)
            await waitFrames(350)
            await snap("timbuktu-remote-control-dark.png", in: outputDir, focusedOnly: true)
            await snap("timbuktu-remote-control.png", in: outputDir, focusedOnly: true)
            appState.appearance.selectMode(prevAppearance, persist: false)
        }
    }

    /// Focused Retina QA capture for Remote Control 1× Screenshot, Live Animated GIF
    /// Screen Recording (`● 0:12 Stop`), and `Keys ▾` Special Key Menu in Light & Dark
    /// Platinum across both Timbuktu Pro and ANA/ARD Remote Control windows.
    /// Activated via: `AFTERTALK_CAPTURE_DIR=/tmp/remote-shots AFTERTALK_REMOTE_CAPTURE=1`
    static func runRemoteCaptureAndKeysSequence(appState: AppState, outputDir: URL) async {
        appState.setMainWindowCompact(false, persist: false)
        appState.showMainWindow = false
        appState.discovery.stop()
        appState.appearance.selectScheme(10, persist: false) // Classic Mac OS 9 Lavender
        await waitFrames(200)

        let tb = appState.timbuktuService
        tb.seedDemoHosts()
        let ana = appState.anaService
        ana.seedDemoLab()

        // 1. Timbuktu Pro Remote Control (System 7.5.5 capture): idle, recording, and Keys ▾ menu
        if let q700 = tb.hosts.first(where: { $0.endpoint.name == "Quadra 700" }) {
            appState.appearance.selectMode(.light, persist: false)
            tb.openDemoRemoteScreen(for: q700, controlMode: true)
            await waitFrames(350)
            await snap("timbuktu-remote-control-light.png", in: outputDir, focusedOnly: true)

            if let tbWin = tb.remoteWindows.last {
                tbWin.capture.seedRecordingForScreenshot(elapsedSeconds: 12, frameCount: 48)
                await waitFrames(250)
                await snap("timbuktu-remote-recording-light.png", in: outputDir, focusedOnly: true)

                tbWin.capture.demoOpenKeysMenu = true
                await waitFrames(250)
                await snap("timbuktu-remote-keys-menu-light.png", in: outputDir, focusedOnly: true)

                appState.appearance.selectMode(.dark, persist: false)
                await waitFrames(250)
                await snap("timbuktu-remote-keys-menu-dark.png", in: outputDir, focusedOnly: true)

                tbWin.capture.cancelRecording()
                tbWin.capture.seedRecordingForScreenshot(elapsedSeconds: 12, frameCount: 48)
            }

            // Re-open clean Dark Platinum Timbuktu window for recording + idle states (no popup)
            tb.remoteWindows.removeAll()
            await waitFrames(100)
            appState.appearance.selectMode(.dark, persist: false)
            tb.openDemoRemoteScreen(for: q700, controlMode: true)
            await waitFrames(350)
            await snap("timbuktu-remote-control-dark.png", in: outputDir, focusedOnly: true)

            if let tbWin = tb.remoteWindows.last {
                tbWin.capture.seedRecordingForScreenshot(elapsedSeconds: 12, frameCount: 48)
                await waitFrames(250)
                await snap("timbuktu-remote-recording-dark.png", in: outputDir, focusedOnly: true)
                tbWin.capture.cancelRecording()
            }
            tb.remoteWindows.removeAll()
        }

        // 2. ANA / ARD Remote Control (Mac OS 9.2.2 capture): Light & Dark idle and active recording
        if let first = ana.machines.first {
            appState.appearance.selectMode(.light, persist: false)
            ana.openRemoteScreen(for: first, controlMode: true, useHelper: false)
            if let anaWin = ana.remoteWindows.last,
               let decoded = TimbuktuService.loadRealCapturePNG(
                   envKey: "AFTERTALK_ANA_CAPTURE_PNG",
                   fallbackRelativePath: "website/public/classic/remote-macos9-desktop.png"
               ) ?? TimbuktuService.loadRealCapturePNG(
                   envKey: "AFTERTALK_ANA_CAPTURE_PNG",
                   fallbackRelativePath: "website/public/classic/hero-macos9-finder.png"
               ),
               var fb = try? ANAFramebuffer(width: decoded.width, height: decoded.height) {
                try? fb.replaceRGBA(decoded.rgba, width: decoded.width, height: decoded.height)
                anaWin.uploadFramebuffer(fb)
                anaWin.frameCount = 1
            }
            await waitFrames(350)
            await snap("ana-remote-control-light.png", in: outputDir, focusedOnly: true)

            appState.appearance.selectMode(.dark, persist: false)
            await waitFrames(300)
            await snap("ana-remote-control-dark.png", in: outputDir, focusedOnly: true)

            if let anaWin = ana.remoteWindows.last {
                anaWin.capture.seedRecordingForScreenshot(elapsedSeconds: 12, frameCount: 48)
            }
            appState.appearance.selectMode(.light, persist: false)
            await waitFrames(300)
            await snap("ana-remote-recording-light.png", in: outputDir, focusedOnly: true)

            appState.appearance.selectMode(.dark, persist: false)
            await waitFrames(300)
            await snap("ana-remote-recording-dark.png", in: outputDir, focusedOnly: true)

            if let anaWin = ana.remoteWindows.last {
                anaWin.capture.cancelRecording()
            }
            ana.remoteWindows.removeAll()
        }

        ana.stopAll()
        tb.stopAll()
        await waitFrames(150)
        Application.quit()
    }
}
