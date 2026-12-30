// AppState+RemoteHost.swift
// AfterTalkGUI
//
// Runtime `HostSessionMode` switching (`.local` vs `.remote`), saved remote
// hosts persistence, window titlebar host suffixing (`AfterTalk — Studio Pi`),
// Host Switcher modal actions, and remote folder browsing (`Choose Folder on <Host>`).

import Foundation
import SwiftImGui
import AfterTalkDaemon
import AppleTalkP2P

extension AppState {

    /// Formats a Classic Mac window title with the active remote host suffix
    /// when attached to a remote daemon (e.g., `"AfterTalk — Studio Pi"`,
    /// `"Settings — Studio Pi"`), and leaves it unchanged in local mode.
    ///
    /// Always preserves the stable `###windowID` suffix so ImGui never resets
    /// window geometry when switching between local and remote hosts.
    func windowTitle(_ baseTitle: String, windowID: String) -> String {
        switch hostSessionMode {
        case .local:
            return "\(baseTitle)\(windowID)"
        case .remote(let session):
            return "\(baseTitle) \u{2014} \(session.hostName)\(windowID)"
        }
    }

    /// Runtime capability matrix for the active host (either local machine or connected remote daemon).
    var activeHostCapabilities: DaemonHostCapabilities {
        switch hostSessionMode {
        case .local:
            return DaemonHostCapabilities.currentHost(
                hostName: PlatformBridge.localSystemDisplayName(),
                hostID: "local",
                allowMCPTunnel: true,
                allowP2P: true,
                lanFallbackEnabled: remoteManagementService.lanFallbackEnabled
            )
        case .remote(let session):
            return session.capabilities
        }
    }

    /// Runtime capability gates enabling NetBoot, MCP, AirPrint, and FUSE UIs
    /// dynamically in Browser Admin (`AfterTalkGUI.wasm`) when connected to a
    /// remote daemon host that supports them.
    var canShowNetBootUI: Bool { activeHostCapabilities.supportsNetBoot }
    var canShowMCPUI: Bool { activeHostCapabilities.supportsMCPTunnel }
    var canShowFUSEUI: Bool { activeHostCapabilities.supportsFUSE }
    var canShowFSKitUI: Bool { activeHostCapabilities.supportsFSKit }
    var canShowAirPrintUI: Bool { activeHostCapabilities.supportsAirPrint }

    /// Opens `Settings -> Remote Management`.
    func openRemoteManagementSettingsWindow() {
        selectedSettingsTab = SettingsPane.remoteManagement.rawValue
        showSettings = true
        SetWindowFocus.now(AfterTalkWindowID.settings)
    }

    /// Opens the Classic Mac OS 9 Platinum `Switch Host...` dialog.
    func openHostSwitcherDialog() {
        hostSwitcherError = ""
        hostSwitcherShowAdvancedLAN = false
        showAddRemoteHostModal = false
        showHostSwitcher = true
        SetWindowFocus.now(AfterTalkWindowID.hostSwitcher)
    }

    /// Opens the Classic Mac OS 9 Platinum `Connect to Remote Host` pairing modal.
    func openAddRemoteHostDialog() {
        hostSwitcherError = ""
        hostSwitcherShowAdvancedLAN = false
        showAddRemoteHostModal = true
        SetWindowFocus.now(AfterTalkWindowID.addRemoteHost)
    }

    /// Switches back to controlling `This Mac (Local)` cleanly.
    func disconnectRemoteHost() {
        #if !os(WASI)
        let activeClient = activeRemoteAdminClient
        activeRemoteAdminClient = nil
        if let activeClient {
            Task { await activeClient.close() }
        }
        #endif
        hostSessionMode = .local
        remoteFolderBrowser.isOpen = false
        #if os(WASI)
        WASIAssetRegistry.notifyAdminDisconnect()
        if WASIAssetRegistry.isRemoteAdminMode {
            showMainWindow = false
            showHostSwitcher = true
            SetWindowFocus.now(AfterTalkWindowID.hostSwitcher)
        }
        #endif
    }

