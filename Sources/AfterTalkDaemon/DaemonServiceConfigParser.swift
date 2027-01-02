// DaemonServiceConfigParser.swift
// AfterTalkDaemon
//
// The one parser of service configurations: `daemon.json`, remote daemon management,
// `StandaloneMCPBackend` and, through `MCPServiceConfigParser`, the desktop app's MCP
// server. Each caller decides with a `ServiceSecretSource` where passwords may come
// from. Every default and validation rule is that of the service's own library.

#if !os(WASI)

public import Foundation
public import AfterTalkClient
public import AfterTalkChat
import Shared
import AFPSession
import AppleTalkCore
public import AFPServer
public import AppleTalkRouter
public import ARAPServer
public import MacIPGateway
public import NetBootServer
public import PAPProtocol
public import AirPrintBridge
public import RetroProxy
public import TimeServer
import Utilities

/// Strongly-typed parsers translating `[String: DaemonValue]` service configs
/// into each AfterTalk library's canonical configuration type.
public enum DaemonServiceConfigParser {

    /// Resolves the password of an account that this host will accept logins for.
    ///
    /// An account without a password would let anyone in under that name, so a missing or empty
    /// password is a configuration error. Guest access has its own explicit `allow_guest` switch.
    private static func requiredAccountPassword(
        _ cfg: [String: DaemonValue],
        field: String,
        username: String,
        secrets: ServiceSecretSource
    ) throws -> String {
        guard let password = try secrets.value(of: field, in: cfg) else {
            throw DaemonError.invalidArgument(
                "User '\(username)' has no password. Set '\(field)', '\(field)_secret' or '\(field)_env', or use 'allow_guest' for access without a password."
            )
        }
        return password
    }

    // MARK: Checked Numbers

    /// Largest accepted `quota_mb`: the byte count (`MiB << 20`) must stay inside `UInt64`.
    static let maximumQuotaMegabytes = UInt64.max >> 20

    /// Converts a configuration or RPC number to `T`, or fails with the field name and range.
    ///
    /// `T(value)` traps on an out-of-range value, so one bad number in `daemon.json` or in a
    /// `startService` request would stop the process and every service in it.
    ///
    /// - Returns: `nil` when the field is absent or JSON `null`.
    static func optionalInteger<T: FixedWidthInteger & Sendable>(
        _ value: DaemonValue?,
        _ field: String,
        in range: ClosedRange<T> = T.min...T.max
    ) throws -> T? {
        guard let value, !value.isNull else { return nil }
        guard let raw = value.intValue, let exact = T(exactly: raw), range.contains(exact) else {
            let shown: String
            switch value {
            case .int(let i): shown = String(i)
            case .double(let d): shown = String(d)
            case .string(let s): shown = "'\(s)'"
            default: shown = "value"
            }
            // The limits of `Int` mean nothing to the reader.
            let expected = T.self == Int.self && range == T.min...T.max
                ? "a whole number" : "a whole number from \(range.lowerBound) to \(range.upperBound)"
            throw DaemonError.invalidArgument("Invalid \(field) \(shown); expected \(expected).")
        }
        return exact
    }

    /// The value of a field that has two names. JSON `null` counts as absent, so the other name is used.
    static func firstSet(_ preferred: DaemonValue?, _ other: DaemonValue?) -> DaemonValue? {
        if let preferred, !preferred.isNull { return preferred }
        return other
    }

    /// ``optionalInteger(_:_:in:)`` with a default for an absent field.
    static func integer<T: FixedWidthInteger & Sendable>(
        _ value: DaemonValue?,
        _ field: String,
        default fallback: T,
        in range: ClosedRange<T> = T.min...T.max
    ) throws -> T {
        try optionalInteger(value, field, in: range) ?? fallback
    }

    /// Reads a `quota_mb` field. Zero or a negative number means "no quota".
    public static func quotaMegabytes(_ value: DaemonValue?) throws -> UInt64? {
        guard let raw: Int = try optionalInteger(value, "quota_mb"), raw > 0 else { return nil }
        guard UInt64(raw) <= maximumQuotaMegabytes else {
            throw DaemonError.invalidArgument("Invalid quota_mb \(raw); the largest supported quota is \(maximumQuotaMegabytes) MB.")
        }
        return UInt64(raw)
    }

    // MARK: 1. AFP Server

    /// Settings of an AFP server that apply to each volume that does not set its own.
    public struct AFPVolumeDefaults: Sendable {
        var readOnly = false
        var guestWrite = false
        var timeMachine = false
        var quotaMegabytes: UInt64?
        var legacyVolumeSizeCap = AFPLegacyVolumeSizeCap.none
        var autoRestoreTypeCreator = false

        /// No server settings: a volume that is added to a running server.
        public init() {}

        init(server cfg: [String: DaemonValue]) throws {
            readOnly = cfg["read_only"]?.boolValue ?? false
            guestWrite = cfg["guest_write"]?.boolValue ?? false
            timeMachine = cfg["time_machine"]?.boolValue ?? false
            quotaMegabytes = try DaemonServiceConfigParser.quotaMegabytes(cfg["quota_mb"])
            legacyVolumeSizeCap = try DaemonServiceConfigParser.legacyVolumeCap(cfg["legacy_volume_cap"]) ?? .none
            autoRestoreTypeCreator = cfg["fix_a_fork"]?.boolValue ?? false
        }
    }

    /// Reads a `legacy_volume_cap` field. `nil` when it is absent.
    public static func legacyVolumeCap(_ value: DaemonValue?) throws -> AFPLegacyVolumeSizeCap? {
        guard let raw = value?.stringValue else { return nil }
        guard let cap = AFPLegacyVolumeSizeCap.parse(raw) else {
            throw DaemonError.invalidArgument("Invalid legacy_volume_cap '\(raw)'. Expected 'none', '2gb', or '4gb'.")
        }
        return cap
    }

    /// Reads one volume: a folder, a disk image, or a volume of another AFP server.
    ///
    /// The name of a folder or disk image is empty when the configuration has none. The result can
    /// hold the passwords for another server; saving it leaves them out.
    public static func parseVolume(
        _ obj: [String: DaemonValue],
        defaults: AFPVolumeDefaults = AFPVolumeDefaults(),
        secrets: ServiceSecretSource
    ) throws -> AFPSharedVolumeConfig {
        let explicitKind = obj["kind"]?.stringValue?.lowercased()
        if explicitKind == "remote_afp" || explicitKind == "proxy" || obj["host"] != nil || obj["url"] != nil {
            return try parseProxyVolumeValue(.object(obj), defaults: defaults, secrets: secrets)
        }
        let imagePath = nonBlank(obj["image_path"])
        guard let rawPath = imagePath ?? nonBlank(obj["local_path"]) ?? nonBlank(obj["path"]) else {
            throw DaemonError.invalidArgument("A volume requires 'local_path', 'image_path', or remote AFP 'host'+'volume' or 'url'.")
        }
        let path = DaemonConfigStore.expandPath(rawPath)
        let isDiskImage = imagePath != nil
            || explicitKind == "disk_image"
            || explicitKind == "image"
            || obj["image"]?.boolValue == true
            || obj["is_disk_image"]?.boolValue == true
            || AFPVolumeFactory.isDiskImageFile(at: path)
        // Zero is an answer too: this volume has no quota although the server's default is one.
        // Disk images are read-only and never use a quota, so theirs is not read at all.
        let quota: UInt64? = if isDiskImage {
            nil
        } else if let value = obj["quota_mb"], !value.isNull {
            try quotaMegabytes(value)
        } else {
            defaults.quotaMegabytes
        }
        let isReadOnly = obj["read_only"]?.boolValue ?? defaults.readOnly
        return AFPSharedVolumeConfig(
            name: nonBlank(obj["name"]) ?? "",
            path: path,
            kind: isDiskImage ? .diskImage : .folder,
            p2pAudience: peerAudience(obj) ?? .localLANOnly,
            isReadOnly: isReadOnly,
            isTimeMachineTarget: !isReadOnly && (obj["time_machine"]?.boolValue ?? defaults.timeMachine),
            quotaMegabytes: quota,
            legacyVolumeSizeCap: try legacyVolumeCap(obj["legacy_volume_cap"]) ?? defaults.legacyVolumeSizeCap,
            autoRestoreTypeCreator: obj["fix_a_fork"]?.boolValue ?? defaults.autoRestoreTypeCreator,
            guestReadOnly: !(obj["guest_write"]?.boolValue ?? defaults.guestWrite)
        )
    }

    /// Which peers may open the volume: `p2p_audience`, or `nil` without a known value.
    static func peerAudience(_ obj: [String: DaemonValue]) -> AFPP2PAudience? {
        obj["p2p_audience"]?.stringValue.flatMap(AFPP2PAudience.init(rawValue:))
    }

    /// A text field without surrounding white space. `nil` when nothing is left.
    private static func nonBlank(_ value: DaemonValue?) -> String? {
        guard let text = value?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }

    /// Names neither the URL nor what is wrong in it. A URL that cannot be read may still have a password in it, and
    /// read-only administrators and the log get to see this.
    private static let unreadableProxyURL = DaemonError.invalidArgument(
        "The URL of a remote AppleShare volume cannot be read. Expected afp://user:password@host:port/volume, with special characters percent-encoded."
    )

    /// Reads a volume of another AFP server: an `afp://` URL, or an object with `url` or with
    /// `host` and `volume`.
    public static func parseProxyVolumeValue(
        _ value: DaemonValue,
        defaults: AFPVolumeDefaults = AFPVolumeDefaults(),
        secrets: ServiceSecretSource
    ) throws -> AFPSharedVolumeConfig {
        if let rawURL = value.stringValue, !rawURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            var remote = try remoteVolume(fromURL: rawURL)
            if defaults.readOnly { remote.isReadOnly = true }
            return AFPSharedVolumeConfig(
                name: remote.effectiveDisplayName,
                path: remote.formattedURL(includeCredentials: false),
                kind: .remoteAFP,
                isReadOnly: remote.isReadOnly,
                legacyVolumeSizeCap: defaults.legacyVolumeSizeCap,
                remoteAFPConfig: remote,
                guestReadOnly: !defaults.guestWrite
            )
        }

        guard let obj = value.objectValue else {
            throw DaemonError.invalidArgument("Each proxy_volumes entry must be an afp:// URL string or {host, volume, port?, display_name?, username?, password?, read_only?, guest_write?, allow_cleartext_password?}.")
        }

