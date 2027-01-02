// DaemonConfig.swift
// AfterTalkDaemon
//
// Versioned `daemon.json` configuration schema, remote management access models,
// host capability descriptors, and runtime status models shared across CLI,
// native desktop GUI, Browser Admin GUI (WASI), and MCP.

import AppleTalkCore
public import Foundation

// MARK: - Errors

/// Errors raised by `AfterTalkDaemon` configuration loading, validation, and
/// service supervision.
public enum DaemonError: Error, LocalizedError, Sendable, Equatable {
    case invalidConfig(String)
    case unsupportedSchemaVersion(found: Int, supported: Int)
    case configAlreadyExists(String)
    case configNotFound(String)
    /// This user may not open the configuration.
    case accessDenied(String)
    case serviceNotFound(String)
    case unknownServiceKind(String)
    case invalidArgument(String)
    case operationFailed(String)
    case unauthorized(String)

    public var errorDescription: String? {
        switch self {
        case .invalidConfig(let msg): return "Invalid daemon configuration: \(msg)"
        case .unsupportedSchemaVersion(let found, let supported):
            return "Unsupported daemon.json schema_version \(found) (this version of AfterTalk supports up to \(supported))."
        case .configAlreadyExists(let path):
            return "Configuration file already exists at '\(path)'. Pass --force to overwrite."
        case .configNotFound(let path):
            return "Daemon configuration file not found at '\(path)'. Run 'aft daemon init' to create one."
        case .accessDenied(let path):
            return "You don't have permission to open '\(path)'. Run the command as the user that the daemon runs as, "
                + "for example with 'sudo -u aftertalk aft daemon ...', or choose another file with --config."
        case .serviceNotFound(let id):
            return "Managed service '\(id)' not found."
        case .unknownServiceKind(let kind):
            return "Unknown daemon service kind '\(kind)'."
        case .invalidArgument(let msg):
            return msg
        case .operationFailed(let msg):
            return msg
        case .unauthorized(let msg):
            return "Unauthorized: \(msg)"
        }
    }
}

// MARK: - Service Kinds

/// Canonical supervised service kinds managed by ``DaemonSupervisor`` and
/// configured declaratively inside `daemon.json`.
public enum DaemonServiceKind: String, CaseIterable, Codable, Hashable, Sendable {
    case afpServer = "afp_server"
    case printServer = "print_server"
    case airPrintBridge = "airprint_bridge"
    case router = "router"
    case p2p = "p2p"
    case backup = "backup"
    case netboot = "netboot"
    case retroProxy = "retro_proxy"
    case macip = "macip"
    case arap = "arap"
    case timeServer = "time_server"
    case chat = "chat"
    case packetMonitor = "packet_monitor"
    case mcp = "mcp"

    /// Human-readable Platinum display title for this service kind.
    public var displayName: String {
        switch self {
        case .afpServer: return "AppleShare"
        case .printServer: return "Virtual Printers (PAP / LPR)"
        case .airPrintBridge: return "AirPrint Bridge"
        case .router: return "AppleTalk Router"
        case .p2p: return "Peer Sharing"
        case .backup: return "Scheduled Backups"
        case .netboot: return "NetBoot Server"
        case .retroProxy: return "Retro Proxy & TLS Bridge"
        case .macip: return "MacIP Gateway"
        case .arap: return "Dial-In Server (ARAP / PPP)"
        case .timeServer: return "Time Server"
        case .chat: return "Chat Room"
        case .packetMonitor: return "Packet Monitor"
        case .mcp: return "MCP Server"
        }
    }

    /// Parses a service kind or common CLI/MCP alias into a canonical ``DaemonServiceKind``.
    public static func parse(_ raw: String) -> DaemonServiceKind? {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch lower {
        case "afp_server", "file_sharing", "afp", "appleshare":
            return .afpServer
        case "print_server", "print", "lpr", "pap":
            return .printServer
        case "airprint_bridge", "airprint":
            return .airPrintBridge
        case "router", "appletalk_router":
            return .router
        case "p2p", "trusted_peers":
            return .p2p
        case "backup", "backups":
            return .backup
        case "netboot":
            return .netboot
        case "retro_proxy", "proxy":
            return .retroProxy
        case "macip", "macip_gateway":
            return .macip
        case "arap", "dial_in", "ppp":
            return .arap
        case "time_server", "time", "timelord", "sntp":
            return .timeServer
        case "packet_monitor", "packets":
            return .packetMonitor
        case "mcp":
            return .mcp
        default:
            return DaemonServiceKind(rawValue: lower)
        }
    }
}

