// MCPServiceConfigParser.swift
// AfterTalkMCP
//
// Single-source-of-truth MCP service configuration parser shared by BOTH
// `StandaloneMCPBackend` and `AfterTalkGUI`'s `GUIMCPBackend`.
//
// Delegates every default value, normalization rule, and validation check to
// the underlying library configuration builders (`AFPServerConfig.build`,
// `RetroHTTPProxyConfiguration.build`, `TLSBridgeRuleBuilder.build`,
// `PrintServerServiceConfiguration.build`, `TimeServerServiceConfiguration.build`,
// `MacIPGatewayConfiguration.build`, `ARAPServerConfiguration.build`,
// `AppleTalkRouterConfig.build`, and `NetBootServerConfiguration.build`)
// so CLI, GUI, and MCP can never drift on option names or defaults.

#if !os(WASI)
public import Foundation
public import MCP
public import AfterTalkClient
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

// MARK: - Parsed MCP Service Configurations

/// Shared, strongly-typed parsers translating MCP `service_start` `[String: Value]`
/// dictionaries directly into each library's canonical configuration builder.
public enum MCPServiceConfigParser {

    // MARK: 1. AFP Server

    public struct ParsedAFPVolumeSpec: Sendable, Equatable {
        public let localPath: String
        public let name: String
        public let kind: AFPSharedVolumeKind
        public let readOnly: Bool
        public let isTimeMachineTarget: Bool
        public let quotaMegabytes: UInt64?
        public let legacyVolumeSizeCap: AFPLegacyVolumeSizeCap
        public let autoRestoreTypeCreator: Bool
        public let remoteAFPConfig: RemoteAFPProxyConfig?
        /// Whether guests may change files. `false` unless the caller asks for it with `guest_write`.
        public let guestWrite: Bool

        /// Whether guests get read-only access, given the volume's own access mode.
        public var guestReadOnly: Bool { readOnly || !guestWrite }

        public var isDiskImage: Bool { kind == .diskImage }
        public var isRemoteAFP: Bool { kind == .remoteAFP }

        public init(
            localPath: String,
            name: String,
            kind: AFPSharedVolumeKind = .folder,
            readOnly: Bool = false,
            isTimeMachineTarget: Bool = false,
            quotaMegabytes: UInt64? = nil,
            legacyVolumeSizeCap: AFPLegacyVolumeSizeCap = .none,
            autoRestoreTypeCreator: Bool = false,
            remoteAFPConfig: RemoteAFPProxyConfig? = nil,
            guestWrite: Bool = false
        ) {
            self.guestWrite = guestWrite
            self.localPath = localPath
            self.name = name
            self.kind = kind
            self.readOnly = (kind == .diskImage) ? true : readOnly
            self.isTimeMachineTarget = (kind != .folder) ? false : (isTimeMachineTarget && !readOnly)
            self.quotaMegabytes = (kind != .folder) ? nil : quotaMegabytes
            self.legacyVolumeSizeCap = legacyVolumeSizeCap
            self.autoRestoreTypeCreator = (kind != .folder) ? false : autoRestoreTypeCreator
            self.remoteAFPConfig = (kind == .remoteAFP) ? remoteAFPConfig : nil
        }
    }

    /// Parse a single MCP remote AFP proxy volume definition (either an `afp://...` string or
    /// an object `{ host, port?, volume|remote_volume, display_name|name?, username?, password?, password_env?, guest?, read_only? }`).
    public static func parseProxyVolumeValue(
        _ value: Value,
        defaultReadOnly: Bool = false,
        defaultLegacyCap: AFPLegacyVolumeSizeCap = .none,
        defaultGuestWrite: Bool = false
    ) throws -> ParsedAFPVolumeSpec {
        if let rawURL = value.stringValue, !rawURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            do {
                var parsed = try RemoteAFPProxyConfig.parse(rawURL)
                if defaultReadOnly { parsed.isReadOnly = true }
                return ParsedAFPVolumeSpec(
                    localPath: parsed.formattedURL(includeCredentials: false),
                    name: parsed.effectiveDisplayName,
                    kind: .remoteAFP,
                    readOnly: parsed.isReadOnly,
                    legacyVolumeSizeCap: defaultLegacyCap,
                    remoteAFPConfig: parsed,
                    guestWrite: defaultGuestWrite
                )
            } catch {
                throw AfterTalkMCPError.invalidArgument("Invalid proxy_volumes URL '\(rawURL)': \(error.localizedDescription)")
            }
        }

        guard let obj = value.objectValue else {
            throw AfterTalkMCPError.invalidArgument("Each proxy_volumes entry must be an afp:// URL string or {host, volume, port?, display_name?, username?, password?, read_only?, guest_write?, allow_cleartext_password?}.")
        }
        let guestWrite = obj["guest_write"]?.boolValue ?? defaultGuestWrite

