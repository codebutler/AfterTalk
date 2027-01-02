// ScreenshotCapture+Toolbar.swift
// AfterTalkGUI
//
// Automated Retina Metal screenshot capture sequence verifying the unified main
// "AfterTalk" window with Classic Mac OS 9 Platinum WDEF 64 Zoom Box:
// - Expanded mode: AppleShare + Zones, Printers, Remote Control
// - Zoom-collapsed (Toolbar-Only) mode: idle + with a 1:1 service dropdown popup open
// - Settings -> Application -> General (updated startup controls)
// - Both Light Platinum and Dark Platinum with clean isolated demo data (zero private IPs!)
// Triggered via AFTERTALK_TOOLBAR_CAPTURE=1.

import Foundation
import AfterTalkClient
import SwiftImGui
import AFPServer
import AppleTalkCore
import RetroProxy
import AppleNetworkAssistant
import PPCToolbox

extension ScreenshotCapture {
    static func runToolbarCaptureSequence(appState: AppState, outputDir: URL) async {
        let initialAppearance = appState.appearance.modeOverride
        appState.appearance.selectScheme(10, persist: false) // Classic Mac OS 9 Lavender
        appState.discovery.stop()
        appState.discovery.bonjour.clearResults()
        appState.discovery.slp.clearResults()
        appState.discovery.errorMessage = ""
        appState.showSettings = false
        appState.showCustomizeToolbar = false

        let savedPinned = appState.pinnedToolbarServices

        // Clean isolated demo data (zero personal hostnames or private IPs)
        appState.savedServerStore.seedDemo([
            SavedServer(
                name: "AppleShare IP 6.3",
                transportType: "tcp",
                host: "appleshare.local",
                port: 548,
                interface: nil,
                isGuest: false,
                username: "macuser",
                lastVolume: "Macintosh HD"
            ),
            SavedServer(
                name: "PowerMac 8500",
                transportType: "ethertalk",
                host: "200.55.250",
                port: 548,
                interface: "en0",
                isGuest: true,
                username: "",
                lastVolume: "System 8.6"
            ),
        ])

        appState.links.offInterfaces = []
        appState.links.interfaces = ["en0", "vmenet0"]
        appState.discovery.nbp.seedDemo(
            entries: [
                DiscoveredServer(object: "Quadra 800", type: "AFPServer", zone: "Engineering", network: 200, node: 42, socket: 250, interface: "vmenet0"),
                DiscoveredServer(object: "Macintosh SE/30", type: "AFPServer", zone: "Engineering", network: 200, node: 88, socket: 254, interface: "vmenet0"),
                DiscoveredServer(object: "PowerMac G4", type: "AFPServer", zone: "Engineering", network: 200, node: 142, socket: 254, interface: "en0"),
                DiscoveredServer(object: "LaserWriter 16/600 PS", type: "LaserWriter", zone: "Engineering", network: 200, node: 71, socket: 129, interface: "en0"),
                DiscoveredServer(object: "ImageWriter II", type: "ImageWriter", zone: "Engineering", network: 200, node: 74, socket: 130, interface: "en0"),
                DiscoveredServer(object: "Color StyleWriter 2500", type: "ColorStyleWriter", zone: "Engineering", network: 200, node: 79, socket: 131, interface: "en0"),
            ],
            statuses: [
                InterfaceBrowseStatus(interface: "vmenet0", state: .browsing),
                InterfaceBrowseStatus(interface: "en0", state: .browsing),
            ],
            zones: ["Accounting", "Engineering", "Media Lab", "Twilight"],
            selectedZone: "Engineering"
        )
        if let q800Idx = appState.chooserServers.rows.firstIndex(where: { $0.liveDisplayName == "Quadra 800" }) {
            appState.chooserServers.selectedIndex = Int32(q800Idx)
        }
        appState.chooserPrinters.selectedIndex = 0
        appState.chooserPrinters.selectedID = appState.chooserPrinters.printers.first?.id
        appState.chooserPrinters.status = "status: idle; source: LaserWriter 16/600 PS"

        // Seed Remote Control demo machines (ANA/ARD + Program Linking)
        appState.anaService.seedDemoLab()
        appState.ppcService.isDemoMode = true
        appState.ppcService.hosts = [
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
                    name: "Quadra 800",
                    zone: "Engineering",
                    address: AppleTalkAddress(network: 200, node: 42, socket: 251)
                ),
                interface: "vmenet0"
            ),
        ]
        appState.ppcService.manualEPPCHosts = []
        if let firstHost = appState.remoteControlHosts.first {
            appState.selectRemoteControlHost(firstHost)
        }

        // Seed realistic active/stopped toolbar service states:
        // - Pinned: AppleShare (running -> full color), Printing (stopped -> 50% checkerboard),
        //   Peers (running + 2 pending badge -> full color)
        // - Unpinned auto-shown while active: Proxy (running -> full color)
        appState.pinnedToolbarServices = appState.defaultPinnedToolbarServices
        appState.fileSharingService.serverName = "AfterTalk Server"
        appState.computerName.choose("AfterTalk Server", save: false)
        appState.fileSharingService.volumes = [
            SharedVolumeConfig(name: "Public", path: "/Users/Shared/Public"),
        ]
        appState.fileSharingService.isRunning = true
        appState.printSharingService.isRunning = false
        appState.p2pService.seedDemo()
        appState.retroProxyService.seedDemo(mode: .retro)
        appState.mcpService.clearDemo()

        func capturePair(_ suffix: String, mode: AppearanceMode) async {
            appState.appearance.modeOverride = mode
            appState.appearance.applyMode()
            await waitFrames(250)

            // 1. Expanded Main Window — AppleShare + AppleTalk Zones
            appState.setMainWindowViewMode(.chooser, persist: false)
            appState.selectChooserService(.appleShare)
            appState.setMainWindowCompact(false, persist: false)
            appState.showMainWindow = true
            SetWindowPosition.now(AfterTalkWindowID.main, x: 140, y: 100)
            SetWindowFocus.now(AfterTalkWindowID.main)
            await waitFrames(350)
            await snap("01-unified-expanded-appleshare-\(suffix).png", in: outputDir, focusedOnly: true)

            // 2. Expanded Main Window — Printers
            appState.selectChooserService(.printers)
            if let lwIdx = appState.chooserPrinters.printers.firstIndex(where: { $0.object.contains("LaserWriter") }) {
                appState.chooserPrinters.selectedIndex = Int32(lwIdx)
                appState.chooserPrinters.selectedID = appState.chooserPrinters.printers[lwIdx].id
            } else {
                appState.chooserPrinters.selectedIndex = 0
                appState.chooserPrinters.selectedID = appState.chooserPrinters.printers.first?.id
            }
            appState.chooserPrinters.status = "status: idle; source: LaserWriter 16/600 PS"
            await waitFrames(300)
            await snap("02-unified-expanded-printers-\(suffix).png", in: outputDir, focusedOnly: true)

            // 3. Expanded Main Window — Remote Control
            appState.selectChooserService(.remoteControl)
            if let firstHost = appState.remoteControlHosts.first {
                appState.selectRemoteControlHost(firstHost)
            }
            await waitFrames(300)
            await snap("03-unified-expanded-remotecontrol-\(suffix).png", in: outputDir, focusedOnly: true)

            // 4. Zoom-Collapsed (Toolbar-Only) Mode — Idle
            appState.setMainWindowCompact(true, persist: false)
            SetWindowPosition.now(AfterTalkWindowID.main, x: 140, y: 100)
            SetWindowFocus.now(AfterTalkWindowID.main)
            await waitFrames(350)
            await snap("04-unified-compact-idle-\(suffix).png", in: outputDir, focusedOnly: true)

            // 5. Zoom-Collapsed (Toolbar-Only) Mode — AppleShare 1:1 Service Dropdown Popup Open
            SetWindowFocus.now(AfterTalkWindowID.main)
            appState.demoOpenToolbarPopupID = "##bevel_menu_tb_appleShare"
            await waitFrames(350)
            await snap("05-unified-compact-menu-\(suffix).png", in: outputDir, focusedOnly: false)
            NativeWindowManager.shared.dismissAllPopups()
            await waitFrames(150)

            // 6. Settings -> Application -> General (updated unified startup wording)
            appState.showMainWindow = false
            appState.selectedSettingsPane = .appearance
            appState.selectedApplicationSettingsTab = 0
            appState.showSettings = true
            SetWindowFocus.now(AfterTalkWindowID.settings)
            await waitFrames(350)
            await snap("06-settings-general-\(suffix).png", in: outputDir, focusedOnly: true)
            appState.showSettings = false
            await waitFrames(150)
        }

        // Capture full suite in Light Platinum, then Dark Platinum
        await capturePair("light", mode: .light)
        await capturePair("dark", mode: .dark)

        // Cleanup
        appState.appearance.modeOverride = initialAppearance
        appState.appearance.applyMode()
        appState.pinnedToolbarServices = savedPinned
        appState.fileSharingService.isRunning = false
        appState.retroProxyService.clearDemo()
        appState.anaService.stopAll()
        appState.ppcService.isDemoMode = false
        appState.ppcService.hosts = []
        appState.showMainWindow = false
        await waitFrames(150)
        Application.quit()
    }
}
