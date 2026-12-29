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
import AppleTalkRouter
import AppleTalkP2P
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

/// Full-featured headless ``AfterTalkMCPBackend`` actor.
///
/// Also reused as the fallback/helper layer by `GUIMCPBackend` for operations
/// not directly held in `AppState` (eliminating code duplication between CLI and GUI!).
public actor StandaloneMCPBackend: AfterTalkMCPBackend {
    public nonisolated let configuration: MCPConfiguration
    public nonisolated let eventBus: MCPEventBus
    public nonisolated let coordinator: MachineCoordinator
    let transferTracker: MCPTransferTracker

    let logger = Logger(label: "com.codebutler.aftertalk.mcp.backend")

    // MARK: - AFP Session Pool

    struct ManagedAFPSession {
        let id: String
        let session: AFPSession
        let serverName: String
        let hostDescription: String
        let transportType: String
        let serverKey: String?
        let isReadOnly: Bool
        var lastUsed: Date
        var openVolumes: Set<String>
        var loginMessage: String?
        var noticeTask: Task<Void, Never>?
    }

    var sessions: [String: ManagedAFPSession] = [:]
    var nextSessionNumber: Int = 1

    // MARK: - ANA / ARD Persistent Session Pool

    struct ManagedANASession {
        let id: String
        let session: ANASession
        let target: String
        let transportType: String
        var lastUsed: Date
        var activeChat: ANAChatSession? = nil
    }

    var anaSessions: [String: ManagedANASession] = [:]
    var nextANASessionNumber: Int = 1

    // MARK: - Packet Monitor Ring Buffer (2,000 packets)

    struct PacketBufferState {
        static let capacity = 2000
        var isCapturing: Bool = false
        var interface: String = ""
        var modeLabel: String = ""
        var activeProtocolFilter: Set<AppleTalkPacketProtocol> = []
        var packets: [DecodedAppleTalkPacket] = []
        var totalCaptured: UInt64 = 0
        var nextID: UInt64 = 1
        var selectedPacketID: UInt64? = nil
        var task: Task<Void, Never>? = nil
    }

    var packetBuffer = PacketBufferState()

    // MARK: - Managed Services Registry

    enum RunningServiceHandle {
        case packetMonitor
        case afpServer(server: AFPServerCore, task: Task<Void, Never>, configSummary: Value)
        case printServer(
            multiServer: PAPMultiPrinterServer?,
            lprServer: LPRServer?,
            io: (any AppleTalkDatagramIO)?,
            jobs: PrintJobRecorder,
            configSummary: Value
        )
        case airPrintBridge(
            bridge: AirPrintBridge,
            io: (any AppleTalkDatagramIO)?
        )
        case router(router: AppleTalkRouter)
        case macip(gateway: MacIPGateway, io: any AppleTalkDatagramIO)
        case timeServer(timeLord: TimeLordServer?, sntp: SNTPServer?, io: (any AppleTalkDatagramIO)?)
        case netboot(coordinator: NetBootServerCoordinator)
        case retroProxy(http: RetroHTTPProxyServer?, tls: RetroTLSBridgeServer?, logBuffer: RetroProxyLogBuffer)
        case arap(server: ARAPServer)
        case adspBridge(task: Task<Void, Never>, summary: Value)
        case backup(manager: AFPBackupManager)
    }

    struct ManagedServiceEntry {
        let id: String
        let kind: String
        let startedAt: Date
        let handle: RunningServiceHandle
    }

    var services: [String: ManagedServiceEntry] = [:]
    var nextServiceNumber: Int = 1

    // MARK: - P2P Manager (lazy-initialized)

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
        coordinator: MachineCoordinator? = nil
    ) {
        self.configuration = configuration
        self.eventBus = eventBus
        self.coordinator = coordinator ?? MachineCoordinator(pacingMilliseconds: configuration.perMachinePacingMilliseconds)
        self.transferTracker = MCPTransferTracker(eventBus: eventBus)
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
                "time_server", "netboot", "retro_proxy", "arap", "adsp_bridge"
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

    func loadSavedServersSafe() -> [SavedServer] {
        #if os(macOS)
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        let url = appSupport.appendingPathComponent("AfterTalkGUI/servers.json")
        #else
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/aftertalk/servers.json")
        #endif
        guard let data = try? Data(contentsOf: url) else { return [] }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        var loaded = (try? dec.decode([SavedServer].self, from: data)) ?? []
        #if os(macOS)
        for i in loaded.indices {
            if loaded[i].password.isEmpty {
                loaded[i].password = KeychainCredentialStore.get(serverKey: loaded[i].key, kind: .loginPassword)
            }
            if loaded[i].volumePassword.isEmpty {
                loaded[i].volumePassword = KeychainCredentialStore.get(serverKey: loaded[i].key, kind: .volumePassword)
            }
        }
        #endif
        return loaded
    }

    // MARK: - Internal Transport Helpers

    func resolveAppleTalkTransport(_ spec: TransportSpec?) throws -> Shared.NetworkTransport {
        let effective = spec ?? TransportSpec(
            type: configuration.defaultTransportType ?? "ethertalk",
            interface: configuration.defaultInterface ?? NetworkInterfaces.defaultEthernetInterface()
        )
        let (tx, _) = try effective.resolveNetworkTransport(
            defaultInterface: configuration.defaultInterface,
            defaultTransportType: configuration.defaultTransportType
        )
        return tx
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

    // MARK: - GUI Stubs (overridden by GUIMCPBackend)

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
        p2pDesiredEnabled = false
        let serviceIDs = Array(services.keys)
        for sid in serviceIDs {
            _ = try? await stopService(serviceID: sid, graceSeconds: nil, message: nil)
        }
        packetBuffer.task?.cancel()
        packetBuffer.task = nil
        packetBuffer.isCapturing = false

        if let p2p = p2pManager {
            p2pStarted = false
            await p2p.stop()
        }

        #if os(Linux)
        for (_, m) in fuseMounts {
            await m.session.stopAsync()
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

/// Thread-safe recorder capturing received virtual printer jobs for MCP inspection.
final class PrintJobRecorder: @unchecked Sendable {
    struct Entry: Codable, Sendable {
        let id: String
        let title: String
        let source: String
        let byteCount: Int
        let outputDetail: String
        let receivedAt: Date
    }

    private let lock = NSLock()
    private var entries: [Entry] = []

    func record(title: String, source: String, byteCount: Int, outputDetail: String) {
        lock.withLock {
            entries.insert(
                Entry(
                    id: UUID().uuidString,
                    title: title,
                    source: source,
                    byteCount: byteCount,
                    outputDetail: outputDetail,
                    receivedAt: Date()
                ),
                at: 0
            )
            if entries.count > 100 {
                entries.removeLast(entries.count - 100)
            }
        }
    }

    func list() -> [Entry] {
        lock.withLock { entries }
    }
}

/// Thread-safe error box used to capture async startup failures before `waitUntilListening()` resumes.
final class StartErrorBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: (any Error)?

    func set(_ error: any Error) {
        lock.withLock { stored = error }
    }

    var error: (any Error)? {
        lock.withLock { stored }
    }
}
#endif
