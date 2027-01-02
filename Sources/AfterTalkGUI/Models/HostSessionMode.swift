// HostSessionMode.swift
// AfterTalkGUI
//
// Runtime `HostSessionMode` (`.local` vs `.remote`), saved remote daemon host
// records, host-side `RemoteManagementService` (backing `Settings -> Remote Management`),
// and remote host folder browser state for `Choose Folder on <Host>`.

import Foundation
import SwiftImGui
import AfterTalkDaemon
import AppleTalkP2P

/// Connection lifecycle of an active remote daemon session.
enum RemoteHostConnectionState: Equatable, Sendable {
    case connecting
    case connected
    case reconnecting
    case disconnected(String)

    var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }
}

/// Transport description shown in the sunken Finder-style remote host header bar.
enum RemoteHostTransportKind: String, Codable, Equatable, Hashable, Sendable {
    case p2pDirect = "p2p_direct"
    case p2pRelayed = "p2p_relayed"
    case lanHTTPS = "lan_https"

    var displayLabel: String {
        switch self {
        case .p2pDirect: return "P2P Direct"
        case .p2pRelayed: return "P2P Relayed"
        case .lanHTTPS: return "LAN HTTPS"
        }
    }
}

/// Persistent saved remote daemon entry stored in `remote_hosts.json` (or IndexedDB in WASI).
struct SavedRemoteHost: Codable, Equatable, Hashable, Identifiable, Sendable {
    var id: String
    var hostName: String
    var hostID: String
    var daemonPeerID: String
    var daemonFingerprint: String
    var role: AdminRole
    var preferredTransport: RemoteHostTransportKind
    var lanAddress: String?
    /// TOFU-pinned SHA-256 TLS certificate fingerprint for direct `wss://` LAN connections.
    var pinnedTLSFingerprint: String?
    var lastConnectedAt: Date

    init(
        id: String = UUID().uuidString,
        hostName: String,
        hostID: String = "",
        daemonPeerID: String,
        daemonFingerprint: String = "",
        role: AdminRole = .admin,
        preferredTransport: RemoteHostTransportKind = .p2pDirect,
        lanAddress: String? = nil,
        pinnedTLSFingerprint: String? = nil,
        lastConnectedAt: Date = Date()
    ) {
        self.id = id
        self.hostName = hostName
        self.hostID = hostID
        self.daemonPeerID = daemonPeerID
        self.daemonFingerprint = daemonFingerprint
        self.role = role
        self.preferredTransport = preferredTransport
        self.lanAddress = lanAddress
        self.pinnedTLSFingerprint = pinnedTLSFingerprint
        self.lastConnectedAt = lastConnectedAt
    }
}

/// Active remote daemon session state attached to `RemoteHostController.sessionMode`.
struct RemoteHostSession: Equatable, Sendable {
    var savedHostID: String
    var hostName: String
    var hostID: String
    var daemonPeerID: String
    var role: AdminRole
    var transportKind: RemoteHostTransportKind
    var lanEndpoint: String?
    var connectionState: RemoteHostConnectionState
    var capabilities: DaemonHostCapabilities
    var remoteServices: [DaemonServiceSummary]

    /// Clean, glanceable connection summary rendered in Charcoal 12pt in the sunken
    /// Platinum header bar above the main toolbar.
    /// Examples: `"Connected to Studio Pi"`, `"Connected to Studio Pi (Read-Only)"`,
    /// `"Reconnecting to Studio Pi..."`.
    var headerSummaryText: String {
        switch connectionState {
        case .connected:
            if role == .readOnly {
                return "Connected to \(hostName) (Read-only)"
            }
            return "Connected to \(hostName)"
        case .connecting:
            return "Connecting to \(hostName)..."
        case .reconnecting:
            return "Reconnecting to \(hostName)..."
        case .disconnected(let reason):
            if reason.isEmpty {
                return "Disconnected from \(hostName)"
            }
            return "Disconnected from \(hostName), \(reason)"
        }
    }

    /// Detailed transport & permission breakdown shown in a hover tooltip on the
    /// remote host header bar (e.g. `"P2P Direct, Admin"` or `"LAN HTTPS (192.168.1.50:8749), Read-Only"`).
    var headerTooltipText: String {
        let route: String
        if transportKind == .lanHTTPS, let lan = lanEndpoint, !lan.isEmpty {
            route = "\(transportKind.displayLabel) (\(lan))"
        } else {
            route = transportKind.displayLabel
        }
        return "\(route), \(role.displayName)"
    }
}

