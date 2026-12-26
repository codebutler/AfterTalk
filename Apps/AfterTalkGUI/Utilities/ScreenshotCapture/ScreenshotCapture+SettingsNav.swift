// ScreenshotCapture+SettingsNav.swift
// AfterTalkGUI
//
// Automated Retina Metal screenshot capture sequence verifying the left-side
// Settings navigation list (icons + right-aligned service status dots) and
// consistent pane header / body layout across all 11 panes in Light & Dark Platinum.
// Triggered via AFTERTALK_SETTINGS_NAV_CAPTURE=1.

import Foundation
import SwiftImGui
import AppleTalkCore
import AFPServer

extension ScreenshotCapture {
    static func runSettingsNavCaptureSequence(appState: AppState, outputDir: URL) async {
        appState.showChooser = false
        appState.showToolbar = false
        appState.selectScheme(10)
        appState.selectAppearanceMode(.light)
        await waitFrames(250)

        // Seed a realistic mix of service statuses so all dot states are visible in the left nav:
        // Running (green): AppleShare, Proxy, NetBoot, MCP
        // Starting (amber): Time
        // Error (red): Dial-In
        // Stopped (muted gray): Printing, MacIP
        appState.fileSharingService.serverName = "Eric's Mac"
        appState.fileSharingService.enableTCP = true
        appState.fileSharingService.enableBonjour = true
        appState.fileSharingService.enableSLP = true
        appState.fileSharingService.tcpPort = "548"
        appState.fileSharingService.volumes = [
            SharedVolumeConfig(name: "Macintosh Files", path: "/Users/eric/Shared/Macintosh Files"),
            SharedVolumeConfig(name: "Classic Software", path: "/Users/eric/Shared/Classic Software"),
        ]
        appState.fileSharingService.selectedVolumeIndex = 0
        appState.fileSharingService.isRunning = true
        appState.fileSharingService.boundTCPAddress = "192.168.1.42:548"
        appState.fileSharingService.connectedSessions = [
            AFPServerSessionInfo(
                id: 1, aspSessionID: 1,
                client: AppleTalkAddress(network: 65280, node: 226, socket: 251),
                userName: "Akira", isLoggedIn: true, isGuest: false, openForks: 1,
                openVolumes: ["Macintosh Files"],
                connectedSince: Date().addingTimeInterval(-1800)
            ),
        ]

        appState.retroProxyService.seedDemo(mode: .retro)
        appState.netBootService.seedDemo(withNetBoot1: false)
        appState.mcpService.seedDemo(active: true)

        appState.timeServerService.isStarting = true
        appState.arapService.errorMessage = "Serial port /dev/cu.usbserial-FT232R not connected."

        appState.showSettings = true
        SetWindowFocus.now(AfterTalkWindowID.settings)

        let panes: [(Int32, String)] = [
            (0, "01-appletalk.png"),
            (1, "02-finder.png"),
            (9, "03-appearance.png"),
            (2, "04-appleshare.png"),
            (3, "05-printing.png"),
            (4, "06-macip.png"),
            (5, "07-time.png"),
            (6, "08-proxy.png"),
            (7, "09-netboot.png"),
            (8, "10-dialin.png"),
            (10, "11-mcp.png"),
        ]

        for (tab, filename) in panes {
            appState.selectedSettingsTab = tab
            await waitFrames(250)
            await snap(filename, in: outputDir, focusedOnly: true)
        }

        // Dark Platinum spot-checks (AppleShare running + Proxy running)
        appState.selectAppearanceMode(.dark)
        appState.selectedSettingsTab = 2
        await waitFrames(300)
        await snap("12-appleshare-dark.png", in: outputDir, focusedOnly: true)

        appState.selectedSettingsTab = 6
        await waitFrames(250)
        await snap("13-proxy-dark.png", in: outputDir, focusedOnly: true)

        // All 6 unified Service Activity windows (Light Platinum)
        appState.showSettings = false
        appState.selectAppearanceMode(.light)
        await waitFrames(200)

        appState.showAppleShareActivity = true
        SetWindowFocus.now(AfterTalkWindowID.appleShareActivity)
        await waitFrames(300)
        await snap("14-activity-appleshare.png", in: outputDir, focusedOnly: true)
        appState.showAppleShareActivity = false

        appState.printSharingService.isRunning = true
        appState.printSharingService.boundInterface = LToUDPConstants.interfaceString()
        appState.printSharingService.boundAddress = "65280.1"
        appState.showPrinters = true
        SetWindowFocus.now(AfterTalkWindowID.printers)
        await waitFrames(300)
        await snap("15-activity-printing.png", in: outputDir, focusedOnly: true)
        appState.showPrinters = false
        appState.printSharingService.isRunning = false
        appState.printSharingService.boundInterface = ""
        appState.printSharingService.boundAddress = ""

        appState.showRetroProxyLog = true
        SetWindowFocus.now(AfterTalkWindowID.retroProxyLog)
        await waitFrames(300)
        await snap("16-activity-proxy.png", in: outputDir, focusedOnly: true)
        appState.showRetroProxyLog = false

        appState.showNetBootActivity = true
        SetWindowFocus.now(AfterTalkWindowID.netBootActivity)
        await waitFrames(300)
        await snap("17-activity-netboot.png", in: outputDir, focusedOnly: true)
        appState.showNetBootActivity = false

        appState.arapService.seedDemo(active: true)
        appState.showARAPActivity = true
        SetWindowFocus.now(AfterTalkWindowID.arapActivity)
        await waitFrames(300)
        await snap("18-activity-dialin.png", in: outputDir, focusedOnly: true)
        appState.showARAPActivity = false
        appState.arapService.clearDemo()

        appState.mcpService.selectedActivityTab = 0
        appState.showMCPActivity = true
        SetWindowFocus.now(AfterTalkWindowID.mcpActivity)
        await waitFrames(300)
        await snap("19-activity-mcp-clients.png", in: outputDir, focusedOnly: true)

        appState.mcpService.selectedActivityTab = 1
        await waitFrames(250)
        await snap("20-activity-mcp-log.png", in: outputDir, focusedOnly: true)
        appState.mcpService.selectedActivityTab = 0
        appState.showMCPActivity = false

        // Cleanup
        appState.fileSharingService.isRunning = false
        appState.fileSharingService.connectedSessions = []
        appState.fileSharingService.boundTCPAddress = ""
        appState.retroProxyService.clearDemo()
        appState.netBootService.clearDemo()
        appState.mcpService.clearDemo()
        appState.timeServerService.isStarting = false
        appState.arapService.errorMessage = ""
        appState.showSettings = false
        appState.selectAppearanceMode(.light)
        await waitFrames(150)
        Application.quit()
    }
}