    /// Handles an incoming `aftertalk://admin/...` deep-link invite URL (from macOS
    /// LaunchServices or browser `#key=...` hash navigation), pre-filling the 3-line
    /// pairing box and bringing the pairing UI to the front.
    @discardableResult
    func handleIncomingURL(_ url: URL) -> Bool {
        let raw = url.absoluteString
        let lower = raw.lowercased()
        guard lower.hasPrefix("aftertalk://admin/") else { return false }
        hostSwitcherKeyDraft = raw
        hostSwitcherError = ""
        if showSetupWizard {
            setupWizard.setupMode = .remote
            setupWizard.currentStep = .remoteHost
            SetWindowFocus.now(AfterTalkWindowID.setupWizard)
        } else if PlatformBridge.isBrowserHosted && !showMainWindow {
            showHostSwitcher = true
            SetWindowFocus.now(AfterTalkWindowID.hostSwitcher)
        } else {
            showAddRemoteHostModal = true
            SetWindowFocus.now(AfterTalkWindowID.addRemoteHost)
        }
        return true
    }

    /// Connects (or pairs) to a remote daemon using a single-use `aftadmin1...`
    /// or `aftertalk://admin/...` pairing key. Returns `true` if connected.
    @discardableResult
    func connectWithAdminKey(_ rawKey: String, customLabel: String = "") -> Bool {
        // Strip internal whitespace/newlines from pasted multi-line wrapped keys
        let trimmed = rawKey.filter { !$0.isWhitespace && !$0.isNewline }
        guard !trimmed.isEmpty else {
            hostSwitcherError = "Paste an admin key to connect."
            return false
        }
        do {
            let parsed = try AdminPairingKey.parse(trimmed)
            #if os(WASI)
            if WASIAssetRegistry.requestAdminConnectP2P(adminKey: trimmed, daemonPeerID: "") {
                hostSwitcherError = ""
                return true
            }
            #endif
            let displayName = !customLabel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? customLabel.trimmingCharacters(in: .whitespacesAndNewlines)
                : (parsed.hostNameHint ?? "Remote Host")
            let peerCode = Bech32.encode(hrp: "aft", data: parsed.daemonPublicKeyBytes)
            let fp = String(parsed.daemonPeerID.prefix(8)).uppercased()
            let saved = SavedRemoteHost(
                hostName: displayName,
                hostID: parsed.daemonPeerID,
                daemonPeerID: peerCode,
                daemonFingerprint: fp,
                role: .admin,
                preferredTransport: .p2pDirect
            )
            upsertSavedRemoteHost(saved)
            attachRemoteSession(
                savedHost: saved,
                connectionState: .connected,
                capabilities: DaemonHostCapabilities(
                    platform: "Linux",
                    hostName: displayName,
                    hostID: parsed.daemonPeerID,
                    afterTalkVersion: "1.0.0",
                    supportsEtherTalk: true,
                    supportsNetBoot: true,
                    supportsAirPrint: true,
                    supportsFUSE: true,
                    supportsFSKit: false,
                    supportsMCPTunnel: true,
                    supportsP2P: true,
                    supportsLANFallback: false
                )
            )
            hostSwitcherKeyDraft = ""
            hostSwitcherError = ""
            showHostSwitcher = false
            showAddRemoteHostModal = false
            showMainWindow = true
            SetWindowFocus.now(AfterTalkWindowID.main)
            return true
        } catch {
            hostSwitcherError = error.localizedDescription
            return false
        }
    }

