// RemoteHostController.swift
// AfterTalkGUI
//
// Switching between this computer and a remote AfterTalk daemon: the Switch Host and pairing
// windows, certificate trust, saved hosts, and choosing folders on the remote host.

import Foundation
import SwiftImGui
import AfterTalkDaemon
import AppleTalkCore
import AppleTalkP2P

/// The host whose services the app shows, and the windows used to change it.
@MainActor
final class RemoteHostController {
    var sessionMode: HostSessionMode = .local
    var savedHosts: [SavedRemoteHost] = []
    var showSwitcher = false {
        didSet { if oldValue && !showSwitcher { cancelHostCheck() } }
    }
    var showAddHost = false {
        didSet { if oldValue && !showAddHost { cancelHostCheck() } }
    }
    @State var selectedIndex: Int32 = 0
    @State var keyDraft: String = ""
    @State var showAdvancedLAN: Bool = false
    @State var lanURLDraft: String = ""
    @State var errorMessage: String = ""
    @State var pairingStatus: String = ""
    private var hostCheck: Task<Void, Never>?
    private var checkingHost: Bool { hostCheck != nil }
    var trustPrompt: PendingTLSTrustPrompt? = nil
    @State var showTrustDetails: Bool = false
    private var onTrustedHostConnected: (() -> Void)? = nil
    let folderBrowser = RemoteFolderBrowserState()
    /// The service picked in the list of the remote host.
    var selectedServiceID: String? = nil
    /// The service whose start, stop or restart the host has not answered yet.
    private(set) var pendingServiceID: String? = nil
    private(set) var serviceError = ""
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
        loadSavedHosts()
    }

    /// Runtime capability matrix for the active host (either local machine or connected remote daemon).
    var capabilities: DaemonHostCapabilities {
        switch sessionMode {
        case .local:
            return DaemonHostCapabilities.currentHost(
                hostName: ComputerName.system,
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
        if !checkingHost { pairingStatus = "" }
        errorMessage = ""
        showAdvancedLAN = false
        showAddHost = false
        showSwitcher = true
        SetWindowFocus.now(AfterTalkWindowID.hostSwitcher)
    }

    /// Opens the Classic Mac OS 9 Platinum `Connect to Remote Host` pairing modal.
    func openAddHost() {
        if !checkingHost { pairingStatus = "" }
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
        selectedServiceID = nil
        endServiceAction()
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

    func cancelHostCheck() {
        hostCheck?.cancel()
        hostCheck = nil
        pairingStatus = ""
        cancelTrustPrompt()
    }

    /// Returns true only for a browser connection request. Native pairing verifies
    /// and saves a host without switching the controls or completing remote setup.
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
        guard !checkingHost, trustPrompt == nil else { return false }
        pairingStatus = ""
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
        let key: AdminPairingKey?
        do {
            key = cleanedKey.isEmpty ? nil : try AdminPairingKey.parse(cleanedKey)
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
        #if os(WASI)
        // Delegate live ws:// / wss:// CBOR pairing & RPC to the
        // browser admin host shim (`admin-boot.js`), which calls back
        // `wasi_gui_admin_apply_live_session` or `wasi_gui_admin_set_error`.
        _ = key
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
        errorMessage = Self.remoteControlUnavailableMessage
        return false
        #else
        let port = url.port ?? 443
        guard scheme == "wss", (1...65535).contains(port),
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              url.path.isEmpty || url.path == "/ws" else {
            errorMessage = "Use a secure daemon URL such as wss://192.168.1.50:8749/ws."
            return false
        }
        let address = Self.lanAddress(host: host, port: port)
        let saved = savedHosts.first { $0.lanAddress?.lowercased() == address }
        if let key, let saved, !saved.daemonPeerID.isEmpty,
           (try? NodeIdentity.parsePeerReference(saved.daemonPeerID).peerID) != key.daemonPeerID {
            errorMessage = "A different host is saved at this address. Remove it before you connect to a new host."
            return false
        }
        guard key != nil || saved?.daemonPeerID.isEmpty == false else {
            errorMessage = "Paste an admin key to connect to this host."
            return false
        }

        errorMessage = ""
        pairingStatus = "Checking \(address)..."
        hostCheck = Task {
            defer {
                // A cancelled probe may finish after the user has started another.
                if !Task.isCancelled { hostCheck = nil }
            }
            do {
                try Task.checkCancellation()
                let certificate = try await LANWebSocketClientConnector.probeServerCertificateInfo(
                    webSocketURL: trimmedURL
                )
                try Task.checkCancellation()
                let observed = certificate.sha256Fingerprint
                let trusted = pinnedFingerprint ?? saved?.pinnedTLSFingerprint
                guard trusted.map(SelfSignedTLSIdentity.normalizeFingerprint)
                        == SelfSignedTLSIdentity.normalizeFingerprint(observed) else {
                    pairingStatus = ""
                    presentTrustPrompt(
                        host: host, port: port, webSocketURL: trimmedURL, adminKey: cleanedKey,
                        observedFingerprint: observed, previousPinnedFingerprint: trusted,
                        subjectCommonName: certificate.subjectCommonName,
                        issuerCommonName: certificate.issuerCommonName,
                        publicKeyAlgorithm: certificate.publicKeyAlgorithm,
                        validFrom: certificate.validFrom, validUntil: certificate.validUntil,
                        serialNumber: certificate.serialNumber, isSelfSigned: certificate.isSelfSigned
                    )
                    return
                }
                try await verifyLANHost(url: trimmedURL, address: address, pin: observed, key: key, saved: saved)
                try Task.checkCancellation()
                if keyDraft.filter({ !$0.isWhitespace }) == cleanedKey { keyDraft = "" }
                let result = key == nil ? "Verified" : "Key accepted by"
                pairingStatus = "\(result) \(address). Controls still apply to this computer."
            } catch {
                guard !Task.isCancelled else { return }
                pairingStatus = ""
                errorMessage = error.localizedDescription
            }
        }
        // A pairing check never opens a control session or finishes remote setup.
        return false
        #endif
    }

    #if !os(WASI)
    /// Use the app's persistent peer identity and discard the RPC client after authentication.
    private func verifyLANHost(
        url: String, address: String, pin: String, key: AdminPairingKey?, saved: SavedRemoteHost?
    ) async throws {
        let identity: NodeIdentity = try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result { try NodeIdentity.loadOrCreate() })
            }
        }
        try Task.checkCancellation()
        let expectedID: String
        let client: RemoteAdminClient
        let ack: AdminHandshakeAck
        if let key {
            expectedID = key.daemonPeerID
            (client, ack) = try await LANWebSocketClientConnector.connectAndPair(
                webSocketURL: url, clientIdentity: identity, clientLabel: "AfterTalk",
                pairingKey: key, expectedTLSFingerprint: pin
            )
        } else if let saved {
            expectedID = try NodeIdentity.parsePeerReference(saved.daemonPeerID).peerID
            (client, ack) = try await LANWebSocketClientConnector.connectAuthenticated(
                webSocketURL: url, clientIdentity: identity, daemonPeerID: saved.daemonPeerID,
                expectedTLSFingerprint: pin
            )
        } else {
            throw DaemonError.invalidArgument("This host needs an admin key.")
        }
        await client.close()
        // An accepted invite is spent. Save that pairing even if the dialog
        // closed during the handshake. A cancelled verification can be discarded.
        if key == nil { try Task.checkCancellation() }
        guard case .accepted(let name, let hostID, let peer, let role, _) = ack,
              try NodeIdentity.parsePeerReference(peer).peerID == expectedID else {
            throw DaemonError.unauthorized("The host did not confirm the expected identity.")
        }
        let existing = savedHosts.first {
            (try? NodeIdentity.parsePeerReference($0.daemonPeerID).peerID) == expectedID
        }
        let record = SavedRemoteHost(
            id: existing?.id ?? UUID().uuidString, hostName: name, hostID: hostID,
            daemonPeerID: existing?.daemonPeerID ?? peer,
            daemonFingerprint: NodeIdentity.fingerprint(forPeerID: expectedID),
            role: role, preferredTransport: .lanHTTPS, lanAddress: address, pinnedTLSFingerprint: pin
        )
        guard upsertSavedHost(record) else {
            throw DaemonError.operationFailed("The host accepted this identity, but AfterTalk could not save the host.")
        }
    }
    #endif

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

    /// `host:port` as it stands in a URL, where an IPv6 address needs brackets (RFC 3986, 3.2.2).
    nonisolated static func lanAddress(host: String, port: Int) -> String {
        let host = host.lowercased()
        return host.contains(":") && !host.hasPrefix("[") ? "[\(host)]:\(port)" : "\(host):\(port)"
    }

    /// Connects to a previously saved remote daemon host with the saved identity.
    func connectSavedHost(_ host: SavedRemoteHost) {
        #if os(WASI)
        if !host.daemonPeerID.isEmpty,
           WASIAssetRegistry.requestAdminConnectP2P(adminKey: "", daemonPeerID: host.daemonPeerID) {
            errorMessage = ""
            return
        }
        #else
        if host.preferredTransport == .lanHTTPS, let address = host.lanAddress {
            connectViaDirectLAN(urlString: "wss://\(address)/ws")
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
        endServiceAction()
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

    // MARK: - Services of the Remote Host

    /// Asks the remote daemon to start, stop or restart one of its services. `updateServices` shows the
    /// result.
    func perform(_ action: RemoteServiceAction, onService id: String) {
        guard case .remote(let session) = sessionMode, session.connectionState == .connected,
              pendingServiceID == nil else { return }
        serviceError = ""
        #if os(WASI)
        if WASIAssetRegistry.requestAdminServiceAction(serviceID: id, action: action.rawValue) {
            pendingServiceID = id
            return
        }
        #endif
        serviceError = Self.remoteControlUnavailableMessage
    }

    /// Takes the services as the remote daemon reports them now.
    /// - Parameter endsAction: The report answers the action that `perform` asked for.
    /// - Parameter error: Why that action failed.
    func updateServices(_ services: [DaemonServiceSummary], endsAction: Bool, error: String = "") {
        guard case .remote(var session) = sessionMode else { return }
        session.remoteServices = services
        sessionMode = .remote(session)
        if endsAction {
            pendingServiceID = nil
            serviceError = error
        }
    }

    /// Shows that the connection to the remote daemon ended by itself.
    func connectionLost() {
        guard case .remote(var session) = sessionMode else { return }
        session.connectionState = .disconnected("")
        sessionMode = .remote(session)
        endServiceAction()
        if folderBrowser.isLoading {
            folderBrowser.isLoading = false
            folderBrowser.errorMessage = "The connection to \(session.hostName) is lost."
        }
    }

    /// Shows why the remote host could not be reached: next to its services after a lost connection, or
    /// in the list of hosts.
    func connectionFailed(_ message: String) {
        if case .remote(var session) = sessionMode {
            session.connectionState = .disconnected("")
            sessionMode = .remote(session)
            serviceError = message
            return
        }
        errorMessage = message
        showSwitcher = true
        SetWindowFocus.now(AfterTalkWindowID.hostSwitcher)
    }

    /// Connects again to the host whose connection was lost.
    func reconnect() {
        guard case .remote(var session) = sessionMode,
              let host = savedHosts.first(where: { $0.id == session.savedHostID }) else { return }
        connectSavedHost(host)
        guard errorMessage.isEmpty else {
            serviceError = errorMessage
            return
        }
        session.connectionState = .reconnecting
        sessionMode = .remote(session)
    }

    private func endServiceAction() {
        pendingServiceID = nil
        serviceError = ""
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

    @discardableResult
    func persistSavedHosts() -> Bool {
        #if !os(WASI)
        let url = savedHostsURL
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try enc.encode(savedHosts).write(to: url, options: .atomic)
        } catch {
            return false
        }
        #endif
        return true
    }

    @discardableResult
    func upsertSavedHost(_ host: SavedRemoteHost) -> Bool {
        let previous = savedHosts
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
        guard persistSavedHosts() else {
            savedHosts = previous
            return false
        }
        return true
    }

    func removeSavedHost(id: String) {
        guard !checkingHost, trustPrompt == nil else { return }
        pairingStatus = ""
        let previous = savedHosts
        savedHosts.removeAll { $0.id == id }
        guard persistSavedHosts() else {
            savedHosts = previous
            errorMessage = "AfterTalk could not remove the saved host."
            return
        }
        if case .remote(let session) = sessionMode, session.savedHostID == id {
            disconnect()
        }
    }
}
