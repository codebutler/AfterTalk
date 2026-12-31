// DaemonSupervisor.swift
// AfterTalkDaemon
//
// Shared headless multi-service supervision actor extracted from
// `StandaloneMCPBackend+Services.swift`. Supervises all AfterTalk services
// (AFP File Sharing, PAP/LPR Printing, AirPrint Bridge, AppleTalk Router,
// P2P Trusted Peers, Scheduled Backups, NetBoot, Retro Proxy & TLS Bridge,
// MacIP Gateway, ARAP/PPP Dial-In, Time Server, Packet Monitor, ADSP Bridge)
// from a single versioned `daemon.json` config and `EncryptedFileCredentialStore`.

#if !os(WASI)

public import Foundation
import Logging
public import AppleTalkCore
import AFPServer
import AFPSession
import AppleTalkRouter
public import AppleTalkP2P
import ClassicMacArchives
import MacIPGateway
import PAPProtocol
import AirPrintBridge
import TimeServer
import ARAPServer
import NetBootServer
import RetroProxy
public import AfterTalkClient
import Shared
import Utilities

/// Thread-safe recorder capturing received virtual printer jobs for daemon / MCP inspection.
public final class DaemonPrintJobRecorder: @unchecked Sendable {
    public struct Entry: Codable, Sendable, Equatable {
        public let id: String
        public let title: String
        public let source: String
        public let byteCount: Int
        public let outputDetail: String
        public let receivedAt: Date

        public init(
            id: String = UUID().uuidString,
            title: String,
            source: String,
            byteCount: Int,
            outputDetail: String,
            receivedAt: Date = Date()
        ) {
            self.id = id
            self.title = title
            self.source = source
            self.byteCount = byteCount
            self.outputDetail = outputDetail
            self.receivedAt = receivedAt
        }
    }

    private let lock = NSLock()
    private var entries: [Entry] = []

    public init() {}

    public func record(title: String, source: String, byteCount: Int, outputDetail: String) {
        lock.withLock {
            entries.insert(
                Entry(
                    title: title,
                    source: source,
                    byteCount: byteCount,
                    outputDetail: outputDetail
                ),
                at: 0
            )
            if entries.count > 100 {
                entries.removeLast(entries.count - 100)
            }
        }
    }

    public func list() -> [Entry] {
        lock.withLock { entries }
    }
}

/// Thread-safe error box used to capture async startup failures before `waitUntilListening()` resumes.
final class DaemonStartErrorBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: (any Error)?

    func set(_ error: any Error) {
        lock.withLock { stored = error }
    }

    var error: (any Error)? {
        lock.withLock { stored }
    }
}

/// Runtime options passed to ``DaemonSupervisor`` beyond `daemon.json`.
public struct DaemonSupervisorOptions: Sendable, Equatable {
    public var useXPC: Bool
    public var defaultInterface: String?
    public var defaultTransportType: String?
    public var defaultReceiveInterface: String?
    public var afterTalkVersion: String
    /// Where shared folders keep file IDs, comments and attributes between runs
    /// (``AFPServerConfig/volumeStateDirectory``); nil keeps them in memory.
    public var volumeStateDirectory: URL?

    public init(
        useXPC: Bool = false,
        defaultInterface: String? = nil,
        defaultTransportType: String? = nil,
        defaultReceiveInterface: String? = nil,
        afterTalkVersion: String = "1.0.0",
        volumeStateDirectory: URL? = nil
    ) {
        self.useXPC = useXPC
        self.defaultInterface = defaultInterface
        self.defaultTransportType = defaultTransportType
        self.defaultReceiveInterface = defaultReceiveInterface
        self.afterTalkVersion = afterTalkVersion
        self.volumeStateDirectory = volumeStateDirectory
    }
}

