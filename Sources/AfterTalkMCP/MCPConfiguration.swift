// MCPConfiguration.swift
// AfterTalkMCP
//
// Configuration, capability profiles, and runtime options for AfterTalkMCP.

#if !os(WASI)
public import Foundation
import AfterTalkClient

/// Logical MCP tool groups that can be selectively enabled via `--profile`.
public enum MCPProfile: String, CaseIterable, Codable, Hashable, Sendable {
    /// AppleTalk discovery, probing, packet inspector, AFP client, Classic Mac inspection/archives, printing client.
    case core
    /// Unified 5-tool service lifecycle covering all 10 AfterTalk daemons.
    case services
    /// Serverless P2P Trusted Peers (`AppleTalkP2P`).
    case p2p
    /// OS VFS volume mounts (macOS FSKit / Linux FUSE 3).
    case mounts
    /// Remote Classic Mac control (`PPCToolbox` Remote Apple Events; future ANA `#84`).
    case remote
    /// Generic live `AfterTalkGUI` state & control bridge (auto-enabled when GUI-attached).
    case gui

    /// Default set of profiles enabled for trusted clients (GUI profile added automatically when attached).
    public static let defaultStandalone: Set<MCPProfile> = [.core, .services, .p2p, .mounts, .remote]
    /// Default set of profiles enabled when hosted inside `AfterTalkGUI`.
    public static let defaultGUI: Set<MCPProfile> = [.core, .services, .p2p, .mounts, .remote, .gui]

    /// Parses a comma-separated profile specification (`"all"` or `"core,services,p2p"`).
    public static func parseList(_ spec: String) -> (profiles: Set<MCPProfile>, invalid: [String]) {
        let trimmed = spec.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed.lowercased() == "all" {
            return (Set(Self.allCases), [])
        }
        var result: Set<MCPProfile> = []
        var invalid: [String] = []
        for token in trimmed.split(separator: ",", omittingEmptySubsequences: true) {
            let clean = token.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if clean == "all" {
                result.formUnion(Self.allCases)
            } else if let p = MCPProfile(rawValue: clean) {
                result.insert(p)
            } else if !clean.isEmpty {
                invalid.append(clean)
            }
        }
        return (result, invalid)
    }
}

/// Operating mode of an `AfterTalkMCP` server instance.
public enum MCPRuntimeMode: String, Codable, Equatable, Sendable {
    case standalone
    case guiAttached = "gui-attached"
}

/// Configuration for an `AfterTalkMCP` server instance.
public struct MCPConfiguration: Sendable, Equatable {
    /// Version of the running AfterTalk build, as MCP clients see it.
    public static let runningVersion = AfterTalkVersionResolver.resolve(probe: .current()).displayString

    public var serverName: String
    public var serverVersion: String
    public var mode: MCPRuntimeMode
    public var enabledProfiles: Set<MCPProfile>
    public var readOnly: Bool
    public var defaultInterface: String?
    public var defaultTransportType: String?
    public var defaultReceiveInterface: String?
    public var useXPC: Bool
    public var sessionIdleTimeoutSeconds: TimeInterval
    public var perMachinePacingMilliseconds: Int
    public var socketPath: String
    /// Host folders that tools may read or write, or `nil` for no limit. Set for clients that reach
    /// this server through a daemon's remote tunnel.
    public var allowedLocalRoots: [String]?
    /// Host files and folders that no tool may use, whatever ``allowedLocalRoots`` says, with symbolic links
    /// resolved. A daemon's remote tunnel puts the daemon's own keys and configuration here.
    public var privateLocalPaths: [String] = []
    /// Whether tools may connect to other computers and show captured packets. False for a read-only client of a
    /// daemon's remote tunnel: it could otherwise look around in the daemon's network.
    public var allowsConnections = true
    /// Whether the client is on another computer, connected through a daemon's remote tunnel. The services
    /// it starts cannot use passwords or private files of this computer.
    public var isRemoteTunnel = false
    /// Where folders shared by `afp_server` keep file IDs, comments and attributes between runs
    /// (`AFPServerConfig.volumeStateDirectory`); nil keeps them in memory.
    public var volumeStateDirectory: URL?

    public init(
        serverName: String = "AfterTalk",
        serverVersion: String = MCPConfiguration.runningVersion,
        mode: MCPRuntimeMode = .standalone,
        enabledProfiles: Set<MCPProfile> = MCPProfile.defaultStandalone,
        readOnly: Bool = false,
        defaultInterface: String? = nil,
        defaultTransportType: String? = nil,
        defaultReceiveInterface: String? = nil,
        useXPC: Bool = false,
        sessionIdleTimeoutSeconds: TimeInterval = 900,
        perMachinePacingMilliseconds: Int = 0,
        socketPath: String = MCPConfiguration.defaultSocketPath(),
        allowedLocalRoots: [String]? = nil
    ) {
        self.serverName = serverName
        self.serverVersion = serverVersion
        self.mode = mode
        self.enabledProfiles = enabledProfiles
        self.readOnly = readOnly
        self.defaultInterface = defaultInterface
        self.defaultTransportType = defaultTransportType
        self.defaultReceiveInterface = defaultReceiveInterface
        self.useXPC = useXPC
        self.sessionIdleTimeoutSeconds = max(30, sessionIdleTimeoutSeconds)
        self.perMachinePacingMilliseconds = max(0, perMachinePacingMilliseconds)
        self.socketPath = socketPath
        self.allowedLocalRoots = allowedLocalRoots
    }

    /// Default owner-only (`0600`) Unix domain socket path used by `AfterTalkGUI` and `aft mcp`.
    public static func defaultSocketPath() -> String {
        if let override = ProcessInfo.processInfo.environment["AFTERTALK_MCP_SOCKET"], !override.isEmpty {
            return override
        }
        #if os(macOS)
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return appSupport
            .appendingPathComponent("AfterTalkGUI", isDirectory: true)
            .appendingPathComponent("mcp.sock")
            .path
        #else
        if let xdgRuntime = ProcessInfo.processInfo.environment["XDG_RUNTIME_DIR"], !xdgRuntime.isEmpty {
            return URL(fileURLWithPath: xdgRuntime)
                .appendingPathComponent("aftertalk", isDirectory: true)
                .appendingPathComponent("mcp.sock")
                .path
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/aftertalk/mcp.sock")
            .path
        #endif
    }
}
#endif
