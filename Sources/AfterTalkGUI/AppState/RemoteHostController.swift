// RemoteHostController.swift
// AfterTalkGUI
//
// Switching between this computer and a remote AfterTalk daemon: the Switch Host and pairing
// windows, certificate trust, saved hosts, and choosing folders on the remote host.

import Foundation
import SwiftImGui
import AfterTalkDaemon
import AppleTalkP2P

/// The host whose services the app shows, and the windows used to change it.
@MainActor
final class RemoteHostController {
    var sessionMode: HostSessionMode = .local
    var savedHosts: [SavedRemoteHost] = []
    @State var showSwitcher: Bool = false
    @State var showAddHost: Bool = false
    @State var selectedIndex: Int32 = 0
    @State var keyDraft: String = ""
    @State var showAdvancedLAN: Bool = false
    @State var lanURLDraft: String = ""
    @State var errorMessage: String = ""
    var trustPrompt: PendingTLSTrustPrompt? = nil
    @State var showTrustDetails: Bool = false
    private var onTrustedHostConnected: (() -> Void)? = nil
    let folderBrowser = RemoteFolderBrowserState()
    #if !os(WASI)
    var adminClient: RemoteAdminClient? = nil
    #endif
    /// Called when the browser admin page loses its host, before it shows the host list again.
    var onAdminPageDisconnected: () -> Void = {}
    private let management: RemoteManagementService
    private let savedHostsURL: URL

    init(management: RemoteManagementService, savedHostsURL: URL = RemoteHostController.defaultSavedHostsURL) {
        self.management = management
        self.savedHostsURL = savedHostsURL
    }

    /// Runtime capability matrix for the active host (either local machine or connected remote daemon).
    var capabilities: DaemonHostCapabilities {
        switch sessionMode {
        case .local:
            return DaemonHostCapabilities.currentHost(
                hostName: PlatformBridge.localSystemDisplayName(),
                hostID: "local",
                allowMCPTunnel: true,
                allowP2P: true,
                lanFallbackEnabled: management.lanFallbackEnabled
            )
        case .remote(let session):
            return session.capabilities
        }
    }

    /// Opens the Classic Mac OS 9 Platinum `Switch Host...` dialog.
    func openSwitcher() {
        errorMessage = ""
        showAdvancedLAN = false
        showAddHost = false
        showSwitcher = true
        SetWindowFocus.now(AfterTalkWindowID.hostSwitcher)
    }

    /// Opens the Classic Mac OS 9 Platinum `Connect to Remote Host` pairing modal.
    func openAddHost() {
        errorMessage = ""
        showAdvancedLAN = false
        showAddHost = true
        SetWindowFocus.now(AfterTalkWindowID.addRemoteHost)
    }

    /// Switches back to controlling `This Mac (Local)` cleanly.
    func disconnect() {
        #if !os(WASI)
        let activeClient = adminClient
        adminClient = nil
        if let activeClient {
            Task { await activeClient.close() }
        }
        #endif
        sessionMode = .local
        folderBrowser.isOpen = false
        #if os(WASI)
        WASIAssetRegistry.notifyAdminDisconnect()
        if WASIAssetRegistry.isRemoteAdminMode {
            onAdminPageDisconnected()
            showSwitcher = true
            SetWindowFocus.now(AfterTalkWindowID.hostSwitcher)
        }
        #endif
    }

    /// Shown whenever no live remote session can be opened. The host is never presented as connected
    /// in that case: every control in this window would still act on this computer.
    static var remoteControlUnavailableMessage: String {
        #if os(WASI)
        "This page cannot open a connection to the remote host. Reload it and try again."
        #else
        "This app cannot control remote hosts yet. Open the host's admin page in a web browser, "
            + "or use \"aft daemon remote\"."
        #endif
    }