/// Pending Trust-On-First-Use (TOFU) or certificate-change confirmation modal state
/// for native direct LAN `wss://` connections.
struct PendingTLSTrustPrompt: Equatable, Sendable {
    var host: String
    var port: Int
    var webSocketURL: String
    var adminKey: String
    var observedFingerprint: String
    /// Non-nil when this host already had a pinned certificate fingerprint that no longer matches.
    var previousPinnedFingerprint: String?
    /// Optional X.509 certificate metadata displayed when the user clicks "View Certificate...".
    var subjectCommonName: String? = nil
    var issuerCommonName: String? = nil
    var publicKeyAlgorithm: String? = nil
    var validFrom: String? = nil
    var validUntil: String? = nil
    var serialNumber: String? = nil
    var isSelfSigned: Bool = true

    var isCertificateChanged: Bool {
        guard let prev = previousPinnedFingerprint, !prev.isEmpty else { return false }
        return prev.uppercased() != observedFingerprint.uppercased()
    }
}

/// Runtime host mode for the AfterTalk desktop app and Browser Admin GUI.
enum HostSessionMode: Equatable, Sendable {
    /// Controlling local services and network interfaces directly on this machine.
    case local
    /// Controlling a remote headless AfterTalk daemon over P2P `"admin"` DataChannel or LAN HTTPS/WSS.
    case remote(RemoteHostSession)

    var isRemote: Bool {
        if case .remote = self { return true }
        return false
    }

    var remoteSession: RemoteHostSession? {
        if case .remote(let session) = self { return session }
        return nil
    }
}

/// State backing the Classic Mac OS 9 Platinum `Choose Folder on <Host>` remote path browser modal.
@MainActor
final class RemoteFolderBrowserState {
    @State var isOpen: Bool = false
    var hostName: String = ""
    var currentPath: String = "/"
    var parentPath: String? = nil
    var allowedRoots: [String] = []
    var entries: [RemoteHostDirectoryEntry] = []
    /// Items the remote host left out because the folder holds too many.
    var omittedEntries: Int = 0
    @State var selectedIndex: Int32 = -1
    var isLoading: Bool = false
    var errorMessage: String = ""
    var onChoose: ((String) -> Void)?

    var selectedEntry: RemoteHostDirectoryEntry? {
        let idx = Int(selectedIndex)
        guard idx >= 0, idx < entries.count else { return nil }
        return entries[idx]
    }
}

private extension DaemonRemoteManagementConfig {
    /// The part that the settings pane shows as switches and fields, without the lists.
    var settings: DaemonRemoteManagementConfig {
        var copy = self
        copy.authorizedAdmins = []
        copy.allowedBrowseRoots = []
        copy.pendingInvites = []
        return copy
    }
}

/// Host-side service backing `Settings -> Remote Management`.
///
/// Manages remote management configuration (P2P admin access, MCP tunneling,
/// optional direct LAN HTTPS/WSS connections, allowed browse roots), generates
/// single-use `aftadmin1...` pairing keys, and maintains the Authorized Admin Keys list.
@MainActor
final class RemoteManagementService {
    @State var isRunning: Bool = false
    @State var allowP2P: Bool = true
    @State var allowMCPTunneling: Bool = true
    @State var lanFallbackEnabled: Bool = false
    @State var lanBindScopeIndex: Int32 = 0 // 0 = Localhost only, 1 = LAN (0.0.0.0)
    @State var lanPort: String = "\(RemoteLANFallbackConfig.defaultPort)"
    /// The last port that the text was. It stays in the file while the text is not one.
    private var lastLANPort = RemoteLANFallbackConfig.defaultPort
    @State var lanTLSModeIndex: Int32 = 0 // 0 = Auto Self-Signed, 1 = Custom Certificate, 2 = Behind Reverse Proxy
    @State var serveBrowserAdminGUI: Bool = true

    @State var showAddAdminKeyModal: Bool = false
    @State var inviteRoleIndex: Int32 = 0 // 0 = Admin, 1 = Read-Only
    @State var inviteLabel: String = ""
    @State var generatedAdminKey: String = ""
    @State var generatedAdminExpiresAt: Date? = nil
    @State var adminKeyCopied: Bool = false