// MARK: - Remote Management Access Models

/// Role granted to a paired remote administrator.
public enum AdminRole: String, CaseIterable, Codable, Hashable, Sendable {
    /// Full supervision, service start/stop, config edits, file transfers, and protocol tunnels.
    case admin = "admin"
    /// Read-only inspection, monitoring, discovery, and read-only browsing.
    case readOnly = "read_only"

    public var displayName: String {
        switch self {
        case .admin: return "Admin"
        case .readOnly: return "Read-only"
        }
    }
}

/// An authorized remote administrator client identified by its `aft1...` peer code.
public struct AuthorizedAdminKey: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: String
    /// Bech32 `aft1...` peer code of the authorized client.
    public var peerID: String
    /// Short human-readable fingerprint (e.g., `A7F2-91C4`).
    public var fingerprint: String
    /// Human-friendly label (e.g., `"MacBook Pro"`, `"Browser Admin"`).
    public var label: String
    /// Effective permission level (`admin` or `read_only`).
    public var role: AdminRole
    public var addedAt: Date
    public var lastSeenAt: Date?

    enum CodingKeys: String, CodingKey {
        case id
        case peerID = "peer_id"
        case fingerprint
        case label
        case role
        case addedAt = "added_at"
        case lastSeenAt = "last_seen_at"
    }

    public init(
        id: String = UUID().uuidString,
        peerID: String,
        fingerprint: String,
        label: String,
        role: AdminRole = .admin,
        addedAt: Date = Date(),
        lastSeenAt: Date? = nil
    ) {
        self.id = id
        self.peerID = peerID
        self.fingerprint = fingerprint
        self.label = label
        self.role = role
        self.addedAt = addedAt
        self.lastSeenAt = lastSeenAt
    }
}

/// A pending single-use `aftadmin1...` pairing invite persisted on the daemon.
///
/// The plaintext 256-bit `oneTimeSecret` is never persisted and never sent. The daemon keeps
/// the lowercase hex `SHA256(oneTimeSecret)` digest, which is also the HMAC key that a pairing
/// proof is checked against (``AdminPairingAuthority/computeHMACProof(oneTimeSecret:clientPublicKey:daemonPublicKey:nonce:)``).
/// Anyone who reads the digest while the invite is valid could pair with it, so `daemon.json`
/// is written with mode `0600` and the digest is never returned to a remote client. The entry
/// is burned on the first valid proof.
public struct PendingAdminInvite: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: String
    /// Lowercase hex SHA-256 digest of the 256-bit one-time pairing secret.
    public var secretHashHex: String
    public var role: AdminRole
    public var label: String
    public var createdAt: Date
    public var expiresAt: Date

    enum CodingKeys: String, CodingKey {
        case id
        case secretHashHex = "secret_hash_hex"
        case role
        case label
        case createdAt = "created_at"
        case expiresAt = "expires_at"
    }

    public init(
        id: String = UUID().uuidString,
        secretHashHex: String,
        role: AdminRole = .admin,
        label: String = "",
        createdAt: Date = Date(),
        expiresAt: Date
    ) {
        self.id = id
        self.secretHashHex = secretHashHex
        self.role = role
        self.label = label
        self.createdAt = createdAt
        self.expiresAt = expiresAt
    }

    public func isExpired(at date: Date = Date()) -> Bool {
        date >= expiresAt
    }
}

/// TLS certificate mode for the optional air-gapped LAN HTTPS/WSS fallback listener.
public enum RemoteTLSMode: String, CaseIterable, Codable, Hashable, Sendable {
    case autoSelfSigned = "auto_self_signed"
    case customCertificate = "custom_certificate"
    case behindReverseProxy = "behind_reverse_proxy"

    public var displayName: String {
        switch self {
        case .autoSelfSigned: return "Auto Self-Signed"
        case .customCertificate: return "Custom Certificate"
        case .behindReverseProxy: return "Behind Reverse Proxy"
        }
    }
}

