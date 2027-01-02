// StandaloneMCPBackend.swift
// AfterTalkMCP
//
// Core actor definition, state pools, host introspection (`capabilities`,
// `interfaces`, `saved_servers`), transport helpers, GUI stubs, and clean
// shutdown for `StandaloneMCPBackend`.
//
// Domain implementations live in cohesive sibling extension files:
// - `StandaloneMCPBackend+Discovery.swift`
// - `StandaloneMCPBackend+PacketInspector.swift`
// - `StandaloneMCPBackend+AFPSessions.swift`
// - `StandaloneMCPBackend+FileTarget.swift`
// - `StandaloneMCPBackend+ClassicMac.swift`
// - `StandaloneMCPBackend+Printing.swift`
// - `StandaloneMCPBackend+Services.swift`
// - `StandaloneMCPBackend+ServiceSnapshots.swift`
// - `StandaloneMCPBackend+P2P.swift`
// - `StandaloneMCPBackend+Mounts.swift`
// - `StandaloneMCPBackend+PPC.swift`
// - `StandaloneMCPBackend+ANA.swift`
// - `StandaloneMCPBackend+ANAScreen.swift`

#if !os(WASI)
public import Foundation
import Logging
public import MCP
import AppleTalkCore
import AFPProtocol
import AFPServer
import AFPSession
import AFPFuse
import AfterTalkClient
public import AfterTalkDaemon
import AppleTalkRouter
public import AppleTalkP2P
import AppleNetworkAssistant
import ClassicMacArchives
import MacIPGateway
import PAPProtocol
import AirPrintBridge
import PPCToolbox
import TimeServer
import ARAPServer
import NetBootServer
import RetroProxy
import Shared
import Utilities