    @State var authorizedAdmins: [AuthorizedAdminKey] = []
    @State var selectedAdminIndex: Int32 = -1

    @State var allowedBrowseRoots: [String] = []
    @State var selectedRootIndex: Int32 = -1
    @State var newRootDraft: String = ""
    @State var selectedSubTab: Int32 = 0 // 0 = Authorized Keys, 1 = Allowed Folders

    @State var errorMessage: String = ""

    #if !os(WASI)
    private let configURL: URL
    /// Revision of the configuration shown, so that an older result cannot replace a newer one.
    private var shownRevision: UInt64 = 0
    /// The switches as last read from the file or saved, to tell which ones the user changed.
    private var knownSwitches = DaemonRemoteManagementConfig()
    /// The same as last known to be in the file. A change that could not be saved is tried again.
    private var savedSwitches = DaemonRemoteManagementConfig()
    private var pendingSaves = 0
    /// The most recent change to `daemon.json`. Changes are saved in the order they were made.
    private(set) var lastSave: Task<Void, Never>?
    private var isGeneratingKey = false
    private var refreshTask: Task<Void, Never>?

    init(configURL: URL = DaemonConfigStore.userConfigURL()) {
        self.configURL = configURL
        loadFromDisk()
    }
    #endif

    var statusSubtitle: String {
        if isRunning {
            let modes: [String] = [
                allowP2P ? "P2P" : nil,
                lanFallbackEnabled ? "LAN :\(Self.port(lanPort) ?? lastLANPort)" : nil,
            ].compactMap { $0 }
            let modeText = modes.isEmpty ? "No transports enabled" : modes.joined(separator: ", ")
            let keyCount = authorizedAdmins.count
            let keyWord = keyCount == 1 ? "1 authorized key" : "\(keyCount) authorized keys"
            return "\(modeText), \(keyWord)"
        }
        return "Allows another AfterTalk app or web browser to manage this computer."
    }

    func loadFromDisk() {
        #if !os(WASI)
        guard let cfg = try? DaemonConfigStore.load(from: configURL) else { return }
        applyConfig(cfg.remoteManagement)
        #endif
    }

    func applyConfig(_ rm: DaemonRemoteManagementConfig) {
        isRunning = rm.enabled
        allowP2P = rm.allowP2P
        allowMCPTunneling = rm.allowMCPTunneling
        lanFallbackEnabled = rm.lanFallback.enabled
        lanBindScopeIndex = (rm.lanFallback.bindHost == "0.0.0.0") ? 1 : 0
        lanPort = "\(rm.lanFallback.port)"
        lastLANPort = rm.lanFallback.port
        switch rm.lanFallback.tlsMode {
        case .autoSelfSigned: lanTLSModeIndex = 0
        case .customCertificate: lanTLSModeIndex = 1
        case .behindReverseProxy: lanTLSModeIndex = 2
        }
        serveBrowserAdminGUI = rm.lanFallback.serveBrowserAdminGUI
        authorizedAdmins = rm.authorizedAdmins
        allowedBrowseRoots = rm.allowedBrowseRoots
        #if !os(WASI)
        knownSwitches = buildConfig()
        savedSwitches = knownSwitches
        #endif
    }

    private static func port(_ text: String) -> UInt16? {
        UInt16(text.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0 > 0 ? $0 : nil }
    }

    /// What is wrong with the text in the LAN port field.
    var lanPortError: String {
        !lanFallbackEnabled || Self.port(lanPort) != nil ? "" : "The LAN port must be a number from 1 to 65535. Until then it stays \(lastLANPort)."
    }

    func buildConfig(lanPort: String? = nil) -> DaemonRemoteManagementConfig {
        let lanPort = lanPort ?? self.lanPort
        let portVal = Self.port(lanPort) ?? lastLANPort
        let tlsMode: RemoteTLSMode
        switch lanTLSModeIndex {
        case 1: tlsMode = .customCertificate
        case 2: tlsMode = .behindReverseProxy
        default: tlsMode = .autoSelfSigned
        }
        return DaemonRemoteManagementConfig(
            enabled: isRunning,
            allowP2P: allowP2P,
            allowMCPTunneling: allowMCPTunneling,
            lanFallback: RemoteLANFallbackConfig(
                enabled: lanFallbackEnabled,
                bindHost: lanBindScopeIndex == 1 ? "0.0.0.0" : "127.0.0.1",
                port: portVal,
                tlsMode: tlsMode,
                serveBrowserAdminGUI: serveBrowserAdminGUI
            ),
            allowedBrowseRoots: allowedBrowseRoots,
            authorizedAdmins: authorizedAdmins,
            pendingInvites: []
        )
    }