/// Optional air-gapped LAN HTTPS/WSS fallback configuration (`--listen`).
public struct RemoteLANFallbackConfig: Codable, Equatable, Hashable, Sendable {
    public static let defaultPort: UInt16 = 8749

    public var enabled: Bool
    public var bindHost: String
    public var port: UInt16
    public var tlsMode: RemoteTLSMode
    public var certificatePath: String?
    public var privateKeyPath: String?
    public var serveBrowserAdminGUI: Bool

    enum CodingKeys: String, CodingKey {
        case enabled
        case bindHost = "bind_host"
        case port
        case tlsMode = "tls_mode"
        case certificatePath = "certificate_path"
        case privateKeyPath = "private_key_path"
        case serveBrowserAdminGUI = "serve_browser_admin_gui"
    }

    public init(
        enabled: Bool = false,
        bindHost: String = "127.0.0.1",
        port: UInt16 = RemoteLANFallbackConfig.defaultPort,
        tlsMode: RemoteTLSMode = .autoSelfSigned,
        certificatePath: String? = nil,
        privateKeyPath: String? = nil,
        serveBrowserAdminGUI: Bool = true
    ) {
        self.enabled = enabled
        self.bindHost = bindHost
        self.port = port
        self.tlsMode = tlsMode
        self.certificatePath = certificatePath
        self.privateKeyPath = privateKeyPath
        self.serveBrowserAdminGUI = serveBrowserAdminGUI
    }
}

/// Remote management configuration block inside `daemon.json`.
public struct DaemonRemoteManagementConfig: Codable, Equatable, Hashable, Sendable {
    public var enabled: Bool
    public var allowP2P: Bool
    public var allowMCPTunneling: Bool
    public var lanFallback: RemoteLANFallbackConfig
    /// Optional allow-list of host directories browsable via remote folder picker.
    /// When empty, defaults to the daemon user's home directory and configured share roots.
    public var allowedBrowseRoots: [String]
    public var authorizedAdmins: [AuthorizedAdminKey]
    public var pendingInvites: [PendingAdminInvite]

    enum CodingKeys: String, CodingKey {
        case enabled
        case allowP2P = "allow_p2p"
        case allowMCPTunneling = "allow_mcp_tunneling"
        case lanFallback = "lan_fallback"
        case allowedBrowseRoots = "allowed_browse_roots"
        case authorizedAdmins = "authorized_admins"
        case pendingInvites = "pending_invites"
    }

    public init(
        enabled: Bool = true,
        allowP2P: Bool = true,
        allowMCPTunneling: Bool = true,
        lanFallback: RemoteLANFallbackConfig = RemoteLANFallbackConfig(),
        allowedBrowseRoots: [String] = [],
        authorizedAdmins: [AuthorizedAdminKey] = [],
        pendingInvites: [PendingAdminInvite] = []
    ) {
        self.enabled = enabled
        self.allowP2P = allowP2P
        self.allowMCPTunneling = allowMCPTunneling
        self.lanFallback = lanFallback
        self.allowedBrowseRoots = allowedBrowseRoots
        self.authorizedAdmins = authorizedAdmins
        self.pendingInvites = pendingInvites
    }
}

// MARK: - Declarative Service Configuration

/// Declarative entry for a single supervised service in `daemon.json`.
public struct DaemonServiceConfig: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: String
    public var kind: DaemonServiceKind
    public var enabled: Bool
    /// Whether the daemon tries again, with a growing delay, when the service could not start.
    public var autoRestart: Bool
    public var config: [String: DaemonValue]

    enum CodingKeys: String, CodingKey {
        case id
        case kind
        case enabled
        case autoRestart = "auto_restart"
        case config
    }

    public init(
        id: String,
        kind: DaemonServiceKind,
        enabled: Bool = true,
        autoRestart: Bool = true,
        config: [String: DaemonValue] = [:]
    ) {
        self.id = id
        self.kind = kind
        self.enabled = enabled
        self.autoRestart = autoRestart
        self.config = config
    }

    /// People write `daemon.json` by hand, so everything with a default may be left out.
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try values.decode(String.self, forKey: .id),
            kind: try values.decode(DaemonServiceKind.self, forKey: .kind),
            enabled: try values.decodeIfPresent(Bool.self, forKey: .enabled) ?? true,
            autoRestart: try values.decodeIfPresent(Bool.self, forKey: .autoRestart) ?? true,
            config: try values.decodeIfPresent([String: DaemonValue].self, forKey: .config) ?? [:]
        )
    }
}