/// Runs every MCP tool without the desktop app.
///
/// `GUIMCPBackend` holds one too: the tools that don't depend on the app call it directly
/// (``AfterTalkMCPBackend/standalone``), and it answers for services that the app doesn't run.
public actor StandaloneMCPBackend: AfterTalkMCPBackend {
    public nonisolated var standalone: StandaloneMCPBackend { self }
    public nonisolated let configuration: MCPConfiguration
    public nonisolated let eventBus: MCPEventBus
    public nonisolated let coordinator: MachineCoordinator
    public nonisolated let daemonSupervisor: DaemonSupervisor
    let transferTracker: MCPTransferTracker

    let logger = Logger(label: "com.codebutler.aftertalk.mcp.backend")

    // MARK: - AFP Session Pool

    /// An open connection to a file server, which the tools name by `id`.
    struct ManagedAFPSession {
        let id: String
        let session: AFPSession
        let serverName: String
        /// How the server was reached.
        let transport: TransportSpec
        let hostDescription: String
        let transportType: String
        let serverKey: String?
        /// What opened the session and its first volume, so that a mount can connect again by itself.
        let login: (username: String, password: String, isGuest: Bool, volumePassword: String?)
        let isReadOnly: Bool
        var lastUsed: Date
        var openVolumes: Set<String>
        var loginMessage: String?
        var noticeTask: Task<Void, Never>?
    }

    var sessions: [String: ManagedAFPSession] = [:]
    var nextSessionNumber: Int = 1

    // MARK: - ANA / ARD Persistent Session Pool

    /// An open Network Assistant connection to a Mac, which the tools name by `id`.
    struct ManagedANASession {
        let id: String
        let session: ANASession
        let target: String
        let transportType: String
        var lastUsed: Date
        var activeChat: ANAChatSession? = nil
        /// Whether a client that may only read opened it. Such clients may close only these.
        var isFromReadOnlyClient = !MCPStoredSecrets.areAllowed
    }

    var anaSessions: [String: ManagedANASession] = [:]
    var nextANASessionNumber: Int = 1

    /// Closes sessions that nobody uses any more, see ``closeIdleSessionsLater()``.
    var idleSessionTask: Task<Void, Never>?

    // MARK: - P2P Manager (lazy-initialized)

    /// The node of the desktop app, when this backend belongs to one.
    let appPeerManager: (@Sendable () async -> P2PManager?)?
    var p2pManager: P2PManager?
    var p2pStarted: Bool = false

    // MARK: - Linux FUSE Mount Sessions

    #if os(Linux)
    var fuseMounts: [String: (session: FuseMountSession, client: AFPClient, volumeID: UInt16, volumeName: String, host: String, task: Task<Void, Never>)] = [:]
    #endif

    // MARK: - Cached Last Discovery

    var lastDiscoverySummary: Value = .object([:])

    public init(
        configuration: MCPConfiguration = MCPConfiguration(),
        eventBus: MCPEventBus = MCPEventBus(),
        coordinator: MachineCoordinator? = nil,
        daemonSupervisor: DaemonSupervisor? = nil,
        appPeerManager: (@Sendable () async -> P2PManager?)? = nil
    ) {
        self.appPeerManager = appPeerManager
        self.configuration = configuration
        self.eventBus = eventBus
        self.coordinator = coordinator ?? MachineCoordinator(pacingMilliseconds: configuration.perMachinePacingMilliseconds)
        self.transferTracker = MCPTransferTracker(eventBus: eventBus)
        if let daemonSupervisor {
            self.daemonSupervisor = daemonSupervisor
        } else {
            let bus = eventBus
            self.daemonSupervisor = DaemonSupervisor(
                options: DaemonSupervisorOptions(
                    useXPC: configuration.useXPC,
                    defaultInterface: configuration.defaultInterface,
                    defaultTransportType: configuration.defaultTransportType,
                    defaultReceiveInterface: configuration.defaultReceiveInterface,
                    afterTalkVersion: configuration.serverVersion,
                    volumeStateDirectory: configuration.volumeStateDirectory
                ),
                onServiceChanged: { sid in
                    if sid == "packets" {
                        await bus.notifyResourceUpdated("aftertalk://packets")
                    } else {
                        await bus.notifyResourceUpdated("aftertalk://services", "aftertalk://services/\(sid)/snapshot")
                    }
                },
                onPacketCaptured: { _ in
                    await bus.notifyResourceUpdated("aftertalk://packets")
                }
            )
        }
    }

    public func transfersSnapshot() async -> Value {
        await transferTracker.snapshot()
    }

    // MARK: - Capabilities & Host Introspection

    public func capabilitiesSnapshot() async -> Value {
        #if os(macOS)
        let platform = "macOS"
        #elseif os(Linux)
        let platform = "Linux"
        #else
        let platform = "Other"
        #endif
        return .object([
            "server_name": .string(configuration.serverName),
            "server_version": .string(configuration.serverVersion),
            "mode": .string(configuration.mode.rawValue),
            "platform": .string(platform),
            "read_only": .bool(configuration.readOnly),
            "enabled_profiles": .array(configuration.enabledProfiles.map(\.rawValue).sorted().map { .string($0) }),
            "available_profiles": .array(MCPProfile.allCases.map(\.rawValue).map { .string($0) }),
            "supported_transports": .array(["tcp", "ethertalk", "ltoudp", "aurp", "tashtalk", "p2p", "bonjour", "slp"].map { .string($0) }),
            "supported_file_targets": .array(["afp", "local", "disk_image", "archive"].map { .string($0) }),
            "supported_service_kinds": .array([
                "packet_monitor", "afp_server", "backup", "print_server", "router", "macip",
                "time_server", "chat", "netboot", "retro_proxy", "arap"
            ].map { .string($0) }),
            "default_interface": configuration.defaultInterface.map { .string($0) } ?? .string(NetworkInterfaces.defaultEthernetInterface()),
            "use_xpc": .bool(configuration.useXPC),
            "socket_path": .string(configuration.socketPath),
        ])
    }

    public func listInterfaces() async -> Value {
        let defaultIface = NetworkInterfaces.defaultEthernetInterface()
        let active = NetworkInterfaces.allEthernetInterfaces()
        let ethList: [Value] = active.map { iface in
            let mac = NetworkInterfaces.macAddress(for: iface)?.map { String(format: "%02x", $0) }.joined(separator: ":")
            return .object([
                "name": .string(iface),
                "is_default": .bool(iface == defaultIface),
                "mac_address": mac.map { .string($0) } ?? .null,
            ])
        }
        let serials: [Value] = SerialPortDiscovery.availableDevices().map { dev in
            .object([
                "path": .string(dev.path),
                "name": .string(dev.name),
                "kind": .string(dev.kind.rawValue),
            ])
        }
        return .object([
            "default_interface": .string(defaultIface),
            "runtime_mode": .string(configuration.useXPC ? "xpc" : "standalone"),
            "ethernet_interfaces": .array(ethList),
            "serial_devices": .array(serials),
        ])
    }

    public func savedServersSnapshot() async -> Value {
        let records = loadSavedServersSafe()
        let items: [Value] = records.map { s in
            .object([
                "key": .string(s.key),
                "name": .string(s.name),
                "transport_type": .string(s.transportType),
                "host": .string(s.host),
                "port": .int(Int(s.port)),
                "interface": s.interface.map { .string($0) } ?? .null,
                "is_guest": .bool(s.isGuest),
                "username": .string(s.username),
                "has_saved_password": .bool(!s.password.isEmpty),
                "last_volume": .string(s.lastVolume),
                "last_connected": .string(ISO8601DateFormatter().string(from: s.lastConnected)),
            ])
        }
        return .object([
            "count": .int(items.count),
            "servers": .array(items),
        ])
    }

    /// The desktop app's saved servers. They carry passwords only when this call may use stored
    /// passwords (``MCPStoredSecrets``).
    func loadSavedServersSafe() -> [SavedServer] {
        Self.loadSavedServers(from: SavedServer.appListURL, passwords: .app)
    }

    static func loadSavedServers(from url: URL, passwords: SavedPasswordStore) -> [SavedServer] {
        SavedServer.loadList(from: url, passwords: MCPStoredSecrets.areAllowed ? passwords : nil)
    }

    // MARK: - Internal Transport Helpers

    func resolveAppleTalkTransport(_ spec: TransportSpec?) throws -> Shared.NetworkTransport {
        try (spec ?? TransportSpec()).resolveNetworkTransport(
            defaultInterface: configuration.defaultInterface,
            defaultTransportType: configuration.defaultTransportType
        ).transport
    }

    func openDatagramIO(
        transport: Shared.NetworkTransport,
        replySocket: UInt8 = 0x20,
        isServerNode: Bool = false,
        preferredNode: UInt8? = nil
    ) async throws -> OpenedAppleTalkIO {
        try await AppleTalkDatagramOpener.open(
            transport: transport,
            mode: configuration.useXPC ? .xpc : .standalone,
            replySocket: replySocket,
            receiveInterface: configuration.defaultReceiveInterface,
            isServerNode: isServerNode,
            preferredNode: preferredNode,
            promiscuous: true
        )
    }

    /// Opens the network that `spec` names for as long as `body` runs.
    func withClient<T: Sendable>(
        transport spec: TransportSpec?,
        replySocket: UInt8,
        setup: AppleTalkClientSetup = AppleTalkClientSetup(),
        _ body: (AppleTalkClient) async throws -> T
    ) async throws -> T {
        try await withAppleTalkClient(
            transport: resolveAppleTalkTransport(spec),
            mode: configuration.useXPC ? .xpc : .standalone,
            replySocket: replySocket,
            receiveInterface: configuration.defaultReceiveInterface,
            setup: setup,
            body
        )
    }

    /// Opens the network that `spec` names. The caller closes the connection.
    func openClient(
        transport spec: TransportSpec?, replySocket: UInt8, setup: AppleTalkClientSetup = AppleTalkClientSetup()
    ) async throws -> AppleTalkClient {
        try await AppleTalkDatagramOpener.openClient(
            transport: resolveAppleTalkTransport(spec),
            mode: configuration.useXPC ? .xpc : .standalone,
            replySocket: replySocket,
            receiveInterface: configuration.defaultReceiveInterface,
            setup: setup
        )
    }

    // MARK: - The app's windows, which only `GUIMCPBackend` can reach

    public func guiGetState(path: String?) async throws -> Value {
        throw AfterTalkMCPError.guiNotAttached
    }

    public func guiDispatch(action: String, params: [String: Value]?) async throws -> Value {
        throw AfterTalkMCPError.guiNotAttached
    }

    public func guiScreenshot(windowID: String?) async throws -> (payload: Value, pngData: Data) {
        throw AfterTalkMCPError.guiNotAttached
    }

    // MARK: - Clean Shutdown

    var isShuttingDown = false
    var p2pDesiredEnabled = false

    public func shutdown() async {
        isShuttingDown = true
        await daemonSupervisor.shutdown()
        await closeClientState()
    }

    /// Ends everything that this backend opened for its own clients: connections to Macs, mounts and
    /// its P2P node. Services keep running, because the supervisor may be shared with the daemon.
    func closeClientState() async {
        isShuttingDown = true
        p2pDesiredEnabled = false
        idleSessionTask?.cancel()
        idleSessionTask = nil

        if let p2p = p2pManager {
            p2pStarted = false
            await p2p.stop()
        }

        #if os(Linux)
        for (_, m) in fuseMounts {
            try? await m.session.stopAsync()
            m.task.cancel()
            try? await m.client.closeVolume(m.volumeID)
            await m.client.disconnect()
        }
        fuseMounts.removeAll()
        #endif

        let sessionIDs = Array(sessions.keys)
        for sid in sessionIDs {
            _ = try? await disconnectAFP(sessionID: sid)
        }

        await closeAllANASessions()
    }
}
#endif