    /// Connects (or pairs) to a remote daemon using a single-use `aftadmin1...`
    /// or `aftertalk://admin/...` pairing key. Returns `true` if a connection was started.
    @discardableResult
    func connectWithAdminKey(_ rawKey: String) -> Bool {
        // Strip internal whitespace/newlines from pasted multi-line wrapped keys
        let trimmed = rawKey.filter { !$0.isWhitespace && !$0.isNewline }
        guard !trimmed.isEmpty else {
            errorMessage = "Paste an admin key to connect."
            return false
        }
        do {
            _ = try AdminPairingKey.parse(trimmed)
            #if os(WASI)
            if WASIAssetRegistry.requestAdminConnectP2P(adminKey: trimmed, daemonPeerID: "") {
                errorMessage = ""
                return true
            }
            #endif
            errorMessage = Self.remoteControlUnavailableMessage
            return false
        } catch {
            errorMessage = error.localizedDescription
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
            errorMessage = "Enter a WebSocket URL (for example, wss://192.168.1.50:8749/ws)."
            return false
        }
        guard let url = URL(string: trimmedURL),
              let scheme = url.scheme?.lowercased(),
              (scheme == "ws" || scheme == "wss"),
              let host = url.host, !host.isEmpty else {
            errorMessage = "Enter a valid ws:// or wss:// URL."
            return false
        }
        let cleanedKey = adminKey.filter { !$0.isWhitespace && !$0.isNewline }
        if !cleanedKey.isEmpty {
            do {
                _ = try AdminPairingKey.parse(cleanedKey)
            } catch {
                errorMessage = error.localizedDescription
                return false
            }
        }
        #if os(WASI)
        // Delegate live ws:// / wss:// CBOR pairing & mutual Ed25519 RPC to the
        // browser admin host shim (`admin-boot.js`), which calls back
        // `wasi_gui_admin_apply_live_session` or `wasi_gui_admin_set_error`.
        let port = url.port ?? (scheme == "wss" ? 443 : 80)
        let savedPin = savedHosts.first(where: { $0.lanAddress == "\(host):\(port)" })?.pinnedTLSFingerprint
        if WASIAssetRegistry.requestAdminConnectLAN(
            url: trimmedURL,
            tlsFingerprint: pinnedFingerprint ?? savedPin ?? "",
            adminKey: cleanedKey
        ) {
            errorMessage = ""
            return true
        }
        #endif
        errorMessage = Self.remoteControlUnavailableMessage
        return false
    }

