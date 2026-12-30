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

/// Active remote daemon session state attached to `AppState.hostSessionMode`.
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
                return "Connected to \(hostName) (Read-Only)"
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
    @State var selectedIndex: Int32 = -1
    var isLoading: Bool = false
    var errorMessage: String = ""
    var onChoose: ((String) -> Void)?

    var selectedEntry: RemoteHostDirectoryEntry? {
        let idx = Int(selectedIndex)
        guard idx >= 0, idx < entries.count else { return nil }
        return entries[idx]
    }

    var effectiveChosenPath: String {
        if let entry = selectedEntry, entry.isDirectory {
            return entry.fullPath
        }
        return currentPath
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
    private var configURL: URL { DaemonConfigStore.defaultConfigURL() }
    #endif

    init() {
        loadFromDisk()
    }

    var statusSubtitle: String {
        if isRunning {
            let modes: [String] = [
                allowP2P ? "P2P" : nil,
                lanFallbackEnabled ? "LAN :\(lanPort)" : nil,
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
        switch rm.lanFallback.tlsMode {
        case .autoSelfSigned: lanTLSModeIndex = 0
        case .customCertificate: lanTLSModeIndex = 1
        case .behindReverseProxy: lanTLSModeIndex = 2
        }
        serveBrowserAdminGUI = rm.lanFallback.serveBrowserAdminGUI
        authorizedAdmins = rm.authorizedAdmins
        allowedBrowseRoots = rm.allowedBrowseRoots
    }

    func buildConfig() -> DaemonRemoteManagementConfig {
        let portVal = UInt16(lanPort.trimmingCharacters(in: .whitespacesAndNewlines)) ?? RemoteLANFallbackConfig.defaultPort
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

    func persistConfig() {
        #if !os(WASI)
        do {
            var cfg = (try? DaemonConfigStore.load(from: configURL)) ?? DaemonConfig()
            let existingInvites = cfg.remoteManagement.pendingInvites
            var updated = buildConfig()
            updated.pendingInvites = existingInvites
            cfg.remoteManagement = updated
            try DaemonConfigStore.save(cfg, to: configURL)
            errorMessage = ""
        } catch {
            errorMessage = error.localizedDescription
        }
        #endif
    }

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
        do {
            let identity = try NodeIdentity.loadOrCreate()
            let role: AdminRole = inviteRoleIndex == 1 ? .readOnly : .admin
            let (_, pending, created) = try AdminPairingAuthority.generateInvite(
                daemonIdentity: identity,
                hostName: hostName,
                role: role,
                label: inviteLabel
            )
            var cfg = (try? DaemonConfigStore.load(from: configURL)) ?? DaemonConfig(hostName: hostName)
            cfg.remoteManagement.enabled = true
            cfg.remoteManagement.pendingInvites.append(pending)
            try DaemonConfigStore.save(cfg, to: configURL)
            isRunning = true
            generatedAdminKey = created.adminKey
            generatedAdminExpiresAt = created.expiresAt
            adminKeyCopied = false
            errorMessage = ""
        } catch {
            errorMessage = "Failed to generate admin key: \(error.localizedDescription)"
        }
        #else
        errorMessage = "Connect to a remote host first to create admin keys."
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
        authorizedAdmins.remove(at: idx)
        if authorizedAdmins.isEmpty {
            selectedAdminIndex = -1
        } else {
            selectedAdminIndex = Int32(min(idx, authorizedAdmins.count - 1))
        }
        persistConfig()
    }

    func addAllowedBrowseRoot(_ path: String) {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !allowedBrowseRoots.contains(trimmed) else { return }
        allowedBrowseRoots.append(trimmed)
        persistConfig()
    }

    func removeSelectedBrowseRoot() {
        let idx = Int(selectedRootIndex)
        guard idx >= 0, idx < allowedBrowseRoots.count else { return }
        allowedBrowseRoots.remove(at: idx)
        if allowedBrowseRoots.isEmpty {
            selectedRootIndex = -1
        } else {
            selectedRootIndex = Int32(min(idx, allowedBrowseRoots.count - 1))
        }
        persistConfig()
    }
}
