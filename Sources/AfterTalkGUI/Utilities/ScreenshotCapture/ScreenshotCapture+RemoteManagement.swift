// ScreenshotCapture+RemoteManagement.swift
// AfterTalkGUI
//
// Automated paired Light & Dark 2x Retina headless offscreen Metal screenshot
// capture sequence for Remote Management & Host Switcher polish:
// - Settings -> Remote Management (Authorized Keys tab & Allowed Folders tab)
// - Add Admin Key modal
// - Main Window in Remote-Client Mode ("AfterTalk — Studio Pi" with shared PlatinumBanner)
// - Switch Host dialog (Saved Hosts list + Add.../Remove/Close/Connect)
// - Connect to Remote Host modal (collapsed & Direct LAN expanded)
// - Trust Certificate TOFU modal (default + View Certificate expanded)
// - Choose Folder on Studio Pi modal (subfolder selected -> Open, no selection -> Choose)

import Foundation
import AfterTalkClient
import AfterTalkDaemon
import SwiftImGui

extension ScreenshotCapture {
    static func runRemoteManagementCaptureSequence(appState: AppState, outputDir: URL) async {
        let initialAppearance = appState.appearanceOverride
        appState.selectScheme(10, persist: false)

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
        rm.selectedSubTab = 0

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

            // 1a. Settings -> Remote Management (Authorized Keys tab)
            appState.hostSessionMode = .local
            appState.showMainWindow = false
            appState.showHostSwitcher = false
            appState.showAddRemoteHostModal = false
            appState.remoteFolderBrowser.isOpen = false
            rm.showAddAdminKeyModal = false
            appState.pendingTLSTrustPrompt = nil
            appState.showTrustCertificateDetails = false
            rm.selectedSubTab = 0
            appState.selectedSettingsTab = SettingsPane.remoteManagement.rawValue
            appState.showSettings = true
            SetWindowFocus.now(AfterTalkWindowID.settings)
            await waitFrames(350)
            await snap("remote-management-settings-\(suffix).png", in: outputDir, focusedOnly: true)

            // 1b. Settings -> Remote Management (Allowed Folders tab)
            rm.selectedSubTab = 1
            SetWindowFocus.now(AfterTalkWindowID.settings)
            await waitFrames(300)
            await snap("remote-management-folders-\(suffix).png", in: outputDir, focusedOnly: true)
            rm.selectedSubTab = 0

            // 1c. Add Admin Key Platinum modal (opened from Settings -> Remote -> Add...)
            rm.inviteLabel = "MacBook Pro"
            rm.inviteRoleIndex = 0
            rm.generatedAdminKey = "aftadmin1qyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgp8v4k9m"
            rm.adminKeyCopied = false
            rm.showAddAdminKeyModal = true
            SetWindowFocus.now(AfterTalkWindowID.addAdminKey)
            await waitFrames(350)
            await snap("add-admin-key-modal-\(suffix).png", in: outputDir, focusedOnly: true)
            rm.showAddAdminKeyModal = false

            // 2. Main Window in Remote-Client Mode ("AfterTalk — Studio Pi" + PlatinumBanner + Hub card)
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

            // 3a. Switch Host dialog (clean Saved Hosts list + Add.../Remove/Close/Connect)
            appState.showMainWindow = false
            appState.hostSwitcherSelectedIndex = 1
            appState.hostSwitcherShowAdvancedLAN = false
            appState.hostSwitcherKeyDraft = ""
            appState.hostSwitcherLANURLDraft = ""
            appState.showAddRemoteHostModal = false
            appState.showHostSwitcher = true
            SetWindowFocus.now(AfterTalkWindowID.hostSwitcher)
            await waitFrames(350)
            await snap("host-switcher-\(suffix).png", in: outputDir, focusedOnly: true)

            // 3b. Connect to Remote Host modal (opened from Switch Host -> Add..., collapsed)
            appState.showHostSwitcher = false
            appState.hostSwitcherShowAdvancedLAN = false
            appState.hostSwitcherKeyDraft = ""
            appState.hostSwitcherLANURLDraft = ""
            appState.showAddRemoteHostModal = true
            SetWindowFocus.now(AfterTalkWindowID.addRemoteHost)
            await waitFrames(350)
            await snap("host-switcher-add-\(suffix).png", in: outputDir, focusedOnly: true)

            // 3c. Connect to Remote Host modal with Direct LAN Connection (Advanced) expanded
            appState.hostSwitcherShowAdvancedLAN = true
            appState.hostSwitcherKeyDraft = "aftadmin1qyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgp8v4k9m"
            appState.hostSwitcherLANURLDraft = "wss://192.168.1.50:8749/ws"
            SetWindowFocus.now(AfterTalkWindowID.addRemoteHost)
            await waitFrames(350)
            await snap("host-switcher-advanced-\(suffix).png", in: outputDir, focusedOnly: true)
            appState.showAddRemoteHostModal = false
            appState.hostSwitcherShowAdvancedLAN = false
            appState.hostSwitcherKeyDraft = ""
            appState.hostSwitcherLANURLDraft = ""

            // 3d. Native TOFU Trust Certificate modal (default collapsed state)
            appState.pendingTLSTrustPrompt = PendingTLSTrustPrompt(
                host: "192.168.1.50",
                port: 8749,
                webSocketURL: "wss://192.168.1.50:8749/ws",
                adminKey: "",
                observedFingerprint: "A7:F2:91:C4:3D:88:10:E9:4B:6C:2A:55:9E:01:7F:D3:54:8E:BF:11:EE:15:95:DF:F4:56:60:A0:AB:FA:F4:94",
                previousPinnedFingerprint: nil,
                subjectCommonName: "Studio Pi",
                issuerCommonName: "Studio Pi",
                publicKeyAlgorithm: "ECDSA P-256",
                validFrom: "Dec 30, 2026",
                validUntil: "Dec 29, 2031",
                serialNumber: "4B:18:E2:09:7C:3A:D1:55",
                isSelfSigned: true
            )
            appState.showTrustCertificateDetails = false
            SetWindowFocus.now(AfterTalkWindowID.trustCertificate)
            await waitFrames(350)
            await snap("trust-certificate-tofu-\(suffix).png", in: outputDir, focusedOnly: true)

            // 3e. Native TOFU Trust Certificate modal (View Certificate details expanded)
            appState.showTrustCertificateDetails = true
            SetWindowFocus.now(AfterTalkWindowID.trustCertificate)
            await waitFrames(350)
            await snap("trust-certificate-details-\(suffix).png", in: outputDir, focusedOnly: true)
            appState.showTrustCertificateDetails = false
            appState.pendingTLSTrustPrompt = nil

            // 4a. Choose Folder on Studio Pi (subfolder selected -> Choose "shares" | Cancel | Open)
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

            // 4b. Choose Folder on Studio Pi (no selection -> Cancel | Choose)
            appState.remoteFolderBrowser.selectedIndex = -1
            SetWindowFocus.now(AfterTalkWindowID.remoteFolderBrowser)
            await waitFrames(300)
            await snap("remote-folder-browser-choose-\(suffix).png", in: outputDir, focusedOnly: true)
            appState.remoteFolderBrowser.isOpen = false
        }

        // Clean teardown
        appState.remoteFolderBrowser.isOpen = false
        appState.showAddRemoteHostModal = false
        appState.showHostSwitcher = false
        appState.showSettings = false
        appState.hostSessionMode = .local
        appState.appearanceOverride = initialAppearance
        appState.applyCurrentAppearance()
        await waitFrames(150)
        Application.quit()
    }
}