    /// Connects directly to a local LAN daemon over `ws://` / `wss://` (Advanced).
    ///
    /// For `wss://` endpoints, uses Trust-On-First-Use (TOFU) certificate pinning:
    /// previously trusted hosts reuse their saved `pinnedTLSFingerprint`, and if
    /// an unknown or changed certificate is observed, surfaces `TrustCertificateDialog`.
    @discardableResult
    func connectViaDirectLAN(
        urlString: String,
        adminKey: String = "",
        pinnedFingerprint: String? = nil,
        onConnected: (() -> Void)? = nil
    ) -> Bool {
        let trimmedURL = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedURL.isEmpty else {
            hostSwitcherError = "Enter a WebSocket URL (for example, wss://192.168.1.50:8749/ws)."
            return false
        }
        guard let url = URL(string: trimmedURL),
              let scheme = url.scheme?.lowercased(),
              (scheme == "ws" || scheme == "wss"),
              let host = url.host, !host.isEmpty else {
            hostSwitcherError = "Enter a valid ws:// or wss:// URL."
            return false
        }
        let port = url.port ?? (scheme == "wss" ? 443 : 80)
        let cleanedKey = adminKey.filter { !$0.isWhitespace && !$0.isNewline }
        var displayHost = host
        var peerCode = ""
        if !cleanedKey.isEmpty {
            do {
                let parsed = try AdminPairingKey.parse(cleanedKey)
                if let hint = parsed.hostNameHint, !hint.isEmpty {
                    displayHost = hint
                }
                peerCode = Bech32.encode(hrp: "aft", data: parsed.daemonPublicKeyBytes)
            } catch {
                hostSwitcherError = error.localizedDescription
                return false
            }
        }
        let lanAddr = "\(host):\(port)"
        let savedPin = savedRemoteHosts.first(where: { $0.lanAddress == lanAddr })?.pinnedTLSFingerprint
        #if !os(WASI)
        // Native Trust-On-First-Use (TOFU) for `wss://`: probe the server's leaf certificate
        // SHA-256 fingerprint before attaching whenever the user hasn't just confirmed this cert.
        if scheme == "wss" && pinnedFingerprint == nil {
            hostSwitcherError = ""
            Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    let certInfo = try await LANWebSocketClientConnector.probeServerCertificateInfo(
                        webSocketURL: trimmedURL
                    )
                    let observedFP = certInfo.sha256Fingerprint
                    if let savedPin, !savedPin.isEmpty {
                        if SelfSignedTLSIdentity.normalizeFingerprint(savedPin) == SelfSignedTLSIdentity.normalizeFingerprint(observedFP) {
                            _ = self.connectViaDirectLAN(
                                urlString: trimmedURL,
                                adminKey: cleanedKey,
                                pinnedFingerprint: observedFP,
                                onConnected: onConnected
                            )
                        } else {
                            self.presentTLSTrustPrompt(
                                host: host,
                                port: port,
                                webSocketURL: trimmedURL,
                                adminKey: cleanedKey,
                                observedFingerprint: observedFP,
                                previousPinnedFingerprint: savedPin,
                                certInfo: certInfo,
                                onConnected: onConnected
                            )
                        }
                    } else {
                        self.presentTLSTrustPrompt(
                            host: host,
                            port: port,
                            webSocketURL: trimmedURL,
                            adminKey: cleanedKey,
                            observedFingerprint: observedFP,
                            previousPinnedFingerprint: nil,
                            certInfo: certInfo,
                            onConnected: onConnected
                        )
                    }
                } catch {
                    self.hostSwitcherError = "Could not verify certificate for \(host):\(port): \(error.localizedDescription)"
                }
            }
            return false
        }
        #endif
        let existingPin = pinnedFingerprint ?? savedPin
        #if os(WASI)
        // Delegate live ws:// / wss:// CBOR pairing & mutual Ed25519 RPC to the
        // browser admin host shim (`admin-boot.js`), which calls back
        // `wasi_gui_admin_apply_live_session` or `wasi_gui_admin_set_error`.
        if WASIAssetRegistry.requestAdminConnectLAN(
            url: trimmedURL,
            tlsFingerprint: existingPin ?? "",
            adminKey: cleanedKey
        ) {
            hostSwitcherError = ""
            return true
        }
        #endif
        let saved = SavedRemoteHost(
            hostName: displayHost,
            hostID: "lan-\(host)-\(port)",
            daemonPeerID: peerCode,
            daemonFingerprint: existingPin.map { String($0.prefix(11)).uppercased() } ?? "LAN",
            role: .admin,
            preferredTransport: .lanHTTPS,
            lanAddress: lanAddr,
            pinnedTLSFingerprint: existingPin
        )
        upsertSavedRemoteHost(saved)
        attachRemoteSession(
            savedHost: saved,
            connectionState: .connected,
            capabilities: DaemonHostCapabilities(
                platform: "Linux",
                hostName: displayHost,
                hostID: saved.hostID,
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
        )
        hostSwitcherKeyDraft = ""
        hostSwitcherLANURLDraft = ""
        hostSwitcherError = ""
        showHostSwitcher = false
        showAddRemoteHostModal = false
        showMainWindow = true
        SetWindowFocus.now(AfterTalkWindowID.main)
        onConnected?()
        return true
    }

    /// Presents the Classic Mac Platinum `Trust Certificate` TOFU confirmation modal
    /// when a direct LAN `wss://` endpoint presents an untrusted or changed certificate.
    func presentTLSTrustPrompt(
        host: String,
        port: Int,
        webSocketURL: String,
        adminKey: String,
        observedFingerprint: String,
        previousPinnedFingerprint: String?,
        subjectCommonName: String? = nil,
        issuerCommonName: String? = nil,
        publicKeyAlgorithm: String? = nil,
        validFrom: String? = nil,
        validUntil: String? = nil,
        serialNumber: String? = nil,
        isSelfSigned: Bool = true,
        onConnected: (() -> Void)? = nil
    ) {
        pendingTLSTrustOnConnected = onConnected
        showTrustCertificateDetails = false
        pendingTLSTrustPrompt = PendingTLSTrustPrompt(
            host: host,
            port: port,
            webSocketURL: webSocketURL,
            adminKey: adminKey,
            observedFingerprint: observedFingerprint,
            previousPinnedFingerprint: previousPinnedFingerprint,
            subjectCommonName: subjectCommonName,
            issuerCommonName: issuerCommonName,
            publicKeyAlgorithm: publicKeyAlgorithm,
            validFrom: validFrom,
            validUntil: validUntil,
            serialNumber: serialNumber,
            isSelfSigned: isSelfSigned
        )
        SetWindowFocus.now(AfterTalkWindowID.trustCertificate)
    }

    #if !os(WASI)
    /// Convenience overload populating `PendingTLSTrustPrompt` directly from a parsed `TLSCertificateSummary`.
    func presentTLSTrustPrompt(
        host: String,
        port: Int,
        webSocketURL: String,
        adminKey: String,
        observedFingerprint: String,
        previousPinnedFingerprint: String?,
        certInfo: TLSCertificateSummary,
        onConnected: (() -> Void)? = nil
    ) {
        presentTLSTrustPrompt(
            host: host,
            port: port,
            webSocketURL: webSocketURL,
            adminKey: adminKey,
            observedFingerprint: observedFingerprint,
            previousPinnedFingerprint: previousPinnedFingerprint,
            subjectCommonName: certInfo.subjectCommonName,
            issuerCommonName: certInfo.issuerCommonName,
            publicKeyAlgorithm: certInfo.publicKeyAlgorithm,
            validFrom: certInfo.validFrom,
            validUntil: certInfo.validUntil,
            serialNumber: certInfo.serialNumber,
            isSelfSigned: certInfo.isSelfSigned,
            onConnected: onConnected
        )
    }
    #endif

    /// Saves the observed SHA-256 TLS certificate fingerprint for the host (TOFU)
    /// and completes the direct LAN connection.
    func acceptPendingTLSTrustPrompt() {
        guard let prompt = pendingTLSTrustPrompt else { return }
        let completion = pendingTLSTrustOnConnected
        showTrustCertificateDetails = false
        pendingTLSTrustPrompt = nil
        pendingTLSTrustOnConnected = nil
        _ = connectViaDirectLAN(
            urlString: prompt.webSocketURL,
            adminKey: prompt.adminKey,
            pinnedFingerprint: prompt.observedFingerprint,
            onConnected: completion
        )
    }

    /// Dismisses the `Trust Certificate` TOFU modal without trusting the certificate.
    func cancelPendingTLSTrustPrompt() {
        showTrustCertificateDetails = false
        pendingTLSTrustPrompt = nil
        pendingTLSTrustOnConnected = nil
    }

    /// Connects to a previously saved remote daemon host via mutual Ed25519 authentication.
    func connectSavedRemoteHost(_ host: SavedRemoteHost) {
        #if os(WASI)
        if !host.daemonPeerID.isEmpty,
           WASIAssetRegistry.requestAdminConnectP2P(adminKey: "", daemonPeerID: host.daemonPeerID) {
            hostSwitcherError = ""
            return
        }
        #endif
        var updated = host
        updated.lastConnectedAt = Date()
        upsertSavedRemoteHost(updated)
        attachRemoteSession(
            savedHost: updated,
            connectionState: .connected,
            capabilities: DaemonHostCapabilities(
                platform: "Linux",
                hostName: updated.hostName,
                hostID: updated.hostID.isEmpty ? updated.daemonPeerID : updated.hostID,
                afterTalkVersion: "1.0.0",
                supportsEtherTalk: true,
                supportsNetBoot: true,
                supportsAirPrint: true,
                supportsFUSE: true,
                supportsFSKit: false,
                supportsMCPTunnel: true,
                supportsP2P: true,
                supportsLANFallback: updated.preferredTransport == .lanHTTPS
            )
        )
        hostSwitcherError = ""
        showHostSwitcher = false
    }

    /// Activates a remote daemon session in `AppState` (also used by live RPC connectors and QA capture).
    func attachRemoteSession(
        savedHost: SavedRemoteHost,
        connectionState: RemoteHostConnectionState,
        capabilities: DaemonHostCapabilities,
        remoteServices: [DaemonServiceSummary] = []
    ) {
        hostSessionMode = .remote(
            RemoteHostSession(
                savedHostID: savedHost.id,
                hostName: savedHost.hostName,
                hostID: savedHost.hostID,
                daemonPeerID: savedHost.daemonPeerID,
                role: savedHost.role,
                transportKind: savedHost.preferredTransport,
                lanEndpoint: savedHost.lanAddress,
                connectionState: connectionState,
                capabilities: capabilities,
                remoteServices: remoteServices
            )
        )
    }

    /// Opens the Platinum `Choose Folder on <Host>` modal to browse folders on the remote daemon host.
    func openRemoteFolderBrowser(
        initialPath: String? = nil,
        onChoose: @escaping (String) -> Void
    ) {
        guard let session = hostSessionMode.remoteSession else { return }
        remoteFolderBrowser.hostName = session.hostName
        remoteFolderBrowser.onChoose = onChoose
        remoteFolderBrowser.errorMessage = ""
        remoteFolderBrowser.selectedIndex = -1
        remoteFolderBrowser.isOpen = true
        SetWindowFocus.now(AfterTalkWindowID.remoteFolderBrowser)
        refreshRemoteFolderListing(path: initialPath)
    }

    /// Loads a remote host directory listing from the active `RemoteAdminClient` (or falls back gracefully when offline/seeded).
    func refreshRemoteFolderListing(path: String?) {
        #if !os(WASI)
        if let client = activeRemoteAdminClient {
            remoteFolderBrowser.isLoading = true
            remoteFolderBrowser.errorMessage = ""
            Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    let resp = try await client.call(.browseHostPath(path: path))
                    switch resp {
                    case .hostDirectory(let listing):
                        self.remoteFolderBrowser.currentPath = listing.path
                        self.remoteFolderBrowser.parentPath = listing.parentPath
                        self.remoteFolderBrowser.allowedRoots = listing.allowedRoots
                        self.remoteFolderBrowser.entries = listing.entries
                        self.remoteFolderBrowser.selectedIndex = -1
                        self.remoteFolderBrowser.isLoading = false
                    case .error(_, let msg):
                        self.remoteFolderBrowser.errorMessage = msg
                        self.remoteFolderBrowser.isLoading = false
                    default:
                        self.remoteFolderBrowser.errorMessage = "Unexpected response from remote host."
                        self.remoteFolderBrowser.isLoading = false
                    }
                } catch {
                    self.remoteFolderBrowser.errorMessage = error.localizedDescription
                    self.remoteFolderBrowser.isLoading = false
                }
            }
            return
        }
        #else
        if WASIAssetRegistry.requestAdminBrowsePath(path: path) {
            remoteFolderBrowser.isLoading = true
            remoteFolderBrowser.errorMessage = ""
            return
        }
        #endif
        if let path, !path.isEmpty {
            remoteFolderBrowser.currentPath = path
        }
    }

    // MARK: - Saved Remote Hosts Persistence

    private static var savedRemoteHostsURL: URL {
        #if os(macOS)
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return appSupport.appendingPathComponent("AfterTalkGUI/remote_hosts.json")
        #else
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/aftertalk/remote_hosts.json")
        #endif
    }

    func loadSavedRemoteHosts() {
        #if !os(WASI)
        guard let data = try? Data(contentsOf: Self.savedRemoteHostsURL) else { return }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        if let decoded = try? dec.decode([SavedRemoteHost].self, from: data) {
            savedRemoteHosts = decoded
        }
        #endif
    }

    func persistSavedRemoteHosts() {
        #if !os(WASI)
        let url = Self.savedRemoteHostsURL
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        if let data = try? enc.encode(savedRemoteHosts) {
            try? data.write(to: url, options: .atomic)
        }
        #endif
    }

    func upsertSavedRemoteHost(_ host: SavedRemoteHost) {
        if let idx = savedRemoteHosts.firstIndex(where: { existing in
            if !host.daemonPeerID.isEmpty && !existing.daemonPeerID.isEmpty {
                return existing.daemonPeerID.caseInsensitiveCompare(host.daemonPeerID) == .orderedSame
            }
            if let lan = host.lanAddress, !lan.isEmpty, existing.lanAddress == lan {
                return true
            }
            return existing.id == host.id
        }) {
            var merged = host
            if merged.pinnedTLSFingerprint == nil {
                merged.pinnedTLSFingerprint = savedRemoteHosts[idx].pinnedTLSFingerprint
            }
            savedRemoteHosts[idx] = merged
        } else {
            savedRemoteHosts.insert(host, at: 0)
        }
        persistSavedRemoteHosts()
    }

    func removeSavedRemoteHost(id: String) {
        savedRemoteHosts.removeAll { $0.id == id }
        if case .remote(let session) = hostSessionMode, session.savedHostID == id {
            disconnectRemoteHost()
        }
        persistSavedRemoteHosts()
    }
}