/// Unified multi-service supervision actor shared by `aft daemon`, `StandaloneMCPBackend`,
/// and remote daemon management.
public actor DaemonSupervisor {

    public typealias PacketCallback = @Sendable (DecodedAppleTalkPacket) async -> Void
    public typealias ChangeCallback = @Sendable (String) async -> Void

    private let logger = Logger(label: "com.codebutler.aftertalk.daemon.supervisor")
    /// For the print servers' job callbacks, which do not run on this actor.
    private static let printLogger = Logger(label: "com.codebutler.aftertalk.daemon.print")

    public private(set) var config: DaemonConfig
    public let options: DaemonSupervisorOptions
    public let credentialStore: EncryptedFileCredentialStore?
    public let startedAt: Date

    private var onServiceChanged: ChangeCallback?
    private var onPacketCaptured: PacketCallback?

    // MARK: - Packet Monitor Ring Buffer (2,000 packets)

    public struct PacketBufferSnapshot: Sendable {
        public let isCapturing: Bool
        public let interface: String
        public let modeLabel: String
        public let activeProtocolFilter: Set<AppleTalkPacketProtocol>
        public let packets: [DecodedAppleTalkPacket]
        public let totalCaptured: UInt64
        public let selectedPacketID: UInt64?
    }

    private struct PacketBufferState {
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

    private var packetBuffer = PacketBufferState()
    private var isShuttingDown = false

    // MARK: - Managed Services Registry

    enum RunningServiceHandle {
        case packetMonitor
        case afpServer(server: AFPServerCore, task: Task<Void, Never>, configSummary: DaemonValue)
        case printServer(
            multiServer: PAPMultiPrinterServer?,
            lprServer: LPRServer?,
            io: (any AppleTalkDatagramIO)?,
            jobs: DaemonPrintJobRecorder,
            configSummary: DaemonValue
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
        case adspBridge(task: Task<Void, Never>, summary: DaemonValue)
        case backup(manager: AFPBackupManager)
        case p2p(manager: P2PManager)
    }

    struct ManagedServiceEntry {
        let id: String
        let kind: DaemonServiceKind
        let startedAt: Date
        var restartCount: Int
        var lastError: String?
        let rawConfig: [String: DaemonValue]
        let handle: RunningServiceHandle
    }

    private var services: [String: ManagedServiceEntry] = [:]
    private var failedServices: [String: (kind: DaemonServiceKind, error: String)] = [:]
    private var nextServiceNumber: Int = 1
    /// Service IDs whose start is still in progress. A start suspends many times before the
    /// service appears in ``services``, so the ID is reserved here before the first suspension.
    private var startingServiceIDs: Set<String> = []

    // MARK: - Lazy P2P Manager

    private var p2pManager: P2PManager?
    private var p2pStarted: Bool = false

    public init(
        config: DaemonConfig = DaemonConfig(),
        options: DaemonSupervisorOptions = DaemonSupervisorOptions(),
        credentialStore: EncryptedFileCredentialStore? = nil,
        onServiceChanged: ChangeCallback? = nil,
        onPacketCaptured: PacketCallback? = nil
    ) {
        self.config = config
        self.options = options
        self.credentialStore = credentialStore
        self.startedAt = Date()
        self.onServiceChanged = onServiceChanged
        self.onPacketCaptured = onPacketCaptured
    }

    public func setCallbacks(
        onServiceChanged: ChangeCallback? = nil,
        onPacketCaptured: PacketCallback? = nil
    ) {
        if let onServiceChanged { self.onServiceChanged = onServiceChanged }
        if let onPacketCaptured { self.onPacketCaptured = onPacketCaptured }
    }

    /// Ports of this daemon's AFP, LPR, Retro Proxy and TLS bridge services, for the MacIP
    /// gateway and PPP dial-in. Services declared in `daemon.json` count before they run, because the gateway may
    /// start first. A service that is started by hand later is not included.
    func macServicePorts() async -> [UInt16] {
        var ports = Set<UInt16>()
        for service in config.services where service.enabled {
            ports.formUnion(DaemonServiceConfigParser.macServicePorts(kind: service.kind, service.config))
        }
        for entry in services.values {
            switch entry.handle {
            case .afpServer(let server, _, _):
                if let port = await server.boundTCPPort { ports.insert(port) }
            case .printServer(_, let lprServer?, _, _, _):
                ports.insert(await lprServer.boundPort)
            case .retroProxy:
                ports.formUnion(DaemonServiceConfigParser.macServicePorts(kind: entry.kind, entry.rawConfig))
            default:
                break
            }
        }
        ports.remove(0)
        return ports.sorted()
    }

    // MARK: - Declarative Supervision (`daemon.json`)

    /// Starts every enabled service declared in `config.services`, isolating
    /// failures per service so one misconfigured entry never aborts the daemon.
    public func startConfiguredServices() async -> [DaemonServiceStartResult] {
        var results: [DaemonServiceStartResult] = []
        for svc in config.services where svc.enabled {
            // Skip if already running under the same ID.
            if services[svc.id] != nil {
                results.append(DaemonServiceStartResult(id: svc.id, kind: svc.kind, started: true))
                continue
            }
            // MCP is managed at the CLI / remote-tunnel boundary rather than inside the service pool.
            if svc.kind == .mcp {
                continue
            }
            do {
                _ = try await startService(kind: svc.kind.rawValue, config: svc.config, serviceID: svc.id)
                failedServices.removeValue(forKey: svc.id)
                results.append(DaemonServiceStartResult(id: svc.id, kind: svc.kind, started: true))
            } catch {
                logger.error("Failed to start configured service '\(svc.id)' (\(svc.kind.rawValue)): \(error.localizedDescription)")
                failedServices[svc.id] = (kind: svc.kind, error: error.localizedDescription)
                results.append(DaemonServiceStartResult(id: svc.id, kind: svc.kind, started: false, error: error.localizedDescription))
            }
        }
        return results
    }

    /// Hot-reloads `daemon.json`: stops removed or disabled services, starts newly
    /// enabled services, and restarts services whose configuration changed.
    public func reloadConfig(_ newConfig: DaemonConfig) async -> DaemonReloadResult {
        let oldConfigByID = Dictionary(uniqueKeysWithValues: config.services.map { ($0.id, $0) })
        let newEnabledByID = Dictionary(uniqueKeysWithValues: newConfig.services.filter(\.enabled).map { ($0.id, $0) })
        self.config = newConfig

        var stoppedIDs: [String] = []
        var startedIDs: [String] = []
        var failed: [String: String] = [:]

        // 1. Stop services that were removed, disabled, or whose config changed.
        for (id, entry) in services {
            if let next = newEnabledByID[id] {
                if let prev = oldConfigByID[id], prev.kind == next.kind, prev.config == next.config {
                    continue
                }
                // Config changed — stop and restart below.
                _ = try? await stopService(serviceID: id, graceSeconds: nil, message: nil)
                stoppedIDs.append(id)
            } else if oldConfigByID[id] != nil {
                // Previously config-managed, now removed or disabled.
                _ = try? await stopService(serviceID: id, graceSeconds: nil, message: nil)
                stoppedIDs.append(id)
            } else {
                // Dynamically started service not declared in daemon.json — leave running.
                _ = entry
            }
        }

        // 2. Start newly added, newly enabled, or changed services.
        for svc in newConfig.services where svc.enabled && svc.kind != .mcp {
            guard services[svc.id] == nil else { continue }
            do {
                _ = try await startService(kind: svc.kind.rawValue, config: svc.config, serviceID: svc.id)
                failedServices.removeValue(forKey: svc.id)
                startedIDs.append(svc.id)
            } catch {
                failedServices[svc.id] = (kind: svc.kind, error: error.localizedDescription)
                failed[svc.id] = error.localizedDescription
            }
        }

        await onServiceChanged?("reload")
        return DaemonReloadResult(stoppedIDs: stoppedIDs.sorted(), startedIDs: startedIDs.sorted(), failed: failed)
    }

    /// Builds a complete ``DaemonRuntimeStatus`` snapshot of the host and all
    /// supervised services.
    public func runtimeStatus(pid: Int32, configPath: String?) async -> DaemonRuntimeStatus {
        let summaries = await listServiceSummaries(kind: nil)
        var peerCode: String? = nil
        var fingerprint: String? = nil
        if let mgr = p2pManager {
            let snap = await mgr.snapshot()
            peerCode = snap.peerCode
            fingerprint = snap.fingerprint
        }
        let caps = DaemonHostCapabilities.currentHost(
            hostName: config.hostName,
            hostID: config.hostID,
            version: options.afterTalkVersion,
            allowMCPTunnel: config.remoteManagement.allowMCPTunneling,
            allowP2P: config.remoteManagement.allowP2P,
            lanFallbackEnabled: config.remoteManagement.lanFallback.enabled
        )
        return DaemonRuntimeStatus(
            hostName: config.hostName,
            hostID: config.hostID,
            pid: pid,
            version: options.afterTalkVersion,
            platform: caps.platform,
            startedAt: startedAt,
            updatedAt: Date(),
            configPath: configPath,
            p2pPeerCode: peerCode,
            p2pFingerprint: fingerprint,
            capabilities: caps,
            services: summaries
        )
    }

    // MARK: - P2P Manager Access

    public func ensureP2PManager() throws -> P2PManager {
        if let existing = p2pManager { return existing }
        let identity = try NodeIdentity.loadOrCreate()
        let store = TrustStore()
        let mgr = P2PManager(identity: identity, trustStore: store)
        p2pManager = mgr
        return mgr
    }

    public func setP2PManager(_ manager: P2PManager, started: Bool) {
        self.p2pManager = manager
        self.p2pStarted = started
    }

    public func isP2PStarted() -> Bool {
        p2pStarted
    }

    public func startP2P() async throws -> P2PManager {
        let mgr = try ensureP2PManager()
        if !p2pStarted {
            await mgr.start()
            p2pStarted = true
        }
        return mgr
    }

    public func stopP2P() async {
        if let mgr = p2pManager, p2pStarted {
            await mgr.stop()
            p2pStarted = false
        }
    }

    // MARK: - Unified Service Lifecycle

    public func listServiceSummaries(kind: String? = nil) async -> [DaemonServiceSummary] {
        let filterKind = kind.flatMap { DaemonServiceKind.parse($0) }
        var out: [DaemonServiceSummary] = []

        for entry in services.values {
            if let filterKind, entry.kind != filterKind { continue }
            let statusVal = (try? await serviceStatus(serviceID: entry.id))?.objectValue ?? [:]
            out.append(DaemonServiceSummary(
                id: entry.id,
                kind: entry.kind,
                state: .running,
                startedAt: entry.startedAt,
                restartCount: entry.restartCount,
                lastError: entry.lastError,
                details: statusVal
            ))
        }

        for (id, info) in failedServices {
            guard services[id] == nil else { continue }
            if let filterKind, info.kind != filterKind { continue }
            out.append(DaemonServiceSummary(
                id: id,
                kind: info.kind,
                state: .failed,
                startedAt: nil,
                restartCount: 0,
                lastError: info.error,
                details: [:]
            ))
        }

        return out.sorted { $0.id < $1.id }
    }

    public func listServices(kind: String? = nil) -> DaemonValue {
        let items: [DaemonValue] = services.values
            .filter { entry in
                guard let kind else { return true }
                if let parsed = DaemonServiceKind.parse(kind) {
                    return entry.kind == parsed
                }
                return entry.kind.rawValue.caseInsensitiveCompare(kind) == .orderedSame
            }
            .sorted { $0.id < $1.id }
            .map { entry in
                .object([
                    "service_id": .string(entry.id),
                    "kind": .string(entry.kind.rawValue),
                    "state": .string("running"),
                    "started_at": .string(ISO8601DateFormatter().string(from: entry.startedAt)),
                    "snapshot_uri": .string("aftertalk://services/\(entry.id)/snapshot"),
                ])
            }
        return .object([
            "count": .int(items.count),
            "services": .array(items),
        ])
    }

    public func startService(
        kind: String,
        config rawCfg: [String: DaemonValue]? = nil,
        serviceID: String? = nil
    ) async throws -> DaemonValue {
        guard !isShuttingDown else {
            throw DaemonError.operationFailed("Daemon supervisor is shutting down.")
        }
        let lowerKind = kind.lowercased()
        let sid: String
        if let serviceID {
            sid = serviceID
        } else {
            while services["\(lowerKind)_\(nextServiceNumber)"] != nil
                    || startingServiceIDs.contains("\(lowerKind)_\(nextServiceNumber)") {
                nextServiceNumber += 1
            }
            sid = "\(lowerKind)_\(nextServiceNumber)"
            nextServiceNumber += 1
        }
        // Replacing the registry entry of a running service would leave its listener open with
        // no way to stop it, so an ID that is in use is refused.
        guard services[sid] == nil, !startingServiceIDs.contains(sid) else {
            throw DaemonError.operationFailed(
                "A service with ID '\(sid)' is already running or starting. Stop or restart it, or choose another ID."
            )
        }
        startingServiceIDs.insert(sid)
        defer { startingServiceIDs.remove(sid) }
        let cfg = rawCfg ?? [:]
        let effectiveDefaultInterface = options.defaultInterface ?? self.config.defaultInterface

        // A service is made of several parts, and nothing can stop those that run already when a
        // later one fails, because the service never gets into the registry.
        var started: [@Sendable () async -> Void] = []
        do {
            try await launchService(
                kind: kind,
                config: cfg,
                serviceID: sid,
                defaultInterface: effectiveDefaultInterface,
                started: &started
            )
        } catch {
            for stop in started.reversed() { await stop() }
            throw error
        }

        if isShuttingDown {
            _ = try? await stopService(serviceID: sid, graceSeconds: 0, message: nil)
            throw DaemonError.operationFailed("Daemon supervisor is shutting down.")
        }

        await onServiceChanged?(sid)
        return try await serviceStatus(serviceID: sid)
    }

    /// Starts all parts of a service and registers it.
    ///
    /// - Parameter started: How to stop each part, added before the part starts. The caller runs
    ///   these in reverse order when this throws.
    private func launchService(
        kind: String,
        config cfg: [String: DaemonValue],
        serviceID sid: String,
        defaultInterface effectiveDefaultInterface: String?,
        started: inout [@Sendable () async -> Void]
    ) async throws {
        let lowerKind = kind.lowercased()
        switch lowerKind {
        case "packet_monitor":
            let txSpec = DaemonTransportSpec.decode(from: cfg["transport"])
            let tx = try resolveAppleTalkTransport(txSpec)
            let opened = try await openDatagramIO(transport: tx, replySocket: 0x20)
            packetBuffer.task?.cancel()
            packetBuffer.isCapturing = true
            packetBuffer.interface = opened.interface
            packetBuffer.modeLabel = opened.localEtherTalk != nil ? "Raw EtherTalk" : "DDP"
            if let protos = cfg["protocols"]?.arrayValue?.compactMap(\.stringValue) {
                packetBuffer.activeProtocolFilter = parseProtocolFilter(protos)
            } else {
                packetBuffer.activeProtocolFilter = []
            }
            let task = Task { [weak self] in
                while !Task.isCancelled {
                    guard let self else { break }
                    if let localEther = opened.localEtherTalk {
                        if let frame = try? await localEther.readFrame() {
                            await localEther.clearPendingDatagrams()
                            if let pkt = AppleTalkPacketDecoder.decodeFrame(
                                frame,
                                timestamp: Date(),
                                interface: opened.interface,
                                id: await self.allocatePacketID()
                            ) {
                                await self.appendBufferedPacket(pkt)
                            }
                        } else {
                            try? await Task.sleep(for: .milliseconds(5))
                        }
                    } else {
                        if let dg = try? await opened.io.readDDP() {
                            let pkt = AppleTalkPacketDecoder.decodeDatagram(
                                dg,
                                timestamp: Date(),
                                interface: opened.interface,
                                id: await self.allocatePacketID()
                            )
                            await self.appendBufferedPacket(pkt)
                        } else {
                            try? await Task.sleep(for: .milliseconds(10))
                        }
                    }
                }
                await opened.io.close()
            }
            packetBuffer.task = task
            services[sid] = ManagedServiceEntry(
                id: sid,
                kind: .packetMonitor,
                startedAt: Date(),
                restartCount: 0,
                lastError: nil,
                rawConfig: cfg,
                handle: .packetMonitor
            )

        case "afp_server", "file_sharing":
            let parsed = try DaemonServiceConfigParser.parseAFPServer(
                cfg,
                defaultInterface: effectiveDefaultInterface,
                credentialStore: credentialStore
            )
            let volumes: [any AFPServerVolume] = try parsed.volumes.enumerated().map { idx, vol in
                let vid = UInt16(idx + 1)
                if vol.isRemoteAFP, let proxyCfg = vol.remoteAFPConfig {
                    return RemoteAFPProxyVolume(
                        config: proxyCfg,
                        volumeID: vid,
                        forceReadOnly: vol.readOnly,
                        legacyVolumeSizeCap: vol.legacyVolumeSizeCap,
                        macEncoding: parsed.config.macEncoding,
                        unicodeNormalization: parsed.config.unicodeNormalization
                    )
                }
                if vol.isDiskImage {
                    return try AFPVolumeFactory.makeDiskImageVolume(
                        at: vol.localPath,
                        volumeID: vid,
                        name: vol.name.isEmpty ? nil : vol.name
                    )
                }
                return LocalFilesystemVolume(
                    name: vol.name,
                    volumeID: vid,
                    rootPath: URL(fileURLWithPath: vol.localPath),
                    readOnly: vol.readOnly,
                    isTimeMachineTarget: vol.isTimeMachineTarget,
                    quotaMegabytes: vol.quotaMegabytes,
                    legacyVolumeSizeCap: vol.legacyVolumeSizeCap,
                    macEncoding: parsed.config.macEncoding,
                    unicodeNormalization: parsed.config.unicodeNormalization,
                    autoRestoreTypeCreator: vol.autoRestoreTypeCreator
                )
            }
            var serverConfig = parsed.config
            serverConfig.volumeStateDirectory = options.volumeStateDirectory
            for (idx, vol) in parsed.volumes.enumerated() {
                serverConfig.volumeAccess[UInt16(idx + 1)] = AFPVolumeAccess(
                    guestAllowed: serverConfig.allowGuest,
                    guestReadOnly: vol.guestReadOnly
                )
            }
            let server = try await AFPServerCore(config: serverConfig, volumes: volumes)
            let startErrorBox = DaemonStartErrorBox()
            let task = Task<Void, Never> {
                do {
                    try await server.start()
                } catch is CancellationError {
                    // Normal shutdown
                } catch {
                    startErrorBox.set(error)
                    await server.stop()
                }
            }
            await server.waitUntilListening()
            if let err = startErrorBox.error {
                task.cancel()
                throw err
            }
            let actualTCPPort = await server.boundTCPPort ?? parsed.config.tcpPort
            let proxySummaries: [DaemonValue] = volumes.compactMap { vol in
                guard vol.isRemoteAFP, let cfg = vol.remoteAFPConfig else { return nil }
                return .object([
                    "volume_id": .int(Int(vol.volumeID)),
                    "display_name": .string(vol.name),
                    "host": .string(cfg.host),
                    "port": .int(Int(cfg.port)),
                    "volume": .string(cfg.remoteVolume),
                    "is_guest": .bool(cfg.isGuest),
                    "username": cfg.isGuest ? .null : .string(cfg.username),
                    "read_only": .bool(vol.isReadOnly),
                    "url": .string(cfg.formattedURL(includeCredentials: false)),
                ])
            }
            let summary: DaemonValue = .object([
                "server_name": .string(parsed.config.serverName),
                "enable_appletalk": .bool(parsed.config.enableAppleTalk),
                "interface": .string(parsed.config.interface),
                "enable_tcp": .bool(parsed.config.enableTCP),
                "tcp_host": .string(parsed.config.tcpHost),
                "tcp_port": .int(Int(actualTCPPort)),
                "allow_guest": .bool(parsed.config.allowGuest),
                "auth_user": parsed.primaryAuthUser.map { .string($0) } ?? .null,
                "user_count": .int(parsed.config.users.count),
                "allow_change_password": .bool(parsed.config.userStore != nil),
                "supports_change_password": .bool(parsed.config.supportsPasswordChange),
                "login_message": .string(parsed.config.loginMessage),
                "mac_encoding": .string(parsed.config.macEncoding.rawValue),
                "unicode_normalization": .string(parsed.config.unicodeNormalization.rawValue),
                "uam_policy_uniform": .bool(parsed.config.transportUAMPolicy.isUniform),
                "tcp_uams": .array(parsed.config.advertisedUAMs(for: .localLAN, transport: .tcp).map { .string($0) }),
                "appletalk_uams": .array(parsed.config.advertisedUAMs(for: .localLAN, transport: .etherTalk).map { .string($0) }),
                "volumes": .array(volumes.map { .string($0.name) }),
                "proxy_volumes": .array(proxySummaries),
            ])
            services[sid] = ManagedServiceEntry(
                id: sid,
                kind: .afpServer,
                startedAt: Date(),
                restartCount: 0,
                lastError: nil,
                rawConfig: cfg,
                handle: .afpServer(server: server, task: task, configSummary: summary)
            )

        case "print_server", "print", "lpr":
            let parsed = try DaemonServiceConfigParser.parsePrintServer(cfg, kind: lowerKind)
            let recorder = DaemonPrintJobRecorder()
            let outputMode = parsed.outputMode
            let processingOptions = parsed.serviceConfig.processingOptions
            var multiServer: PAPMultiPrinterServer? = nil
            var openedIO: (any AppleTalkDatagramIO)? = nil
            var lprServer: LPRServer? = nil
            var boundLPRPort: UInt16 = 0
            var boundPrinters: [DaemonValue] = []

            if parsed.enablePAP {
                let papConfigs = parsed.serviceConfig.buildPAPConfigurations()
                if !papConfigs.isEmpty {
                    let tx = try resolveAppleTalkTransport(parsed.transportSpec)
                    let primarySocket = papConfigs[0].slsSocket
                    let opened = try await openDatagramIO(transport: tx, replySocket: primarySocket, isServerNode: true)
                    openedIO = opened.io
                    started.append { await opened.io.close() }
                    let multi = PAPMultiPrinterServer(
                        io: opened.io,
                        interface: opened.interface,
                        ownsIO: false,
                        configurations: papConfigs,
                        onJobReceived: { job in
                            let title = job.metadata.title ?? "Untitled"
                            let from = "\(job.sourceAddress.network).\(job.sourceAddress.node)"
                            let detail: String
                            do {
                                detail = try await PrintOutputBackend.processAsync(
                                    job: job,
                                    mode: outputMode,
                                    options: processingOptions
                                ).detail
                            } catch {
                                detail = "Failed: \(error)"
                                Self.printLogger.error("Print job \(title.debugDescription) from \(from) failed: \(error)")
                            }
                            recorder.record(title: title, source: from, byteCount: job.data.count, outputDetail: detail)
                        }
                    )
                    started.append { await multi.stop() }
                    let bound = try await multi.start()
                    boundPrinters = bound.map { b in
                        .object([
                            "name": .string(b.printerName),
                            "type": .string(b.printerType.rawValue),
                            "nbp_type": .string(b.nbpType),
                            "address": .string("\(b.address.network).\(b.address.node).\(b.address.socket)"),
                        ])
                    }
                    multiServer = multi
                }
            }

            if parsed.serviceConfig.enableLPR {
                let lprCfg = parsed.serviceConfig.buildLPRConfiguration()
                let lpr = LPRServer(configuration: lprCfg) { job in
                    let detail: String
                    do {
                        detail = try await PrintOutputBackend.processAsync(job: job, mode: outputMode).detail
                    } catch {
                        detail = "Failed: \(error)"
                        Self.printLogger.error("LPR print job failed: \(error)")
                    }
                    recorder.record(title: job.metadata.title ?? "LPR Job", source: "LPR", byteCount: job.data.count, outputDetail: detail)
                }
                started.append { await lpr.stop() }
                boundLPRPort = try await lpr.start()
                lprServer = lpr
            }

            let summary: DaemonValue = .object([
                "printer_name": .string(parsed.serviceConfig.printerName),
                "printer_types": .array(parsed.serviceConfig.printerTypes.map { .string($0.rawValue) }),
                "zone": .string(parsed.serviceConfig.zone),
                "green_bar": .bool(parsed.serviceConfig.greenBarPaper),
                "output_mode": .string(parsed.outputModeName),
                "pap_enabled": .bool(multiServer != nil),
                "bound_printers": .array(boundPrinters),
                "lpr_enabled": .bool(lprServer != nil),
                "lpr_bind_host": .string(parsed.serviceConfig.lprBindHost),
                "lpr_port": lprServer != nil ? .int(Int(boundLPRPort)) : .null,
            ])
            services[sid] = ManagedServiceEntry(
                id: sid,
                kind: .printServer,
                startedAt: Date(),
                restartCount: 0,
                lastError: nil,
                rawConfig: cfg,
                handle: .printServer(multiServer: multiServer, lprServer: lprServer, io: openedIO, jobs: recorder, configSummary: summary)
            )

        case "airprint_bridge", "airprint":
            let parsed = try DaemonServiceConfigParser.parseAirPrintBridge(cfg)
            var openedIO: (any AppleTalkDatagramIO)? = nil
            var ifaceName: String? = nil
            if parsed.attachAppleTalk {
                let tx = try resolveAppleTalkTransport(parsed.transportSpec)
                let opened = try await openDatagramIO(transport: tx, replySocket: 0x24, isServerNode: false)
                openedIO = opened.io
                started.append { await opened.io.close() }
                ifaceName = opened.interface
            }
            let bridge = AirPrintBridge(
                configuration: parsed.config,
                io: openedIO,
                interface: ifaceName,
                ownsIO: false,
                replySocket: 0x24
            )
            started.append { await bridge.stop() }
            _ = try await bridge.start()
            services[sid] = ManagedServiceEntry(
                id: sid,
                kind: .airPrintBridge,
                startedAt: Date(),
                restartCount: 0,
                lastError: nil,
                rawConfig: cfg,
                handle: .airPrintBridge(bridge: bridge, io: openedIO)
            )

        case "router":
            let rCfg = try DaemonServiceConfigParser.parseRouter(cfg)
            let router = AppleTalkRouter(config: rCfg)
            started.append { await router.stop() }
            try await router.start()
            services[sid] = ManagedServiceEntry(
                id: sid,
                kind: .router,
                startedAt: Date(),
                restartCount: 0,
                lastError: nil,
                rawConfig: cfg,
                handle: .router(router: router)
            )

        case "macip":
            let parsed = try DaemonServiceConfigParser.parseMacIP(cfg, serviceHostPorts: await macServicePorts())
            let tx = try resolveAppleTalkTransport(parsed.transportSpec)
            let opened = try await openDatagramIO(transport: tx, replySocket: parsed.config.socket, isServerNode: true)
            started.append { await opened.io.close() }
            let gw = MacIPGateway(io: opened.io, interface: opened.interface, ownsIO: false, configuration: parsed.config)
            started.append { await gw.stop() }
            _ = try await gw.start()
            services[sid] = ManagedServiceEntry(
                id: sid,
                kind: .macip,
                startedAt: Date(),
                restartCount: 0,
                lastError: nil,
                rawConfig: cfg,
                handle: .macip(gateway: gw, io: opened.io)
            )

        case "time_server":
            let parsed = try DaemonServiceConfigParser.parseTimeServer(cfg, defaultEnableTimeLord: false)
            var timeLord: TimeLordServer? = nil
            var sntp: SNTPServer? = nil
            var openedIO: (any AppleTalkDatagramIO)? = nil
            if parsed.serviceConfig.enableTimeLord {
                let tx = try resolveAppleTalkTransport(parsed.transportSpec)
                let tlCfg = parsed.serviceConfig.buildTimeLordConfiguration()
                let opened = try await openDatagramIO(
                    transport: tx,
                    replySocket: parsed.serviceConfig.resolvedTimeLordSocket,
                    isServerNode: true
                )
                openedIO = opened.io
                started.append { await opened.io.close() }
                let tl = TimeLordServer(io: opened.io, interface: opened.interface, ownsIO: false, configuration: tlCfg)
                started.append { await tl.stop() }
                _ = try await tl.start()
                timeLord = tl
            }
            if parsed.serviceConfig.enableSNTP {
                let sCfg = parsed.serviceConfig.buildSNTPConfiguration()
                let srv = SNTPServer(configuration: sCfg)
                started.append { await srv.stop() }
                _ = try await srv.start()
                sntp = srv
            }
            services[sid] = ManagedServiceEntry(
                id: sid,
                kind: .timeServer,
                startedAt: Date(),
                restartCount: 0,
                lastError: nil,
                rawConfig: cfg,
                handle: .timeServer(timeLord: timeLord, sntp: sntp, io: openedIO)
            )

        case "netboot":
            let nbCfg = try DaemonServiceConfigParser.parseNetBoot(cfg, credentialStore: credentialStore)
            let nb = NetBootServerCoordinator(configuration: nbCfg)
            _ = try await nb.start()
            services[sid] = ManagedServiceEntry(
                id: sid,
                kind: .netboot,
                startedAt: Date(),
                restartCount: 0,
                lastError: nil,
                rawConfig: cfg,
                handle: .netboot(coordinator: nb)
            )

        case "retro_proxy":
            let parsed = try DaemonServiceConfigParser.parseRetroProxy(cfg)
            let logBuffer = RetroProxyLogBuffer(capacity: RetroProxyDefaults.logBufferCapacity)
            var httpSrv: RetroHTTPProxyServer? = nil
            var tlsSrv: RetroTLSBridgeServer? = nil
            if parsed.enableHTTP {
                let h = RetroHTTPProxyServer(configuration: parsed.httpConfig, logBuffer: logBuffer)
                started.append { await h.stop() }
                _ = try await h.start()
                httpSrv = h
            }
            if parsed.enableTLS {
                let t = RetroTLSBridgeServer(logBuffer: logBuffer)
                let rules = parsed.tlsRules ?? TLSBridgePreset.defaultRules()
                started.append { await t.stop() }
                _ = try await t.start(rules: rules)
                tlsSrv = t
            }
            services[sid] = ManagedServiceEntry(
                id: sid,
                kind: .retroProxy,
                startedAt: Date(),
                restartCount: 0,
                lastError: nil,
                rawConfig: cfg,
                handle: .retroProxy(http: httpSrv, tls: tlsSrv, logBuffer: logBuffer)
            )

        case "arap":
            let parsed = try DaemonServiceConfigParser.parseARAP(
                cfg, credentialStore: credentialStore, serviceHostPorts: await macServicePorts()
            )
            var attachedRouter: AppleTalkRouter? = nil
            if let routerID = parsed.routerServiceID,
               let entry = services[routerID],
               case .router(let r) = entry.handle {
                attachedRouter = r
            }
            let arap: ARAPServer
            if let attachedRouter {
                arap = ARAPServer(configuration: parsed.config, router: attachedRouter)
            } else if !parsed.bridgePortSpecs.isEmpty {
                var extraPorts: [any RouterPort] = []
                for spec in parsed.bridgePortSpecs {
                    let portCfg = try RouterPortConfig.parseCLISpec(spec)
                    switch portCfg.kind {
                    case .etherTalk:
                        extraPorts.append(EtherTalkRouterPort(config: portCfg))
                    case .udpEthernet:
                        extraPorts.append(UDPEthernetRouterPort(config: portCfg))
                    case .ltoUDP:
                        extraPorts.append(LToUDPRouterPort(config: portCfg))
                    case .tashTalk:
                        extraPorts.append(TashTalkRouterPort(config: portCfg))
                    case .aurp:
                        extraPorts.append(AURPRouterPort(config: portCfg, passiveOnly: portCfg.passiveOnly))
                    case .p2p, .arap:
                        throw DaemonError.invalidArgument("ARAP bridge_ports entry '\(spec)' must be an EtherTalk, UDP Ethernet, LToUDP, TashTalk, or AURP port.")
                    }
                }
                arap = ARAPServer(configuration: parsed.config, bridgePorts: extraPorts)
            } else {
                arap = ARAPServer(configuration: parsed.config)
            }
            started.append { await arap.stop() }
            try await arap.start()
            services[sid] = ManagedServiceEntry(
                id: sid,
                kind: .arap,
                startedAt: Date(),
                restartCount: 0,
                lastError: nil,
                rawConfig: cfg,
                handle: .arap(server: arap)
            )

        case "adsp_bridge":
            let summary: DaemonValue = .object(cfg)
            let task = Task {
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(60))
                }
            }
            services[sid] = ManagedServiceEntry(
                id: sid,
                kind: .adspBridge,
                startedAt: Date(),
                restartCount: 0,
                lastError: nil,
                rawConfig: cfg,
                handle: .adspBridge(task: task, summary: summary)
            )

        case "backup":
            let configURL: URL? = {
                if let raw = cfg["config_path"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
                    return URL(fileURLWithPath: DaemonConfigStore.expandPath(raw))
                }
                if cfg["use_default_config"]?.boolValue == true {
                    return AFPBackupManager.defaultConfigURL()
                }
                return nil
            }()
            let manager = AFPBackupManager(configURL: configURL)
            if let rawJobs = cfg["jobs"]?.arrayValue {
                for rawJob in rawJobs {
                    guard let jobObj = rawJob.objectValue else { continue }
                    let parsed = try DaemonServiceConfigParser.parseBackupJob(jobObj, credentialStore: credentialStore)
                    _ = try await manager.upsertJob(parsed.job, credentials: parsed.credentials)
                }
            }
            if cfg["start_scheduler"]?.boolValue ?? true {
                await manager.startScheduler()
            } else {
                await manager.refreshSnapshots()
            }
            services[sid] = ManagedServiceEntry(
                id: sid,
                kind: .backup,
                startedAt: Date(),
                restartCount: 0,
                lastError: nil,
                rawConfig: cfg,
                handle: .backup(manager: manager)
            )

        case "p2p":
            let mgr = try ensureP2PManager()
            await mgr.updateConfig { p2pCfg in
                if let name = cfg["display_name"]?.stringValue { p2pCfg.displayName = name }
                if let zone = cfg["zone"]?.stringValue { p2pCfg.zoneName = zone }
                if let note = cfg["note"]?.stringValue { p2pCfg.note = note }
                if let relays = cfg["relays"]?.arrayValue?.compactMap(\.stringValue), !relays.isEmpty {
                    p2pCfg.relays = relays
                }
                if let relayOnly = cfg["relay_only"]?.boolValue { p2pCfg.turnServer.relayOnly = relayOnly }
                if let autoBridge = cfg["auto_lan_bridge"]?.boolValue { p2pCfg.autoLANBridge.enabled = autoBridge }
                if let bridgeIfaces = cfg["auto_lan_bridge_interfaces"]?.arrayValue?.compactMap(\.stringValue) {
                    p2pCfg.autoLANBridge.interfaces = P2PAutoLANBridgeBuilder.normalizeLocalInterfaces(bridgeIfaces)
                }
                if let privStr = cfg["privacy_policy"]?.stringValue,
                   let policy = RequestPrivacyPolicy(rawValue: privStr.lowercased()) {
                    p2pCfg.privacyPolicy = policy
                }
            }
            if let visStr = cfg["visibility"]?.stringValue, let vis = PeerVisibility(rawValue: visStr.lowercased()) {
                await mgr.setVisibility(vis)
            }
            if !p2pStarted {
                await mgr.start()
                p2pStarted = true
            }
            services[sid] = ManagedServiceEntry(
                id: sid,
                kind: .p2p,
                startedAt: Date(),
                restartCount: 0,
                lastError: nil,
                rawConfig: cfg,
                handle: .p2p(manager: mgr)
            )

        default:
            throw DaemonError.unknownServiceKind(kind)
        }
    }

    public func stopService(
        serviceID: String,
        graceSeconds: Int? = nil,
        message: String? = nil
    ) async throws -> DaemonValue {
        guard let entry = services.removeValue(forKey: serviceID) else {
            throw DaemonError.serviceNotFound(serviceID)
        }
        switch entry.handle {
        case .packetMonitor:
            packetBuffer.task?.cancel()
            packetBuffer.task = nil
            packetBuffer.isCapturing = false
        case .afpServer(let server, let task, _):
            if let grace = graceSeconds, grace > 0 {
                await server.stop(grace: .seconds(min(grace, 86_400)), message: message)
            } else {
                await server.stop()
            }
            task.cancel()
        case .printServer(let multi, let lpr, let io, _, _):
            if let multi { await multi.stop() }
            if let lpr { await lpr.stop() }
            if let io { await io.close() }
        case .airPrintBridge(let bridge, let io):
            await bridge.stop()
            if let io { await io.close() }
        case .router(let router):
            await router.stop()
        case .macip(let gw, let io):
            await gw.stop()
            await io.close()
        case .timeServer(let tl, let sntp, let io):
            if let tl { await tl.stop() }
            if let sntp { await sntp.stop() }
            if let io { await io.close() }
        case .netboot(let nb):
            await nb.stop()
        case .retroProxy(let http, let tls, _):
            if let http { await http.stop() }
            if let tls { await tls.stop() }
        case .arap(let arap):
            await arap.stop()
        case .adspBridge(let task, _):
            task.cancel()
        case .backup(let manager):
            await manager.stopScheduler()
        case .p2p(let manager):
            await manager.stop()
            p2pStarted = false
        }

        await onServiceChanged?(serviceID)
        return .object(["service_id": .string(serviceID), "kind": .string(entry.kind.rawValue), "stopped": .bool(true)])
    }

    public func restartService(serviceID: String) async throws -> DaemonValue {
        guard let entry = services[serviceID] else {
            throw DaemonError.serviceNotFound(serviceID)
        }
        let kind = entry.kind.rawValue
        let rawConfig = entry.rawConfig
        let nextRestartCount = entry.restartCount + 1
        _ = try await stopService(serviceID: serviceID)
        let status = try await startService(kind: kind, config: rawConfig, serviceID: serviceID)
        if var restarted = services[serviceID] {
            restarted.restartCount = nextRestartCount
            services[serviceID] = restarted
        }
        return status
    }

    public func serviceStatus(serviceID: String) async throws -> DaemonValue {
        guard let entry = services[serviceID] else {
            throw DaemonError.serviceNotFound(serviceID)
        }
        switch entry.handle {
        case .packetMonitor:
            return packetsResourceSnapshot()
        case .afpServer(let server, _, let summary):
            let activeSessions = await server.sessions()
            let activeVols = await server.activeVolumes()
            let proxyVols: [DaemonValue] = activeVols.compactMap { v in
                guard v.isRemoteAFP, let cfg = v.remoteAFPConfig else { return nil }
                return .object([
                    "volume_id": .int(Int(v.volumeID)),
                    "display_name": .string(v.name),
                    "host": .string(cfg.host),
                    "port": .int(Int(cfg.port)),
                    "volume": .string(cfg.remoteVolume),
                    "is_guest": .bool(cfg.isGuest),
                    "username": cfg.isGuest ? .null : .string(cfg.username),
                    "read_only": .bool(v.isReadOnly),
                    "url": .string(cfg.formattedURL(includeCredentials: false)),
                ])
            }
            return .object([
                "service_id": .string(serviceID),
                "kind": .string("afp_server"),
                "config": summary,
                "volumes": .array(activeVols.map { .string($0.name) }),
                "proxy_volumes": .array(proxyVols),
                "active_sessions": .array(activeSessions.map { s in
                    .object([
                        "id": .int(Int(s.id)),
                        "client": .string(s.clientDescription),
                        "user": .string(s.userName),
                        "is_guest": .bool(s.isGuest),
                        "open_forks": .int(s.openForks),
                        "open_volumes": .array(s.openVolumes.map { .string($0) }),
                    ])
                }),
            ])
        case .printServer(_, _, _, let jobs, let summary):
            return .object([
                "service_id": .string(serviceID),
                "kind": .string("print_server"),
                "config": summary,
                "recent_jobs": DaemonValue.fromEncodable(jobs.list()),
            ])
        case .airPrintBridge(let bridge, _):
            let snap = await bridge.snapshot()
            return .object([
                "service_id": .string(serviceID),
                "kind": .string("airprint_bridge"),
                "is_running": .bool(snap.isRunning),
                "bind_host": .string(snap.bindHost),
                "port": .int(Int(snap.boundPort)),
                "advertised_host": .string(snap.advertisedHost),
                "bonjour_enabled": .bool(snap.bonjourEnabled),
                "printers": .array(snap.printers.map { p in
                    .object([
                        "id": .string(p.id),
                        "display_name": .string(p.displayName),
                        "appletalk_target": .string(p.appleTalkTarget),
                        "printer_type": .string(p.printerType.rawValue),
                        "zone": .string(p.zone),
                        "address": .string(p.address),
                        "color_supported": .bool(p.colorSupported),
                        "ipp_uri": .string("ipp://\(snap.advertisedHost):\(snap.boundPort)/\(p.resourcePath)"),
                        "uuid": .string(p.deterministicUUID),
                    ])
                }),
                "recent_jobs": .array(snap.recentJobs.map { j in
                    .object([
                        "job_id": .int(Int(j.jobID)),
                        "printer": .string(j.printerName),
                        "job_name": .string(j.jobName),
                        "user": .string(j.requestingUser),
                        "format": .string(j.documentFormat),
                        "incoming_bytes": .int(j.incomingBytes),
                        "forwarded_bytes": .int(j.forwardedBytes),
                        "state": .int(Int(j.state.rawValue)),
                        "detail": .string(j.detail),
                    ])
                }),
            ])
        case .router(let router):
            return DaemonServiceSnapshots.encodeRouterSnapshot(await router.snapshot(), serviceID: serviceID)
        case .macip(let gw, _):
            return DaemonServiceSnapshots.encodeMacIPSnapshot(await gw.snapshot(), serviceID: serviceID)
        case .timeServer(let tl, let sntp, _):
            return await DaemonServiceSnapshots.encodeTimeServerSnapshot(timeLord: tl, sntp: sntp, serviceID: serviceID)
        case .netboot(let nb):
            let nbConfig = await nb.configuration
            return DaemonServiceSnapshots.encodeNetBootSnapshot(await nb.snapshot(), config: nbConfig, serviceID: serviceID)
        case .retroProxy(let http, let tls, let logBuffer):
            return await DaemonServiceSnapshots.encodeRetroProxySnapshot(http: http, tls: tls, logBuffer: logBuffer, serviceID: serviceID)
        case .arap(let arap):
            return DaemonServiceSnapshots.encodeARAPSnapshot(await arap.snapshot(), serviceID: serviceID)
        case .adspBridge(_, let summary):
            return .object(["service_id": .string(serviceID), "kind": .string("adsp_bridge"), "config": DaemonSecretRedactor.redact(summary)])
        case .backup(let manager):
            let snap = await manager.snapshot()
            return .object([
                "service_id": .string(serviceID),
                "kind": .string("backup"),
                "is_scheduler_running": .bool(snap.isSchedulerRunning),
                "overdue_count": .int(snap.overdueCount),
                "running_count": .int(snap.runningCount),
                "jobs": DaemonValue.fromEncodable(snap.jobs),
            ])
        case .p2p(let manager):
            let snap = await manager.snapshot()
            let cfg = await manager.currentConfig()
            return .object([
                "service_id": .string(serviceID),
                "kind": .string("p2p"),
                "is_running": .bool(snap.isRunning),
                "peer_code": .string(snap.peerCode),
                "fingerprint": .string(snap.fingerprint),
                "display_name": .string(cfg.displayName),
                "zone_name": .string(cfg.zoneName),
                "connected_relays": .int(snap.connectedRelayCount),
                "trusted_peer_count": .int(snap.trustedPeers.count),
            ])
        }
    }

    public func serviceAction(
        serviceID: String,
        action: String,
        params: [String: DaemonValue]? = nil
    ) async throws -> DaemonValue {
        let lowerAction = action.lowercased()
        let p = params ?? [:]

        // Stateless inspection actions that also work without a running service ID
        if serviceID.lowercased() == "netboot" && lowerAction == "list_images" {
            let dir = p["images_dir"]?.stringValue
                ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("NetBoot").path
            let url = URL(fileURLWithPath: DaemonConfigStore.expandPath(dir), isDirectory: true)
            let mgr = NetBootImageManager(imagesDirectory: url)
            let images = await mgr.discoverImages()
            let clientsDir = p["clients_dir"]?.stringValue.map { URL(fileURLWithPath: DaemonConfigStore.expandPath($0), isDirectory: true) }
                ?? url.appendingPathComponent("NetBootClients", isDirectory: true)
            let shadows = NetBootClientShadowInfo.scan(clientsDirectory: clientsDir)
            let a2Dir = p["boot_dir"]?.stringValue.map { URL(fileURLWithPath: DaemonConfigStore.expandPath($0), isDirectory: true) } ?? url
            let a2Files = A2BootBlockStore.load(fromDirectory: a2Dir).metadata
            return .object([
                "images_dir": .string(url.path),
                "images_count": .int(images.count),
                "images": .array(images.map(DaemonServiceSnapshots.encodeNetBootImage)),
                "client_shadows": DaemonValue.fromEncodable(shadows),
                "apple2_boot_files": .array(a2Files.map(DaemonServiceSnapshots.encodeA2BootFile)),
            ])
        }
        if serviceID.lowercased() == "arap" && lowerAction == "list_serial_ports" {
            let ports = SerialPortDiscovery.availableDevices().map { dev -> DaemonValue in
                .object(["path": .string(dev.path), "name": .string(dev.name), "kind": .string(dev.kind.rawValue)])
            }
            return .object(["count": .int(ports.count), "serial_ports": .array(ports)])
        }
        if serviceID.lowercased() == "retro_proxy" && lowerAction == "list_presets" {
            return .object([
                "presets": .array(TLSBridgePreset.allCases.map { preset in
                    let rule = preset.makeRule()
                    return .object([
                        "id": .string(preset.rawValue),
                        "display_name": .string(preset.displayName),
                        "local_port": .int(Int(rule.localPort)),
                        "remote_host": .string(rule.remoteHost),
                        "remote_port": .int(Int(rule.remotePort)),
                        "starttls": .string(rule.startTLS.rawValue),
                    ])
                }),
            ])
        }
        if serviceID.lowercased() == "backup" && lowerAction == "list_snapshots" {
            guard let rawDest = p["destination"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawDest.isEmpty else {
                throw DaemonError.invalidArgument("'destination' is required for stateless backup list_snapshots.")
            }
            let dest = DaemonConfigStore.expandPath(rawDest)
            let snaps = await AFPBackupEngine.listSnapshots(in: dest).map { $0.withoutEntries() }
            return .object([
                "destination": .string(dest),
                "count": .int(snaps.count),
                "snapshots": DaemonValue.fromEncodable(snaps),
            ])
        }

        guard let entry = services[serviceID] else {
            throw DaemonError.serviceNotFound(serviceID)
        }

        switch (entry.handle, lowerAction) {
        case (.packetMonitor, "clear"):
            clearPacketBuffer()
            await onServiceChanged?("packets")
            return .object(["service_id": .string(serviceID), "action": .string("clear"), "ok": .bool(true)])

        case (.packetMonitor, "select_packet"):
            let pid = try DaemonServiceConfigParser.optionalInteger(p["packet_id"], "packet_id", in: 0...UInt64(Int.max)) as UInt64?
            selectPacket(id: pid)
            await onServiceChanged?("packets")
            return .object(["service_id": .string(serviceID), "selected_packet_id": pid.map { .int(Int($0)) } ?? .null])

        case (.packetMonitor, "set_filters"):
            let protos = p["protocols"]?.arrayValue?.compactMap(\.stringValue)
            setPacketFilters(protos)
            await onServiceChanged?("packets")
            return .object([
                "service_id": .string(serviceID),
                "action": .string("set_filters"),
                "active_filters": .array(packetBuffer.activeProtocolFilter.map(\.displayLabel).sorted().map { .string($0) }),
                "ok": .bool(true),
            ])

        case (.afpServer(let server, _, _), "list_volumes"):
            let vols = await server.activeVolumes().map { v -> DaemonValue in
                let kindRaw: String
                if v.isRemoteAFP {
                    kindRaw = AFPSharedVolumeKind.remoteAFP.rawValue
                } else if v.isDiskImage {
                    kindRaw = AFPSharedVolumeKind.diskImage.rawValue
                } else {
                    kindRaw = AFPSharedVolumeKind.folder.rawValue
                }
                var dict: [String: DaemonValue] = [
                    "volume_id": .int(Int(v.volumeID)),
                    "name": .string(v.name),
                    "kind": .string(kindRaw),
                    "is_disk_image": .bool(v.isDiskImage),
                    "is_remote_afp": .bool(v.isRemoteAFP),
                    "is_read_only": .bool(v.isReadOnly),
                    "time_machine": .bool(v.isTimeMachineTarget),
                    "quota_mb": v.quotaMegabytes.map { .int(Int(clamping: $0)) } ?? .null,
                    "legacy_volume_cap": .string(v.legacyVolumeSizeCap.rawValue),
                    "fix_a_fork": .bool(v.autoRestoreTypeCreator),
                    "p2p_audience": .string(v.access.p2pAudience.rawValue),
                    "guest_write": .bool(!v.access.guestReadOnly),
                ]
                if v.isRemoteAFP, let cfg = v.remoteAFPConfig {
                    dict["remote_afp"] = .object([
                        "host": .string(cfg.host),
                        "port": .int(Int(cfg.port)),
                        "volume": .string(cfg.remoteVolume),
                        "is_guest": .bool(cfg.isGuest),
                        "username": cfg.isGuest ? .null : .string(cfg.username),
                        "url": .string(cfg.formattedURL(includeCredentials: false)),
                    ])
                }
                return .object(dict)
            }
            return .object(["service_id": .string(serviceID), "count": .int(vols.count), "volumes": .array(vols)])

        case (.afpServer(let server, _, _), "add_volume"):
            let explicitKind = p["kind"]?.stringValue?.lowercased()
            let audience = p["p2p_audience"]?.stringValue.flatMap(AFPP2PAudience.init(rawValue:)) ?? .localLANOnly
            let allowGuest = await server.config.allowGuest
            // Guests can only read unless the caller asks for more, as in the configuration file.
            let guestWrite = p["guest_write"]?.boolValue ?? false

            if explicitKind == "remote_afp" || explicitKind == "proxy" || p["host"] != nil || p["url"] != nil {
                let parsedProxy = try DaemonServiceConfigParser.parseProxyVolumeValue(.object(p), credentialStore: credentialStore)
                guard let proxyCfg = parsedProxy.remoteAFPConfig else {
                    throw DaemonError.invalidArgument("Invalid remote_afp proxy volume parameters.")
                }
                let vid = await server.allocateVolumeID()
                let proxyVol = RemoteAFPProxyVolume(
                    config: proxyCfg,
                    volumeID: vid,
                    forceReadOnly: parsedProxy.readOnly,
                    legacyVolumeSizeCap: parsedProxy.legacyVolumeSizeCap,
                    macEncoding: await server.config.macEncoding,
                    unicodeNormalization: await server.config.unicodeNormalization
                )
                let access = AFPVolumeAccess(guestAllowed: allowGuest, guestReadOnly: proxyVol.isReadOnly || !guestWrite, p2pAudience: audience)
                await server.addVolume(proxyVol, access: access)
                return .object([
                    "service_id": .string(serviceID),
                    "volume_id": .int(Int(vid)),
                    "name": .string(proxyVol.name),
                    "kind": .string(AFPSharedVolumeKind.remoteAFP.rawValue),
                    "is_remote_afp": .bool(true),
                    "is_read_only": .bool(proxyVol.isReadOnly),
                    "p2p_audience": .string(audience.rawValue),
                    "remote_afp": .object([
                        "host": .string(proxyCfg.host),
                        "port": .int(Int(proxyCfg.port)),
                        "volume": .string(proxyCfg.remoteVolume),
                        "is_guest": .bool(proxyCfg.isGuest),
                        "username": proxyCfg.isGuest ? .null : .string(proxyCfg.username),
                        "url": .string(proxyCfg.formattedURL(includeCredentials: false)),
                    ]),
                    "ok": .bool(true),
                ])
            }

            let explicitImagePath = p["image_path"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let rawPath = (explicitImagePath ?? p["local_path"]?.stringValue ?? p["path"]?.stringValue)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawPath.isEmpty else {
                throw DaemonError.invalidArgument("'local_path', 'image_path', or remote AFP 'host'+'volume'/'url' is required for add_volume.")
            }
            let localPath = DaemonConfigStore.expandPath(rawPath)
            let wantsDiskImage = (explicitImagePath != nil && !explicitImagePath!.isEmpty)
                || explicitKind == "disk_image"
                || explicitKind == "image"
                || p["image"]?.boolValue == true
                || p["is_disk_image"]?.boolValue == true
                || AFPVolumeFactory.isDiskImageFile(at: localPath)

            if wantsDiskImage {
                let rawName = p["name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
                let vid = await server.allocateVolumeID()
                let diskVol: DiskImageVolume
                do {
                    diskVol = try AFPVolumeFactory.makeDiskImageVolume(
                        at: localPath,
                        volumeID: vid,
                        name: (rawName?.isEmpty == false) ? rawName : nil
                    )
                } catch {
                    throw DaemonError.invalidArgument("Failed to open classic disk image '\(localPath)': \(error)")
                }
                let access = AFPVolumeAccess(guestAllowed: allowGuest, guestReadOnly: true, p2pAudience: audience)
                await server.addVolume(diskVol, access: access)
                return .object([
                    "service_id": .string(serviceID),
                    "volume_id": .int(Int(vid)),
                    "name": .string(diskVol.name),
                    "kind": .string(AFPSharedVolumeKind.diskImage.rawValue),
                    "is_disk_image": .bool(true),
                    "container_format": .string(diskVol.containerFormat.rawValue),
                    "is_read_only": .bool(true),
                    "time_machine": .bool(false),
                    "quota_mb": .null,
                    "p2p_audience": .string(audience.rawValue),
                    "ok": .bool(true),
                ])
            }

            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: localPath, isDirectory: &isDir), isDir.boolValue else {
                throw DaemonError.invalidArgument("Directory does not exist: \(localPath)")
            }
            let rawName = p["name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let fallbackName = URL(fileURLWithPath: localPath).lastPathComponent
            let name = rawName.isEmpty ? (fallbackName.isEmpty ? "Shared" : fallbackName) : rawName
            let readOnly = p["read_only"]?.boolValue ?? false
            let timeMachine = (p["time_machine"]?.boolValue ?? false) && !readOnly
            let quotaMB: UInt64? = try DaemonServiceConfigParser.quotaMegabytes(p["quota_mb"])
            let legacyCap: AFPLegacyVolumeSizeCap
            if let rawCap = p["legacy_volume_cap"]?.stringValue {
                guard let parsedCap = AFPLegacyVolumeSizeCap.parse(rawCap) else {
                    throw DaemonError.invalidArgument("Invalid legacy_volume_cap '\(rawCap)'. Expected 'none', '2gb', or '4gb'.")
                }
                legacyCap = parsedCap
            } else {
                legacyCap = .none
            }
            let fixAFork = p["fix_a_fork"]?.boolValue ?? false
            let vid = await server.allocateVolumeID()
            let vol = LocalFilesystemVolume(
                name: name,
                volumeID: vid,
                rootPath: URL(fileURLWithPath: localPath),
                readOnly: readOnly,
                isTimeMachineTarget: timeMachine,
                quotaMegabytes: quotaMB,
                legacyVolumeSizeCap: legacyCap,
                macEncoding: await server.config.macEncoding,
                unicodeNormalization: await server.config.unicodeNormalization,
                autoRestoreTypeCreator: fixAFork
            )
            let access = AFPVolumeAccess(guestAllowed: allowGuest, guestReadOnly: readOnly || !guestWrite, p2pAudience: audience)
            await server.addVolume(vol, access: access)
            return .object([
                "service_id": .string(serviceID),
                "volume_id": .int(Int(vid)),
                "name": .string(name),
                "kind": .string(AFPSharedVolumeKind.folder.rawValue),
                "is_disk_image": .bool(false),
                "is_read_only": .bool(readOnly),
                "time_machine": .bool(timeMachine),
                "quota_mb": quotaMB.map { .int(Int(clamping: $0)) } ?? .null,
                "legacy_volume_cap": .string(legacyCap.rawValue),
                "fix_a_fork": .bool(fixAFork),
                "p2p_audience": .string(audience.rawValue),
                "ok": .bool(true),
            ])

        case (.afpServer(let server, _, _), "remove_volume"):
            let targetID: UInt16?
            if let vid = p["volume_id"]?.intValue, vid > 0 && vid <= Int(UInt16.max) {
                targetID = UInt16(vid)
            } else if let name = p["name"]?.stringValue, !name.isEmpty {
                targetID = await server.activeVolumes().first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame })?.volumeID
            } else {
                throw DaemonError.invalidArgument("'volume_id' or 'name' is required for remove_volume.")
            }
            guard let vid = targetID else {
                return .object(["service_id": .string(serviceID), "removed": .bool(false), "ok": .bool(false)])
            }
            let removed = await server.removeVolume(volumeID: vid)
            return .object(["service_id": .string(serviceID), "volume_id": .int(Int(vid)), "removed": .bool(removed), "ok": .bool(removed)])

        case (.afpServer(let server, _, _), "update_volume"):
            let currentVolumes = await server.activeVolumes()
            let existing: AFPServerVolumeSnapshot?
            if let vid = p["volume_id"]?.intValue, vid > 0 && vid <= Int(UInt16.max) {
                existing = currentVolumes.first(where: { $0.volumeID == UInt16(vid) })
            } else if let name = p["name"]?.stringValue, !name.isEmpty {
                existing = currentVolumes.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame })
            } else {
                throw DaemonError.invalidArgument("'volume_id' or 'name' is required for update_volume.")
            }
            guard let snap = existing else {
                return .object(["service_id": .string(serviceID), "updated": .bool(false), "ok": .bool(false)])
            }
            let newName = p["new_name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            let effectiveName = (newName?.isEmpty == false) ? newName : nil
            let newReadOnly = p["read_only"]?.boolValue
            let newTimeMachine = p["time_machine"]?.boolValue
            let newQuotaMB: UInt64??
            if p.keys.contains("quota_mb") {
                newQuotaMB = .some(try DaemonServiceConfigParser.quotaMegabytes(p["quota_mb"]))
            } else {
                newQuotaMB = nil
            }
            let newLegacyCap: AFPLegacyVolumeSizeCap?
            if let rawCap = p["legacy_volume_cap"]?.stringValue {
                guard let parsedCap = AFPLegacyVolumeSizeCap.parse(rawCap) else {
                    throw DaemonError.invalidArgument("Invalid legacy_volume_cap '\(rawCap)'. Expected 'none', '2gb', or '4gb'.")
                }
                newLegacyCap = parsedCap
            } else {
                newLegacyCap = nil
            }
            let newFixAFork = p["fix_a_fork"]?.boolValue
            let newAudience = p["p2p_audience"]?.stringValue.flatMap(AFPP2PAudience.init(rawValue:))
            var access = snap.access
            // Without an explicit `guest_write`, guests keep write access only if they have it now.
            let guestWrite = p["guest_write"]?.boolValue ?? !access.guestReadOnly
            access.guestReadOnly = (newReadOnly ?? snap.isReadOnly) || !guestWrite
            if let newAudience { access.p2pAudience = newAudience }
            let updated = await server.updateVolume(
                volumeID: snap.volumeID,
                name: effectiveName,
                isReadOnly: newReadOnly,
                access: access,
                isTimeMachineTarget: newTimeMachine,
                quotaMegabytes: newQuotaMB,
                legacyVolumeSizeCap: newLegacyCap,
                autoRestoreTypeCreator: newFixAFork
            )
            return .object([
                "service_id": .string(serviceID),
                "volume_id": .int(Int(snap.volumeID)),
                "updated": .bool(updated),
                "ok": .bool(updated),
            ])

        case (.afpServer(let server, _, _), "broadcast_message"):
            guard let msg = p["message"]?.stringValue else {
                throw DaemonError.invalidArgument("'message' is required.")
            }
            await server.sendServerMessage(msg)
            return .object(["service_id": .string(serviceID), "broadcast": .string(msg), "ok": .bool(true)])

        case (.afpServer(let server, _, _), "disconnect_peer"):
            guard let pid = p["peer_id"]?.stringValue, !pid.isEmpty else {
                throw DaemonError.invalidArgument("'peer_id' is required.")
            }
            await server.disconnectPeer(peerID: pid)
            return .object(["service_id": .string(serviceID), "disconnected_peer": .string(pid), "ok": .bool(true)])

        case (.afpServer(let server, _, _), "disconnect_session"):
            guard let sessionID: UInt32 = try DaemonServiceConfigParser.optionalInteger(p["session_id"], "session_id") else {
                throw DaemonError.invalidArgument("'session_id' (integer) is required for disconnect_session.")
            }
            let grace: Int? = try DaemonServiceConfigParser.optionalInteger(p["grace_seconds"], "grace_seconds", in: 0...86_400)
            let msg = p["message"]?.stringValue
            let ok = await server.disconnectSession(
                id: sessionID,
                grace: grace.map { .seconds($0) } ?? .zero,
                message: msg
            )
            return .object(["service_id": .string(serviceID), "disconnected_session_id": .int(Int(sessionID)), "ok": .bool(ok)])

        case (.afpServer(let server, _, _), "cancel_shutdown"):
            let msg = p["message"]?.stringValue
            await server.cancelShutdown(message: msg)
            return .object(["service_id": .string(serviceID), "action": .string("cancel_shutdown"), "ok": .bool(true)])

        case (.afpServer(let server, _, _), "set_login_message"):
            let msg = p["message"]?.stringValue ?? ""
            await server.setLoginMessage(msg)
            return .object(["service_id": .string(serviceID), "login_message": .string(msg), "ok": .bool(true)])

        case (.printServer(_, _, _, let jobs, _), "list_jobs"):
            return .object(["service_id": .string(serviceID), "jobs": DaemonValue.fromEncodable(jobs.list())])

        case (.airPrintBridge(let bridge, _), "list_printers"):
            let snap = await bridge.snapshot()
            return .object([
                "service_id": .string(serviceID),
                "count": .int(snap.printers.count),
                "printers": .array(snap.printers.map { p in
                    .object([
                        "id": .string(p.id),
                        "display_name": .string(p.displayName),
                        "appletalk_target": .string(p.appleTalkTarget),
                        "printer_type": .string(p.printerType.rawValue),
                        "ipp_uri": .string("ipp://\(snap.advertisedHost):\(snap.boundPort)/\(p.resourcePath)"),
                        "color_supported": .bool(p.colorSupported),
                    ])
                }),
            ])

        case (.airPrintBridge(let bridge, _), "list_jobs"):
            let snap = await bridge.snapshot()
            return .object([
                "service_id": .string(serviceID),
                "count": .int(snap.recentJobs.count),
                "jobs": .array(snap.recentJobs.map { j in
                    .object([
                        "job_id": .int(Int(j.jobID)),
                        "printer": .string(j.printerName),
                        "job_name": .string(j.jobName),
                        "user": .string(j.requestingUser),
                        "format": .string(j.documentFormat),
                        "state": .int(Int(j.state.rawValue)),
                        "detail": .string(j.detail),
                    ])
                }),
            ])

        case (.retroProxy(_, _, let logBuffer), "clear_log"):
            logBuffer.clear()
            return .object(["service_id": .string(serviceID), "action": .string("clear_log"), "ok": .bool(true)])

        case (.retroProxy(_, _, let logBuffer), "get_logs"):
            let limit = min(200, max(1, p["limit"]?.intValue ?? 50))
            let entries = logBuffer.snapshot().suffix(limit).map(DaemonServiceSnapshots.encodeRetroLogEntry)
            return .object(["service_id": .string(serviceID), "count": .int(entries.count), "logs": .array(entries)])

        case (.retroProxy(let http, _, _), "update_config"):
            guard let http else {
                throw DaemonError.operationFailed("HTTP proxy is not running on service '\(serviceID)'.")
            }
            let current = await http.configuration
            let parsed = try DaemonServiceConfigParser.parseRetroProxy(p)
            let updated = RetroHTTPProxyConfiguration(
                bindHost: current.bindHost,
                port: current.port,
                transformMode: p["mode"] != nil || p["transform_mode"] != nil ? parsed.httpConfig.transformMode : current.transformMode,
                upgradeHTTPToHTTPS: p["upgrade_http_to_https"]?.boolValue ?? current.upgradeHTTPToHTTPS,
                waybackDate: p["wayback_date"] != nil ? parsed.httpConfig.waybackDate : current.waybackDate,
                transcodeModernImages: p["transcode_modern_images"]?.boolValue ?? current.transcodeModernImages,
                maxImageWidth: p["max_image_width"]?.intValue ?? current.maxImageWidth,
                allowInsecureUpstreamTLS: p["allow_insecure_upstream_tls"]?.boolValue ?? current.allowInsecureUpstreamTLS,
                maxBodyBytes: p["max_body_bytes"]?.intValue ?? current.maxBodyBytes,
                connectTimeoutSeconds: p["connect_timeout_seconds"]?.intValue ?? current.connectTimeoutSeconds,
                waybackBaseURL: p["wayback_base_url"] != nil ? parsed.httpConfig.waybackBaseURL : current.waybackBaseURL
            )
            await http.updateConfiguration(updated)
            return try await serviceStatus(serviceID: serviceID)

        case (.netboot(let nb), "reload_images"):
            let images = await nb.reloadImages()
            let snap = await nb.snapshot()
            return .object([
                "service_id": .string(serviceID),
                "images_count": .int(images.count),
                "images": .array(images.map(DaemonServiceSnapshots.encodeNetBootImage)),
                "apple2_boot_files": .array((snap.apple2?.bootFiles ?? []).map(DaemonServiceSnapshots.encodeA2BootFile)),
            ])

        case (.netboot(let nb), "list_images"):
            let snap = await nb.snapshot()
            let nbConfig = await nb.configuration
            let clientsURL = nbConfig.clientsDirectory
                ?? nbConfig.imagesDirectory.appendingPathComponent("NetBootClients", isDirectory: true)
            let shadows = NetBootClientShadowInfo.scan(clientsDirectory: clientsURL)
            let a2Files = snap.apple2?.bootFiles
                ?? A2BootBlockStore.load(fromDirectory: nbConfig.apple2.bootDirectory ?? nbConfig.imagesDirectory).metadata
            return .object([
                "service_id": .string(serviceID),
                "images_count": .int(snap.images.count),
                "images": .array(snap.images.map(DaemonServiceSnapshots.encodeNetBootImage)),
                "client_shadows": DaemonValue.fromEncodable(shadows),
                "apple2_boot_files": .array(a2Files.map(DaemonServiceSnapshots.encodeA2BootFile)),
            ])

        case (.arap(let arap), "disconnect_client"):
            guard let clientID = p["client_id"]?.stringValue, !clientID.isEmpty else {
                throw DaemonError.invalidArgument("'client_id' is required for ARAP disconnect_client.")
            }
            let msg = p["message"]?.stringValue ?? "Disconnected by administrator."
            let disconnected = await arap.disconnectClient(id: clientID, message: msg)
            return .object(["service_id": .string(serviceID), "client_id": .string(clientID), "disconnected": .bool(disconnected)])

        case (.router(let router), "broadcast_rtmp"):
            await router.broadcastRTMPNow()
            return .object(["service_id": .string(serviceID), "action": .string("broadcast_rtmp"), "ok": .bool(true)])

        case (.backup(let manager), "list_jobs"):
            let snap = await manager.snapshot()
            return .object([
                "service_id": .string(serviceID),
                "is_scheduler_running": .bool(snap.isSchedulerRunning),
                "overdue_count": .int(snap.overdueCount),
                "running_count": .int(snap.runningCount),
                "jobs": DaemonValue.fromEncodable(snap.jobs),
            ])

        case (.backup(let manager), "add_job"):
            let parsed = try DaemonServiceConfigParser.parseBackupJob(p, credentialStore: credentialStore)
            let saved = try await manager.upsertJob(parsed.job, credentials: parsed.credentials)
            return .object([
                "service_id": .string(serviceID),
                "job": DaemonValue.fromEncodable(saved),
                "ok": .bool(true),
            ])

        case (.backup(let manager), "remove_job"):
            guard let jobID = p["job_id"]?.stringValue ?? p["id"]?.stringValue, !jobID.isEmpty else {
                throw DaemonError.invalidArgument("'job_id' is required for remove_job.")
            }
            await manager.removeJob(id: jobID)
            return .object(["service_id": .string(serviceID), "job_id": .string(jobID), "removed": .bool(true), "ok": .bool(true)])

        case (.backup(let manager), "run_now"):
            guard let jobID = p["job_id"]?.stringValue ?? p["id"]?.stringValue, !jobID.isEmpty else {
                throw DaemonError.invalidArgument("'job_id' is required for run_now.")
            }
            let dryRun = p["dry_run"]?.boolValue ?? false
            let pw = try DaemonServiceConfigParser.resolveConfiguredSecret(
                literal: p["password"]?.stringValue,
                secretKey: p["password_secret"]?.stringValue,
                envVar: p["password_env"]?.stringValue,
                credentialStore: credentialStore,
                field: "password"
            )
            let vpw = try DaemonServiceConfigParser.resolveConfiguredSecret(
                literal: p["volume_password"]?.stringValue,
                secretKey: p["volume_password_secret"]?.stringValue,
                envVar: p["volume_password_env"]?.stringValue,
                credentialStore: credentialStore,
                field: "volume_password"
            )
            let creds: AFPBackupCredentials? = (pw != nil || vpw != nil)
                ? AFPBackupCredentials(password: pw, volumePassword: vpw)
                : nil
            let manifest = try await manager.runBackupNow(jobID: jobID, dryRun: dryRun, credentials: creds)
            return .object([
                "service_id": .string(serviceID),
                "job_id": .string(jobID),
                "snapshot": DaemonValue.fromEncodable(manifest.withoutEntries()),
                "ok": .bool(manifest.status != .failed),
            ])

        case (.backup(let manager), "cancel"):
            guard let jobID = p["job_id"]?.stringValue ?? p["id"]?.stringValue, !jobID.isEmpty else {
                throw DaemonError.invalidArgument("'job_id' is required for cancel.")
            }
            await manager.cancelBackup(jobID: jobID)
            return .object(["service_id": .string(serviceID), "job_id": .string(jobID), "cancelled": .bool(true), "ok": .bool(true)])

        case (.backup(let manager), "list_snapshots"):
            if let jobID = p["job_id"]?.stringValue ?? p["id"]?.stringValue, !jobID.isEmpty {
                let snaps = try await manager.listSnapshots(forJobID: jobID).map { $0.withoutEntries() }
                return .object([
                    "service_id": .string(serviceID),
                    "job_id": .string(jobID),
                    "count": .int(snaps.count),
                    "snapshots": DaemonValue.fromEncodable(snaps),
                ])
            }
            guard let rawDest = p["destination"]?.stringValue, !rawDest.isEmpty else {
                throw DaemonError.invalidArgument("'job_id' or 'destination' is required for list_snapshots.")
            }
            let dest = DaemonConfigStore.expandPath(rawDest)
            let snaps = await AFPBackupEngine.listSnapshots(in: dest).map { $0.withoutEntries() }
            return .object([
                "service_id": .string(serviceID),
                "destination": .string(dest),
                "count": .int(snaps.count),
                "snapshots": DaemonValue.fromEncodable(snaps),
            ])

        case (.backup(let manager), "refresh"):
            await manager.refreshSnapshots()
            return try await serviceStatus(serviceID: serviceID)

        default:
            throw DaemonError.invalidArgument("Unsupported action '\(action)' for service kind '\(entry.kind.rawValue)'.")
        }
    }

    // MARK: - Packet Monitor Ring Buffer Accessors

    public func packetBufferSnapshot() -> PacketBufferSnapshot {
        PacketBufferSnapshot(
            isCapturing: packetBuffer.isCapturing,
            interface: packetBuffer.interface,
            modeLabel: packetBuffer.modeLabel,
            activeProtocolFilter: packetBuffer.activeProtocolFilter,
            packets: packetBuffer.packets,
            totalCaptured: packetBuffer.totalCaptured,
            selectedPacketID: packetBuffer.selectedPacketID
        )
    }

    public func clearPacketBuffer() {
        packetBuffer.packets.removeAll(keepingCapacity: true)
        packetBuffer.totalCaptured = 0
        packetBuffer.nextID = 1
        packetBuffer.selectedPacketID = nil
    }

    public func selectPacket(id: UInt64?) {
        packetBuffer.selectedPacketID = id
    }

    public func setPacketFilters(_ protocols: [String]?) {
        packetBuffer.activeProtocolFilter = parseProtocolFilter(protocols)
    }

    public func packetsResourceSnapshot() -> DaemonValue {
        let recent = packetBuffer.packets.suffix(50).map { pkt -> DaemonValue in
            var obj: [String: DaemonValue] = [
                "id": .int(Int(pkt.id)),
                "timestamp": .string(ISO8601DateFormatter().string(from: pkt.timestamp)),
                "interface": .string(pkt.interface),
                "protocol": .string(pkt.protocolKind.displayLabel),
                "source": .string(pkt.sourceAddress),
                "destination": .string(pkt.destinationAddress),
                "length": .int(pkt.length),
                "summary": .string(pkt.summary),
                "has_redacted_credentials": .bool(!pkt.redactedByteRanges.isEmpty),
            ]
            if let sMac = pkt.sourceMAC { obj["source_mac"] = .string(sMac) }
            if let dMac = pkt.destinationMAC { obj["destination_mac"] = .string(dMac) }
            return .object(obj)
        }
        return .object([
            "is_capturing": .bool(packetBuffer.isCapturing),
            "interface": .string(packetBuffer.interface),
            "mode": .string(packetBuffer.modeLabel),
            "active_filters": .array(packetBuffer.activeProtocolFilter.map(\.displayLabel).sorted().map { .string($0) }),
            "total_captured": .int(Int(packetBuffer.totalCaptured)),
            "buffered_count": .int(packetBuffer.packets.count),
            "selected_packet_id": packetBuffer.selectedPacketID.map { .int(Int($0)) } ?? .null,
            "recent_packets": .array(recent),
        ])
    }

    public func routerSnapshots() async -> [DaemonValue] {
        var list: [DaemonValue] = []
        for entry in services.values {
            if case .router(let r) = entry.handle {
                list.append(DaemonServiceSnapshots.encodeRouterSnapshot(await r.snapshot(), serviceID: entry.id))
            }
        }
        return list
    }

    public func macipSnapshots() async -> [DaemonValue] {
        var list: [DaemonValue] = []
        for entry in services.values {
            if case .macip(let g, _) = entry.handle {
                list.append(DaemonServiceSnapshots.encodeMacIPSnapshot(await g.snapshot(), serviceID: entry.id))
            }
        }
        return list
    }

    // MARK: - Shutdown

    public func shutdown() async {
        isShuttingDown = true
        let serviceIDs = Array(services.keys)
        for sid in serviceIDs {
            _ = try? await stopService(serviceID: sid)
        }
        packetBuffer.task?.cancel()
        packetBuffer.task = nil
        packetBuffer.isCapturing = false
        await stopP2P()
    }

    // MARK: - Internal Helpers

    private func allocatePacketID() -> UInt64 {
        let id = packetBuffer.nextID
        packetBuffer.nextID += 1
        return id
    }

    internal func appendBufferedPacket(_ pkt: DecodedAppleTalkPacket) async {
        packetBuffer.totalCaptured += 1
        packetBuffer.packets.append(pkt)
        if packetBuffer.packets.count > PacketBufferState.capacity {
            packetBuffer.packets.removeFirst(packetBuffer.packets.count - PacketBufferState.capacity)
        }
        await onPacketCaptured?(pkt)
    }

    private func parseProtocolFilter(_ list: [String]?) -> Set<AppleTalkPacketProtocol> {
        guard let list, !list.isEmpty else { return [] }
        return AppleTalkPacketProtocol.parseFilterList(list.joined(separator: ",")).protocols
    }

    private func resolveAppleTalkTransport(_ spec: DaemonTransportSpec?) throws -> Shared.NetworkTransport {
        let defaultIface = options.defaultInterface ?? config.defaultInterface ?? NetworkInterfaces.defaultEthernetInterface()
        let defaultTx = options.defaultTransportType ?? config.defaultTransport ?? "ethertalk"
        let effective = spec ?? DaemonTransportSpec(type: defaultTx, interface: defaultIface)
        let (tx, _) = try effective.resolveNetworkTransport(
            defaultInterface: defaultIface,
            defaultTransportType: defaultTx
        )
        return tx
    }

    private func openDatagramIO(
        transport: Shared.NetworkTransport,
        replySocket: UInt8 = 0x20,
        isServerNode: Bool = false,
        preferredNode: UInt8? = nil
    ) async throws -> OpenedAppleTalkIO {
        try await AppleTalkDatagramOpener.open(
            transport: transport,
            mode: options.useXPC ? .xpc : .standalone,
            replySocket: replySocket,
            receiveInterface: options.defaultReceiveInterface ?? config.defaultReceiveInterface,
            isServerNode: isServerNode,
            preferredNode: preferredNode,
            promiscuous: true
        )
    }
}

#endif