        if let rawURL = obj["url"]?.stringValue, !rawURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            var parsed: RemoteAFPProxyConfig
            do {
                parsed = try RemoteAFPProxyConfig.parse(rawURL)
            } catch {
                throw AfterTalkMCPError.invalidArgument("Invalid proxy volume url '\(rawURL)': \(error.localizedDescription)")
            }
            if let displayOverride = obj["display_name"]?.stringValue ?? obj["name"]?.stringValue,
               !displayOverride.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                parsed.displayName = displayOverride.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if let ro = obj["read_only"]?.boolValue {
                parsed.isReadOnly = ro
            } else if defaultReadOnly {
                parsed.isReadOnly = true
            }
            if let pwd = try secret(obj, key: "password", envKey: "password_env") {
                parsed.password = pwd
            }
            if let allowCleartext = obj["allow_cleartext_password"]?.boolValue {
                parsed.allowCleartextPassword = allowCleartext
            }
            let volLegacyCap: AFPLegacyVolumeSizeCap
            if let rawCap = obj["legacy_volume_cap"]?.stringValue {
                guard let cap = AFPLegacyVolumeSizeCap.parse(rawCap) else {
                    throw AfterTalkMCPError.invalidArgument("Invalid proxy volume legacy_volume_cap '\(rawCap)'.")
                }
                volLegacyCap = cap
            } else {
                volLegacyCap = defaultLegacyCap
            }
            return ParsedAFPVolumeSpec(
                localPath: parsed.formattedURL(includeCredentials: false),
                name: parsed.effectiveDisplayName,
                kind: .remoteAFP,
                readOnly: parsed.isReadOnly,
                legacyVolumeSizeCap: volLegacyCap,
                remoteAFPConfig: parsed,
                guestWrite: guestWrite
            )
        }

        guard let rawHost = obj["host"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawHost.isEmpty else {
            throw AfterTalkMCPError.invalidArgument("Each proxy_volumes object requires a non-empty 'host'.")
        }
        guard let rawVol = (obj["volume"]?.stringValue ?? obj["remote_volume"]?.stringValue)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !rawVol.isEmpty else {
            throw AfterTalkMCPError.invalidArgument("Each proxy_volumes object requires a non-empty 'volume' (or 'remote_volume').")
        }
        let portInt = obj["port"]?.intValue ?? Int(RemoteAFPProxyConfig.defaultPort)
        guard portInt >= 1 && portInt <= Int(UInt16.max) else {
            throw AfterTalkMCPError.invalidArgument("Invalid proxy_volumes port \(portInt); expected 1–65535.")
        }
        let displayName = (obj["display_name"]?.stringValue ?? obj["name"]?.stringValue ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let username = (obj["username"]?.stringValue ?? obj["user"]?.stringValue ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let password = try secret(obj, key: "password", envKey: "password_env")
        let volumePassword = obj["volume_password"]?.stringValue
        let isGuest = obj["guest"]?.boolValue ?? username.isEmpty
        let isReadOnly = obj["read_only"]?.boolValue ?? defaultReadOnly

        let volLegacyCap: AFPLegacyVolumeSizeCap
        if let rawCap = obj["legacy_volume_cap"]?.stringValue {
            guard let cap = AFPLegacyVolumeSizeCap.parse(rawCap) else {
                throw AfterTalkMCPError.invalidArgument("Invalid proxy volume legacy_volume_cap '\(rawCap)'.")
            }
            volLegacyCap = cap
        } else {
            volLegacyCap = defaultLegacyCap
        }

        let proxyCfg = RemoteAFPProxyConfig(
            host: rawHost,
            port: UInt16(portInt),
            remoteVolume: rawVol,
            displayName: displayName,
            isGuest: isGuest,
            username: username,
            password: password,
            volumePassword: volumePassword,
            isReadOnly: isReadOnly,
            allowCleartextPassword: obj["allow_cleartext_password"]?.boolValue
        )
        return ParsedAFPVolumeSpec(
            localPath: proxyCfg.formattedURL(includeCredentials: false),
            name: proxyCfg.effectiveDisplayName,
            kind: .remoteAFP,
            readOnly: proxyCfg.isReadOnly,
            legacyVolumeSizeCap: volLegacyCap,
            remoteAFPConfig: proxyCfg,
            guestWrite: guestWrite
        )
    }

    public struct ParsedAFPServerConfig: Sendable {
        public let config: AFPServerConfig
        public let volumes: [ParsedAFPVolumeSpec]
        public let primaryAuthUser: String?
        public let primaryAuthPassword: String
        public let allowChangePassword: Bool
        public let transportSpec: TransportSpec?
    }

    /// Parse MCP `afp_server` config into ``AFPServerConfig`` via ``AFPServerConfig/build``.
    ///
    /// Supports both directory shares (`volumes: [{local_path, name, read_only?, time_machine?, quota_mb?}]`)
    /// and live read-only classic disk image shares via either `volumes: [{image_path, name?}]`
    /// (`kind: "disk_image"` / `image: true`) or `images: ["/path/to/MacOS9.iso", {path, name?}]`.
    public static func parseAFPServer(
        _ cfg: [String: Value],
        defaultInterface: String? = nil,
        defaultEnableAppleTalk: Bool = false,
        defaultEnableTCP: Bool = true,
        requireVolumes: Bool = true
    ) throws -> ParsedAFPServerConfig {
        let serverName = cfg["server_name"]?.stringValue ?? AFPServerConfig.Defaults.serverName
        let defaultReadOnly = cfg["read_only"]?.boolValue ?? false
        let defaultGuestWrite = cfg["guest_write"]?.boolValue ?? false
        let defaultTimeMachine = cfg["time_machine"]?.boolValue ?? false
        let defaultQuotaMB: UInt64? = cfg["quota_mb"]?.intValue.flatMap { $0 > 0 ? UInt64($0) : nil }
        let defaultLegacyCap: AFPLegacyVolumeSizeCap
        if let rawCap = cfg["legacy_volume_cap"]?.stringValue {
            guard let parsed = AFPLegacyVolumeSizeCap.parse(rawCap) else {
                throw AfterTalkMCPError.invalidArgument("Invalid legacy_volume_cap '\(rawCap)'. Expected 'none', '2gb', or '4gb'.")
            }
            defaultLegacyCap = parsed
        } else {
            defaultLegacyCap = .none
        }
        let defaultFixAFork = cfg["fix_a_fork"]?.boolValue
            ?? cfg["auto_restore_type_creator"]?.boolValue
            ?? false

        let macEncoding: MacScriptEncoding
        if let rawEnc = cfg["mac_encoding"]?.stringValue {
            guard let parsed = MacScriptEncoding.parse(rawEnc) else {
                throw AfterTalkMCPError.invalidArgument("Invalid mac_encoding '\(rawEnc)'. Expected 'macroman' or 'shift-jis'.")
            }
            macEncoding = parsed
        } else {
            macEncoding = AFPServerConfig.Defaults.macEncoding
        }

        let unicodeNormalization: AFPUnicodeNormalization
        if let rawNorm = cfg["unicode_normalization"]?.stringValue {
            guard let parsed = AFPUnicodeNormalization.parse(rawNorm) else {
                throw AfterTalkMCPError.invalidArgument("Invalid unicode_normalization '\(rawNorm)'. Expected 'nfc', 'nfd', or 'preserve'.")
            }
            unicodeNormalization = parsed
        } else {
            unicodeNormalization = AFPServerConfig.Defaults.unicodeNormalization
        }

        var transportUAMPolicy: AFPTransportUAMPolicy = AFPServerConfig.Defaults.transportUAMPolicy
        if let rawPreset = cfg["uam_policy"]?.stringValue {
            guard let parsed = AFPTransportUAMPolicy.preset(named: rawPreset) else {
                throw AfterTalkMCPError.invalidArgument("Invalid uam_policy '\(rawPreset)'. Expected 'uniform' (no unencrypted passwords on TCP), 'all', 'strict-tcp', or 'modern-tcp'.")
            }
            transportUAMPolicy = parsed
        }
        if let atList = Self.parseUAMValue(cfg["appletalk_uams"]) {
            transportUAMPolicy.localTalkUAMs = atList
            transportUAMPolicy.etherTalkUAMs = atList
        } else if cfg["appletalk_uams"] != nil {
            throw AfterTalkMCPError.invalidArgument("Invalid appletalk_uams list. Expected UAM names (guest, cleartext, randnum, 2way, dhcast128, dhx2).")
        }
        if let ltList = Self.parseUAMValue(cfg["localtalk_uams"]) {
            transportUAMPolicy.localTalkUAMs = ltList
        } else if cfg["localtalk_uams"] != nil {
            throw AfterTalkMCPError.invalidArgument("Invalid localtalk_uams list.")
        }
        if let etList = Self.parseUAMValue(cfg["ethertalk_uams"]) {
            transportUAMPolicy.etherTalkUAMs = etList
        } else if cfg["ethertalk_uams"] != nil {
            throw AfterTalkMCPError.invalidArgument("Invalid ethertalk_uams list.")
        }
        if let tcpList = Self.parseUAMValue(cfg["tcp_uams"]) {
            transportUAMPolicy.tcpUAMs = tcpList
        } else if cfg["tcp_uams"] != nil {
            throw AfterTalkMCPError.invalidArgument("Invalid tcp_uams list.")
        }

        var parsedVolumes: [ParsedAFPVolumeSpec] = []
        if let volArray = cfg["volumes"]?.arrayValue {
            for v in volArray {
                guard let obj = v.objectValue else {
                    throw AfterTalkMCPError.invalidArgument("Each volume entry must be an object with 'local_path', 'image_path', or remote AFP proxy fields.")
                }
                let explicitKind = obj["kind"]?.stringValue?.lowercased()
                if explicitKind == "remote_afp" || explicitKind == "proxy" || obj["host"] != nil || obj["url"] != nil {
                    parsedVolumes.append(try parseProxyVolumeValue(
                        v,
                        defaultReadOnly: defaultReadOnly,
                        defaultLegacyCap: defaultLegacyCap,
                        defaultGuestWrite: defaultGuestWrite
                    ))
                    continue
                }
                let explicitImagePath = obj["image_path"]?.stringValue
                let rawPath = explicitImagePath ?? obj["local_path"]?.stringValue ?? obj["path"]?.stringValue
                guard let rawPath, !rawPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw AfterTalkMCPError.invalidArgument("Each volume entry requires 'local_path', 'image_path', or remote AFP 'host'+'volume'.")
                }
                let expandedPath = MCPPathNormalizer.expandLocalPath(rawPath)
                let isDiskImage = explicitImagePath != nil
                    || explicitKind == "disk_image"
                    || explicitKind == "image"
                    || obj["image"]?.boolValue == true
                    || obj["is_disk_image"]?.boolValue == true
                    || AFPVolumeFactory.isDiskImageFile(at: expandedPath)
                let kind: AFPSharedVolumeKind = isDiskImage ? .diskImage : .folder

                let volName: String
                if let explicitName = obj["name"]?.stringValue, !explicitName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    volName = explicitName
                } else if isDiskImage {
                    // For disk images, an empty name instructs DiskImageVolume to adopt the HFS MDB volume name.
                    volName = ""
                } else {
                    throw AfterTalkMCPError.invalidArgument("Each folder volume entry requires 'local_path' and 'name'.")
                }

                let volReadOnly = isDiskImage ? true : (obj["read_only"]?.boolValue ?? defaultReadOnly)
                let volTimeMachine = isDiskImage ? false : ((obj["time_machine"]?.boolValue ?? defaultTimeMachine) && !volReadOnly)
                let volQuotaMB: UInt64?
                if isDiskImage {
                    volQuotaMB = nil
                } else if let qVal = obj["quota_mb"]?.intValue {
                    volQuotaMB = qVal > 0 ? UInt64(qVal) : nil
                } else {
                    volQuotaMB = defaultQuotaMB
                }
                let volLegacyCap: AFPLegacyVolumeSizeCap
                if let rawCap = obj["legacy_volume_cap"]?.stringValue {
                    guard let parsed = AFPLegacyVolumeSizeCap.parse(rawCap) else {
                        throw AfterTalkMCPError.invalidArgument("Invalid volume legacy_volume_cap '\(rawCap)'. Expected 'none', '2gb', or '4gb'.")
                    }
                    volLegacyCap = parsed
                } else {
                    volLegacyCap = defaultLegacyCap
                }
                let volFixAFork = isDiskImage
                    ? false
                    : (obj["fix_a_fork"]?.boolValue ?? obj["auto_restore_type_creator"]?.boolValue ?? defaultFixAFork)
                parsedVolumes.append(ParsedAFPVolumeSpec(
                    localPath: expandedPath,
                    name: volName,
                    kind: kind,
                    readOnly: volReadOnly,
                    isTimeMachineTarget: volTimeMachine,
                    quotaMegabytes: volQuotaMB,
                    legacyVolumeSizeCap: volLegacyCap,
                    autoRestoreTypeCreator: volFixAFork,
                    guestWrite: obj["guest_write"]?.boolValue ?? defaultGuestWrite
                ))
            }
        }

        // Also accept top-level `images: ["/path/to/disk.img", {path/image_path, name?}]`
        if let imageArray = cfg["images"]?.arrayValue {
            for entry in imageArray {
                if let str = entry.stringValue, !str.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    let (imgPath, explicitName) = AFPVolumeFactory.parseImageSpec(str)
                    parsedVolumes.append(ParsedAFPVolumeSpec(
                        localPath: MCPPathNormalizer.expandLocalPath(imgPath),
                        name: explicitName ?? "",
                        kind: .diskImage,
                        readOnly: true
                    ))
                } else if let obj = entry.objectValue,
                          let rawPath = obj["image_path"]?.stringValue ?? obj["local_path"]?.stringValue ?? obj["path"]?.stringValue,
                          !rawPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    let volName = obj["name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    parsedVolumes.append(ParsedAFPVolumeSpec(
                        localPath: MCPPathNormalizer.expandLocalPath(rawPath),
                        name: volName,
                        kind: .diskImage,
                        readOnly: true
                    ))
                } else {
                    throw AfterTalkMCPError.invalidArgument("Each entry in config.images must be a file path string or {image_path|path, name?}.")
                }
            }
        }

        // Also accept top-level `proxy_volumes: [{host, port?, volume, display_name?, username?, password?, read_only?}, "afp://..."]`
        if let proxyArray = cfg["proxy_volumes"]?.arrayValue {
            for entry in proxyArray {
                parsedVolumes.append(try parseProxyVolumeValue(
                    entry,
                    defaultReadOnly: defaultReadOnly,
                    defaultLegacyCap: defaultLegacyCap,
                    defaultGuestWrite: defaultGuestWrite
                ))
            }
        }

        if requireVolumes && parsedVolumes.isEmpty {
            throw AfterTalkMCPError.invalidArgument("afp_server requires config.volumes, config.images, or config.proxy_volumes.")
        }

        let transportSpec = try requireTransport(cfg["transport"])
        let hasAppleTalkFlag = cfg["enable_appletalk"]?.boolValue != nil
        let hasTCPFlag = cfg["enable_tcp"]?.boolValue != nil
        let enableAppleTalk: Bool
        let enableTCP: Bool
        if hasAppleTalkFlag {
            enableAppleTalk = cfg["enable_appletalk"]?.boolValue ?? defaultEnableAppleTalk
            enableTCP = cfg["enable_tcp"]?.boolValue ?? (hasTCPFlag ? defaultEnableTCP : !enableAppleTalk)
        } else if transportSpec != nil {
            enableAppleTalk = true
            enableTCP = cfg["enable_tcp"]?.boolValue ?? defaultEnableTCP
        } else {
            enableAppleTalk = defaultEnableAppleTalk
            enableTCP = cfg["enable_tcp"]?.boolValue ?? defaultEnableTCP
        }

        let tcpHost = cfg["tcp_host"]?.stringValue ?? AFPServerConfig.Defaults.tcpHost
        let tcpPort = try MCPArgument.port(cfg["tcp_port"]?.intValue, name: "tcp_port", default: AFPServerConfig.Defaults.tcpPort)
        let enableBonjour = cfg["enable_bonjour"]?.boolValue ?? AFPServerConfig.Defaults.enableBonjour
        let enableSLP = cfg["enable_slp"]?.boolValue ?? AFPServerConfig.Defaults.enableSLP
        let slpPort = try MCPArgument.port(cfg["slp_port"]?.intValue, name: "slp_port", default: AFPServerConfig.Defaults.slpPort)
        let allowGuest = cfg["allow_guest"]?.boolValue ?? AFPServerConfig.Defaults.allowGuest
        let allowChangePassword = cfg["allow_change_password"]?.boolValue ?? AFPServerConfig.Defaults.allowChangePassword
        let minPasswordLength = cfg["minimum_password_length"]?.intValue ?? AFPServerConfig.Defaults.minimumPasswordLength
        let disallowSamePassword = cfg["disallow_same_password"]?.boolValue ?? AFPServerConfig.Defaults.disallowSamePassword
        let loginMessage = cfg["login_message"]?.stringValue ?? AFPServerConfig.Defaults.loginMessage
        let localNode = UInt8(clamping: cfg["local_node"]?.intValue ?? Int(AFPServerConfig.Defaults.localNode))
        let network = UInt16(clamping: cfg["network"]?.intValue ?? Int(AFPServerConfig.Defaults.network))
        let machineType = cfg["machine_type"]?.stringValue ?? AFPServerConfig.Defaults.machineType

        let authUserRaw = cfg["auth_user"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let authUser: String? = authUserRaw.isEmpty ? nil : authUserRaw
        let authPass = try secret(cfg, key: "auth_pass", envKey: "auth_pass_env") ?? ""
        if let authUser {
            try requirePassword(authPass, service: "afp_server", username: authUser, hint: "'auth_pass' or 'auth_pass_env'")
        }

        var extraUsers: [(username: String, password: String)] = []
        if let usersArr = cfg["users"]?.arrayValue {
            for item in usersArr {
                guard let obj = item.objectValue,
                      let u = obj["username"]?.stringValue, !u.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    continue
                }
                let p = try secret(obj, key: "password", envKey: "password_env") ?? ""
                try requirePassword(p, service: "afp_server", username: u, hint: "'password' or 'password_env'")
                extraUsers.append((username: u, password: p))
            }
        }

        let users = AFPServerConfig.makeUsers(
            username: authUser,
            password: authPass,
            additional: extraUsers,
            canChangePassword: allowChangePassword
        )
        if !allowGuest && users.isEmpty {
            throw AfterTalkMCPError.invalidArgument("afp_server requires 'auth_user' or 'users' when 'allow_guest' is false.")
        }

        // Resolve AppleTalk interface string (supporting EtherTalk, LToUDP, and TashTalk specs).
        let rawInterface = resolveAppleTalkInterfaceString(
            explicitInterface: cfg["interface"]?.stringValue,
            transport: transportSpec,
            defaultInterface: defaultInterface
        )

        let config = AFPServerConfig.build(
            serverName: serverName,
            interface: rawInterface,
            localNode: localNode,
            network: network,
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

    // MARK: 2. Retro Proxy & TLS Bridge

    public struct ParsedRetroProxyConfig: Sendable {
        public let enableHTTP: Bool
        public let httpConfig: RetroHTTPProxyConfiguration
        public let enableTLS: Bool
        public let tlsRules: [TLSBridgeForwardRule]?
        public let tlsBindHost: String
    }

    /// Parse MCP `retro_proxy` config using ``RetroHTTPProxyConfiguration/build`` and ``TLSBridgeRuleBuilder``.
    public static func parseRetroProxy(_ cfg: [String: Value]) throws -> ParsedRetroProxyConfig {
        let enableHTTP = cfg["enable_http"]?.boolValue ?? cfg["enable_http_proxy"]?.boolValue ?? true
        let enableTLS = cfg["enable_tls_bridge"]?.boolValue ?? cfg["enable_tls"]?.boolValue ?? false

        let rawMode = (cfg["mode"] ?? cfg["transform_mode"] ?? cfg["transform"])?.stringValue
        let transformMode: RetroTransformMode
        if let rawMode, !rawMode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard let parsed = RetroTransformMode.parse(rawMode) else {
                throw RetroProxyConfigError.invalidTransformMode(rawMode)
            }
            transformMode = parsed
        } else {
            transformMode = RetroProxyDefaults.transformMode
        }

        let httpPort = try MCPArgument.port(cfg["http_port"]?.intValue ?? cfg["port"]?.intValue, name: "http_port", default: RetroProxyDefaults.httpPort)
        let httpConfig = try RetroHTTPProxyConfiguration.build(
            bindHost: cfg["bind_host"]?.stringValue,
            port: httpPort,
            transformMode: transformMode,
            upgradeHTTPToHTTPS: cfg["upgrade_http_to_https"]?.boolValue ?? RetroProxyDefaults.upgradeHTTPToHTTPS,
            waybackDate: cfg["wayback_date"]?.stringValue,
            transcodeModernImages: cfg["transcode_modern_images"]?.boolValue ?? RetroProxyDefaults.transcodeModernImages,
            maxImageWidth: cfg["max_image_width"]?.intValue ?? RetroProxyDefaults.maxImageWidth,
            allowInsecureUpstreamTLS: cfg["allow_insecure_upstream_tls"]?.boolValue ?? RetroProxyDefaults.allowInsecureUpstreamTLS,
            maxBodyBytes: cfg["max_body_bytes"]?.intValue ?? RetroProxyDefaults.maxBodyBytes,
            connectTimeoutSeconds: cfg["connect_timeout_seconds"]?.intValue ?? RetroProxyDefaults.connectTimeoutSeconds,
            waybackBaseURL: cfg["wayback_base_url"]?.stringValue
        )

        let tlsBindHost = cfg["tls_bind_host"]?.stringValue ?? RetroProxyDefaults.tlsBindHost
        let presets = cfg["tls_presets"]?.arrayValue?.compactMap(\.stringValue)
            ?? cfg["presets"]?.arrayValue?.compactMap(\.stringValue)
            ?? []
        let forwards = cfg["tls_forwards"]?.arrayValue?.compactMap(\.stringValue)
            ?? cfg["forwards"]?.arrayValue?.compactMap(\.stringValue)
            ?? []
        let allowInsecureTLS = cfg["allow_insecure_tls"]?.boolValue ?? false

        let explicitRules: [TLSBridgeForwardRule]?
        if !presets.isEmpty || !forwards.isEmpty {
            explicitRules = try TLSBridgeRuleBuilder.build(
                presets: presets,
                forwardSpecs: forwards,
                localHost: tlsBindHost,
                allowInsecureTLS: allowInsecureTLS
            )
        } else {
            explicitRules = nil
        }

        return ParsedRetroProxyConfig(
            enableHTTP: enableHTTP,
            httpConfig: httpConfig,
            enableTLS: enableTLS || (explicitRules != nil),
            tlsRules: explicitRules,
            tlsBindHost: tlsBindHost
        )
    }

    // MARK: 3. Virtual Print Server (PAP + GrayShare ADSP + RFC 1179 LPR)

    public struct ParsedPrintServerConfig: Sendable {
        public let serviceConfig: PrintServerServiceConfiguration
        public let outputMode: PrintOutputMode
        public let outputModeName: String
        public let outputDirectory: URL
        public let cupsPrinterName: String?
        public let enablePAP: Bool
        public let transportSpec: TransportSpec?
    }

    /// Parse MCP `print_server` / `print` / `lpr` config using ``PrintServerServiceConfiguration/build``.
    public static func parsePrintServer(_ cfg: [String: Value], kind: String) throws -> ParsedPrintServerConfig {
        let lowerKind = kind.lowercased()
        let defaultEnablePAP = (lowerKind != "lpr")
        let enablePAP = cfg["enable_pap"]?.boolValue ?? defaultEnablePAP

        let lprObj = cfg["lpr"]?.objectValue
        let enableLPR = lprObj?["enabled"]?.boolValue ?? cfg["enable_lpr"]?.boolValue ?? (lowerKind == "lpr")
        let lprPort = try MCPArgument.port(lprObj?["port"]?.intValue ?? cfg["lpr_port"]?.intValue, name: "lpr_port", default: PrintServerServiceConfiguration.Defaults.lprPort)
        let lprBindHost = lprObj?["bind_host"]?.stringValue ?? cfg["lpr_bind_host"]?.stringValue

        var rawTypes: [String] = []
        if let arr = (cfg["printer_types"] ?? cfg["types"])?.arrayValue {
            rawTypes = arr.compactMap(\.stringValue)
        } else if let single = (cfg["printer_type"] ?? cfg["type"])?.stringValue {
            rawTypes = [single]
        }

        let serviceConfig = try PrintServerServiceConfiguration.build(
            printerName: cfg["printer_name"]?.stringValue ?? cfg["name"]?.stringValue,
            printerTypeTokens: rawTypes,
            zone: cfg["zone"]?.stringValue,
            maxConcurrentJobs: cfg["max_concurrent_jobs"]?.intValue ?? cfg["max_jobs"]?.intValue ?? PrintServerServiceConfiguration.Defaults.maxConcurrentJobs,
            greenBarPaper: cfg["green_bar"]?.boolValue ?? cfg["green_bar_paper"]?.boolValue ?? PrintServerServiceConfiguration.Defaults.greenBarPaper,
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
        let outDir = URL(fileURLWithPath: MCPPathNormalizer.expandLocalPath(outDirStr))
        let modeStr = cfg["output_mode"]?.stringValue?.lowercased() ?? "pdf"
        let cupsName = cfg["cups_printer"]?.stringValue

        let outputMode: PrintOutputMode
        switch modeStr {
        case "cups":
            if let cups = cupsName, !cups.isEmpty {
                outputMode = .cupsPrinter(name: cups)
            } else {
                outputMode = .savePDF(directory: outDir)
            }
        case "png":
            outputMode = .savePNG(directory: outDir)
        case "raw":
            outputMode = .saveRaw(directory: outDir)
        case "postscript", "ps":
            outputMode = .savePostScript(directory: outDir)
        default:
            outputMode = .savePDF(directory: outDir)
        }

        return ParsedPrintServerConfig(
            serviceConfig: serviceConfig,
            outputMode: outputMode,
            outputModeName: modeStr,
            outputDirectory: outDir,
            cupsPrinterName: cupsName,
            enablePAP: enablePAP,
            transportSpec: try requireTransport(cfg["transport"])
        )
    }

    // MARK: 4. Time Server (TimeLord ATP + SNTP UDP 123)

    public struct ParsedTimeServerConfig: Sendable {
        public let serviceConfig: TimeServerServiceConfiguration
        public let transportSpec: TransportSpec?
    }

    /// Parse MCP `time_server` config using ``TimeServerServiceConfiguration/build``.
    public static func parseTimeServer(
        _ cfg: [String: Value],
        defaultEnableTimeLord: Bool = false
    ) throws -> ParsedTimeServerConfig {
        let transportSpec = try requireTransport(cfg["transport"])
        let enableTL = cfg["enable_timelord"]?.boolValue ?? (transportSpec != nil ? true : defaultEnableTimeLord)
        let enableSNTP = cfg["enable_sntp"]?.boolValue ?? TimeServerServiceConfiguration.Defaults.enableSNTP

        let tzMode: TimeLordTimeZoneMode
        if let rawTZ = cfg["time_zone_mode"]?.stringValue ?? cfg["timezone_mode"]?.stringValue {
            tzMode = try TimeServerServiceConfiguration.parseTimeZoneMode(rawTZ)
        } else if cfg["gmt"]?.boolValue == true {
            tzMode = .gmt
        } else {
            tzMode = TimeServerServiceConfiguration.Defaults.timeZoneMode
        }

        let socket = cfg["socket"]?.intValue.map { UInt8(clamping: $0) }
        let sntpPort = try MCPArgument.port(cfg["sntp_port"]?.intValue, name: "sntp_port", default: TimeServerServiceConfiguration.Defaults.sntpPort)
        let stratum = UInt8(clamping: cfg["stratum"]?.intValue ?? Int(TimeServerServiceConfiguration.Defaults.sntpStratum))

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

    // MARK: 5. MacIP Gateway

    public struct ParsedMacIPConfig: Sendable {
        public let config: MacIPGatewayConfiguration
        public let transportSpec: TransportSpec?
    }

    /// Parse MCP `macip` config using ``MacIPGatewayConfiguration/build``.
    public static func parseMacIP(_ cfg: [String: Value]) throws -> ParsedMacIPConfig {
        let socket = UInt8(clamping: cfg["socket"]?.intValue ?? Int(MacIPGatewayConfiguration.Defaults.socket))
        let mtu = cfg["mtu"]?.intValue ?? MacIPGatewayConfiguration.Defaults.mtu
        let leaseDuration = cfg["lease_duration"]?.numericDoubleValue ?? MacIPGatewayConfiguration.Defaults.leaseDuration
        let enableICMP = cfg["enable_icmp_proxy"]?.boolValue ?? MacIPGatewayConfiguration.Defaults.enableICMPProxy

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
            additionalHostPorts: try additionalHostPorts(cfg)
        )
        return ParsedMacIPConfig(config: config, transportSpec: try requireTransport(cfg["transport"]))
    }

    /// `additional_host_ports`: ports on this computer that MacIP and PPP clients may reach besides the
    /// standard service ports (``NATHostServices/standard``).
    private static func additionalHostPorts(_ cfg: [String: Value]) throws -> [UInt16] {
        guard let value = cfg["additional_host_ports"], !value.isNull else { return [] }
        let ports = value.arrayValue?.map { $0.intValue.flatMap(UInt16.init(exactly:)) ?? 0 }
        guard let ports, !ports.contains(0) else {
            throw AfterTalkMCPError.invalidArgument("'additional_host_ports' must be a list of port numbers (1-65535).")
        }
        return ports
    }

    // MARK: 6. ARAP Dial-In Server

    public struct ParsedARAPConfig: Sendable {
        public let config: ARAPServerConfiguration
        public let bridgePortSpecs: [String]
        public let routerServiceID: String?
        public let primaryAuthUser: String?
        public let primaryAuthPassword: String
    }

    /// Parse MCP `arap` (ARAP & PPP Dial-In) config using ``ARAPServerConfiguration/build``.
    public static func parseARAP(_ cfg: [String: Value]) throws -> ParsedARAPConfig {
        let protocolMode: DialInProtocolMode
        if let rawProto = (cfg["protocol_mode"] ?? cfg["mode"])?.stringValue {
            guard let parsed = DialInProtocolMode.parse(rawProto) else {
                throw AfterTalkMCPError.invalidArgument("Invalid dial-in protocol_mode '\(rawProto)'. Expected 'auto', 'arap', or 'ppp'.")
            }
            protocolMode = parsed
        } else if cfg["ppp"]?.boolValue == true {
            protocolMode = .ppp
        } else {
            protocolMode = ARAPServerConfiguration.Defaults.protocolMode
        }

        let pppAuthMode: PPPAuthMode
        if let rawAuth = (cfg["ppp_auth_mode"] ?? cfg["ppp_auth"])?.stringValue {
            guard let parsed = PPPAuthMode.parse(rawAuth) else {
                throw AfterTalkMCPError.invalidArgument("Invalid ppp_auth_mode '\(rawAuth)'. Expected 'auto', 'pap', 'chap', or 'none'.")
            }
            pppAuthMode = parsed
        } else {
            pppAuthMode = ARAPServerConfiguration.Defaults.pppAuthMode
        }

        let serialPath = cfg["serial_device"]?.stringValue ?? cfg["serial_device_path"]?.stringValue
        let enableSerialFlag = cfg["enable_serial"]?.boolValue
        let effectiveSerial: String? = (enableSerialFlag == false) ? nil : serialPath
        let baud = try MCPArgument.uint32(cfg["serial_baud_rate"]?.intValue ?? cfg["baud_rate"]?.intValue, name: "serial_baud_rate", default: ARAPServerConfiguration.Defaults.serialBaudRate)
        let flowControl = cfg["serial_hardware_flow_control"]?.boolValue ?? cfg["hardware_flow_control"]?.boolValue ?? ARAPServerConfiguration.Defaults.serialHardwareFlowControl
        let enableTCP = cfg["enable_tcp"]?.boolValue ?? (effectiveSerial == nil || cfg["tcp_port"] != nil)
        let tcpPort = try cfg["tcp_port"]?.intValue.map { try MCPArgument.port($0, name: "tcp_port", default: 0) }
        let tcpBindHost = cfg["tcp_bind_host"]?.stringValue

        let modemMode: ATModemMode
        if let rawMode = cfg["modem_mode"]?.stringValue?.lowercased() {
            switch rawMode {
            case "physical", "physical_modem", "physicalmodemanswer", "hayes":
                modemMode = .physicalModemAnswer
            case "direct", "raw", "directrawmnp4", "direct_raw_mnp4":
                modemMode = .directRawMNP4
            default:
                modemMode = .nullModemEmulator
            }
        } else if cfg["modem_answer"]?.boolValue == true {
            modemMode = .physicalModemAnswer
        } else {
            modemMode = ARAPServerConfiguration.Defaults.modemMode
        }

        let network = UInt16(clamping: cfg["network"]?.intValue ?? Int(ARAPServerConfiguration.Defaults.network))
        // Without a value, the library lets guests in only while there are no accounts.
        let allowGuest = cfg["allow_guest"]?.boolValue
        let maxConnect = UInt32(clamping: cfg["max_connect_time_seconds"]?.intValue ?? Int(ARAPServerConfiguration.Defaults.maxConnectTimeSeconds))

        var users: [ARAPUserAccount] = []
        if let authUser = cfg["auth_user"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !authUser.isEmpty {
            let authPass = try secret(cfg, key: "auth_pass", envKey: "auth_pass_env") ?? ""
            try requirePassword(authPass, service: "arap", username: authUser, hint: "'auth_pass' or 'auth_pass_env'")
            users.append(ARAPUserAccount(username: authUser, password: authPass))
        }
        if let arr = cfg["users"]?.arrayValue {
            for item in arr {
                guard let obj = item.objectValue,
                      let u = obj["username"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !u.isEmpty else {
                    continue
                }
                let p = try secret(obj, key: "password", envKey: "password_env") ?? ""
                try requirePassword(p, service: "arap", username: u, hint: "'password' or 'password_env'")
                users.append(ARAPUserAccount(username: u, password: p))
            }
        }

        let pppMRU = UInt16(clamping: cfg["ppp_mru"]?.intValue ?? Int(ARAPServerConfiguration.Defaults.pppMRU))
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
            physicalModemInit: cfg["physical_modem_init"]?.stringValue ?? cfg["modem_init"]?.stringValue,
            network: network,
            zone: cfg["zone"]?.stringValue,
            serverName: cfg["server_name"]?.stringValue,
            banner: cfg["banner"]?.stringValue,
            allowGuest: allowGuest,
            users: users,
            maxConnectTimeSeconds: maxConnect,
            pppSubnetCIDR: (cfg["ppp_subnet"] ?? cfg["ppp_subnet_cidr"])?.stringValue,
            pppGatewayIP: (cfg["ppp_gateway_ip"] ?? cfg["ppp_gateway"])?.stringValue,
            pppPoolStart: cfg["ppp_pool_start"]?.stringValue,
            pppPoolEnd: cfg["ppp_pool_end"]?.stringValue,
            pppPrimaryDNS: (cfg["ppp_primary_dns"] ?? cfg["ppp_dns"])?.stringValue,
            pppSecondaryDNS: cfg["ppp_secondary_dns"]?.stringValue,
            pppAuthMode: pppAuthMode,
            pppMRU: pppMRU,
            pppEnableICMPProxy: pppICMP,
            pppAdditionalHostPorts: try additionalHostPorts(cfg)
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

    // MARK: 7. AppleTalk Router

    /// Parse MCP `router` config using ``AppleTalkRouterConfig/build``.
    public static func parseRouter(_ cfg: [String: Value]) throws -> AppleTalkRouterConfig {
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
                    let localPort = try MCPArgument.port(obj["local_port"]?.intValue, name: "local_port", default: AppleTalkRouterConfig.Defaults.aurpLocalPort)
                    var aurpCfg = try RouterPortConfig.parseAURPPeerSpec(peer, localPort: localPort)
                    aurpCfg.passiveOnly = obj["passive_only"]?.boolValue ?? false
                    structuredPorts.append(aurpCfg)
                } else if let kindRaw = obj["kind"]?.stringValue,
                          let kind = Self.parseRouterPortKind(kindRaw),
                          let rawIface = obj["interface"]?.stringValue {
                    let iface: String
                    if kind == .udpEthernet, let resolved = UDPEthernetSpec.resolve(rawIface) {
                        iface = UDPEthernetSpec.isUDPEthernetInterface(rawIface)
                            ? rawIface.trimmingCharacters(in: .whitespacesAndNewlines)
                            : resolved.canonicalString
                    } else {
                        iface = rawIface
                    }
                    let seedMode = obj["seed_mode"]?.stringValue.flatMap { RouterSeedMode(rawValue: $0.lowercased()) } ?? .softSeed
                    let range: AppleTalkNetworkRange?
                    if let rangeStr = obj["network_range"]?.stringValue {
                        range = try RouterPortConfig.parseNetworkRange(rangeStr)
                    } else if let start = obj["network_start"]?.intValue {
                        let end = obj["network_end"]?.intValue ?? start
                        range = AppleTalkNetworkRange(start: UInt16(clamping: start), end: UInt16(clamping: end))
                    } else {
                        range = nil
                    }
                    let zones = obj["zones"]?.arrayValue?.compactMap(\.stringValue) ?? []
                    let preferredNode = obj["preferred_node"]?.intValue.map { UInt8(clamping: $0) }
                    let localPort = try MCPArgument.port(obj["local_port"]?.intValue, name: "local_port", default: AppleTalkRouterConfig.Defaults.aurpLocalPort)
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
            }
        }

        let aurpPeers = cfg["aurp_peers"]?.arrayValue?.compactMap(\.stringValue) ?? []
        let aurpLocalPort = try MCPArgument.port(cfg["aurp_local_port"]?.intValue, name: "aurp_local_port", default: AppleTalkRouterConfig.Defaults.aurpLocalPort)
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
            throw AfterTalkMCPError.invalidArgument("router requires config.ports (e.g. ['vmenet0:100-105:Engineering', 'udp://127.0.0.1:15000:110-115:QEMU', 'ltoudp:200:LocalTalk']).")
        }
        return config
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

    /// Parse MCP `netboot` config using ``NetBootServerConfiguration/build``.
    public static func parseNetBoot(_ cfg: [String: Value]) throws -> NetBootServerConfiguration {
        let defaultImagesDir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("NetBoot").path
        let imagesDir = cfg["images_dir"]?.stringValue ?? defaultImagesDir

        let nb1Obj = cfg["netboot1"]?.objectValue
        let enableNB1 = nb1Obj?["enabled"]?.boolValue ?? cfg["enable_netboot1"]?.boolValue ?? false
        let nb1Range = nb1Obj?["ip_range"]?.stringValue ?? cfg["netboot1_range"]?.stringValue
        let nb1Mask = nb1Obj?["subnet_mask"]?.stringValue ?? cfg["netboot1_mask"]?.stringValue
        let nb1Router = nb1Obj?["router"]?.stringValue ?? cfg["netboot1_router"]?.stringValue
        let nb1DNS = nb1Obj?["dns_server"]?.stringValue ?? cfg["netboot1_dns"]?.stringValue
        let nb1Lease = try MCPArgument.uint32(nb1Obj?["lease_time_seconds"]?.intValue, name: "netboot1.lease_time_seconds", default: NetBootServerConfiguration.Defaults.netBoot1LeaseSeconds)

        var nb1Reservations: [String] = []
        if let arr = (nb1Obj?["reservations"] ?? cfg["netboot1_reservations"])?.arrayValue {
            nb1Reservations = arr.compactMap(\.stringValue)
        } else if let map = (nb1Obj?["reservations"] ?? cfg["netboot1_reservations"])?.objectValue {
            for (mac, ipVal) in map {
                if let ip = ipVal.stringValue {
                    nb1Reservations.append("\(mac)=\(ip)")
                }
            }
        }

        let a2Obj = cfg["apple2"]?.objectValue
        let enableA2 = a2Obj?["enabled"]?.boolValue ?? cfg["enable_apple2"]?.boolValue ?? false
        let a2BootDir = a2Obj?["boot_dir"]?.stringValue ?? cfg["apple2_boot_dir"]?.stringValue
        let a2Tx = try requireTransport(a2Obj?["transport"] ?? cfg["apple2_transport"])
        let a2ExplicitIface = a2Obj?["interface"]?.stringValue ?? cfg["apple2_interface"]?.stringValue
        let a2Iface = (a2ExplicitIface != nil || a2Tx != nil)
            ? resolveAppleTalkInterfaceString(explicitInterface: a2ExplicitIface, transport: a2Tx, defaultInterface: nil)
            : nil
        let a2Name = a2Obj?["server_name"]?.stringValue ?? cfg["apple2_server_name"]?.stringValue
        let a2Zone = a2Obj?["zone"]?.stringValue ?? cfg["apple2_zone"]?.stringValue
        let a2Socket = (a2Obj?["socket"]?.intValue ?? cfg["apple2_socket"]?.intValue).flatMap { v -> UInt8? in
            (1...254).contains(v) ? UInt8(v) : nil
        }
        let a2P16Blocks = a2Obj?["prodos16_boot_blocks"]?.stringValue ?? cfg["apple2_prodos16_boot_blocks"]?.stringValue
        let a2IIeBlocks = a2Obj?["apple2e_boot_blocks"]?.stringValue ?? cfg["apple2_apple2e_boot_blocks"]?.stringValue
        let a2P16Img = a2Obj?["prodos16_image"]?.stringValue ?? cfg["apple2_prodos16_image"]?.stringValue
        let a2EnableAFP = a2Obj?["enable_afp"]?.boolValue ?? cfg["apple2_enable_afp"]?.boolValue ?? true
        let a2VolDir = a2Obj?["volume_dir"]?.stringValue ?? cfg["apple2_volume_dir"]?.stringValue
        let a2VolName = a2Obj?["volume_name"]?.stringValue ?? cfg["apple2_volume_name"]?.stringValue
        let a2AllowGuest = a2Obj?["allow_guest"]?.boolValue ?? cfg["apple2_allow_guest"]?.boolValue ?? true

        // Default PowerPC NetBoot on unless the caller enabled Apple II standalone without specifying images_dir.
        let defaultEnablePPC = !(enableA2 && cfg["images_dir"] == nil)
        let enablePPC = cfg["enable_ppc"]?.boolValue ?? defaultEnablePPC

        let shadowBytes = cfg["default_shadow_size_bytes"]?.intValue.map { UInt64(max(0, $0)) }
            ?? NetBootServerConfiguration.Defaults.defaultShadowSizeBytes

        return try NetBootServerConfiguration.build(
            enablePowerPCNetBoot: enablePPC,
            imagesDirectoryPath: imagesDir,
            clientsDirectoryPath: cfg["clients_dir"]?.stringValue,
            serverIP: cfg["server_ip"]?.stringValue,
            bindHost: cfg["bind_host"]?.stringValue,
            tftpPort: try MCPArgument.port(cfg["tftp_port"]?.intValue, name: "tftp_port", default: NetBootServerConfiguration.Defaults.tftpPort),
            bsdpPort: try MCPArgument.port(cfg["bsdp_port"]?.intValue, name: "bsdp_port", default: NetBootServerConfiguration.Defaults.bsdpPort),
            startAFPServer: cfg["start_afp_server"]?.boolValue ?? NetBootServerConfiguration.Defaults.startAFPServer,
            afpPort: try MCPArgument.port(cfg["afp_port"]?.intValue, name: "afp_port", default: NetBootServerConfiguration.Defaults.afpPort),
            serverName: cfg["server_name"]?.stringValue,
            sharedVolumeName: cfg["shared_volume_name"]?.stringValue,
            shadowVolumeName: cfg["shadow_volume_name"]?.stringValue,
            afpUsername: cfg["afp_username"]?.stringValue ?? cfg["afp_user"]?.stringValue,
            afpPassword: cfg["afp_password"]?.stringValue,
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
            apple2Interface: a2Iface,
            apple2ServerName: a2Name,
            apple2Zone: a2Zone,
            apple2Socket: a2Socket,
            apple2ProDOS16BootBlocksPath: a2P16Blocks,
            apple2IIeBootBlocksPath: a2IIeBlocks,
            apple2ProDOS16ImagePath: a2P16Img,
            apple2EnableAFP: a2EnableAFP,
            apple2AFPVolumeDirectoryPath: a2VolDir,
            apple2AFPVolumeName: a2VolName,
            apple2AFPAllowGuest: a2AllowGuest
        )
    }

    // MARK: 9. AirPrint / IPP 2.0 Printer Bridge

    public struct ParsedAirPrintBridgeConfig: Sendable {
        public let config: AirPrintBridgeConfiguration
        public let transportSpec: TransportSpec?
        public let attachAppleTalk: Bool
    }

    /// Parse MCP `airprint_bridge` / `airprint` config into ``AirPrintBridgeConfiguration``.
    ///
    /// Supports `printers: [{name, target, type?, zone?, address?, color?, enabled?}]` (or shorthand
    /// string entries), `bind_host`, `port`, `enable_bonjour`, `zone`, and optional `transport` /
    /// `attach_appletalk` (`false` lets loopback tests start the IPP listener without an Ethernet interface).
    public static func parseAirPrintBridge(
        _ cfg: [String: Value],
        requireActivePrinters: Bool = true
    ) throws -> ParsedAirPrintBridgeConfig {
        let bindHost = cfg["bind_host"]?.stringValue ?? AirPrintBridgeConfiguration.Defaults.bindHost
        let rawPort = cfg["port"]?.intValue ?? Int(AirPrintBridgeConfiguration.Defaults.port)
        guard rawPort >= 0 && rawPort <= Int(UInt16.max) else {
            throw AirPrintConfigError.invalidPort(rawPort)
        }
        let port = UInt16(rawPort)
        let enableBonjour = cfg["enable_bonjour"]?.boolValue ?? cfg["bonjour"]?.boolValue ?? AirPrintBridgeConfiguration.Defaults.enableBonjour
        let zone = cfg["zone"]?.stringValue ?? AirPrintBridgeConfiguration.Defaults.zone
        let transportSpec = try requireTransport(cfg["transport"])
        let attachAppleTalk = cfg["attach_appletalk"]?.boolValue ?? (transportSpec != nil || cfg["interface"] != nil)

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
                    let target = obj["target"]?.stringValue ?? obj["appletalk_target"]?.stringValue ?? obj["name"]?.stringValue ?? ""
                    guard !target.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        throw AfterTalkMCPError.invalidArgument("Each airprint_bridge printer entry requires 'target' or 'name'.")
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
                        address: obj["address"]?.stringValue ?? "",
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

    // MARK: - Helpers

    /// Decodes a `transport` object; throws when one is present but malformed.
    private static func requireTransport(_ value: Value?) throws -> TransportSpec? {
        guard case .object? = value else { return nil }
        return try MCPToolRegistrar.decodeOpt(TransportSpec.self, value)
    }

    public static func decodeTransport(_ value: Value?) -> TransportSpec? {
        guard let value, case .object(let dict) = value else { return nil }
        return try? MCPValueCodec.decodeArguments(TransportSpec.self, from: dict)
    }

    private static func resolveAppleTalkInterfaceString(
        explicitInterface: String?,
        transport: TransportSpec?,
        defaultInterface: String?
    ) -> String {
        if let tx = transport, let kind = tx.type?.lowercased() {
            switch kind {
            case "ltoudp":
                if let rawGroup = tx.ltoudpGroup, let parsed = LToUDPConstants.parseSpec(rawGroup) {
                    return LToUDPConstants.interfaceString(group: parsed.group, port: parsed.port)
                }
                let group = tx.ltoudpGroup ?? LToUDPConstants.defaultMulticastGroup
                let port = tx.port ?? LToUDPConstants.defaultPort
                return LToUDPConstants.interfaceString(group: group, port: port)
            case "tashtalk":
                if let dev = tx.serialDevice, !dev.isEmpty {
                    let normalized = TashTalkConstants.isAutoSpec(dev)
                        ? TashTalkConstants.autoDeviceToken
                        : dev
                    return TashTalkConstants.interfaceString(device: normalized)
                }
                return TashTalkConstants.interfaceString(device: TashTalkConstants.autoDeviceToken)
            case "ethertalk":
                if let iface = tx.interface, !iface.isEmpty {
                    return iface
                }
            default:
                break
            }
        }
        if let explicit = explicitInterface?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
            return explicit
        }
        return defaultInterface ?? NetworkInterfaces.defaultEthernetInterface()
    }

    // MARK: 10. Scheduled Incremental AFP Backups

    /// Parses a backup target dictionary from MCP `service_start(kind: "backup")` or
    /// `service_action(..., action: "add_job")` into a canonical ``AFPBackupJobConfig``
    /// plus ephemeral ``AFPBackupCredentials`` read from host environment variables.
    public static func parseBackupJob(
        _ dict: [String: Value]
    ) throws -> (job: AFPBackupJobConfig, credentials: AFPBackupCredentials) {
        let host = (dict["host"]?.stringValue ?? dict["transport"]?.objectValue?["host"]?.stringValue ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty else {
            throw AfterTalkMCPError.invalidArgument("'host' is required for a backup target.")
        }
        let rawDest = (dict["destination"]?.stringValue ?? dict["dest"]?.stringValue ?? dict["destination_path"]?.stringValue ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawDest.isEmpty else {
            throw AfterTalkMCPError.invalidArgument("'destination' (local snapshot directory) is required for a backup target.")
        }
        let destination = MCPPathNormalizer.expandLocalPath(rawDest)

        let transportObj = dict["transport"]?.objectValue
        let transportType = (dict["transport_type"]?.stringValue
            ?? transportObj?["type"]?.stringValue
            ?? dict["transport"]?.stringValue
            ?? "tcp").lowercased()
        let port = UInt16(clamping: dict["port"]?.intValue ?? transportObj?["port"]?.intValue ?? 548)
        let iface = dict["interface"]?.stringValue ?? transportObj?["interface"]?.stringValue
        let localNode = (dict["local_node"]?.intValue ?? transportObj?["local_node"]?.intValue).flatMap { UInt8(exactly: $0) }
        let uam = dict["uam"]?.stringValue

        let volumeName = (dict["volume"]?.stringValue ?? dict["volume_name"]?.stringValue ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let subpath = (dict["subpath"]?.stringValue ?? dict["remote_subpath"]?.stringValue ?? "/")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let name = (dict["name"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName = name.isEmpty ? (volumeName.isEmpty ? host : "\(host) — \(volumeName)") : name

        let scheduleRaw = dict["schedule"]?.stringValue ?? dict["interval"]?.stringValue ?? "daily"
        guard let interval = AFPBackupScheduleInterval.parse(scheduleRaw) else {
            throw AfterTalkMCPError.invalidArgument("Invalid backup schedule '\(scheduleRaw)'. Use manual, hourly, daily, or weekly.")
        }

        let username = (dict["username"]?.stringValue ?? dict["user"]?.stringValue ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let isGuest = dict["is_guest"]?.boolValue ?? dict["guest"]?.boolValue ?? username.isEmpty

        let keep: Int? = (dict["keep"]?.intValue ?? dict["max_snapshots"]?.intValue).flatMap { $0 > 0 ? $0 : nil }
        let overdueSeconds: Double? = {
            if let hrs = dict["overdue_hours"]?.doubleValue ?? dict["overdue_hours"]?.intValue.map(Double.init), hrs > 0 {
                return hrs * 3600.0
            }
            if let sec = dict["overdue_after_seconds"]?.doubleValue ?? dict["overdue_after_seconds"]?.intValue.map(Double.init), sec > 0 {
                return sec
            }
            return nil
        }()

        let job = AFPBackupJobConfig(
            id: dict["id"]?.stringValue ?? dict["job_id"]?.stringValue ?? UUID().uuidString,
            name: resolvedName,
            transport: AFPBackupTransportConfig(
                transportType: transportType,
                host: host,
                port: port,
                interface: iface,
                localNode: localNode,
                uam: uam,
                savedServerKey: dict["saved_server_key"]?.stringValue
            ),
            isGuest: isGuest,
            username: username,
            volumeName: volumeName,
            remoteSubpath: subpath.isEmpty ? "/" : subpath,
            destinationPath: destination,
            interval: interval,
            enabled: dict["enabled"]?.boolValue ?? true,
            maxSnapshotsToKeep: keep,
            overdueAfterSeconds: overdueSeconds,
            includeSystemFolders: dict["include_system_folders"]?.boolValue ?? false
        )

        let passwordEnv = dict["password_env"]?.stringValue
        let volPasswordEnv = dict["volume_password_env"]?.stringValue
        let loginPW = try passwordEnv.map { try MCPCredentialEnvironment.value(named: $0, argument: "password_env") }
        let volPW = try volPasswordEnv.map { try MCPCredentialEnvironment.value(named: $0, argument: "volume_password_env") }
        return (job, AFPBackupCredentials(password: loginPW, volumePassword: volPW))
    }

    /// The inline secret under `key`, else the value of the environment variable named by `envKey`.
    private static func secret(_ dict: [String: Value], key: String, envKey: String) throws -> String? {
        if let inline = dict[key]?.stringValue { return inline }
        guard let name = dict[envKey]?.stringValue, !name.isEmpty else { return nil }
        return try MCPCredentialEnvironment.value(named: name, argument: envKey)
    }

    /// Refuses an account with an empty password, which would let anyone in under that name.
    private static func requirePassword(_ password: String, service: String, username: String, hint: String) throws {
        guard !password.isEmpty else {
            throw AfterTalkMCPError.invalidArgument("\(service) user '\(username)' needs a non-empty password. Set \(hint).")
        }
    }

    private static func parseUAMValue(_ value: Value?) -> [String]? {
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
