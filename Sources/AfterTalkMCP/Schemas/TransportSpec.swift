// TransportSpec.swift
// AfterTalkMCP
//
// Unified transport, credential, and virtual-filesystem (FileTarget) schemas
// shared across all AfterTalkMCP tools and resources.

#if !os(WASI)
public import Foundation
public import AppleTalkCore
import AFPProtocol
import AFPSession
import AfterTalkClient
import ClassicMacArchives
public import Shared
import Utilities

// MARK: - Unified TransportSpec

/// Unified transport specification accepted by all AppleTalk, AFP, PAP, and PPC tools.
///
/// Omitting `transport` (or individual fields) inherits the active `AfterTalkGUI`
/// settings when attached, or CLI defaults (`--default-interface` / `--default-transport`).
public struct TransportSpec: Codable, Equatable, Sendable {
    public var type: String?
    public var host: String?
    public var port: UInt16?
    public var interface: String?
    public var ltoudpGroup: String?
    public var aurpPeer: String?
    public var aurpLocalPort: UInt16?
    public var localNode: UInt8?
    public var peerID: String?
    public var serialDevice: String?

    enum CodingKeys: String, CodingKey {
        case type
        case host
        case port
        case interface
        case ltoudpGroup = "ltoudp_group"
        case aurpPeer = "aurp_peer"
        case aurpLocalPort = "aurp_local_port"
        case localNode = "local_node"
        case peerID = "peer_id"
        case serialDevice = "serial_device"
    }

    public init(
        type: String? = nil,
        host: String? = nil,
        port: UInt16? = nil,
        interface: String? = nil,
        ltoudpGroup: String? = nil,
        aurpPeer: String? = nil,
        aurpLocalPort: UInt16? = nil,
        localNode: UInt8? = nil,
        peerID: String? = nil,
        serialDevice: String? = nil
    ) {
        self.type = type
        self.host = host
        self.port = port
        self.interface = interface
        self.ltoudpGroup = ltoudpGroup
        self.aurpPeer = aurpPeer
        self.aurpLocalPort = aurpLocalPort
        self.localNode = localNode
        self.peerID = peerID
        self.serialDevice = serialDevice
    }

    /// Resolves this specification to an AfterTalk ``NetworkTransport`` plus optional
    /// target ``AppleTalkAddress`` (required for AppleTalk transports when connecting).
    public func resolveNetworkTransport(
        defaultInterface: String? = nil,
        defaultTransportType: String? = nil
    ) throws -> (transport: NetworkTransport, serverAddress: AppleTalkAddress?) {
        let inferredType: String
        if let explicit = type?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !explicit.isEmpty {
            inferredType = explicit
        } else if let aurp = aurpPeer, !aurp.isEmpty {
            inferredType = "aurp"
        } else if let serial = serialDevice, !serial.isEmpty {
            inferredType = "tashtalk"
        } else if let group = ltoudpGroup, !group.isEmpty {
            inferredType = "ltoudp"
        } else if let iface = interface, UDPEthernetSpec.isUDPEthernetInterface(iface) {
            inferredType = "ethertalk"
        } else if let h = host, !h.isEmpty {
            inferredType = NetworkInterfaces.detectTransport(from: h)
        } else if let def = defaultTransportType?.lowercased(), !def.isEmpty {
            inferredType = def
        } else {
            inferredType = "ethertalk"
        }

        let parsedAddress: AppleTalkAddress? = host.flatMap { try? AddressParser.parseAddress($0) }

        switch inferredType {
        case "tcp":
            guard let host, !host.isEmpty else {
                throw AfterTalkMCPError.invalidArgument("TCP transport requires 'host'.")
            }
            return (.tcp(host: host, port: port ?? 548), nil)

        case "ethertalk", "appletalk":
            let iface = interface ?? defaultInterface ?? NetworkInterfaces.defaultEthernetInterface()
            return (.etherTalk(interface: iface), parsedAddress)

        case "ltoudp":
            if let spec = ltoudpGroup, let parsed = LToUDPConstants.parseSpec(spec) {
                return (.ltoUDP(group: parsed.group, port: parsed.port), parsedAddress)
            }
            return (.ltoUDP(), parsedAddress)

        case "aurp":
            guard let aurpSpec = aurpPeer, let parsed = AURPConstants.parseSpec(aurpSpec) else {
                throw AfterTalkMCPError.invalidArgument("AURP transport requires 'aurp_peer' (host[:port]).")
            }
            return (.aurp(peerHost: parsed.peerHost, peerPort: parsed.peerPort, localPort: aurpLocalPort ?? AURPConstants.defaultPort), parsedAddress)

        case "tashtalk":
            let rawDev = serialDevice?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let rawDev, !rawDev.isEmpty {
                let normalized = TashTalkConstants.isAutoSpec(rawDev)
                    ? TashTalkConstants.autoDeviceToken
                    : (TashTalkConstants.parseSpec(rawDev) ?? rawDev)
                return (.tashTalk(device: normalized), parsedAddress)
            }
            return (.tashTalk(device: TashTalkConstants.autoDeviceToken), parsedAddress)

        default:
            throw AfterTalkMCPError.invalidArgument("Unsupported transport type '\(inferredType)'. Expected tcp, ethertalk, ltoudp, aurp, tashtalk, bonjour, slp, or p2p.")
        }
    }
}