        let legacyCap = try legacyVolumeCap(obj["legacy_volume_cap"]) ?? defaults.legacyVolumeSizeCap
        let guestWrite = obj["guest_write"]?.boolValue ?? defaults.guestWrite
        let remote = if let rawURL = obj["url"]?.stringValue,
                        !rawURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            try remoteVolume(fromURL: rawURL, overriddenBy: obj, defaults: defaults, secrets: secrets)
        } else {
            try remoteVolume(fromFields: obj, defaults: defaults, secrets: secrets)
        }
        return AFPSharedVolumeConfig(
            name: remote.effectiveDisplayName,
            path: remote.formattedURL(includeCredentials: false),
            kind: .remoteAFP,
            p2pAudience: peerAudience(obj) ?? .localLANOnly,
            isReadOnly: remote.isReadOnly,
            legacyVolumeSizeCap: legacyCap,
            remoteAFPConfig: remote,
            guestReadOnly: !guestWrite
        )
    }

    private static func remoteVolume(fromURL rawURL: String) throws -> RemoteAFPProxyConfig {
        do {
            return try RemoteAFPProxyConfig.parse(rawURL)
        } catch {
            throw unreadableProxyURL
        }
    }

    /// Reads a volume given by its URL. Fields beside the URL replace what the URL says.
    private static func remoteVolume(
        fromURL rawURL: String,
        overriddenBy obj: [String: DaemonValue],
        defaults: AFPVolumeDefaults,
        secrets: ServiceSecretSource
    ) throws -> RemoteAFPProxyConfig {
        var remote = try remoteVolume(fromURL: rawURL)
        if let displayName = nonBlank((obj["display_name"]?.stringValue ?? obj["name"]?.stringValue).map(DaemonValue.string)) {
            remote.displayName = displayName
        }
        if let readOnly = obj["read_only"]?.boolValue {
            remote.isReadOnly = readOnly
        } else if defaults.readOnly {
            remote.isReadOnly = true
        }
        if let password = try secrets.value(of: "password", in: obj) {
            remote.password = password
        }
        if let password = try secrets.value(of: "volume_password", in: obj) {
            remote.volumePassword = password
        }
        if let allowCleartext = obj["allow_cleartext_password"]?.boolValue {
            remote.allowCleartextPassword = allowCleartext
        }
        return remote
    }

    /// Reads a volume given by `host` and `volume`.
    private static func remoteVolume(
        fromFields obj: [String: DaemonValue],
        defaults: AFPVolumeDefaults,
        secrets: ServiceSecretSource
    ) throws -> RemoteAFPProxyConfig {
        guard let host = nonBlank(obj["host"]) else {
            throw DaemonError.invalidArgument("Each proxy_volumes object requires a non-empty 'host'.")
        }
        guard let volume = nonBlank(obj["volume"]) else {
            throw DaemonError.invalidArgument("Each proxy_volumes object requires a non-empty 'volume'.")
        }
        let port: UInt16 = try integer(obj["port"], "proxy_volumes port", default: RemoteAFPProxyConfig.defaultPort, in: 1...UInt16.max)
        let displayName = (obj["display_name"]?.stringValue ?? obj["name"]?.stringValue ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let username = nonBlank(obj["username"]) ?? ""
        return RemoteAFPProxyConfig(
            host: host,
            port: port,
            remoteVolume: volume,
            displayName: displayName,
            isGuest: obj["guest"]?.boolValue ?? username.isEmpty,
            username: username,
            password: try secrets.value(of: "password", in: obj),
            volumePassword: try secrets.value(of: "volume_password", in: obj),
            isReadOnly: obj["read_only"]?.boolValue ?? defaults.readOnly,
            allowCleartextPassword: obj["allow_cleartext_password"]?.boolValue
        )
    }

    /// The checked settings of the file server.
    public struct ParsedAFPServerConfig: Sendable {
        public let config: AFPServerConfig
        public let volumes: [AFPSharedVolumeConfig]
        public let primaryAuthUser: String?
        public let primaryAuthPassword: String
        public let allowChangePassword: Bool
        public let transportSpec: DaemonTransportSpec?
    }

    public static func parseAFPServer(
        _ cfg: [String: DaemonValue],
        requireVolumes: Bool = true,
        secrets: ServiceSecretSource
    ) throws -> ParsedAFPServerConfig {
        let serverName = cfg["server_name"]?.stringValue ?? AFPServerConfig.Defaults.serverName
        let volumeDefaults = try AFPVolumeDefaults(server: cfg)

        let macEncoding = try macEncoding(cfg)
        let unicodeNormalization = try unicodeNormalization(cfg)
        let transportUAMPolicy = try transportUAMPolicy(cfg)
        let parsedVolumes = try parseVolumeList(cfg["volumes"], defaults: volumeDefaults, secrets: secrets)
            + parseImageList(cfg["images"])
            + parseProxyVolumeList(cfg["proxy_volumes"], defaults: volumeDefaults, secrets: secrets)
        if requireVolumes && parsedVolumes.isEmpty {
            throw DaemonError.invalidArgument("afp_server requires config.volumes, config.images, or config.proxy_volumes.")
        }

        var transportSpec = try appleTalkTransport(cfg["transport"], interface: cfg["interface"]?.stringValue)
        // An address of its own without a type means TCP, as everywhere a transport is read.
        let isTCPOnly = transportSpec?.type?.lowercased() == "tcp"
            || transportSpec == DaemonTransportSpec(host: transportSpec?.host, port: transportSpec?.port)
            && transportSpec?.host.map(NetworkInterfaces.detectTransport(from:)) == "tcp"
        let tcpSpec = isTCPOnly ? transportSpec : nil
        let enableAppleTalk = cfg["enable_appletalk"]?.boolValue ?? !isTCPOnly
        let enableTCP = cfg["enable_tcp"]?.boolValue ?? true
        if isTCPOnly { transportSpec = nil }

        let tcpHost = cfg["tcp_host"]?.stringValue ?? tcpSpec?.host ?? AFPServerConfig.Defaults.tcpHost
        let tcpPort = try integer(cfg["tcp_port"], "tcp_port", default: tcpSpec?.port ?? AFPServerConfig.Defaults.tcpPort)
        let enableBonjour = cfg["enable_bonjour"]?.boolValue ?? AFPServerConfig.Defaults.enableBonjour
        let enableSLP = cfg["enable_slp"]?.boolValue ?? AFPServerConfig.Defaults.enableSLP
        let slpPort = try integer(cfg["slp_port"], "slp_port", default: AFPServerConfig.Defaults.slpPort)
        let allowGuest = cfg["allow_guest"]?.boolValue ?? AFPServerConfig.Defaults.allowGuest
        let allowChangePassword = cfg["allow_change_password"]?.boolValue ?? AFPServerConfig.Defaults.allowChangePassword
        let minPasswordLength = try integer(cfg["minimum_password_length"], "minimum_password_length", default: AFPServerConfig.Defaults.minimumPasswordLength)
        let disallowSamePassword = cfg["disallow_same_password"]?.boolValue ?? AFPServerConfig.Defaults.disallowSamePassword
        let loginMessage = cfg["login_message"]?.stringValue ?? AFPServerConfig.Defaults.loginMessage
        let machineType = cfg["machine_type"]?.stringValue ?? AFPServerConfig.Defaults.machineType

        let accounts = try parseAFPAccounts(cfg, allowChangePassword: allowChangePassword, secrets: secrets)
        let users = accounts.users
        if cfg["allow_change_password"]?.boolValue == true, !users.contains(where: \.canChangePassword) {
            throw DaemonError.invalidArgument(
                "'allow_change_password' needs an account with its password in the credential vault ('auth_pass_secret' or 'password_secret') under a key that nothing else uses, so that a new one can be saved."
            )
        }
        if !allowGuest && users.isEmpty {
            throw DaemonError.invalidArgument("afp_server requires 'auth_user' or 'users' when 'allow_guest' is false.")
        }

        let config = AFPServerConfig.build(
            serverName: serverName,
            enableAppleTalk: enableAppleTalk,
            enableTCP: enableTCP,
            tcpHost: tcpHost,
            tcpPort: tcpPort,
            enableBonjour: enableBonjour,
            enableSLP: enableSLP,
            slpPort: slpPort,
            machineType: machineType,
            transportUAMPolicy: transportUAMPolicy,
            macEncoding: macEncoding,
            unicodeNormalization: unicodeNormalization,
            allowGuest: allowGuest,
            users: users,
            allowChangePassword: allowChangePassword,
            savePassword: { username, password in
                guard let key = accounts.savedKey(username),
                      let text = MacRomanCodec.decode(Data(password)) else {
                    throw DaemonError.operationFailed("The password of this account cannot be saved.")
                }
                try await secrets.save(text, forKey: key)
            },
            minimumPasswordLength: minPasswordLength,
            disallowSamePassword: disallowSamePassword,
            loginMessage: loginMessage
        )

        return ParsedAFPServerConfig(
            config: config,
            volumes: parsedVolumes,
            primaryAuthUser: users.first?.username,
            primaryAuthPassword: users.first?.password ?? "",
            allowChangePassword: allowChangePassword,
            transportSpec: transportSpec
        )
    }

    private static func macEncoding(_ cfg: [String: DaemonValue]) throws -> MacScriptEncoding {
        guard let raw = cfg["mac_encoding"]?.stringValue else { return AFPServerConfig.Defaults.macEncoding }
        guard let parsed = MacScriptEncoding.parse(raw) else {
            throw DaemonError.invalidArgument("Invalid mac_encoding '\(raw)'. Expected 'macroman' or 'shift-jis'.")
        }
        return parsed
    }

    private static func unicodeNormalization(_ cfg: [String: DaemonValue]) throws -> AFPUnicodeNormalization {
        guard let raw = cfg["unicode_normalization"]?.stringValue else { return AFPServerConfig.Defaults.unicodeNormalization }
        guard let parsed = AFPUnicodeNormalization.parse(raw) else {
            throw DaemonError.invalidArgument("Invalid unicode_normalization '\(raw)'. Expected 'nfc', 'nfd', or 'preserve'.")
        }
        return parsed
    }

    /// Reads which ways to log in each network offers: the preset `uam_policy`, then the lists for
    /// single networks, which replace what the preset says.
    private static func transportUAMPolicy(_ cfg: [String: DaemonValue]) throws -> AFPTransportUAMPolicy {
        var policy: AFPTransportUAMPolicy = AFPServerConfig.Defaults.transportUAMPolicy
        if let rawPreset = cfg["uam_policy"]?.stringValue {
            guard let parsed = AFPTransportUAMPolicy.preset(named: rawPreset) else {
                throw DaemonError.invalidArgument("Invalid uam_policy '\(rawPreset)'. Expected 'uniform' (no cleartext passwords over TCP), 'all', 'strict-tcp', or 'modern-tcp'.")
            }
            policy = parsed
        }
        if let atList = Self.parseUAMValue(cfg["appletalk_uams"]) {
            policy.localTalkUAMs = atList
            policy.etherTalkUAMs = atList
        } else if cfg["appletalk_uams"] != nil {
            throw DaemonError.invalidArgument("Invalid appletalk_uams list. Expected UAM names (guest, cleartext, randnum, 2way, dhcast128, dhx2).")
        }
        if let ltList = Self.parseUAMValue(cfg["localtalk_uams"]) {
            policy.localTalkUAMs = ltList
        } else if cfg["localtalk_uams"] != nil {
            throw DaemonError.invalidArgument("Invalid localtalk_uams list.")
        }
        if let etList = Self.parseUAMValue(cfg["ethertalk_uams"]) {
            policy.etherTalkUAMs = etList
        } else if cfg["ethertalk_uams"] != nil {
            throw DaemonError.invalidArgument("Invalid ethertalk_uams list.")
        }
        if let tcpList = Self.parseUAMValue(cfg["tcp_uams"]) {
            policy.tcpUAMs = tcpList
        } else if cfg["tcp_uams"] != nil {
            throw DaemonError.invalidArgument("Invalid tcp_uams list.")
        }
        return policy
    }

    private static func parseVolumeList(
        _ value: DaemonValue?,
        defaults volumeDefaults: AFPVolumeDefaults,
        secrets: ServiceSecretSource
    ) throws -> [AFPSharedVolumeConfig] {
        var volumes: [AFPSharedVolumeConfig] = []
        for v in value?.arrayValue ?? [] {
            guard let obj = v.objectValue else {
                throw DaemonError.invalidArgument("Each volume entry must be an object with 'local_path', 'image_path', or remote AFP proxy fields.")
            }
            let volume = try parseVolume(obj, defaults: volumeDefaults, secrets: secrets)
            guard volume.kind != .folder || !volume.name.isEmpty else {
                throw DaemonError.invalidArgument("Each folder volume entry requires 'local_path' and 'name'.")
            }
            volumes.append(volume)
        }
        return volumes
    }

    /// Reads `images`: disk image files, each given by its path or by an object.
    private static func parseImageList(_ value: DaemonValue?) throws -> [AFPSharedVolumeConfig] {
        var volumes: [AFPSharedVolumeConfig] = []
        for entry in value?.arrayValue ?? [] {
            if let str = entry.stringValue, !str.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let (imgPath, explicitName) = AFPVolumeFactory.parseImageSpec(str)
                volumes.append(AFPSharedVolumeConfig(
                    name: explicitName ?? "",
                    path: DaemonConfigStore.expandPath(imgPath),
                    kind: .diskImage,
                    isReadOnly: true
                ))
            } else if let obj = entry.objectValue,
                      let rawPath = obj["image_path"]?.stringValue ?? obj["local_path"]?.stringValue ?? obj["path"]?.stringValue,
                      !rawPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let volName = obj["name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                volumes.append(AFPSharedVolumeConfig(
                    name: volName,
                    path: DaemonConfigStore.expandPath(rawPath),
                    kind: .diskImage,
                    isReadOnly: true
                ))
            } else {
                throw DaemonError.invalidArgument("Each entry in config.images must be a file path string or {image_path|path, name?}.")
            }
        }
        return volumes
    }

    private static func parseProxyVolumeList(
        _ value: DaemonValue?,
        defaults volumeDefaults: AFPVolumeDefaults,
        secrets: ServiceSecretSource
    ) throws -> [AFPSharedVolumeConfig] {
        var volumes: [AFPSharedVolumeConfig] = []
        for (index, entry) in (value?.arrayValue ?? []).enumerated() {
            do {
                volumes.append(try parseProxyVolumeValue(entry, defaults: volumeDefaults, secrets: secrets))
            } catch {
                throw DaemonError.invalidArgument("Entry \(index + 1) of proxy_volumes: \(error.localizedDescription)")
            }
        }
        return volumes
    }

    /// Reads the accounts of an AFP server: `auth_user`, then those in `users`.
    ///
    /// - Returns: The accounts, and the vault key under which a user's changed password is saved.
    private static func parseAFPAccounts(
        _ cfg: [String: DaemonValue],
        allowChangePassword: Bool,
        secrets: ServiceSecretSource
    ) throws -> (users: [AFPServerUser], savedKey: @Sendable (String) -> String?) {
        let authUserRaw = cfg["auth_user"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let authUser: String? = authUserRaw.isEmpty ? nil : authUserRaw
        let authPass = try authUser.map {
            try requiredAccountPassword(cfg, field: "auth_pass", username: $0, secrets: secrets)
        } ?? ""

        // Where a password that a user changes is saved: the vault key of the account, if it has one.
        var savedKeys: [(username: String, key: String?)] = []
        if let authUser { savedKeys.append((authUser, secrets.vaultKey(of: "auth_pass", in: cfg, service: cfg))) }
        var extraUsers: [(username: String, password: String)] = []
        if let usersArr = cfg["users"]?.arrayValue {
            for item in usersArr {
                guard let obj = item.objectValue,
                      let u = obj["username"]?.stringValue, !u.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    continue
                }
                let p = try requiredAccountPassword(obj, field: "password", username: u, secrets: secrets)
                extraUsers.append((username: u, password: p))
                savedKeys.append((
                    u.trimmingCharacters(in: .whitespacesAndNewlines),
                    secrets.vaultKey(of: "password", in: obj, service: cfg)
                ))
            }
        }

        // Of two entries for one user the first counts, as in `makeUsers`.
        let savedKey: @Sendable (String) -> String? = { [savedKeys] username in
            savedKeys.first { MacRomanFastRelString.equal($0.username, username) }?.key
        }
        let users = AFPServerConfig.makeUsers(
            username: authUser,
            password: authPass,
            additional: extraUsers
        ).map { user in
            var user = user
            user.canChangePassword = allowChangePassword && savedKey(user.username) != nil
            return user
        }
        return (users, savedKey)
    }

    // MARK: 2. Retro Proxy & TLS Bridge

    /// The checked settings of the web proxy for old browsers.
    public struct ParsedRetroProxyConfig: Sendable {
        public let enableHTTP: Bool
        public let httpConfig: RetroHTTPProxyConfiguration
        public let enableTLS: Bool
        /// The rules to run when `enableTLS` is set.
        public let tlsRules: [TLSBridgeForwardRule]
        public let tlsBindHost: String
    }

    public static func parseRetroProxy(_ cfg: [String: DaemonValue]) throws -> ParsedRetroProxyConfig {
        let enableHTTP = cfg["enable_http"]?.boolValue ?? true
        let enableTLS = cfg["enable_tls_bridge"]?.boolValue ?? false

        let rawMode = firstSet(cfg["mode"], cfg["transform_mode"])?.stringValue
        let transformMode: RetroTransformMode
        if let rawMode, !rawMode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard let parsed = RetroTransformMode.parse(rawMode) else {
                throw RetroProxyConfigError.invalidTransformMode(rawMode)
            }
            transformMode = parsed
        } else {
            transformMode = RetroProxyDefaults.transformMode
        }

        let httpPort = try integer(firstSet(cfg["http_port"], cfg["port"]), "http_port", default: RetroProxyDefaults.httpPort)
        let httpConfig = try RetroHTTPProxyConfiguration.build(
            bindHost: cfg["bind_host"]?.stringValue,
            port: httpPort,
            transformMode: transformMode,
            upgradeHTTPToHTTPS: cfg["upgrade_http_to_https"]?.boolValue ?? RetroProxyDefaults.upgradeHTTPToHTTPS,
            waybackDate: cfg["wayback_date"]?.stringValue,
            transcodeModernImages: cfg["transcode_modern_images"]?.boolValue ?? RetroProxyDefaults.transcodeModernImages,
            maxImageWidth: try integer(cfg["max_image_width"], "max_image_width", default: RetroProxyDefaults.maxImageWidth),
            allowInsecureUpstreamTLS: cfg["allow_insecure_upstream_tls"]?.boolValue ?? RetroProxyDefaults.allowInsecureUpstreamTLS,
            maxBodyBytes: try integer(cfg["max_body_bytes"], "max_body_bytes", default: RetroProxyDefaults.maxBodyBytes),
            connectTimeoutSeconds: try integer(cfg["connect_timeout_seconds"], "connect_timeout_seconds", default: RetroProxyDefaults.connectTimeoutSeconds, in: 0...86_400),
            waybackBaseURL: cfg["wayback_base_url"]?.stringValue
        )

        let tlsBindHost = cfg["tls_bind_host"]?.stringValue ?? RetroProxyDefaults.tlsBindHost
        let presets = cfg["tls_presets"]?.arrayValue?.compactMap(\.stringValue)
            ?? []
        let forwards = cfg["tls_forwards"]?.arrayValue?.compactMap(\.stringValue)
            ?? []
        let allowInsecureTLS = cfg["allow_insecure_tls"]?.boolValue ?? false

        let hasExplicitRules = !presets.isEmpty || !forwards.isEmpty
        let rules: [TLSBridgeForwardRule]
        if hasExplicitRules {
            rules = try TLSBridgeRuleBuilder.build(
                presets: presets,
                forwardSpecs: forwards,
                localHost: tlsBindHost,
                allowInsecureTLS: allowInsecureTLS
            )
        } else {
            rules = TLSBridgePreset.defaultRules(localHost: tlsBindHost, allowInsecureTLS: allowInsecureTLS)
        }

        return ParsedRetroProxyConfig(
            enableHTTP: enableHTTP,
            httpConfig: httpConfig,
            enableTLS: enableTLS || hasExplicitRules,
            tlsRules: rules,
            tlsBindHost: tlsBindHost
        )
    }

    // MARK: 3. Virtual Print Server (PAP + GrayShare ADSP + RFC 1179 LPR)

    /// The checked settings of the printers shared with Macs.
    public struct ParsedPrintServerConfig: Sendable {
        public let serviceConfig: PrintServerServiceConfiguration
        public let outputMode: PrintOutputMode
        public let outputModeName: String
        public let outputDirectory: URL
        public let cupsPrinterName: String?
        public let enablePAP: Bool
        public let transportSpec: DaemonTransportSpec?
    }

    public static func parsePrintServer(_ cfg: [String: DaemonValue], kind: String) throws -> ParsedPrintServerConfig {
        let lowerKind = kind.lowercased()
        let defaultEnablePAP = (lowerKind != "lpr")
        let enablePAP = cfg["enable_pap"]?.boolValue ?? defaultEnablePAP

        let lprObj = cfg["lpr"]?.objectValue
        let enableLPR = lprObj?["enabled"]?.boolValue ?? cfg["enable_lpr"]?.boolValue ?? (lowerKind == "lpr")
        let lprPort = try integer(firstSet(lprObj?["port"], cfg["lpr_port"]), "lpr_port", default: PrintServerServiceConfiguration.Defaults.lprPort)
        let lprBindHost = lprObj?["bind_host"]?.stringValue ?? cfg["lpr_bind_host"]?.stringValue

        var rawTypes: [String] = []
        if let arr = cfg["printer_types"]?.arrayValue {
            rawTypes = arr.compactMap(\.stringValue)
        } else if let single = firstSet(cfg["printer_type"], cfg["type"])?.stringValue {
            rawTypes = [single]
        }

        let serviceConfig = try PrintServerServiceConfiguration.build(
            printerName: cfg["printer_name"]?.stringValue ?? cfg["name"]?.stringValue,
            printerTypeTokens: rawTypes,
            zone: cfg["zone"]?.stringValue,
            maxConcurrentJobs: try integer(cfg["max_concurrent_jobs"], "max_concurrent_jobs", default: PrintServerServiceConfiguration.Defaults.maxConcurrentJobs),
            greenBarPaper: cfg["green_bar"]?.boolValue ?? PrintServerServiceConfiguration.Defaults.greenBarPaper,
            enableLPR: enableLPR,
            lprOnly: !enablePAP && enableLPR,
            lprBindHost: lprBindHost,
            lprPort: lprPort,
            idleStatus: cfg["idle_status"]?.stringValue,
            busyStatus: cfg["busy_status"]?.stringValue
        )

        let defaultDir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Downloads/AfterTalk Prints").path
        let outDirStr = cfg["output_dir"]?.stringValue ?? defaultDir
        let outDir = URL(fileURLWithPath: DaemonConfigStore.expandPath(outDirStr))
        let modeStr = cfg["output_mode"]?.stringValue?.lowercased() ?? "pdf"
        let cupsName = cfg["cups_printer"]?.stringValue

        let outputMode: PrintOutputMode
        switch modeStr {
        case "cups":
            guard let cups = cupsName, !cups.isEmpty else {
                throw DaemonError.invalidArgument("output_mode 'cups' requires 'cups_printer', the name of the printer.")
            }
            outputMode = .cupsPrinter(name: cups)
        case "png":
            outputMode = .savePNG(directory: outDir)
        case "raw":
            outputMode = .saveRaw(directory: outDir)
        case "postscript", "ps":
            outputMode = .savePostScript(directory: outDir)
        case "pdf":
            outputMode = .savePDF(directory: outDir)
        default:
            throw DaemonError.invalidArgument("Invalid output_mode '\(modeStr)'. Expected 'pdf', 'png', 'raw', 'ps', or 'cups'.")
        }

        return ParsedPrintServerConfig(
            serviceConfig: serviceConfig,
            outputMode: outputMode,
            outputModeName: modeStr,
            outputDirectory: outDir,
            cupsPrinterName: cupsName,
            enablePAP: enablePAP,
            transportSpec: try DaemonTransportSpec.decodeChecked(from: cfg["transport"])
        )
    }

    // MARK: 4. Time Server (TimeLord ATP + SNTP UDP 123)

    /// The checked settings of the time server.
    public struct ParsedTimeServerConfig: Sendable {
        public let serviceConfig: TimeServerServiceConfiguration
        public let transportSpec: DaemonTransportSpec?
    }

    public static func parseTimeServer(
        _ cfg: [String: DaemonValue],
        defaultEnableTimeLord: Bool = false
    ) throws -> ParsedTimeServerConfig {
        let transportSpec = try DaemonTransportSpec.decodeChecked(from: cfg["transport"])
        let enableTL = cfg["enable_timelord"]?.boolValue ?? (transportSpec != nil ? true : defaultEnableTimeLord)
        let enableSNTP = cfg["enable_sntp"]?.boolValue ?? TimeServerServiceConfiguration.Defaults.enableSNTP

        let tzMode: TimeLordTimeZoneMode
        if let rawTZ = cfg["time_zone_mode"]?.stringValue {
            tzMode = try TimeServerServiceConfiguration.parseTimeZoneMode(rawTZ)
        } else if cfg["gmt"]?.boolValue == true {
            tzMode = .gmt
        } else {
            tzMode = TimeServerServiceConfiguration.Defaults.timeZoneMode
        }

        let socket = try optionalInteger(cfg["socket"], "socket") as UInt8?
        let sntpPort = try integer(cfg["sntp_port"], "sntp_port", default: TimeServerServiceConfiguration.Defaults.sntpPort)
        let stratum = try integer(cfg["stratum"], "stratum", default: TimeServerServiceConfiguration.Defaults.sntpStratum)

        let serviceConfig = try TimeServerServiceConfiguration.build(
            enableTimeLord: enableTL,
            enableSNTP: enableSNTP,
            serverName: cfg["name"]?.stringValue ?? cfg["server_name"]?.stringValue,
            zone: cfg["zone"]?.stringValue,
            timeZoneMode: tzMode,
            socket: socket,
            sntpHost: cfg["sntp_host"]?.stringValue,
            sntpPort: sntpPort,
            sntpStratum: stratum
        )

        return ParsedTimeServerConfig(serviceConfig: serviceConfig, transportSpec: transportSpec)
    }

    // MARK: Chat room

    /// Reads a chat room: `room`, `zone`, `socket` and `transport`.
    public static func parseChat(
        _ cfg: [String: DaemonValue], computerName: String
    ) throws -> (config: ChatServerConfiguration, transportSpec: DaemonTransportSpec?) {
        do {
            var config = try ChatServerConfiguration(
                roomName: cfg["room"]?.stringValue ?? ChatServerConfiguration.defaultRoomName(forComputer: computerName),
                zone: cfg["zone"]?.stringValue ?? "*",
                socket: try optionalInteger(cfg["socket"], "socket", in: 1...254)
            )
            config.computerName = computerName
            return (config, try DaemonTransportSpec.decodeChecked(from: cfg["transport"]))
        } catch let error as ChatServerError {
            throw DaemonError.invalidArgument(error.localizedDescription)
        }
    }

    // MARK: 5. MacIP Gateway

    /// The checked settings of the MacIP gateway.
    public struct ParsedMacIPConfig: Sendable {
        public let config: MacIPGatewayConfiguration
        public let transportSpec: DaemonTransportSpec?
    }

    /// Reads `additional_host_ports` of a MacIP or dial-in service: ports on this computer that
    /// its Macs may reach besides the standard ones.
    private static func additionalHostPorts(_ cfg: [String: DaemonValue]) throws -> [UInt16] {
        guard let value = cfg["additional_host_ports"], !value.isNull else { return [] }
        let invalid = DaemonError.invalidArgument("Invalid additional_host_ports; expected a list of port numbers from 1 to 65535.")
        guard let list = value.arrayValue else { throw invalid }
        return try list.map { item in
            guard let port: UInt16 = try optionalInteger(item, "additional_host_ports", in: 1...UInt16.max) else { throw invalid }
            return port
        }
    }

    /// Reads a MacIP gateway configuration.
    ///
    /// - Parameter serviceHostPorts: Ports of the daemon's own services, which Macs behind the
    ///   gateway may reach in addition to the standard ones and `additional_host_ports`.
    public static func parseMacIP(
        _ cfg: [String: DaemonValue],
        serviceHostPorts: [UInt16] = []
    ) throws -> ParsedMacIPConfig {
        let hostPorts = try additionalHostPorts(cfg)
        let socket = try integer(cfg["socket"], "socket", default: MacIPGatewayConfiguration.Defaults.socket)
        let mtu = try integer(cfg["mtu"], "mtu", default: MacIPGatewayConfiguration.Defaults.mtu)
        let leaseDuration = cfg["lease_duration"]?.doubleValue ?? MacIPGatewayConfiguration.Defaults.leaseDuration
        guard leaseDuration.isFinite, leaseDuration >= 0 else {
            throw DaemonError.invalidArgument("Invalid lease_duration \(leaseDuration); expected a number of seconds that is not negative.")
        }
        let enableICMP = cfg["enable_icmp_proxy"]?.boolValue ?? MacIPGatewayConfiguration.Defaults.enableICMPProxy

        let mode = (cfg["mode"]?.stringValue ?? "shared").lowercased()
        guard ["shared", "direct"].contains(mode) else { throw MacIPGatewayConfigError.invalidMode(mode) }

        let config = try MacIPGatewayConfiguration.build(
            gatewayName: cfg["gateway_name"]?.stringValue ?? cfg["name"]?.stringValue,
            zone: cfg["zone"]?.stringValue,
            subnetCIDR: cfg["subnet"]?.stringValue,
            gatewayIP: cfg["gateway_ip"]?.stringValue,
            poolStart: cfg["pool_start"]?.stringValue,
            poolEnd: cfg["pool_end"]?.stringValue,
            dnsServer: cfg["dns_server"]?.stringValue,
            secondaryDNSServer: cfg["secondary_dns_server"]?.stringValue,
            socket: socket,
            mtu: mtu,
            leaseDuration: leaseDuration,
            enableICMPProxy: enableICMP,
            additionalHostPorts: hostPorts,
            serviceTCPPorts: serviceHostPorts,
            direct: mode == "direct",
            lanInterface: cfg["lan_interface"]?.stringValue
        )
        return ParsedMacIPConfig(config: config, transportSpec: try DaemonTransportSpec.decodeChecked(from: cfg["transport"]))
    }

    // MARK: 6. ARAP Dial-In Server

    /// The checked settings of the dial-in server.
    public struct ParsedARAPConfig: Sendable {
        public let config: ARAPServerConfiguration
        public let bridgePortSpecs: [String]
        public let routerServiceID: String?
        public let primaryAuthUser: String?
        public let primaryAuthPassword: String
    }

    /// Reads a dial-in configuration.
    ///
    /// - Parameter serviceHostPorts: Ports of the daemon's own services, which PPP callers may
    ///   reach in addition to the standard ones and `additional_host_ports`.
    public static func parseARAP(
        _ cfg: [String: DaemonValue],
        secrets: ServiceSecretSource,
        serviceHostPorts: [UInt16] = []
    ) throws -> ParsedARAPConfig {
        let protocolMode = try dialInProtocolMode(cfg)
        let pppAuthMode = try pppAuthMode(cfg)

        let serialPath = cfg["serial_device"]?.stringValue
        let enableSerialFlag = cfg["enable_serial"]?.boolValue
        let effectiveSerial: String? = (enableSerialFlag == false) ? nil : serialPath
        let baud = try integer(cfg["serial_baud_rate"], "serial_baud_rate", default: ARAPServerConfiguration.Defaults.serialBaudRate)
        let flowControl = cfg["serial_hardware_flow_control"]?.boolValue ?? ARAPServerConfiguration.Defaults.serialHardwareFlowControl
        let enableTCP = cfg["enable_tcp"]?.boolValue ?? (effectiveSerial == nil || cfg["tcp_port"] != nil)
        let tcpPort = try optionalInteger(cfg["tcp_port"], "tcp_port") as UInt16?
        let tcpBindHost = cfg["tcp_bind_host"]?.stringValue

        let modemMode = modemMode(cfg)

        let network = try integer(cfg["network"], "network", default: ARAPServerConfiguration.Defaults.network)
        // Unset, guests may only dial in when there are no accounts (``ARAPAuthPolicy``).
        let allowGuest = cfg["allow_guest"]?.boolValue
        let maxConnect = try integer(cfg["max_connect_time_seconds"], "max_connect_time_seconds", default: ARAPServerConfiguration.Defaults.maxConnectTimeSeconds)

        let users = try parseDialInUsers(cfg, secrets: secrets)
        let pppMRU = try integer(cfg["ppp_mru"], "ppp_mru", default: ARAPServerConfiguration.Defaults.pppMRU)
        let pppICMP = cfg["ppp_enable_icmp_proxy"]?.boolValue ?? ARAPServerConfiguration.Defaults.pppEnableICMPProxy

        let config = try ARAPServerConfiguration.build(
            protocolMode: protocolMode,
            serialDevicePath: effectiveSerial,
            serialBaudRate: baud,
            serialHardwareFlowControl: flowControl,
            tcpBindHost: tcpBindHost,
            enableTCP: enableTCP,
            tcpPort: tcpPort,
            modemMode: modemMode,
            physicalModemInit: cfg["physical_modem_init"]?.stringValue,
            network: network,
            zone: cfg["zone"]?.stringValue,
            serverName: cfg["server_name"]?.stringValue,
            allowGuest: allowGuest,
            users: users,
            maxConnectTimeSeconds: maxConnect,
            pppSubnetCIDR: cfg["ppp_subnet"]?.stringValue,
            pppGatewayIP: cfg["ppp_gateway_ip"]?.stringValue,
            pppPoolStart: cfg["ppp_pool_start"]?.stringValue,
            pppPoolEnd: cfg["ppp_pool_end"]?.stringValue,
            pppPrimaryDNS: cfg["ppp_primary_dns"]?.stringValue,
            pppSecondaryDNS: cfg["ppp_secondary_dns"]?.stringValue,
            pppAuthMode: pppAuthMode,
            pppMRU: pppMRU,
            pppEnableICMPProxy: pppICMP,
            pppAdditionalHostPorts: try additionalHostPorts(cfg),
            pppServiceTCPPorts: serviceHostPorts
        )

        let bridgeSpecs = cfg["bridge_ports"]?.arrayValue?.compactMap(\.stringValue) ?? []
        return ParsedARAPConfig(
            config: config,
            bridgePortSpecs: bridgeSpecs,
            routerServiceID: cfg["router_service_id"]?.stringValue,
            primaryAuthUser: users.first?.username,
            primaryAuthPassword: users.first?.password ?? ""
        )
    }

    private static func dialInProtocolMode(_ cfg: [String: DaemonValue]) throws -> DialInProtocolMode {
        if let raw = firstSet(cfg["protocol_mode"], cfg["mode"])?.stringValue {
            guard let parsed = DialInProtocolMode.parse(raw) else {
                throw DaemonError.invalidArgument("Invalid dial-in protocol_mode '\(raw)'. Expected 'auto', 'arap', or 'ppp'.")
            }
            return parsed
        }
        return cfg["ppp"]?.boolValue == true ? .ppp : ARAPServerConfiguration.Defaults.protocolMode
    }

    private static func pppAuthMode(_ cfg: [String: DaemonValue]) throws -> PPPAuthMode {
        guard let raw = cfg["ppp_auth_mode"]?.stringValue else { return ARAPServerConfiguration.Defaults.pppAuthMode }
        guard let parsed = PPPAuthMode.parse(raw) else {
            throw DaemonError.invalidArgument("Invalid ppp_auth_mode '\(raw)'. Expected 'auto', 'pap', 'chap', or 'none'.")
        }
        return parsed
    }

    private static func modemMode(_ cfg: [String: DaemonValue]) -> ATModemMode {
        switch cfg["modem_mode"]?.stringValue?.lowercased() {
        case "physical", "physical_modem", "physicalmodemanswer", "hayes":
            return .physicalModemAnswer
        case "direct", "raw", "directrawmnp4", "direct_raw_mnp4":
            return .directRawMNP4
        case .some:
            return .nullModemEmulator
        case nil:
            return cfg["modem_answer"]?.boolValue == true ? .physicalModemAnswer : ARAPServerConfiguration.Defaults.modemMode
        }
    }

    /// Reads who may dial in: `auth_user`, then the accounts in `users`.
    private static func parseDialInUsers(
        _ cfg: [String: DaemonValue],
        secrets: ServiceSecretSource
    ) throws -> [ARAPUserAccount] {
        var users: [ARAPUserAccount] = []
        if let authUser = cfg["auth_user"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !authUser.isEmpty {
            let authPass = try requiredAccountPassword(cfg, field: "auth_pass", username: authUser, secrets: secrets)
            users.append(ARAPUserAccount(username: authUser, password: authPass))
        }
        if let arr = cfg["users"]?.arrayValue {
            for item in arr {
                guard let obj = item.objectValue,
                      let u = obj["username"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !u.isEmpty else {
                    continue
                }
                let p = try requiredAccountPassword(obj, field: "password", username: u, secrets: secrets)
                users.append(ARAPUserAccount(username: u, password: p))
            }
        }
        return users
    }

    // MARK: 7. AppleTalk Router

    public static func parseRouter(_ cfg: [String: DaemonValue]) throws -> AppleTalkRouterConfig {
        let portValues = cfg["ports"]?.arrayValue ?? []
        var portSpecs: [String] = []
        var structuredPorts: [RouterPortConfig] = []

        for p in portValues {
            if let specStr = p.stringValue {
                portSpecs.append(specStr)
            } else if let obj = p.objectValue {
                if let specStr = obj["spec"]?.stringValue {
                    portSpecs.append(specStr)
                } else if let peer = obj["aurp_peer"]?.stringValue {
                    let localPort = try integer(obj["local_port"], "local_port", default: AppleTalkRouterConfig.Defaults.aurpLocalPort)
                    var aurpCfg = try RouterPortConfig.parseAURPPeerSpec(peer, localPort: localPort)
                    aurpCfg.passiveOnly = obj["passive_only"]?.boolValue ?? false
                    structuredPorts.append(aurpCfg)
                } else {
                    let name = obj["id"]?.stringValue.map { " '\($0)'" } ?? ""
                    guard let kindRaw = obj["kind"]?.stringValue, let kind = Self.parseRouterPortKind(kindRaw) else {
                        throw DaemonError.invalidArgument(
                            "Router port\(name) needs a valid 'kind', not '\(obj["kind"]?.stringValue ?? "")'. "
                                + "Use one of: \(RouterPortKind.allCases.map(\.rawValue).joined(separator: ", "))."
                        )
                    }
                    guard let rawIface = obj["interface"]?.stringValue else {
                        throw DaemonError.invalidArgument("Router port\(name) of kind '\(kindRaw)' needs an 'interface'.")
                    }
                    let iface: String
                    if kind == .udpEthernet, let resolved = UDPEthernetSpec.resolve(rawIface) {
                        iface = UDPEthernetSpec.isUDPEthernetInterface(rawIface)
                            ? rawIface.trimmingCharacters(in: .whitespacesAndNewlines)
                            : resolved.canonicalString
                    } else {
                        iface = rawIface
                    }
                    let seedMode = try Self.parseRouterSeedMode(obj["seed_mode"], ofPort: name)
                    let range: AppleTalkNetworkRange?
                    if let rangeStr = obj["network_range"]?.stringValue {
                        range = try RouterPortConfig.parseNetworkRange(rangeStr)
                    } else if let start: UInt16 = try optionalInteger(obj["network_start"], "network_start") {
                        let end: UInt16 = try integer(obj["network_end"], "network_end", default: start)
                        range = AppleTalkNetworkRange(start: start, end: end)
                    } else {
                        range = nil
                    }
                    let zones = obj["zones"]?.arrayValue?.compactMap(\.stringValue) ?? []
                    let preferredNode = try optionalInteger(obj["preferred_node"], "preferred_node") as UInt8?
                    let localPort = try integer(obj["local_port"], "local_port", default: AppleTalkRouterConfig.Defaults.aurpLocalPort)
                    let passiveOnly = obj["passive_only"]?.boolValue ?? false
                    let phase1Transition = obj["phase1_transition"]?.boolValue ?? false
                    let tashTalkHotplug = obj["tashtalk_hotplug"]?.boolValue ?? (cfg["tashtalk_hotplug"]?.boolValue ?? true)
                    structuredPorts.append(RouterPortConfig(
                        id: obj["id"]?.stringValue,
                        kind: kind,
                        interface: iface,
                        seedMode: seedMode,
                        networkRange: range,
                        zones: zones,
                        defaultZone: obj["default_zone"]?.stringValue,
                        preferredNode: preferredNode,
                        localPort: localPort,
                        passiveOnly: passiveOnly,
                        phase1TransitionEnabled: phase1Transition,
                        tashTalkHotplugEnabled: tashTalkHotplug
                    ))
                }
            } else {
                throw DaemonError.invalidArgument("Each entry of router config.ports must be a text or an object.")
            }
        }

        let aurpPeers = cfg["aurp_peers"]?.arrayValue?.compactMap(\.stringValue) ?? []
        let aurpLocalPort = try integer(cfg["aurp_local_port"], "aurp_local_port", default: AppleTalkRouterConfig.Defaults.aurpLocalPort)
        let aurpPassive = cfg["aurp_passive_only"]?.boolValue ?? false
        let phase1TransitionRouting = cfg["phase1_transition_routing"]?.boolValue
            ?? cfg["phase1_transition"]?.boolValue
            ?? AppleTalkRouterConfig.Defaults.phase1TransitionRouting

        var config = try AppleTalkRouterConfig.build(
            portSpecs: portSpecs,
            additionalPorts: structuredPorts,
            aurpPeers: aurpPeers,
            aurpLocalPort: aurpLocalPort,
            aurpPassiveOnly: aurpPassive,
            phase1TransitionRouting: phase1TransitionRouting
        )
        if let defaultHotplug = cfg["tashtalk_hotplug"]?.boolValue, !defaultHotplug {
            config.ports = config.ports.map { port in
                var copy = port
                if copy.kind == .tashTalk { copy.tashTalkHotplugEnabled = false }
                return copy
            }
        }
        guard !config.ports.isEmpty else {
            throw DaemonError.invalidArgument("router requires config.ports (e.g. ['vmenet0:100-105:Engineering', 'udp://127.0.0.1:15000:110-115:QEMU', 'ltoudp:200:LocalTalk']).")
        }
        return config
    }

    /// A mistake must not turn a port into a soft-seed one, which can give the network its own range and zones.
    private static func parseRouterSeedMode(_ value: DaemonValue?, ofPort name: String) throws -> RouterSeedMode {
        guard let value, value != .null else { return .softSeed }
        let raw = value.stringValue ?? ""
        // Also as the app writes them: "Non-Seed", "Soft-Seed".
        let plain = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().filter { $0 != "-" && $0 != "_" }
        guard let mode = RouterSeedMode(rawValue: plain) else {
            throw DaemonError.invalidArgument(
                "Router port\(name) needs a valid 'seed_mode', not '\(raw)'. "
                    + "Use one of: \(RouterSeedMode.allCases.map(\.rawValue).joined(separator: ", "))."
            )
        }
        return mode
    }

    private static func parseRouterPortKind(_ raw: String) -> RouterPortKind? {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let exact = RouterPortKind(rawValue: lower) {
            return exact
        }
        switch lower {
        case "udp_eth", "udpethernet", "udp-ethernet", "udp_ethernet", "qemu":
            return .udpEthernet
        default:
            return nil
        }
    }

    // MARK: 8. NetBoot 2.0 / 1.0 & Apple II (a2boot) Server

    /// The one AppleTalk network on which Apple IIs start, or `nil` for all.
    static func netBootTransport(_ cfg: [String: DaemonValue]) throws -> DaemonTransportSpec? {
        let apple2 = cfg["apple2"]?.objectValue
        return try appleTalkTransport(
            firstSet(apple2?["transport"], cfg["apple2_transport"]),
            interface: apple2?["interface"]?.stringValue ?? cfg["apple2_interface"]?.stringValue
        )
    }

    public static func parseNetBoot(
        _ cfg: [String: DaemonValue],
        secrets: ServiceSecretSource
    ) throws -> NetBootServerConfiguration {
        let defaultImagesDir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("NetBoot").path
        let imagesDir = cfg["images_dir"]?.stringValue ?? defaultImagesDir

        let nb1Obj = cfg["netboot1"]?.objectValue
        let enableNB1 = nb1Obj?["enabled"]?.boolValue ?? cfg["enable_netboot1"]?.boolValue ?? false
        let nb1Range = nb1Obj?["ip_range"]?.stringValue ?? cfg["netboot1_range"]?.stringValue
        let nb1Mask = nb1Obj?["subnet_mask"]?.stringValue ?? cfg["netboot1_mask"]?.stringValue
        let nb1Router = nb1Obj?["router"]?.stringValue ?? cfg["netboot1_router"]?.stringValue
        let nb1DNS = nb1Obj?["dns_server"]?.stringValue ?? cfg["netboot1_dns"]?.stringValue
        let nb1Lease = try integer(nb1Obj?["lease_time_seconds"], "lease_time_seconds", default: NetBootServerConfiguration.Defaults.netBoot1LeaseSeconds)

        var nb1Reservations: [String] = []
        if let arr = firstSet(nb1Obj?["reservations"], cfg["netboot1_reservations"])?.arrayValue {
            nb1Reservations = arr.compactMap(\.stringValue)
        } else if let map = firstSet(nb1Obj?["reservations"], cfg["netboot1_reservations"])?.objectValue {
            for (mac, ipVal) in map {
                if let ip = ipVal.stringValue {
                    nb1Reservations.append("\(mac)=\(ip)")
                }
            }
        }

        let a2Obj = cfg["apple2"]?.objectValue
        let enableA2 = a2Obj?["enabled"]?.boolValue ?? cfg["enable_apple2"]?.boolValue ?? false
        let a2BootDir = a2Obj?["boot_dir"]?.stringValue ?? cfg["apple2_boot_dir"]?.stringValue
        let a2Name = a2Obj?["server_name"]?.stringValue ?? cfg["apple2_server_name"]?.stringValue
        let a2Zone = a2Obj?["zone"]?.stringValue ?? cfg["apple2_zone"]?.stringValue
        let a2Socket: UInt8? = try optionalInteger(firstSet(a2Obj?["socket"], cfg["apple2_socket"]), "apple2 socket", in: 1...254)
        let a2P16Blocks = a2Obj?["prodos16_boot_blocks"]?.stringValue ?? cfg["apple2_prodos16_boot_blocks"]?.stringValue
        let a2IIeBlocks = a2Obj?["apple2e_boot_blocks"]?.stringValue ?? cfg["apple2_apple2e_boot_blocks"]?.stringValue
        let a2P16Img = a2Obj?["prodos16_image"]?.stringValue ?? cfg["apple2_prodos16_image"]?.stringValue
        let a2EnableAFP = a2Obj?["enable_afp"]?.boolValue ?? cfg["apple2_enable_afp"]?.boolValue ?? true
        let a2VolDir = a2Obj?["volume_dir"]?.stringValue ?? cfg["apple2_volume_dir"]?.stringValue
        let a2VolName = a2Obj?["volume_name"]?.stringValue ?? cfg["apple2_volume_name"]?.stringValue
        let a2AllowGuest = a2Obj?["allow_guest"]?.boolValue ?? cfg["apple2_allow_guest"]?.boolValue ?? true
        let a2AFPUsername = a2Obj?["afp_username"]?.stringValue
            ?? a2Obj?["username"]?.stringValue
            ?? cfg["apple2_afp_username"]?.stringValue
        let a2AFPPassword: String?
        if let a2Obj, let nested = try secrets.value(of: "afp_password", in: a2Obj) ?? secrets.value(of: "password", in: a2Obj) {
            a2AFPPassword = nested
        } else {
            a2AFPPassword = try secrets.value(of: "apple2_afp_password", in: cfg)
        }

        let defaultEnablePPC = !(enableA2 && cfg["images_dir"] == nil)
        let enablePPC = cfg["enable_ppc"]?.boolValue ?? defaultEnablePPC
        let shadowBytes = try optionalInteger(cfg["default_shadow_size_bytes"], "default_shadow_size_bytes")
            ?? NetBootServerConfiguration.Defaults.defaultShadowSizeBytes
        let afpPassword = try secrets.value(of: "afp_password", in: cfg)

        return try NetBootServerConfiguration.build(
            enablePowerPCNetBoot: enablePPC,
            imagesDirectoryPath: imagesDir,
            clientsDirectoryPath: cfg["clients_dir"]?.stringValue,
            serverIP: cfg["server_ip"]?.stringValue,
            bindHost: cfg["bind_host"]?.stringValue,
            tftpPort: try integer(cfg["tftp_port"], "tftp_port", default: NetBootServerConfiguration.Defaults.tftpPort),
            bsdpPort: try integer(cfg["bsdp_port"], "bsdp_port", default: NetBootServerConfiguration.Defaults.bsdpPort),
            startAFPServer: cfg["start_afp_server"]?.boolValue ?? NetBootServerConfiguration.Defaults.startAFPServer,
            afpPort: try integer(cfg["afp_port"], "afp_port", default: NetBootServerConfiguration.Defaults.afpPort),
            serverName: cfg["server_name"]?.stringValue,
            sharedVolumeName: cfg["shared_volume_name"]?.stringValue,
            shadowVolumeName: cfg["shadow_volume_name"]?.stringValue,
            afpUsername: cfg["afp_username"]?.stringValue,
            afpPassword: afpPassword,
            allowedClientMACs: cfg["allowed_macs"]?.arrayValue?.compactMap(\.stringValue) ?? [],
            defaultShadowSizeBytes: shadowBytes,
            enableNetBoot1: enableNB1,
            netBoot1IPRange: nb1Range,
            netBoot1Reservations: nb1Reservations,
            netBoot1SubnetMask: nb1Mask,
            netBoot1Router: nb1Router,
            netBoot1DNS: nb1DNS,
            netBoot1LeaseSeconds: nb1Lease,
            enableApple2: enableA2,
            apple2BootDirectoryPath: a2BootDir,
            apple2ServerName: a2Name,
            apple2Zone: a2Zone,
            apple2Socket: a2Socket,
            apple2ProDOS16BootBlocksPath: a2P16Blocks,
            apple2IIeBootBlocksPath: a2IIeBlocks,
            apple2ProDOS16ImagePath: a2P16Img,
            apple2EnableAFP: a2EnableAFP,
            apple2AFPVolumeDirectoryPath: a2VolDir,
            apple2AFPVolumeName: a2VolName,
            apple2AFPAllowGuest: a2AllowGuest,
            apple2AFPUsername: a2AFPUsername,
            apple2AFPPassword: a2AFPPassword
        )
    }

    // MARK: 9. AirPrint / IPP 2.0 Printer Bridge

    /// The checked settings of the AirPrint bridge.
    public struct ParsedAirPrintBridgeConfig: Sendable {
        public let config: AirPrintBridgeConfiguration
        public let transportSpec: DaemonTransportSpec?
        public let attachAppleTalk: Bool
    }

    public static func parseAirPrintBridge(
        _ cfg: [String: DaemonValue],
        requireActivePrinters: Bool = true
    ) throws -> ParsedAirPrintBridgeConfig {
        let bindHost = cfg["bind_host"]?.stringValue ?? AirPrintBridgeConfiguration.Defaults.bindHost
        let rawPort = cfg["port"]?.intValue ?? Int(AirPrintBridgeConfiguration.Defaults.port)
        guard rawPort >= 0 && rawPort <= Int(UInt16.max) else {
            throw AirPrintConfigError.invalidPort(rawPort)
        }
        let port = UInt16(rawPort)
        let enableBonjour = cfg["enable_bonjour"]?.boolValue ?? AirPrintBridgeConfiguration.Defaults.enableBonjour
        let zone = cfg["zone"]?.stringValue ?? AirPrintBridgeConfiguration.Defaults.zone
        let transportSpec = try appleTalkTransport(cfg["transport"], interface: cfg["interface"]?.stringValue)
        let attachAppleTalk = cfg["attach_appletalk"]?.boolValue ?? true

        var printers: [AirPrintBridgedPrinterConfig] = []
        if let arr = cfg["printers"]?.arrayValue {
            for entry in arr {
                if let str = entry.stringValue, !str.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    printers.append(AirPrintBridgedPrinterConfig(
                        displayName: str,
                        appleTalkTarget: str,
                        printerType: .laserWriter,
                        zone: zone,
                        enabled: true
                    ))
                } else if let obj = entry.objectValue {
                    // `name` is what people see. The printer may be registered under another name, so an address
                    // comes first when there is no target.
                    let address = (obj["address"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    let target = obj["target"]?.stringValue ?? obj["appletalk_target"]?.stringValue
                        ?? (address.isEmpty ? obj["name"]?.stringValue : address) ?? ""
                    guard !target.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        throw DaemonError.invalidArgument("Each airprint_bridge printer entry requires 'target', 'address' or 'name'.")
                    }
                    let displayName = obj["name"]?.stringValue ?? obj["display_name"]?.stringValue ?? target
                    let pType: ClassicPrinterType
                    if let rawType = obj["type"]?.stringValue ?? obj["printer_type"]?.stringValue {
                        guard let parsed = ClassicPrinterType.from(cliToken: rawType) ?? ClassicPrinterType.from(nbpType: rawType) else {
                            throw PrintServerConfigError.unknownPrinterType(rawType)
                        }
                        pType = parsed
                    } else {
                        pType = .laserWriter
                    }
                    printers.append(AirPrintBridgedPrinterConfig(
                        id: obj["slug"]?.stringValue ?? obj["id"]?.stringValue,
                        displayName: displayName,
                        appleTalkTarget: target,
                        printerType: pType,
                        zone: obj["zone"]?.stringValue ?? zone,
                        address: address,
                        interface: obj["interface"]?.stringValue ?? "",
                        colorSupported: obj["color"]?.boolValue ?? obj["color_supported"]?.boolValue,
                        enabled: obj["enabled"]?.boolValue ?? true
                    ))
                }
            }
        }

        let config = try AirPrintBridgeConfiguration.build(
            bindHost: bindHost,
            port: port,
            enableBonjour: enableBonjour,
            zone: zone,
            printers: printers,
            requireActivePrinters: requireActivePrinters
        )

        return ParsedAirPrintBridgeConfig(
            config: config,
            transportSpec: transportSpec,
            attachAppleTalk: attachAppleTalk
        )
    }

    // MARK: 10. Scheduled Incremental AFP Backups

    public static func parseBackupJob(
        _ dict: [String: DaemonValue],
        secrets: ServiceSecretSource
    ) throws -> (job: AFPBackupJobConfig, credentials: AFPBackupCredentials) {
        let host = (dict["host"]?.stringValue ?? dict["transport"]?.objectValue?["host"]?.stringValue ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty else {
            throw DaemonError.invalidArgument("'host' is required for a backup target.")
        }
        let rawDest = (dict["destination"]?.stringValue ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawDest.isEmpty else {
            throw DaemonError.invalidArgument("'destination' (local snapshot directory) is required for a backup target.")
        }
        let destination = DaemonConfigStore.expandPath(rawDest)

        let transportObj = dict["transport"]?.objectValue
        let transportType = (dict["transport_type"]?.stringValue
            ?? transportObj?["type"]?.stringValue
            ?? dict["transport"]?.stringValue
            ?? "tcp").lowercased()
        let port = try integer(firstSet(dict["port"], transportObj?["port"]), "port", default: UInt16(548))
        let iface = dict["interface"]?.stringValue ?? transportObj?["interface"]?.stringValue
        let localNode = try optionalInteger(firstSet(dict["local_node"], transportObj?["local_node"]), "local_node") as UInt8?
        let uam = dict["uam"]?.stringValue

        let volumeName = (dict["volume"]?.stringValue ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let subpath = (dict["subpath"]?.stringValue ?? "/")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let name = (dict["name"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName = name.isEmpty ? (volumeName.isEmpty ? host : "\(host) — \(volumeName)") : name

        let scheduleRaw = dict["schedule"]?.stringValue ?? "daily"
        guard let interval = AFPBackupScheduleInterval.parse(scheduleRaw) else {
            throw DaemonError.invalidArgument("Invalid backup schedule '\(scheduleRaw)'. Use manual, hourly, daily, or weekly.")
        }

        let username = (dict["username"]?.stringValue ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let isGuest = dict["is_guest"]?.boolValue ?? username.isEmpty

        let keep: Int? = try (optionalInteger(dict["keep"], "keep") as Int?).flatMap { $0 > 0 ? $0 : nil }
        let overdueSeconds: Double? = {
            if let hrs = dict["overdue_hours"]?.doubleValue, hrs > 0 {
                return hrs * 3600.0
            }
            if let sec = dict["overdue_after_seconds"]?.doubleValue, sec > 0 {
                return sec
            }
            return nil
        }()

        let transport = AFPBackupTransportConfig(
            transportType: transportType,
            host: host,
            port: port,
            interface: iface,
            localNode: localNode,
            uam: uam,
            savedServerKey: dict["saved_server_key"]?.stringValue
        )
        let remoteSubpath = subpath.isEmpty ? "/" : subpath
        let job = AFPBackupJobConfig(
            // Snapshots belong to a job ID, so a job without one must get the same ID after a
            // daemon restart.
            id: dict["id"]?.stringValue ?? AFPBackupJobConfig.stableID(
                transport: transport,
                username: isGuest ? "" : username,
                volumeName: volumeName,
                remoteSubpath: remoteSubpath,
                destinationPath: destination
            ),
            name: resolvedName,
            transport: transport,
            isGuest: isGuest,
            username: username,
            volumeName: volumeName,
            remoteSubpath: remoteSubpath,
            destinationPath: destination,
            interval: interval,
            enabled: dict["enabled"]?.boolValue ?? true,
            maxSnapshotsToKeep: keep,
            overdueAfterSeconds: overdueSeconds,
            includeSystemFolders: dict["include_system_folders"]?.boolValue ?? false
        )

        let loginPW = try secrets.value(of: "password", in: dict)
        let volPW = try secrets.value(of: "volume_password", in: dict)
        return (job, AFPBackupCredentials(password: loginPW, volumePassword: volPW))
    }

    // MARK: - Helpers

    /// The one AppleTalk network that a service's `transport` or `interface` names, `nil` if neither does.
    private static func appleTalkTransport(_ transport: DaemonValue?, interface: String?) throws -> DaemonTransportSpec? {
        let spec = try DaemonTransportSpec.decodeChecked(from: transport)
        guard let interface = AppleTalkDatagramOpener.given(interface) else { return spec }
        var named = spec ?? DaemonTransportSpec()
        named.interface = named.interface ?? interface
        return named
    }

    private static func parseUAMValue(_ value: DaemonValue?) -> [String]? {
        guard let value else { return nil }
        if let arr = value.arrayValue {
            let tokens = arr.compactMap(\.stringValue)
            return AFPTransportUAMPolicy.parseUAMList(tokens)
        }
        if let str = value.stringValue {
            let tokens = str.split(separator: ",").map(String.init)
            return AFPTransportUAMPolicy.parseUAMList(tokens)
        }
        return nil
    }
}

#endif