// MARK: - Secret Redaction

/// Removes literal secrets from service configurations before they leave the daemon.
///
/// `daemon.json` may hold a password in the clear (`auth_pass`, `password`, ...) or inside an
/// `afp://user:password@host` URL. Status and configuration queries show the setup, never the
/// secret, for every role. Vault key names (`*_secret`) and variable names (`*_env`) are
/// references and stay readable.
public enum DaemonSecretRedactor {
    /// Text shown in place of a secret.
    public static let placeholder = "<redacted>"

    /// Returns `value` with every literal secret at any depth replaced by ``placeholder``.
    public static func redact(_ value: DaemonValue) -> DaemonValue {
        switch value {
        case .object(let dict): return .object(redact(dict))
        case .array(let items): return .array(items.map(redact))
        case .string(let text): return .string(redactURLPassword(text))
        default: return value
        }
    }

    /// Returns `config` with every literal secret at any depth replaced by ``placeholder``.
    public static func redact(_ config: [String: DaemonValue]) -> [String: DaemonValue] {
        var out: [String: DaemonValue] = [:]
        for (key, value) in config {
            switch value {
            case .string(let text) where isSecretField(key) && !text.isEmpty:
                out[key] = .string(placeholder)
            case .string(let text) where key.lowercased() == "turn_server":
                out[key] = .string(redactTURNPassword(text))
            case .int, .double, .bytes:
                out[key] = isSecretField(key) ? .string(placeholder) : value
            default:
                out[key] = redact(value)
            }
        }
        return out
    }

    /// Whether a field holds the secret itself, rather than a reference to it or a setting about it.
    private static func isSecretField(_ key: String) -> Bool {
        let lower = key.lowercased()
        return ["pass", "password", "passphrase", "token", "api_key", "private_key", "secret"].contains { name in
            lower == name || (name != "secret" && lower.hasSuffix("_" + name))
        }
    }

    /// Replaces the password part of a URL's user information (RFC 3986 section 3.2.1), and the
    /// passwords in its query (`afp://host/volume?volpass=...`, ``RemoteAFPProxyConfig/parse(_:)``).
    private static func redactURLPassword(_ text: String) -> String {
        if text.drop(while: \.isWhitespace).lowercased().hasPrefix("turn") { return redactTURNPassword(text) }
        guard text.contains("://"), text.contains("@") || text.contains("?") else { return text }
        guard var components = URLComponents(string: text) else { return placeholder }
        func isSecret(_ item: URLQueryItem) -> Bool {
            let name = item.name.lowercased()
            return item.value?.isEmpty == false && (name == "volpass" || isSecretField(name))
        }
        let items = components.queryItems ?? []
        guard components.password != nil || items.contains(where: isSecret) else { return text }
        if components.password != nil { components.password = "redacted" }
        if items.contains(where: isSecret) {
            components.queryItems = items.map { isSecret($0) ? URLQueryItem(name: $0.name, value: "redacted") : $0 }
        }
        return components.string ?? placeholder
    }

    /// Replaces the password in `turn:user:password@host:port`, the form that `TURNServerConfig.parseAddress(_:)`
    /// reads. It has no slashes, so it is not a URL with user information, and the `turn:` may be missing.
    private static func redactTURNPassword(_ text: String) -> String {
        guard let at = text.lastIndex(of: "@") else { return text }
        let scheme = text.range(of: "turn:", options: [.caseInsensitive, .anchored])
            ?? text.range(of: "turns:", options: [.caseInsensitive, .anchored])
        guard let colon = text[(scheme?.upperBound ?? text.startIndex)..<at].firstIndex(of: ":") else { return text }
        return text[...colon] + "redacted" + text[at...]
    }
}

// MARK: - Versioned `daemon.json` Root Schema

