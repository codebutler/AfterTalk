// ScreenshotCapture+RemoteManagement.swift
// AfterTalkGUI
//
// Automated paired Light & Dark 2x Retina headless offscreen Metal screenshot
// capture sequence for Issue #409 Phase 1:
// - Settings -> Remote Management (Light & Dark)
// - Main Window in Remote-Client Mode ("AfterTalk — Studio Pi", Finder-style
//   sunken Platinum header bar, Level-1 Hub card "Studio Pi") (Light & Dark)
// - Switch Host dialog (Light & Dark)
// - Choose Folder on Studio Pi remote path browser modal (Light & Dark)

import Foundation
import AfterTalkClient
import AfterTalkDaemon
import SwiftImGui

extension ScreenshotCapture {
    static func runRemoteManagementCaptureSequence(appState: AppState, outputDir: URL) async {
        let initialAppearance = appState.appearanceOverride
        appState.selectScheme(10)

        // Seed deterministic host-side Remote Management state (no personal info)
        let rm = appState.remoteManagementService
        rm.isRunning = true
        rm.allowP2P = true
        rm.allowMCPTunneling = true
        rm.lanFallbackEnabled = true
        rm.lanBindScopeIndex = 1
        rm.lanPort = "8749"
        rm.lanTLSModeIndex = 0
        rm.generatedAdminKey = "aftadmin1qyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgp8v4k9m"
        rm.authorizedAdmins = [
            AuthorizedAdminKey(
                id: "admin-1",
                peerID: "aft1macbookproexamplekey0000000000000000000000000000000000000",
                fingerprint: "A7F2-91C4",
                label: "MacBook Pro",
                role: .admin,
                addedAt: Date().addingTimeInterval(-86400 * 5),
                lastSeenAt: Date().addingTimeInterval(-180)
            ),
            AuthorizedAdminKey(
                id: "admin-2",
                peerID: "aft1browseradminexamplekey0000000000000000000000000000000000",
                fingerprint: "4C8D-10E9",
                label: "Browser Admin",
                role: .readOnly,
                addedAt: Date().addingTimeInterval(-86400 * 2),
                lastSeenAt: Date().addingTimeInterval(-3600)
            ),
        ]
        rm.selectedAdminIndex = 0
        rm.allowedBrowseRoots = ["/srv/shares", "/srv/netboot"]
        rm.selectedRootIndex = 0

        // Seed saved remote hosts and remote folder browser entries
        let studioPi = SavedRemoteHost(
            id: "studio-pi",
            hostName: "Studio Pi",
            hostID: "studio-pi-host",
            daemonPeerID: "aft1studiopiexample00000000000000000000000000000000000000000",
            daemonFingerprint: "9F1A-2B4C",
            role: .admin,
            preferredTransport: .p2pDirect
        )
        let garageMacMini = SavedRemoteHost(
            id: "garage-mini",
            hostName: "Garage Mac mini",
            hostID: "garage-mini-host",
            daemonPeerID: "aft1garageminiexample000000000000000000000000000000000000000",
            daemonFingerprint: "2D7E-8A11",
            role: .readOnly,
            preferredTransport: .lanHTTPS,
            lanAddress: "192.168.1.42:8749"
        )
        appState.savedRemoteHosts = [studioPi, garageMacMini]

        let studioPiCaps = DaemonHostCapabilities(
            platform: "Linux",
            hostName: "Studio Pi",
            hostID: "studio-pi-host",
            afterTalkVersion: "1.0.0",
            supportsEtherTalk: true,
            supportsNetBoot: true,
            supportsAirPrint: true,
            supportsFUSE: true,
            supportsFSKit: false,
            supportsMCPTunnel: true,
            supportsP2P: true,
            supportsLANFallback: true
        )

        let themes: [(AppearanceMode, String)] = [(.light, "light"), (.dark, "dark")]
        for (mode, suffix) in themes {
            appState.appearanceOverride = mode
            appState.applyCurrentAppearance()
            await waitFrames(200)

            // 1. Settings -> Remote Management (Local host configuration)
            appState.hostSessionMode = .local
            appState.showMainWindow = false
            appState.showHostSwitcher = false
            appState.remoteFolderBrowser.isOpen = false
            rm.showAddAdminKeyModal = false
            appState.pendingTLSTrustPrompt = nil
            appState.selectedSettingsTab = SettingsPane.remoteManagement.rawValue
            appState.showSettings = true
            SetWindowFocus.now(AfterTalkWindowID.settings)
            await waitFrames(350)
            await snap("remote-management-settings-\(suffix).png", in: outputDir, focusedOnly: true)

            // 1b. Add Admin Key Platinum modal (opened from Settings -> Remote -> Add...)
            rm.inviteLabel = "MacBook Pro"
            rm.inviteRoleIndex = 0
            rm.generatedAdminKey = "aftadmin1qyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgp8v4k9m"
            rm.adminKeyCopied = false
            rm.showAddAdminKeyModal = true
            SetWindowFocus.now(AfterTalkWindowID.addAdminKey)
            await waitFrames(350)
            await snap("add-admin-key-modal-\(suffix).png", in: outputDir, focusedOnly: true)
            rm.showAddAdminKeyModal = false

            // 2. Main Window in Remote-Client Mode ("AfterTalk — Studio Pi" + sunken header bar + Hub card)
            appState.showSettings = false
            appState.attachRemoteSession(
                savedHost: studioPi,
                connectionState: .connected,
                capabilities: studioPiCaps
            )
            appState.mainWindowViewMode = .map
            appState.isMainWindowCompact = false
            appState.showMainWindow = true
            SetWindowFocus.now(AfterTalkWindowID.main)
            await waitFrames(400)
            await snap("remote-client-main-\(suffix).png", in: outputDir, focusedOnly: true)

            // 3. Switch Host dialog (collapsed default single-box 3-line view)
            appState.showMainWindow = false
            appState.hostSwitcherSelectedIndex = 1
            appState.hostSwitcherShowAdvancedLAN = false
            appState.hostSwitcherKeyDraft = ""
            appState.hostSwitcherLANURLDraft = ""
            appState.showHostSwitcher = true
            SetWindowFocus.now(AfterTalkWindowID.hostSwitcher)
            await waitFrames(350)
            await snap("host-switcher-\(suffix).png", in: outputDir, focusedOnly: true)

            // 3b. Switch Host dialog with Direct LAN Connection (Advanced) expanded (URL-only, TOFU)
            appState.hostSwitcherShowAdvancedLAN = true
            appState.hostSwitcherKeyDraft = "aftadmin1qyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgp8v4k9m"
            appState.hostSwitcherLANURLDraft = "wss://192.168.1.50:8749/ws"
            SetWindowFocus.now(AfterTalkWindowID.hostSwitcher)
            await waitFrames(350)
            await snap("host-switcher-advanced-\(suffix).png", in: outputDir, focusedOnly: true)
            appState.hostSwitcherShowAdvancedLAN = false
            appState.hostSwitcherKeyDraft = ""
            appState.hostSwitcherLANURLDraft = ""

            // 3c. Native TOFU Trust Certificate modal
            appState.showHostSwitcher = false
            appState.pendingTLSTrustPrompt = PendingTLSTrustPrompt(
                host: "192.168.1.50",
                port: 8749,
                webSocketURL: "wss://192.168.1.50:8749/ws",
                adminKey: "",
                observedFingerprint: "A7:F2:91:C4:3D:88:10:E9:4B:6C:2A:55:9E:01:7F:D3:54:8E:BF:11:EE:15:95:DF:F4:56:60:A0:AB:FA:F4:94",
                previousPinnedFingerprint: nil
            )
            SetWindowFocus.now(AfterTalkWindowID.trustCertificate)
            await waitFrames(350)
            await snap("trust-certificate-tofu-\(suffix).png", in: outputDir, focusedOnly: true)
            appState.pendingTLSTrustPrompt = nil

            // 4. Choose Folder on Studio Pi remote path browser modal
            appState.showHostSwitcher = false
            appState.remoteFolderBrowser.hostName = "Studio Pi"
            appState.remoteFolderBrowser.currentPath = "/srv/shares"
            appState.remoteFolderBrowser.parentPath = "/srv"
            appState.remoteFolderBrowser.allowedRoots = ["/srv/shares", "/srv/netboot"]
            appState.remoteFolderBrowser.entries = [
                RemoteHostDirectoryEntry(name: "Macintosh Garden", fullPath: "/srv/shares/Macintosh Garden", isDirectory: true, isReadable: true, isWritable: true),
                RemoteHostDirectoryEntry(name: "System 7.5.5 Disks", fullPath: "/srv/shares/System 7.5.5 Disks", isDirectory: true, isReadable: true, isWritable: true),
                RemoteHostDirectoryEntry(name: "Printed PDFs", fullPath: "/srv/shares/Printed PDFs", isDirectory: true, isReadable: true, isWritable: true),
                RemoteHostDirectoryEntry(name: "MacOS922.iso", fullPath: "/srv/shares/MacOS922.iso", isDirectory: false, sizeBytes: 640_000_000, isReadable: true, isWritable: false),
            ]
            appState.remoteFolderBrowser.selectedIndex = 0
            appState.remoteFolderBrowser.isLoading = false
            appState.remoteFolderBrowser.errorMessage = ""
            appState.remoteFolderBrowser.isOpen = true
            SetWindowFocus.now(AfterTalkWindowID.remoteFolderBrowser)
            await waitFrames(350)
            await snap("remote-folder-browser-\(suffix).png", in: outputDir, focusedOnly: true)
        }

        // Clean teardown
        appState.remoteFolderBrowser.isOpen = false
        appState.showHostSwitcher = false
        appState.showSettings = false
        appState.hostSessionMode = .local
        appState.appearanceOverride = initialAppearance
        appState.applyCurrentAppearance()
        await waitFrames(150)
        Application.quit()
    }
}