    /// Saves the switches and the LAN port that the user changed. Everything else in the file stays as
    /// it is, because the daemon, its admin page and `aft daemon` change it too.
    func persistConfig() {
        #if !os(WASI)
        if let port = Self.port(lanPort) { lastLANPort = port }
        let old = knownSwitches
        let new = buildConfig()
        knownSwitches = new
        updateConfig { config in
            func save<Value: Equatable>(_ setting: WritableKeyPath<DaemonRemoteManagementConfig, Value>) {
                if new[keyPath: setting] != old[keyPath: setting] { config[keyPath: setting] = new[keyPath: setting] }
            }
            save(\.enabled)
            save(\.allowP2P)
            save(\.allowMCPTunneling)
            save(\.lanFallback.enabled)
            save(\.lanFallback.bindHost)
            save(\.lanFallback.port)
            save(\.lanFallback.tlsMode)
            save(\.lanFallback.serveBrowserAdminGUI)
        }
        #endif
    }

    #if !os(WASI)
    /// Changes the remote management part of `daemon.json` under its lock, then shows what is now in
    /// the file, or the error.
    private func updateConfig(
        ifMissing fallback: DaemonConfig = DaemonConfig(),
        _ edit: @escaping @Sendable (inout DaemonRemoteManagementConfig) -> Void
    ) {
        let url = configURL
        pendingSaves += 1
        lastSave = Task { [weak self, previous = lastSave] in
            await previous?.value
            defer { self?.pendingSaves -= 1 }
            do {
                let saved = try await DaemonConfigStore.update(at: url, ifMissing: fallback) {
                    edit(&$0.remoteManagement)
                }
                self?.showSaved(saved.config.remoteManagement, revision: saved.revision)
                self?.errorMessage = ""
            } catch {
                self?.errorMessage = error.localizedDescription
                if let self { self.knownSwitches = self.savedSwitches }
            }
        }
    }

    /// Shows what the daemon, its admin page and `aft daemon` have changed in the file.
    func refresh() async {
        guard pendingSaves == 0, let latest = try? await DaemonConfigStore.loadLatest(from: configURL),
              // A change made while the file was read is newer than what was read.
              pendingSaves == 0 else { return }
        showSaved(latest.config.remoteManagement, revision: latest.revision)
    }

    /// Refreshes every two seconds until `isShown` says that nobody can see it any more. The settings
    /// pane calls this each time it is drawn.
    func refreshRepeatedly(while isShown: @escaping @MainActor () -> Bool) {
        guard refreshTask == nil else { return }
        refreshTask = Task { [weak self] in
            while isShown(), let self {
                await self.refresh()
                try? await Task.sleep(for: .seconds(2))
            }
            self?.refreshTask = nil
        }
    }

    private func showSaved(_ config: DaemonRemoteManagementConfig, revision: UInt64) {
        guard revision > shownRevision else { return }
        shownRevision = revision
        // Rows can have moved, so the selection follows the key and the folder, not the row.
        let admin = selected(in: authorizedAdmins, at: selectedAdminIndex)?.peerID
        let root = selected(in: allowedBrowseRoots, at: selectedRootIndex)
        // The switches also stay as they are while they show a change that could not be saved.
        if pendingSaves <= 1, buildConfig().settings == knownSwitches.settings {
            let port = lanPort
            applyConfig(config)
            // Keep the text of a port that is being typed.
            if buildConfig(lanPort: port).lanFallback.port == config.lanFallback.port { lanPort = port }
        } else {
            // A later change is still to be saved: the switches already show it.
            authorizedAdmins = config.authorizedAdmins
            allowedBrowseRoots = config.allowedBrowseRoots
        }
        selectedAdminIndex = Int32(authorizedAdmins.firstIndex { $0.peerID == admin } ?? -1)
        selectedRootIndex = Int32(allowedBrowseRoots.firstIndex { $0 == root } ?? -1)
    }