/// Root versioned configuration document (`daemon.json`) consumed by
/// ``DaemonSupervisor`` and `aft daemon`.
public struct DaemonConfig: Codable, Equatable, Sendable {
    /// Current `daemon.json` schema version.
    public static let currentSchemaVersion: Int = 1

    public var schemaVersion: Int
    public var hostName: String
    public var hostID: String
    public var defaultInterface: String?
    public var defaultTransport: String?
    public var defaultReceiveInterface: String?
    public var credentialsPath: String?
    public var credentialsKeyPath: String?
    public var statusFilePath: String?
    public var remoteManagement: DaemonRemoteManagementConfig
    public var services: [DaemonServiceConfig]

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case hostName = "host_name"
        case hostID = "host_id"
        case defaultInterface = "default_interface"
        case defaultTransport = "default_transport"
        case defaultReceiveInterface = "default_receive_interface"
        case credentialsPath = "credentials_path"
        case credentialsKeyPath = "credentials_key_path"
        case statusFilePath = "status_file_path"
        case remoteManagement = "remote_management"
        case services
    }

    public init(
        schemaVersion: Int = DaemonConfig.currentSchemaVersion,
        hostName: String = DaemonConfig.defaultHostName(),
        hostID: String = UUID().uuidString,
        defaultInterface: String? = nil,
        defaultTransport: String? = nil,
        defaultReceiveInterface: String? = nil,
        credentialsPath: String? = nil,
        credentialsKeyPath: String? = nil,
        statusFilePath: String? = nil,
        remoteManagement: DaemonRemoteManagementConfig = DaemonRemoteManagementConfig(),
        services: [DaemonServiceConfig] = []
    ) {
        self.schemaVersion = schemaVersion
        self.hostName = hostName
        self.hostID = hostID
        self.defaultInterface = defaultInterface
        self.defaultTransport = defaultTransport
        self.defaultReceiveInterface = defaultReceiveInterface
        self.credentialsPath = credentialsPath
        self.credentialsKeyPath = credentialsKeyPath
        self.statusFilePath = statusFilePath
        self.remoteManagement = remoteManagement
        self.services = services
    }

    public static func defaultHostName() -> String {
        ComputerName.system
    }

    /// Returns this configuration as it may be shown to a remote client: no literal service
    /// passwords, and no invite verifiers (``PendingAdminInvite/secretHashHex``), which are
    /// enough to pair with this daemon.
    public func redactedForRemoteClients() -> DaemonConfig {
        var copy = self
        copy.services = services.map { service in
            var shown = service
            shown.config = DaemonSecretRedactor.redact(service.config)
            return shown
        }
        copy.remoteManagement.pendingInvites = remoteManagement.pendingInvites.map { invite in
            var shown = invite
            shown.secretHashHex = ""
            return shown
        }
        return copy
    }

    /// Validates structural invariants of the configuration before starting or saving.
    public func validate() throws {
        guard schemaVersion >= 1 && schemaVersion <= Self.currentSchemaVersion else {
            throw DaemonError.unsupportedSchemaVersion(
                found: schemaVersion,
                supported: Self.currentSchemaVersion
            )
        }
        let trimmedHost = hostName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty else {
            throw DaemonError.invalidConfig("'host_name' must not be empty.")
        }
        let trimmedID = hostID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedID.isEmpty else {
            throw DaemonError.invalidConfig("'host_id' must not be empty.")
        }
        var seenIDs: Set<String> = []
        for svc in services {
            let sid = svc.id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !sid.isEmpty else {
                throw DaemonError.invalidConfig("Every service entry must have a non-empty 'id'.")
            }
            guard seenIDs.insert(sid).inserted else {
                throw DaemonError.invalidConfig("Duplicate service id '\(sid)' in daemon.json.")
            }
        }
        if remoteManagement.lanFallback.enabled {
            guard remoteManagement.lanFallback.port >= 1 else {
                throw DaemonError.invalidConfig("remote_management.lan_fallback.port must be >= 1.")
            }
            if remoteManagement.lanFallback.tlsMode == .customCertificate {
                guard let cert = remoteManagement.lanFallback.certificatePath, !cert.isEmpty,
                      let key = remoteManagement.lanFallback.privateKeyPath, !key.isEmpty else {
                    throw DaemonError.invalidConfig("custom_certificate TLS mode requires both certificate_path and private_key_path.")
                }
            }
        }
    }
}

