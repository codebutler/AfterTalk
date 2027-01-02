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
        let initialAppearance = appState.appearance.modeOverride
        appState.appearance.selectScheme(10, persist: false)

        // Seed deterministic host-side Remote Management state (no personal info)
        let rm = appState.remoteManagementService
        seedRemoteManagement(rm)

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
        appState.remoteHost.savedHosts = [studioPi, garageMacMini]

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
            appState.appearance.modeOverride = mode
            appState.appearance.applyMode()
            await waitFrames(200)

            await captureRemoteManagementSettings(suffix: suffix, appState: appState, outputDir: outputDir)

            // 2. Main window with the services of a remote host ("AfterTalk — Studio Pi")
            appState.showSettings = false
            appState.remoteHost.attachSession(
                savedHost: studioPi,
                connectionState: .connected,
                capabilities: studioPiCaps,
                remoteServices: [
                    DaemonServiceSummary(id: "files", kind: .afpServer, state: .running, details: ["server_name": .string("Studio Pi")]),
                    DaemonServiceSummary(id: "netboot", kind: .netboot, state: .stopped),
                    DaemonServiceSummary(id: "printing", kind: .printServer, state: .failed, lastError: "Port 515 is already in use."),
                    DaemonServiceSummary(id: "proxy", kind: .retroProxy, state: .running),
                    DaemonServiceSummary(id: "time", kind: .timeServer, state: .running),
                ]
            )
            appState.remoteHost.selectedServiceID = "files"
            appState.mainWindowViewMode = .map
            appState.isMainWindowCompact = false
            appState.showMainWindow = true
            SetWindowFocus.now(AfterTalkWindowID.main)
            await waitFrames(400)
            await snap("remote-client-main-\(suffix).png", in: outputDir, focusedOnly: true)
            appState.remoteHost.connectionLost()
            appState.remoteHost.connectionFailed("The keys of the remote host are not on the relays. Check that it is running, is up to date, and uses the same relays.")
            await waitFrames(150)
            await snap("remote-client-lost-\(suffix).png", in: outputDir, focusedOnly: true)

            await captureHostDialogs(suffix: suffix, appState: appState, outputDir: outputDir)

            await captureTrustCertificate(suffix: suffix, appState: appState, outputDir: outputDir)

            await captureRemoteFolderBrowser(suffix: suffix, appState: appState, outputDir: outputDir)
        }

        // Clean teardown
        appState.remoteHost.folderBrowser.isOpen = false
        appState.remoteHost.showAddHost = false
        appState.remoteHost.showSwitcher = false
        appState.showSettings = false
        appState.remoteHost.sessionMode = .local
        appState.appearance.modeOverride = initialAppearance
        appState.appearance.applyMode()
        await waitFrames(150)
        Application.quit()
    }

    /// A host that two admins may manage.
    private static func seedRemoteManagement(_ rm: RemoteManagementService) {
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
    }

    /// The Remote Management settings and Add Admin Key.
    private static func captureRemoteManagementSettings(suffix: String, appState: AppState, outputDir: URL) async {
        let rm = appState.remoteManagementService
        // 1a. Settings -> Remote Management (Authorized Keys tab)
        appState.remoteHost.sessionMode = .local
        appState.showMainWindow = false
        appState.remoteHost.showSwitcher = false
        appState.remoteHost.showAddHost = false
        appState.remoteHost.folderBrowser.isOpen = false
        rm.showAddAdminKeyModal = false
        appState.remoteHost.trustPrompt = nil
        appState.remoteHost.showTrustDetails = false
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
    }

    /// Switch Host and Connect to Remote Host.
    private static func captureHostDialogs(suffix: String, appState: AppState, outputDir: URL) async {
        // 3a. Switch Host dialog (clean Saved Hosts list + Add.../Remove/Close/Connect)
        appState.showMainWindow = false
        appState.remoteHost.selectedIndex = 1
        appState.remoteHost.showAdvancedLAN = false
        appState.remoteHost.keyDraft = ""
        appState.remoteHost.lanURLDraft = ""
        appState.remoteHost.showAddHost = false
        appState.remoteHost.showSwitcher = true
        SetWindowFocus.now(AfterTalkWindowID.hostSwitcher)
        await waitFrames(350)
        await snap("host-switcher-\(suffix).png", in: outputDir, focusedOnly: true)

        // 3b. Connect to Remote Host modal (opened from Switch Host -> Add..., collapsed)
        appState.remoteHost.showSwitcher = false
        appState.remoteHost.showAdvancedLAN = false
        appState.remoteHost.keyDraft = ""
        appState.remoteHost.lanURLDraft = ""
        appState.remoteHost.showAddHost = true
        SetWindowFocus.now(AfterTalkWindowID.addRemoteHost)
        await waitFrames(350)
        await snap("host-switcher-add-\(suffix).png", in: outputDir, focusedOnly: true)

        // 3c. Connect to Remote Host modal with Direct LAN Connection (Advanced) expanded
        appState.remoteHost.showAdvancedLAN = true
        appState.remoteHost.keyDraft = "aftadmin1qyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgp8v4k9m"
        appState.remoteHost.lanURLDraft = "wss://192.168.1.50:8749/ws"
        SetWindowFocus.now(AfterTalkWindowID.addRemoteHost)
        await waitFrames(350)
        await snap("host-switcher-advanced-\(suffix).png", in: outputDir, focusedOnly: true)
        appState.remoteHost.keyDraft = ""
        appState.remoteHost.lanURLDraft = "wss://studio.example:8749/ws"
        appState.remoteHost.pairingStatus = "Key accepted by studio.example:8749. Controls still apply to this computer."
        await waitFrames(350)
        await snap("host-paired-\(suffix).png", in: outputDir, focusedOnly: true)
        appState.remoteHost.pairingStatus = ""
        appState.remoteHost.showAddHost = false
        appState.remoteHost.showAdvancedLAN = false
        appState.remoteHost.keyDraft = ""
        appState.remoteHost.lanURLDraft = ""
    }

    /// The question whether to trust a certificate, closed and with its details.
    private static func captureTrustCertificate(suffix: String, appState: AppState, outputDir: URL) async {
        // 3d. Native TOFU Trust Certificate modal (default collapsed state)
        appState.remoteHost.trustPrompt = PendingTLSTrustPrompt(
            host: "192.168.1.50",
            port: 8749,
            webSocketURL: "wss://192.168.1.50:8749/ws",
            adminKey: "",
            observedFingerprint: "A7:F2:91:C4:3D:88:10:E9:4B:6C:2A:55:9E:01:7F:D3:54:8E:BF:11:EE:15:95:DF:F4:56:60:A0:AB:FA:F4:94",
            previousPinnedFingerprint: nil,
            subjectCommonName: "Studio Pi",
            issuerCommonName: "Studio Pi",
            publicKeyAlgorithm: "ECDSA P-384",
            validFrom: "Dec 30, 2026",
            validUntil: "Dec 29, 2031",
            serialNumber: "4B:18:E2:09:7C:3A:D1:55",
            isSelfSigned: true
        )
        appState.remoteHost.showTrustDetails = false
        SetWindowFocus.now(AfterTalkWindowID.trustCertificate)
        await waitFrames(350)
        await snap("trust-certificate-tofu-\(suffix).png", in: outputDir, focusedOnly: true)

        // 3e. Native TOFU Trust Certificate modal (View Certificate details expanded)
        appState.remoteHost.showTrustDetails = true
        SetWindowFocus.now(AfterTalkWindowID.trustCertificate)
        await waitFrames(350)
        await snap("trust-certificate-details-\(suffix).png", in: outputDir, focusedOnly: true)
        appState.remoteHost.showTrustDetails = false
        appState.remoteHost.trustPrompt = nil
    }

    /// Choosing a folder on the remote host.
    private static func captureRemoteFolderBrowser(suffix: String, appState: AppState, outputDir: URL) async {
        // 4a. Choose Folder on Studio Pi (subfolder selected -> Choose "shares" | Cancel | Open)
        appState.remoteHost.folderBrowser.hostName = "Studio Pi"
        appState.remoteHost.folderBrowser.currentPath = "/srv/shares"
        appState.remoteHost.folderBrowser.parentPath = "/srv"
        appState.remoteHost.folderBrowser.allowedRoots = ["/srv/shares", "/srv/netboot"]
        appState.remoteHost.folderBrowser.entries = [
            RemoteHostDirectoryEntry(name: "Macintosh Garden", fullPath: "/srv/shares/Macintosh Garden", isDirectory: true, isReadable: true, isWritable: true),
            RemoteHostDirectoryEntry(name: "System 7.5.5 Disks", fullPath: "/srv/shares/System 7.5.5 Disks", isDirectory: true, isReadable: true, isWritable: true),
            RemoteHostDirectoryEntry(name: "Printed PDFs", fullPath: "/srv/shares/Printed PDFs", isDirectory: true, isReadable: true, isWritable: true),
            RemoteHostDirectoryEntry(name: "MacOS922.iso", fullPath: "/srv/shares/MacOS922.iso", isDirectory: false, sizeBytes: 640_000_000, isReadable: true, isWritable: false),
        ]
        appState.remoteHost.folderBrowser.selectedIndex = 0
        appState.remoteHost.folderBrowser.isLoading = false
        appState.remoteHost.folderBrowser.errorMessage = ""
        appState.remoteHost.folderBrowser.isOpen = true
        SetWindowFocus.now(AfterTalkWindowID.remoteFolderBrowser)
        await waitFrames(350)
        await snap("remote-folder-browser-\(suffix).png", in: outputDir, focusedOnly: true)

        // 4b. Choose Folder on Studio Pi (no selection -> Cancel | Choose)
        appState.remoteHost.folderBrowser.selectedIndex = -1
        SetWindowFocus.now(AfterTalkWindowID.remoteFolderBrowser)
        await waitFrames(300)
        await snap("remote-folder-browser-choose-\(suffix).png", in: outputDir, focusedOnly: true)
        appState.remoteHost.folderBrowser.isOpen = false
    }
}