    /// Presents the Classic Mac Platinum `Trust Certificate` TOFU confirmation modal
    /// when a direct LAN `wss://` endpoint presents an untrusted or changed certificate.
    func presentTrustPrompt(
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
        onTrustedHostConnected = onConnected
        showTrustDetails = false
        trustPrompt = PendingTLSTrustPrompt(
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

    /// Saves the observed SHA-256 TLS certificate fingerprint for the host (TOFU)
    /// and completes the direct LAN connection.
    func acceptTrustPrompt() {
        guard let prompt = trustPrompt else { return }
        let completion = onTrustedHostConnected
        showTrustDetails = false
        trustPrompt = nil
        onTrustedHostConnected = nil
        _ = connectViaDirectLAN(
            urlString: prompt.webSocketURL,
            adminKey: prompt.adminKey,
            pinnedFingerprint: prompt.observedFingerprint,
            onConnected: completion
        )
    }

    /// Dismisses the `Trust Certificate` TOFU modal without trusting the certificate.
    func cancelTrustPrompt() {
        showTrustDetails = false
        trustPrompt = nil
        onTrustedHostConnected = nil
    }

    /// Connects to a previously saved remote daemon host via mutual Ed25519 authentication.
    func connectSavedHost(_ host: SavedRemoteHost) {
        #if os(WASI)
        if !host.daemonPeerID.isEmpty,
           WASIAssetRegistry.requestAdminConnectP2P(adminKey: "", daemonPeerID: host.daemonPeerID) {
            errorMessage = ""
            return
        }
        #endif
        errorMessage = Self.remoteControlUnavailableMessage
    }

    /// Activates a remote daemon session (also used by live RPC connectors and QA capture).
    func attachSession(
        savedHost: SavedRemoteHost,
        connectionState: RemoteHostConnectionState,
        capabilities: DaemonHostCapabilities,
        remoteServices: [DaemonServiceSummary] = []
    ) {
        sessionMode = .remote(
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
    func openFolderBrowser(
        initialPath: String? = nil,
        onChoose: @escaping (String) -> Void
    ) {
        guard let session = sessionMode.remoteSession else { return }
        folderBrowser.hostName = session.hostName
        folderBrowser.onChoose = onChoose
        folderBrowser.errorMessage = ""
        folderBrowser.selectedIndex = -1
        folderBrowser.isOpen = true
        SetWindowFocus.now(AfterTalkWindowID.remoteFolderBrowser)
        refreshFolderListing(path: initialPath)
    }

    /// Loads a remote host directory listing from the active `RemoteAdminClient` (or falls back gracefully when offline/seeded).
    func refreshFolderListing(path: String?) {
        #if !os(WASI)
        if let client = adminClient {
            folderBrowser.isLoading = true
            folderBrowser.errorMessage = ""
            Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    let resp = try await client.call(.browseHostPath(path: path))
                    switch resp {
                    case .hostDirectory(let listing):
                        self.folderBrowser.currentPath = listing.path
                        self.folderBrowser.parentPath = listing.parentPath
                        self.folderBrowser.allowedRoots = listing.allowedRoots
                        self.folderBrowser.entries = listing.entries
                        self.folderBrowser.omittedEntries = listing.omittedEntries
                        self.folderBrowser.selectedIndex = -1
                        self.folderBrowser.isLoading = false
                    case .error(_, let msg):
                        self.folderBrowser.errorMessage = msg
                        self.folderBrowser.isLoading = false
                    default:
                        self.folderBrowser.errorMessage = "Unexpected response from remote host."
                        self.folderBrowser.isLoading = false
                    }
                } catch {
                    self.folderBrowser.errorMessage = error.localizedDescription
                    self.folderBrowser.isLoading = false
                }
            }
            return
        }
        #else
        if WASIAssetRegistry.requestAdminBrowsePath(path: path) {
            folderBrowser.isLoading = true
            folderBrowser.errorMessage = ""
            return
        }
        #endif
        if let path, !path.isEmpty {
            folderBrowser.currentPath = path
        }
    }

    // MARK: - Saved Hosts

    static var defaultSavedHostsURL: URL {
        #if os(macOS)
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return appSupport.appendingPathComponent("AfterTalkGUI/remote_hosts.json")
        #else
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/aftertalk/remote_hosts.json")
        #endif
    }

    func loadSavedHosts() {
        #if !os(WASI)
        guard let data = try? Data(contentsOf: savedHostsURL) else { return }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        if let decoded = try? dec.decode([SavedRemoteHost].self, from: data) {
            savedHosts = decoded
        }
        #endif
    }

    func persistSavedHosts() {
        #if !os(WASI)
        let url = savedHostsURL
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        if let data = try? enc.encode(savedHosts) {
            try? data.write(to: url, options: .atomic)
        }
        #endif
    }

    func upsertSavedHost(_ host: SavedRemoteHost) {
        if let idx = savedHosts.firstIndex(where: { existing in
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
                merged.pinnedTLSFingerprint = savedHosts[idx].pinnedTLSFingerprint
            }
            savedHosts[idx] = merged
        } else {
            savedHosts.insert(host, at: 0)
        }
        persistSavedHosts()
    }

    func removeSavedHost(id: String) {
        savedHosts.removeAll { $0.id == id }
        if case .remote(let session) = sessionMode, session.savedHostID == id {
            disconnect()
        }
        persistSavedHosts()
    }
}