// MARK: - Credential Reference

/// Credential reference designed to keep plaintext secrets out of LLM prompts.
public struct CredentialRef: Codable, Equatable, Sendable {
    public var mode: String?
    public var username: String?
    public var password: String?
    public var passwordEnv: String?
    public var volumePassword: String?
    public var volumePasswordEnv: String?
    /// Send the login password unencrypted (AFP) or reversibly scrambled (Timbuktu) if the server accepts nothing else.
    public var allowCleartextPassword: Bool?

    enum CodingKeys: String, CodingKey {
        case mode
        case username
        case password
        case passwordEnv = "password_env"
        case volumePassword = "volume_password"
        case volumePasswordEnv = "volume_password_env"
        case allowCleartextPassword = "allow_cleartext_password"
    }

    public init(
        mode: String? = nil,
        username: String? = nil,
        password: String? = nil,
        passwordEnv: String? = nil,
        volumePassword: String? = nil,
        volumePasswordEnv: String? = nil,
        allowCleartextPassword: Bool? = nil
    ) {
        self.allowCleartextPassword = allowCleartextPassword
        self.mode = mode
        self.username = username
        self.password = password
        self.passwordEnv = passwordEnv
        self.volumePassword = volumePassword
        self.volumePasswordEnv = volumePasswordEnv
    }

    /// Resolves effective `(username, password, isGuest)` checking explicit values,
    /// `password_env`, the macOS Keychain (`AFPKeychainStore`), the passwords saved by the desktop app
    /// for the same user (`SavedPasswordStore`), and `AFTERTALK_PASSWORD` for mode `env`.
    /// Without a password source the password is empty; nothing stored is sent unless asked for.
    public func resolve(serverKey: String? = nil) -> (username: String?, password: String?, isGuest: Bool) {
        resolve(serverKey: serverKey, savedPasswords: .app)
    }

    func resolve(
        serverKey: String?, savedPasswords: SavedPasswordStore
    ) -> (username: String?, password: String?, isGuest: Bool) {
        let lowerMode = mode?.lowercased()
        if lowerMode == "guest" {
            return (nil, nil, true)
        }

        let effectiveUser = username?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let user = effectiveUser, !user.isEmpty else {
            return (nil, nil, true)
        }

        if let p = password, !p.isEmpty {
            return (user, p, false)
        }
        if let envName = passwordEnv, !envName.isEmpty {
            // Tool calls reject such a name earlier (`validatePasswordSources()`).
            return (user, Self.environmentPassword(named: envName) ?? "", false)
        }
        guard MCPStoredSecrets.areAllowed else { return (user, "", false) }
        if let key = serverKey {
            #if os(macOS)
            if let kc = AFPKeychainStore.loadPassword(serverKey: key, username: user) {
                return (user, kc, false)
            }
            #endif
            if let saved = savedPasswords.loginPassword(serverKey: key, username: user) {
                return (user, saved, false)
            }
        }
        return (user, defaultEnvironmentPassword ?? "", false)
    }

    /// `AFTERTALK_PASSWORD`, only when the caller asked for it with mode `env`.
    private var defaultEnvironmentPassword: String? {
        mode?.lowercased() == "env" ? Self.environmentPassword(named: "AFTERTALK_PASSWORD") : nil
    }

    private static func environmentPassword(named name: String) -> String? {
        guard MCPStoredSecrets.areAllowed, MCPCredentialEnvironment.isAllowed(name) else { return nil }
        return ProcessInfo.processInfo.environment[name]
    }

    /// Resolves the password for services that have no user name (classic Network Assistant):
    /// `password`, then `password_env`, then `AFTERTALK_PASSWORD` for mode `env`. `nil` in guest mode.
    public func passwordWithoutUsername() -> String? {
        if mode?.lowercased() == "guest" { return nil }
        if let password, !password.isEmpty { return password }
        if let envName = passwordEnv, !envName.isEmpty {
            return Self.environmentPassword(named: envName)
        }
        return defaultEnvironmentPassword
    }