// MARK: - Host Capabilities & Runtime Status

/// Capability matrix advertised by a daemon host to native and Browser Admin GUI clients.
///
/// Drives runtime capability gating in `AfterTalkGUI` (including `AfterTalkGUI.wasm`,
/// which un-hides NetBoot, MCP, AirPrint, and Linux FUSE UIs when attached to a
/// remote host reporting those capabilities).
public struct DaemonHostCapabilities: Codable, Equatable, Hashable, Sendable {
    public var platform: String
    public var hostName: String
    public var hostID: String
    public var afterTalkVersion: String
    public var supportsEtherTalk: Bool
    public var supportsNetBoot: Bool
    public var supportsAirPrint: Bool
    public var supportsFUSE: Bool
    public var supportsFSKit: Bool
    public var supportsMCPTunnel: Bool
    public var supportsP2P: Bool
    public var supportsLANFallback: Bool
    public var supportedServiceKinds: [DaemonServiceKind]

    enum CodingKeys: String, CodingKey {
        case platform
        case hostName = "host_name"
        case hostID = "host_id"
        case afterTalkVersion = "aftertalk_version"
        case supportsEtherTalk = "supports_ethertalk"
        case supportsNetBoot = "supports_netboot"
        case supportsAirPrint = "supports_airprint"
        case supportsFUSE = "supports_fuse"
        case supportsFSKit = "supports_fskit"
        case supportsMCPTunnel = "supports_mcp_tunnel"
        case supportsP2P = "supports_p2p"
        case supportsLANFallback = "supports_lan_fallback"
        case supportedServiceKinds = "supported_service_kinds"
    }

    public init(
        platform: String,
        hostName: String,
        hostID: String,
        afterTalkVersion: String,
        supportsEtherTalk: Bool = true,
        supportsNetBoot: Bool = true,
        supportsAirPrint: Bool = true,
        supportsFUSE: Bool = false,
        supportsFSKit: Bool = false,
        supportsMCPTunnel: Bool = true,
        supportsP2P: Bool = true,
        supportsLANFallback: Bool = true,
        supportedServiceKinds: [DaemonServiceKind] = DaemonServiceKind.allCases
    ) {
        self.platform = platform
        self.hostName = hostName
        self.hostID = hostID
        self.afterTalkVersion = afterTalkVersion
        self.supportsEtherTalk = supportsEtherTalk
        self.supportsNetBoot = supportsNetBoot
        self.supportsAirPrint = supportsAirPrint
        self.supportsFUSE = supportsFUSE
        self.supportsFSKit = supportsFSKit
        self.supportsMCPTunnel = supportsMCPTunnel
        self.supportsP2P = supportsP2P
        self.supportsLANFallback = supportsLANFallback
        self.supportedServiceKinds = supportedServiceKinds
    }

    /// Probes the current local host platform capabilities.
    public static func currentHost(
        hostName: String,
        hostID: String,
        version: String = "1.0.0",
        allowMCPTunnel: Bool = true,
        allowP2P: Bool = true,
        lanFallbackEnabled: Bool = false
    ) -> DaemonHostCapabilities {
        #if os(macOS)
        return DaemonHostCapabilities(
            platform: "macOS",
            hostName: hostName,
            hostID: hostID,
            afterTalkVersion: version,
            supportsEtherTalk: true,
            supportsNetBoot: true,
            supportsAirPrint: true,
            supportsFUSE: false,
            supportsFSKit: true,
            supportsMCPTunnel: allowMCPTunnel,
            supportsP2P: allowP2P,
            supportsLANFallback: lanFallbackEnabled
        )
        #elseif os(Linux)
        return DaemonHostCapabilities(
            platform: "Linux",
            hostName: hostName,
            hostID: hostID,
            afterTalkVersion: version,
            supportsEtherTalk: true,
            supportsNetBoot: true,
            supportsAirPrint: true,
            supportsFUSE: true,
            supportsFSKit: false,
            supportsMCPTunnel: allowMCPTunnel,
            supportsP2P: allowP2P,
            supportsLANFallback: lanFallbackEnabled
        )
        #else
        return DaemonHostCapabilities(
            platform: "WASI",
            hostName: hostName,
            hostID: hostID,
            afterTalkVersion: version,
            supportsEtherTalk: false,
            supportsNetBoot: false,
            supportsAirPrint: false,
            supportsFUSE: false,
            supportsFSKit: false,
            supportsMCPTunnel: false,
            supportsP2P: true,
            supportsLANFallback: false
        )
        #endif
    }
}