    private func selected<Row>(in rows: [Row], at index: Int32) -> Row? {
        rows.indices.contains(Int(index)) ? rows[Int(index)] : nil
    }
    #endif

    func start() {
        isRunning = true
        persistConfig()
    }

    func stop() {
        isRunning = false
        persistConfig()
    }

    /// Generates a real single-use `aftadmin1...` pairing key and persists only its SHA-256 hash.
    func generateAdminKey(hostName: String) {
        #if !os(WASI)
        guard !isGeneratingKey else { return }
        do {
            let identity = try NodeIdentity.loadOrCreate()
            let role: AdminRole = inviteRoleIndex == 1 ? .readOnly : .admin
            let (_, pending, created) = try AdminPairingAuthority.generateInvite(
                daemonIdentity: identity,
                hostName: hostName,
                role: role,
                label: inviteLabel
            )
            isGeneratingKey = true
            updateConfig(ifMissing: DaemonConfig(hostName: hostName)) { config in
                config.enabled = true
                config.pendingInvites.append(pending)
            }
            Task { [weak self, save = lastSave] in
                await save?.value
                guard let self else { return }
                self.isGeneratingKey = false
                // The key works only once its invite is in the file.
                guard self.errorMessage.isEmpty else {
                    self.errorMessage = "Could not create an admin key: \(self.errorMessage)"
                    return
                }
                self.isRunning = true
                self.generatedAdminKey = created.adminKey
                self.generatedAdminExpiresAt = created.expiresAt
                self.adminKeyCopied = false
                // The label or role may have changed while the invite was saved.
                self.updatePendingInvite()
            }
        } catch {
            errorMessage = "Could not create an admin key: \(error.localizedDescription)"
        }
        #else
        errorMessage = "Connect to a remote host first to create admin keys."
        #endif
    }

    /// Saves the label and role that the open dialog shows into the invite of the generated key. An invite
    /// that was used or revoked in the meantime stays gone.
    func updatePendingInvite() {
        #if !os(WASI)
        guard !generatedAdminKey.isEmpty,
              let parsed = try? AdminPairingKey.parse(generatedAdminKey) else {
            return
        }
        let secretHash = AdminPairingAuthority.sha256Hex(parsed.oneTimeSecret)
        let role: AdminRole = inviteRoleIndex == 1 ? .readOnly : .admin
        let label = inviteLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        updateConfig { config in
            guard let idx = config.pendingInvites.lastIndex(where: { $0.secretHashHex == secretHash }) else { return }
            config.pendingInvites[idx].role = role
            config.pendingInvites[idx].label = label
        }
        #endif
    }

    func copyGeneratedKey() {
        guard !generatedAdminKey.isEmpty else { return }
        PlatformBridge.copyToClipboard(generatedAdminKey)
        adminKeyCopied = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            self?.adminKeyCopied = false
        }
    }

    func revokeSelectedAdmin() {
        let idx = Int(selectedAdminIndex)
        guard idx >= 0, idx < authorizedAdmins.count else { return }
        #if !os(WASI)
        let peerID = authorizedAdmins[idx].peerID
        updateConfig { $0.authorizedAdmins.removeAll { $0.peerID == peerID } }
        #else
        authorizedAdmins.remove(at: idx)
        selectedAdminIndex = min(selectedAdminIndex, Int32(authorizedAdmins.count) - 1)
        #endif
    }

    func addAllowedBrowseRoot(_ path: String) {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !allowedBrowseRoots.contains(trimmed) else { return }
        #if !os(WASI)
        updateConfig { config in
            guard !config.allowedBrowseRoots.contains(trimmed) else { return }
            config.allowedBrowseRoots.append(trimmed)
        }
        #else
        allowedBrowseRoots.append(trimmed)
        #endif
    }

    func removeSelectedBrowseRoot() {
        let idx = Int(selectedRootIndex)
        guard idx >= 0, idx < allowedBrowseRoots.count else { return }
        #if !os(WASI)
        let root = allowedBrowseRoots[idx]
        updateConfig { $0.allowedBrowseRoots.removeAll { $0 == root } }
        #else
        allowedBrowseRoots.remove(at: idx)
        selectedRootIndex = min(selectedRootIndex, Int32(allowedBrowseRoots.count) - 1)
        #endif
    }
}