    /// Throws when these credentials ask for a stored password that the call may not use
    /// (``MCPStoredSecrets``), or when `password_env` or `volume_password_env` names a variable that MCP
    /// clients may not read or that is not set, rather than silently signing in with a different password.
    public func validatePasswordSources() throws {
        if password?.isEmpty ?? true, let mode = mode?.lowercased() {
            if ["env", "saved", "keychain"].contains(mode) {
                try MCPStoredSecrets.require(for: "credentials.mode '\(mode)'")
            }
            if mode == "env", passwordEnv?.isEmpty ?? true {
                _ = try MCPCredentialEnvironment.value(named: "AFTERTALK_PASSWORD", argument: "credentials.mode 'env'")
            }
        }
        if password?.isEmpty ?? true, let name = passwordEnv, !name.isEmpty {
            _ = try MCPCredentialEnvironment.value(named: name, argument: "password_env")
        }
        if volumePassword?.isEmpty ?? true, let name = volumePasswordEnv, !name.isEmpty {
            _ = try MCPCredentialEnvironment.value(named: name, argument: "volume_password_env")
        }
    }

    /// Resolves an optional AFP volume password from explicit field, env var, or the stored passwords.
    public func resolveVolumePassword(serverKey: String? = nil, volumeName: String? = nil) -> String? {
        resolveVolumePassword(serverKey: serverKey, volumeName: volumeName, savedPasswords: .app)
    }

    func resolveVolumePassword(
        serverKey: String?, volumeName: String?, savedPasswords: SavedPasswordStore
    ) -> String? {
        if let vp = volumePassword, !vp.isEmpty { return vp }
        if let envName = volumePasswordEnv, !envName.isEmpty,
           let val = Self.environmentPassword(named: envName) {
            return val
        }
        guard MCPStoredSecrets.areAllowed else { return nil }
        guard let key = serverKey, volumeName != nil else { return nil }
        #if os(macOS)
        if let volumeName, let kc = AFPKeychainStore.loadVolumePassword(serverKey: key, volumeName: volumeName) {
            return kc
        }
        #endif
        return savedPasswords.load(.volume, account: key)
    }
}

// MARK: - Unified FileTarget (Classic Mac VFS Target)

/// Unified Classic Mac virtual-filesystem target supporting live AFP volumes,
/// local files (with macOS named resource forks / Linux AppleDouble sidecars),
/// HFS/Disk Copy/NDIF disk images, and MacBinary/BinHex/StuffIt archives.
public indirect enum FileTarget: Codable, Equatable, Sendable {
    case afp(sessionID: String, volume: String?, path: String)
    case local(path: String)
    case diskImage(source: FileTarget, path: String)
    case archive(source: FileTarget, path: String?)

    enum CodingKeys: String, CodingKey {
        case kind
        case sessionID = "session_id"
        case volume
        case path
        case source
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try c.decode(String.self, forKey: .kind).lowercased()
        switch kind {
        case "afp":
            let sessionID = try c.decode(String.self, forKey: .sessionID)
            let volume = try c.decodeIfPresent(String.self, forKey: .volume)
            let path = try c.decodeIfPresent(String.self, forKey: .path) ?? "/"
            self = .afp(sessionID: sessionID, volume: volume, path: path)
        case "local":
            let path = try c.decode(String.self, forKey: .path)
            self = .local(path: path)
        case "disk_image", "diskimage":
            let source = try c.decode(FileTarget.self, forKey: .source)
            let path = try c.decodeIfPresent(String.self, forKey: .path) ?? "/"
            self = .diskImage(source: source, path: path)
        case "archive":
            let source = try c.decode(FileTarget.self, forKey: .source)
            let path = try c.decodeIfPresent(String.self, forKey: .path)
            self = .archive(source: source, path: path)
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .kind,
                in: c,
                debugDescription: "Unknown FileTarget kind '\(kind)'. Expected afp, local, disk_image, or archive."
            )
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .afp(let sessionID, let volume, let path):
            try c.encode("afp", forKey: .kind)
            try c.encode(sessionID, forKey: .sessionID)
            try c.encodeIfPresent(volume, forKey: .volume)
            try c.encode(path, forKey: .path)
        case .local(let path):
            try c.encode("local", forKey: .kind)
            try c.encode(path, forKey: .path)
        case .diskImage(let source, let path):
            try c.encode("disk_image", forKey: .kind)
            try c.encode(source, forKey: .source)
            try c.encode(path, forKey: .path)
        case .archive(let source, let path):
            try c.encode("archive", forKey: .kind)
            try c.encode(source, forKey: .source)
            try c.encodeIfPresent(path, forKey: .path)
        }
    }
}