/// Lifecycle state of an individual supervised service.
public enum DaemonServiceState: String, Codable, Equatable, Hashable, Sendable {
    case stopped
    case starting
    case running
    case failed
}

/// Summary of one supervised service returned in status queries and snapshots.
public struct DaemonServiceSummary: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var kind: DaemonServiceKind
    public var state: DaemonServiceState
    public var startedAt: Date?
    public var restartCount: Int
    public var lastError: String?
    public var details: [String: DaemonValue]

    enum CodingKeys: String, CodingKey {
        case id
        case kind
        case state
        case startedAt = "started_at"
        case restartCount = "restart_count"
        case lastError = "last_error"
        case details
    }

    public init(
        id: String,
        kind: DaemonServiceKind,
        state: DaemonServiceState,
        startedAt: Date? = nil,
        restartCount: Int = 0,
        lastError: String? = nil,
        details: [String: DaemonValue] = [:]
    ) {
        self.id = id
        self.kind = kind
        self.state = state
        self.startedAt = startedAt
        self.restartCount = restartCount
        self.lastError = lastError
        self.details = details
    }
}

/// Complete runtime status snapshot written to the daemon status file and
/// returned over remote control queries.
public struct DaemonRuntimeStatus: Codable, Equatable, Sendable {
    public var hostName: String
    public var hostID: String
    public var pid: Int32
    public var version: String
    public var platform: String
    public var startedAt: Date
    public var updatedAt: Date
    public var configPath: String?
    public var p2pPeerCode: String?
    public var p2pFingerprint: String?
    public var capabilities: DaemonHostCapabilities
    public var services: [DaemonServiceSummary]

    enum CodingKeys: String, CodingKey {
        case hostName = "host_name"
        case hostID = "host_id"
        case pid
        case version
        case platform
        case startedAt = "started_at"
        case updatedAt = "updated_at"
        case configPath = "config_path"
        case p2pPeerCode = "p2p_peer_code"
        case p2pFingerprint = "p2p_fingerprint"
        case capabilities
        case services
    }

    public init(
        hostName: String,
        hostID: String,
        pid: Int32,
        version: String,
        platform: String,
        startedAt: Date,
        updatedAt: Date = Date(),
        configPath: String? = nil,
        p2pPeerCode: String? = nil,
        p2pFingerprint: String? = nil,
        capabilities: DaemonHostCapabilities,
        services: [DaemonServiceSummary]
    ) {
        self.hostName = hostName
        self.hostID = hostID
        self.pid = pid
        self.version = version
        self.platform = platform
        self.startedAt = startedAt
        self.updatedAt = updatedAt
        self.configPath = configPath
        self.p2pPeerCode = p2pPeerCode
        self.p2pFingerprint = p2pFingerprint
        self.capabilities = capabilities
        self.services = services
    }
}

/// Per-service startup outcome returned by ``DaemonSupervisor/startConfiguredServices()``.
public struct DaemonServiceStartResult: Codable, Equatable, Sendable {
    public var id: String
    public var kind: DaemonServiceKind
    public var started: Bool
    public var error: String?

    public init(id: String, kind: DaemonServiceKind, started: Bool, error: String? = nil) {
        self.id = id
        self.kind = kind
        self.started = started
        self.error = error
    }
}

/// Summary of changes applied by ``DaemonSupervisor/reloadConfig(_:)``.
public struct DaemonReloadResult: Codable, Equatable, Sendable {
    public var stoppedIDs: [String]
    public var startedIDs: [String]
    public var failed: [String: String]

    public init(stoppedIDs: [String] = [], startedIDs: [String] = [], failed: [String: String] = [:]) {
        self.stoppedIDs = stoppedIDs
        self.startedIDs = startedIDs
        self.failed = failed
    }
}
