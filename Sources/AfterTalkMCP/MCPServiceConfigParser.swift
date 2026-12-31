// MCPServiceConfigParser.swift
// AfterTalkMCP
//
// Lets the desktop app's MCP server read `service_start` configurations with
// `DaemonServiceConfigParser`, the parser that `StandaloneMCPBackend` and `aft daemon`
// use. Nothing is parsed here: this file converts the values, limits which passwords an
// MCP client may name, and converts the errors.

#if !os(WASI)
public import AFPServer
public import AfterTalkClient
public import AfterTalkDaemon
public import AppleTalkRouter
public import MCP
public import NetBootServer

/// ``AfterTalkDaemon/DaemonServiceConfigParser`` for configurations that come from an MCP client.
public enum MCPServiceConfigParser {
    public typealias ParsedAFPServerConfig = DaemonServiceConfigParser.ParsedAFPServerConfig

    public static func parseAFPServer(
        _ cfg: [String: Value],
        defaultInterface: String? = nil,
        defaultEnableAppleTalk: Bool = false,
        defaultEnableTCP: Bool = true,
        requireVolumes: Bool = true
    ) throws -> ParsedAFPServerConfig {
        try parse(cfg) {
            try DaemonServiceConfigParser.parseAFPServer(
                $0,
                defaultInterface: defaultInterface,
                defaultEnableAppleTalk: defaultEnableAppleTalk,
                defaultEnableTCP: defaultEnableTCP,
                requireVolumes: requireVolumes,
                secrets: $1
            )
        }
    }

    /// Reads the parameters of `add_volume`: a folder, a disk image, or a volume of another AFP server.
    public static func parseVolume(_ params: [String: Value]) throws -> AFPSharedVolumeConfig {
        try parse(params) { try DaemonServiceConfigParser.parseVolume($0, secrets: $1) }
    }

    /// Reads a `quota_mb` field. Zero or a negative number means "no quota".
    public static func quotaMegabytes(_ value: Value?) throws -> UInt64? {
        try parse(["quota_mb": value ?? .null]) { cfg, _ in
            try DaemonServiceConfigParser.quotaMegabytes(cfg["quota_mb"])
        }
    }

    /// Reads a `legacy_volume_cap` field. `nil` when it is absent.
    public static func legacyVolumeCap(_ value: Value?) throws -> AFPLegacyVolumeSizeCap? {
        try parse(["legacy_volume_cap": value ?? .null]) { cfg, _ in
            try DaemonServiceConfigParser.legacyVolumeCap(cfg["legacy_volume_cap"])
        }
    }

    public static func parseRetroProxy(_ cfg: [String: Value]) throws -> DaemonServiceConfigParser.ParsedRetroProxyConfig {
        try parse(cfg) { cfg, _ in try DaemonServiceConfigParser.parseRetroProxy(cfg) }
    }

    public static func parsePrintServer(
        _ cfg: [String: Value], kind: String
    ) throws -> DaemonServiceConfigParser.ParsedPrintServerConfig {
        try parse(cfg) { cfg, _ in try DaemonServiceConfigParser.parsePrintServer(cfg, kind: kind) }
    }

    public static func parseTimeServer(
        _ cfg: [String: Value], defaultEnableTimeLord: Bool = false
    ) throws -> DaemonServiceConfigParser.ParsedTimeServerConfig {
        try parse(cfg) { cfg, _ in
            try DaemonServiceConfigParser.parseTimeServer(cfg, defaultEnableTimeLord: defaultEnableTimeLord)
        }
    }

    public static func parseMacIP(_ cfg: [String: Value]) throws -> DaemonServiceConfigParser.ParsedMacIPConfig {
        try parse(cfg) { cfg, _ in try DaemonServiceConfigParser.parseMacIP(cfg) }
    }

    public static func parseARAP(_ cfg: [String: Value]) throws -> DaemonServiceConfigParser.ParsedARAPConfig {
        try parse(cfg) { try DaemonServiceConfigParser.parseARAP($0, secrets: $1) }
    }

    public static func parseRouter(_ cfg: [String: Value]) throws -> AppleTalkRouterConfig {
        try parse(cfg) { cfg, _ in try DaemonServiceConfigParser.parseRouter(cfg) }
    }

    public static func parseNetBoot(_ cfg: [String: Value]) throws -> NetBootServerConfiguration {
        try parse(cfg) { try DaemonServiceConfigParser.parseNetBoot($0, secrets: $1) }
    }

    public static func parseAirPrintBridge(
        _ cfg: [String: Value], requireActivePrinters: Bool = true
    ) throws -> DaemonServiceConfigParser.ParsedAirPrintBridgeConfig {
        try parse(cfg) { cfg, _ in
            try DaemonServiceConfigParser.parseAirPrintBridge(cfg, requireActivePrinters: requireActivePrinters)
        }
    }

    public static func parseBackupJob(
        _ cfg: [String: Value]
    ) throws -> (job: AFPBackupJobConfig, credentials: AFPBackupCredentials) {
        try parse(cfg) { try DaemonServiceConfigParser.parseBackupJob($0, secrets: $1) }
    }

    /// Runs `body` on the converted configuration, with the password rules for MCP clients.
    /// The desktop app has no credential vault.
    private static func parse<Parsed>(
        _ cfg: [String: Value],
        _ body: ([String: DaemonValue], ServiceSecretSource) throws -> Parsed
    ) throws -> Parsed {
        do {
            return try body(cfg.mapValues(DaemonValue.fromMCPValue), .mcpClient(credentialStore: nil))
        } catch {
            throw mapDaemonErrorToMCP(error)
        }
    }
}

extension ServiceSecretSource {
    /// The rules for a configuration that an MCP client sent: only variables that
    /// ``MCPCredentialEnvironment`` allows.
    static func mcpClient(credentialStore: EncryptedFileCredentialStore?) -> ServiceSecretSource {
        ServiceSecretSource(credentialStore: credentialStore) { name, field in
            try MCPCredentialEnvironment.value(named: name, argument: field)
        }
    }
}
#endif