// MARK: - Classic Mac Path Normalization Helper

/// Turns both Unix `/` paths and Classic Mac HFS `:` paths into the exact names of the items on the
/// way from the volume root.
///
/// A Mac name may contain "/". It is written as ":" in a slash path (``AFPPath/names(inTyped:)``) and
/// as it is in an HFS path.
public enum MCPPathNormalizer {
    /// Normalizes a user/LLM-supplied AFP or HFS path (accepting both `/System Folder/Finder`
    /// and `Macintosh HD:System Folder:Finder`).
    ///
    /// A path is an HFS path when it starts with the volume's name and ":", or has a ":" but no "/".
    public static func normalizeComponents(_ rawPath: String, volumeName: String? = nil) -> [String] {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "/" || trimmed == ":" || trimmed == "." {
            return []
        }

        let colonParts = trimmed.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        let startsWithVolume = colonParts.count > 1
            && volumeName.map { colonParts[0].caseInsensitiveCompare($0) == .orderedSame } ?? false
        var names: [String]
        if startsWithVolume || (!trimmed.contains("/") && colonParts.count > 1) {
            names = colonParts.dropFirst(startsWithVolume ? 1 : 0).filter { !$0.isEmpty }
        } else {
            names = AFPPath.names(inTyped: trimmed)
            if trimmed.hasPrefix("/"), let vol = volumeName, let first = names.first,
               first.caseInsensitiveCompare(vol) == .orderedSame {
                names.removeFirst()
            }
        }
        return names.filter { $0 != "." }
    }

    /// Formats a path as ``slashPath(components:)`` does.
    public static func slashPath(_ rawPath: String, volumeName: String? = nil) -> String {
        slashPath(components: normalizeComponents(rawPath, volumeName: volumeName))
    }

    /// Formats exact names as an AFP relative path (or `"/"` for volume root) that means the same when
    /// it comes back. With a ":" in it, it starts with "/", so it is not taken for an HFS path.
    /// After a "/" the volume's name may come first (``normalizeComponents(_:volumeName:)``), so it is
    /// added for a folder that has the same name as its volume.
    public static func slashPath(components: [String], volumeName: String? = nil) -> String {
        let path = components.map(AFPPath.typed).joined(separator: "/")
        guard path.isEmpty || path.contains(":") else { return path }
        if let volumeName, let first = components.first, first.caseInsensitiveCompare(volumeName) == .orderedSame {
            return "/" + AFPPath.typed(volumeName) + "/" + path
        }
        return "/" + path
    }

    /// Formats Classic Mac HFS colon path (e.g. `"Macintosh HD:System Folder:Finder"`).
    public static func hfsPath(volumeName: String, components: [String], isDirectory: Bool = false) -> String {
        if components.isEmpty {
            return "\(volumeName):"
        }
        let body = "\(volumeName):\(components.joined(separator: ":"))"
        return isDirectory ? "\(body):" : body
    }

    /// Expands `~` in local host paths.
    public static func expandLocalPath(_ path: String) -> String {
        (path as NSString).expandingTildeInPath
    }
}

// MARK: - AfterTalkMCP Error

/// Structured error type surfaced by AfterTalkMCP backends and tools.
public enum AfterTalkMCPError: Error, LocalizedError, Sendable {
    case invalidArgument(String)
    case readOnlyMode(String)
    case sessionNotFound(String)
    case serviceNotFound(String)
    case notSupported(String)
    case guiNotAttached
    case approvalDenied(String)
    case accessDenied(String)
    case operationFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidArgument(let msg): return "Invalid argument: \(msg)"
        case .readOnlyMode(let op): return "Operation '\(op)' is disabled because AfterTalkMCP is running in read-only mode."
        case .sessionNotFound(let id): return "AFP session '\(id)' not found. Call afp_connect or inspect aftertalk://sessions."
        case .serviceNotFound(let id): return "Managed service '\(id)' not found. Call service_list or inspect aftertalk://services."
        case .notSupported(let msg): return "Not supported: \(msg)"
        case .guiNotAttached: return "This tool requires AfterTalkMCP to be attached to a running AfterTalk desktop app instance."
        case .approvalDenied(let msg): return "MCP client approval denied: \(msg)"
        case .accessDenied(let msg): return "Access denied: \(msg)"
        case .operationFailed(let msg): return msg
        }
    }
}
#endif
