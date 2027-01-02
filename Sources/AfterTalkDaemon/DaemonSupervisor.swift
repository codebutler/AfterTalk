// DaemonSupervisor.swift
// AfterTalkDaemon
//
// Runs the services of `daemon.json`, and those that a client starts: their order, restarts,
// events and saved settings. What each kind of service does is in `Services/`.

#if !os(WASI)

public import Foundation
import AFPServer
import AFPSession
import Logging
public import AppleTalkCore
public import AppleTalkP2P
public import AfterTalkClient

/// Runtime options passed to ``DaemonSupervisor`` beyond `daemon.json`.
public struct DaemonSupervisorOptions: Sendable, Equatable {
    public var useXPC: Bool
    /// The default network from the command line. It goes before that of `daemon.json`, also when the
    /// file changes.
    public var defaultInterface: String?
    public var defaultTransportType: String?
    public var defaultReceiveInterface: String?
    public var afterTalkVersion: String
    /// Where shared folders keep file IDs, comments and attributes between runs
    /// (``AFPServerConfig/volumeStateDirectory``); nil keeps them in memory.
    public var volumeStateDirectory: URL?
    /// Location of `daemon.json`, or nil for the default one, and of the identity file if it is not beside
    /// it. Shared folders leave these and the other ``DaemonPrivateFiles`` out.
    public var configURL: URL?
    public var keyFiles: [URL]
    /// How long a service with ``DaemonServiceConfig/autoRestart`` that could not start waits for the next
    /// try. The wait doubles after each, up to 5 minutes.
    public var firstRetryDelay: Duration = .seconds(5)

    public init(
        useXPC: Bool = false,
        defaultInterface: String? = nil,
        defaultTransportType: String? = nil,
        defaultReceiveInterface: String? = nil,
        afterTalkVersion: String = "1.0.0",
        volumeStateDirectory: URL? = nil,
        configURL: URL? = nil,
        keyFiles: [URL] = []
    ) {
        self.useXPC = useXPC
        self.defaultInterface = defaultInterface
        self.defaultTransportType = defaultTransportType
        self.defaultReceiveInterface = defaultReceiveInterface
        self.afterTalkVersion = afterTalkVersion
        self.volumeStateDirectory = volumeStateDirectory
        self.configURL = configURL
        self.keyFiles = keyFiles
    }
}

/// Unified multi-service supervision actor shared by `aft daemon`, `StandaloneMCPBackend`,
/// and remote daemon management.
public actor DaemonSupervisor {

    public typealias PacketCallback = @Sendable (DecodedAppleTalkPacket) async -> Void
    public typealias ChangeCallback = @Sendable (String) async -> Void

    private let logger = Logger(label: "com.codebutler.aftertalk.daemon.supervisor")

    public private(set) var config: DaemonConfig
    public let options: DaemonSupervisorOptions
    private let daemonNetworks: DaemonNetworks
    public let credentialStore: EncryptedFileCredentialStore?
    public let startedAt: Date

    private var onServiceChanged: ChangeCallback?
    private var onPacketCaptured: PacketCallback?

    // MARK: - Packets

    /// What the Packet Monitor has captured, and its filters.
    public struct PacketBufferSnapshot: Sendable {
        public var isCapturing: Bool
        public var interface: String
        public var modeLabel: String
        public var activeProtocolFilter: Set<AppleTalkPacketProtocol>
        public var packets: [DecodedAppleTalkPacket]
        public var totalCaptured: UInt64
        public var selectedPacketID: UInt64?

        public init(
            isCapturing: Bool = false, interface: String = "", modeLabel: String = "",
            activeProtocolFilter: Set<AppleTalkPacketProtocol> = [], packets: [DecodedAppleTalkPacket] = [],
            totalCaptured: UInt64 = 0, selectedPacketID: UInt64? = nil
        ) {
            self.isCapturing = isCapturing
            self.interface = interface
            self.modeLabel = modeLabel
            self.activeProtocolFilter = activeProtocolFilter
            self.packets = packets
            self.totalCaptured = totalCaptured
            self.selectedPacketID = selectedPacketID
        }
    }

    let packets = PacketBuffer()
    private var isShuttingDown = false

    // MARK: - Managed Services Registry

    /// A service that runs, and what it needs to stop or start again.
    private struct RunningService {
        let service: any ManagedService
        /// How to stop it.
        let parts: ServiceParts
        let startedAt = Date()
        var restartCount = 0
        /// The settings for a restart.
        let config: [String: DaemonValue]
        /// Where their passwords come from. A restart must not allow more than the client that started it.
        let secrets: ServiceSecretSource
        /// The networks that it uses, and the defaults at its start.
        let networkUse: NetworkUse
        let defaults: NetworkDefaults
        /// What it was first started with, to tell whether that is what the file says. A restart keeps it.
        var request: Request

        /// The kind and settings of a service, as the client or the file gave them.
        struct Request: Equatable {
            let kind: String
            let config: [String: DaemonValue]
        }

        var kind: DaemonServiceKind { type(of: service).kind }
    }

    /// Someone stopped a service while it was starting, so it has not failed.
    private struct StoppedWhileStarting: LocalizedError {
        let id: String
        var errorDescription: String? { "The service '\(id)' was stopped while it was starting." }
    }

    private var services: [String: RunningService] = [:]
    private var failedServices: [String: (kind: DaemonServiceKind, error: String)] = [:]
    private var nextServiceNumber: Int = 1
    /// Service IDs whose start is still in progress. A start suspends many times before the
    /// service appears in ``services``, so the ID is reserved here before the first suspension.
    private var startingServices: [String: DaemonServiceKind] = [:]
    /// Starting services that someone stopped. They end as soon as their start has.
    private var stoppedStarts: Set<String> = []
    /// Waiting until a start has ended, well or not.
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    /// The last reload. The next one waits for it.
    private var lastReload: Task<DaemonReloadResult, Never>?
    /// Enabled services that someone stopped. A reload leaves them stopped unless their entry changed.
    private var stoppedServiceIDs: Set<String> = []

    /// Waiting to start a service that failed (``DaemonServiceConfig/autoRestart``).
    private var retries: [String: Task<Void, Never>] = [:]

    let peers: DaemonPeers

    /// - Parameter p2pManager: The connection to trusted peers. Without it, a P2P service uses the
    ///   identity of this computer.
    public init(
        config: DaemonConfig = DaemonConfig(),
        options: DaemonSupervisorOptions = DaemonSupervisorOptions(),
        credentialStore: EncryptedFileCredentialStore? = nil,
        p2pManager: P2PManager? = nil,
        onServiceChanged: ChangeCallback? = nil,
        onPacketCaptured: PacketCallback? = nil
    ) {
        self.config = config
        self.options = options
        self.daemonNetworks = DaemonNetworks(mode: options.useXPC ? .xpc : .standalone)
        self.credentialStore = credentialStore
        self.peers = DaemonPeers(manager: p2pManager)
        self.startedAt = Date()
        self.onServiceChanged = onServiceChanged
        self.onPacketCaptured = onPacketCaptured
    }

    /// All networks of this computer, shared with the services that run on them.
    public nonisolated func allNetworks() throws -> AppleTalkNetworks {
        try daemonNetworks.networks(nil, receiveInterface: nil)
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
            ports.formUnion(managedServiceType(of: service.kind)?.macPorts(in: service.config) ?? [])
        }
        for running in services.values {
            ports.formUnion(await running.service.macPorts)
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
                results.append(DaemonServiceStartResult(id: svc.id, kind: svc.kind, started: true))
            } catch {
                logger.error("Failed to start configured service '\(svc.id)' (\(svc.kind.rawValue)): \(error.localizedDescription)")
                noteFailure(of: svc, error)
                results.append(DaemonServiceStartResult(id: svc.id, kind: svc.kind, started: false, error: error.localizedDescription))
            }
        }
        return results
    }

    /// Starts one service of `daemon.json` with its stored settings, also one that is not enabled
    /// there. It runs until it is stopped or the daemon ends: the file stays as it is.
    public func startConfiguredService(serviceID: String) async throws -> DaemonValue {
        guard let stored = config.services.first(where: { $0.id == serviceID && $0.kind != .mcp }) else {
            throw DaemonError.serviceNotFound(serviceID)
        }
        do {
            let status = try await startService(kind: stored.kind.rawValue, config: stored.config, serviceID: serviceID)
            failedServices[serviceID] = nil
            return status
        } catch {
            // A second start of a service that runs is refused too, and that one has not failed.
            if services[serviceID] == nil, startingServices[serviceID] == nil, !(error is StoppedWhileStarting) {
                failedServices[serviceID] = (kind: stored.kind, error: error.localizedDescription)
                if stored.enabled { startRetries(of: stored, after: error) }
            }
            throw error
        }
    }

    /// Hot-reloads `daemon.json`: stops removed or disabled services, starts newly
    /// enabled services, and restarts services whose configuration changed. A service whose entry did not
    /// change stays as someone set it, running or stopped, unless it uses a default network or a computer name that
    /// changed.
    ///
    /// Reloads run one after the other, so that the services end up as the last file says.
    public func reloadConfig(_ newConfig: DaemonConfig) async -> DaemonReloadResult {
        let previous = lastReload
        let reload = Task {
            _ = await previous?.value
            return await self.applyConfig(newConfig)
        }
        lastReload = reload
        return await reload.value
    }

    private func applyConfig(_ newConfig: DaemonConfig) async -> DaemonReloadResult {
        let oldDefaults = networkDefaults
        let isRenamed = newConfig.hostName != config.hostName
        let oldConfigByID = Dictionary(uniqueKeysWithValues: config.services.map { ($0.id, $0) })
        let newEnabledByID = Dictionary(uniqueKeysWithValues: newConfig.services.filter(\.enabled).map { ($0.id, $0) })
        self.config = newConfig
        let unchangedIDs = Set(newConfig.services.filter { service in
            guard let old = oldConfigByID[service.id] else { return false }
            return old.kind == service.kind && old.config == service.config && old.enabled == service.enabled
        }.map(\.id))

        let newDefaults = networkDefaults
        // A client may be starting a service with the old settings or on the old default network.
        while startingServices.keys.contains(where: {
            oldConfigByID[$0] != nil && (!unchangedIDs.contains($0) || oldDefaults != newDefaults || isRenamed)
        }) {
            await withCheckedContinuation { startWaiters.append($0) }
        }
        let movedIDs = Set(newEnabledByID.keys.filter {
            guard unchangedIDs.contains($0), let entry = services[$0] else { return false }
            // These two show the name of the computer (``ServiceStart/computerName``).
            if isRenamed, [.chat, .p2p].contains(newEnabledByID[$0]?.kind) { return true }
            return entry.networkUse.differs(between: entry.defaults, and: newDefaults)
        })

        var stoppedIDs: [String] = []
        var startedIDs: [String] = []
        var failed: [String: String] = [:]

        // 0. End the retries of changed services. One may be starting its service with the old settings at
        // this moment, and keeps the ID until it has cleaned up.
        for id in Array(retries.keys) where !unchangedIDs.contains(id) {
            let retry = retries.removeValue(forKey: id)
            retry?.cancel()
            await retry?.value
        }

        // 1. Stop services that were removed, disabled, or whose config changed.
        for id in Array(services.keys) where !unchangedIDs.contains(id) {
            if let next = newEnabledByID[id] {
                if let prev = oldConfigByID[id], prev.kind == next.kind, prev.config == next.config {
                    continue
                }
                // Config changed — stop and restart below.
                _ = try? await endService(serviceID: id)
                stoppedIDs.append(id)
            } else if oldConfigByID[id] != nil {
                // Previously config-managed, now removed or disabled.
                _ = try? await endService(serviceID: id)
                stoppedIDs.append(id)
            }
            // A service that was started by hand and is not in daemon.json goes on.
        }

        for (id, old) in oldConfigByID where newEnabledByID[id]?.kind != old.kind {
            await peers.forget(id, keeping: sharedVolumes(ofConfigured: id, kind: old.kind))
        }

        // The stops above are part of this reload, so these services start again below.
        stoppedServiceIDs.formIntersection(unchangedIDs)

        // A service that never started has no entry in `services`.
        failedServices = failedServices.filter { newEnabledByID[$0.key] != nil || oldConfigByID[$0.key] == nil }

        // 2. Start newly added, newly enabled, or changed services, and restart others for a changed default
        // network or name, in the order of the file: a service may need those before it.
        for svc in newConfig.services where svc.enabled && svc.kind != .mcp {
            if movedIDs.contains(svc.id), services[svc.id] != nil {
                // It keeps the settings that it runs with, which a client may have given.
                stoppedIDs.append(svc.id)
                do {
                    _ = try await restartService(serviceID: svc.id)
                    startedIDs.append(svc.id)
                } catch {
                    failed[svc.id] = error.localizedDescription
                }
                continue
            }
            guard services[svc.id] == nil, startingServices[svc.id] == nil,
                  !stoppedServiceIDs.contains(svc.id) else { continue }
            do {
                _ = try await startService(kind: svc.kind.rawValue, config: svc.config, serviceID: svc.id)
                startedIDs.append(svc.id)
            } catch {
                noteFailure(of: svc, error)
                failed[svc.id] = error.localizedDescription
            }
        }

        await onServiceChanged?("reload")
        return DaemonReloadResult(stoppedIDs: stoppedIDs.sorted(), startedIDs: startedIDs.sorted(), failed: failed)
    }

    private func noteFailure(of service: DaemonServiceConfig, _ error: any Error) {
        guard !(error is StoppedWhileStarting) else { return }
        failedServices[service.id] = (kind: service.kind, error: error.localizedDescription)
        startRetries(of: service, after: error)
    }

    /// Tries to start `service` again later, with a growing delay, for example because its network
    /// interface is not there yet after a reboot. Not for settings that are wrong: they stay wrong.
    private func startRetries(of service: DaemonServiceConfig, after error: any Error) {
        retries.removeValue(forKey: service.id)?.cancel()
        guard service.autoRestart, !isShuttingDown, Self.canPass(error) else { return }
        retries[service.id] = Task { [weak self, options] in
            var delay = options.firstRetryDelay
            while true {
                do { try await Task.sleep(for: delay) } catch { return }
                guard await self?.retry(service) == true else { return }
                delay = min(delay * 2, .seconds(300))
            }
        }
    }

    /// - Returns: Whether to try once more.
    private func retry(_ service: DaemonServiceConfig) async -> Bool {
        // It may have been started, stopped or changed meanwhile.
        guard !Task.isCancelled, failedServices[service.id] != nil, config.services.contains(service) else { return false }
        do {
            _ = try await startService(kind: service.kind.rawValue, config: service.config, serviceID: service.id)
            guard !Task.isCancelled else {
                // Someone stopped or changed it while it was starting.
                _ = try? await stopService(serviceID: service.id)
                return false
            }
            logger.info("Service '\(service.id)' (\(service.kind.rawValue)) has started after all.")
            return false
        } catch {
            guard !Task.isCancelled, failedServices[service.id] != nil else { return false }
            failedServices[service.id] = (kind: service.kind, error: error.localizedDescription)
            return Self.canPass(error)
        }
    }

    private static func canPass(_ error: any Error) -> Bool {
        switch error as? DaemonError {
        case .invalidArgument, .invalidConfig, .unknownServiceKind: false
        default: true
        }
    }

    /// Builds a complete ``DaemonRuntimeStatus`` snapshot of the host and all
    /// supervised services.
    public func runtimeStatus(pid: Int32, configPath: String?) async -> DaemonRuntimeStatus {
        let summaries = await listServiceSummaries(kind: nil)
        var peerCode: String? = nil
        var fingerprint: String? = nil
        if let mgr = await peers.manager {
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

    // MARK: - Unified Service Lifecycle

    /// The running and failed services, and those of `daemon.json` that do not run.
    public func listServiceSummaries(kind: String? = nil) async -> [DaemonServiceSummary] {
        let filterKind = kind.flatMap { DaemonServiceKind.parse($0) }
        var out: [DaemonServiceSummary] = []

        for (id, entry) in services {
            if let filterKind, entry.kind != filterKind { continue }
            out.append(DaemonServiceSummary(
                id: id,
                kind: entry.kind,
                state: .running,
                startedAt: entry.startedAt,
                restartCount: entry.restartCount,
                lastError: nil,
                details: await entry.service.status().objectValue ?? [:]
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

        // `mcp` is not run by the supervisor, so it has no state here.
        for stored in config.services where stored.kind != .mcp {
            guard services[stored.id] == nil, failedServices[stored.id] == nil else { continue }
            if let filterKind, stored.kind != filterKind { continue }
            out.append(DaemonServiceSummary(
                id: stored.id,
                kind: stored.kind,
                state: startingServices[stored.id] != nil ? .starting : .stopped
            ))
        }

        return out.sorted { $0.id < $1.id }
    }

    public func listServices(kind: String? = nil) -> DaemonValue {
        let items: [DaemonValue] = services
            .filter { _, entry in
                guard let kind else { return true }
                if let parsed = DaemonServiceKind.parse(kind) {
                    return entry.kind == parsed
                }
                return entry.kind.rawValue.caseInsensitiveCompare(kind) == .orderedSame
            }
            .sorted { $0.key < $1.key }
            .map { id, entry in
                .object([
                    "service_id": .string(id),
                    "kind": .string(entry.kind.rawValue),
                    "state": .string("running"),
                    "started_at": .string(ISO8601DateFormatter().string(from: entry.startedAt)),
                    "snapshot_uri": .string("aftertalk://services/\(id)/snapshot"),
                ])
            }
        return .object([
            "count": .int(items.count),
            "services": .array(items),
        ])
    }

    /// Starts a service.
    ///
    /// - Parameter secrets: Where the passwords named in `config` may come from, and whether a remote
    ///   client sent it. Without it, the rules for the owner of this computer apply.
    public func startService(
        kind: String,
        config rawCfg: [String: DaemonValue]? = nil,
        serviceID: String? = nil,
        secrets: ServiceSecretSource? = nil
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
                    || startingServices["\(lowerKind)_\(nextServiceNumber)"] != nil {
                nextServiceNumber += 1
            }
            sid = "\(lowerKind)_\(nextServiceNumber)"
            nextServiceNumber += 1
        }
        // Replacing the registry entry of a running service would leave its listener open with
        // no way to stop it, so an ID that is in use is refused.
        guard services[sid] == nil, startingServices[sid] == nil else {
            throw DaemonError.operationFailed(
                "A service with ID '\(sid)' is already running or starting. Stop or restart it, or choose another ID."
            )
        }
        guard let type = managedServiceTypes.first(where: {
            $0.kind.rawValue == lowerKind || $0.otherNames.contains(lowerKind)
        }) else { throw DaemonError.unknownServiceKind(kind) }
        startingServices[sid] = type.kind
        defer {
            startingServices[sid] = nil
            stoppedStarts.remove(sid)
            for waiter in startWaiters { waiter.resume() }
            startWaiters.removeAll()
        }
        let cfg = rawCfg ?? [:]
        let allowed = secrets ?? .owner(credentialStore: credentialStore)
        try refusePrivateFiles(in: cfg, for: type, from: allowed)

        // A service is made of several parts, and those that run already must stop when a later one
        // fails.
        var parts = ServiceParts()
        let networkUse = NetworkUse()
        let defaults = networkDefaults
        var secrets = allowed
        secrets.keysOfOthers = vaultKeys(exceptOf: sid)
        secrets.currentKeysOfOthers = { [weak self] in await self?.vaultKeys(exceptOf: sid) ?? [] }
        do {
            let service = try await type.init(ServiceStart(
                id: sid,
                name: lowerKind,
                config: cfg,
                computerName: ComputerName.fitted(config.hostName),
                secrets: secrets,
                options: options,
                defaults: defaults,
                networkUse: networkUse,
                privatePaths: { [weak self] in await self?.privatePaths ?? [] },
                supervisor: self,
                daemonNetworks: daemonNetworks,
                packets: packets,
                peers: peers,
                changed: { [weak self] in await self?.onServiceChanged?($0) }
            ), parts: &parts)
            stoppedServiceIDs.remove(sid)
            services[sid] = RunningService(
                service: service, parts: parts, config: cfg.merging(service.restartSettings) { $1 },
                secrets: allowed, networkUse: networkUse, defaults: defaults,
                // `lpr` has other defaults than `print_server`. Every other name of a kind means the same.
                request: .init(kind: lowerKind == "lpr" ? lowerKind : type.kind.rawValue, config: cfg)
            )
            failedServices[sid] = nil
        } catch {
            await parts.stop()
            throw stoppedStarts.contains(sid) ? StoppedWhileStarting(id: sid) : error
        }

        if stoppedStarts.contains(sid) {
            _ = try? await endService(serviceID: sid)
            throw StoppedWhileStarting(id: sid)
        }
        if isShuttingDown {
            _ = try? await stopService(serviceID: sid, graceSeconds: 0, message: nil)
            throw DaemonError.operationFailed("Daemon supervisor is shutting down.")
        }

        if let router = runningService(sid) as? RouterService { await moveDialIn(of: sid, to: router) }
        if let dialIn = runningService(sid) as? ARAPService, let routerID = dialIn.routerServiceID {
            // The router may have started or stopped since the dial-in server looked for it.
            await dialIn.follow((runningService(routerID) as? RouterService)?.router)
        }

        await onServiceChanged?(sid)
        return try await serviceStatus(serviceID: sid)
    }

    /// The network for services that name none.
    public var networkDefaults: NetworkDefaults {
        NetworkDefaults(
            interface: options.defaultInterface ?? config.defaultInterface,
            transportType: options.defaultTransportType ?? config.defaultTransport,
            receiveInterface: options.defaultReceiveInterface ?? config.defaultReceiveInterface
        )
    }

    /// The daemon's own files (``DaemonPrivateFiles``).
    private var privatePaths: [String] {
        DaemonPrivateFiles.paths(config: config, configURL: options.configURL, keyFiles: options.keyFiles)
    }

    /// Refuses settings of a remote client that lead to the daemon's own files.
    private func refusePrivateFiles(
        in settings: [String: DaemonValue], for type: (any ManagedService.Type)?, from source: ServiceSecretSource
    ) throws {
        guard source.isRemote else { return }
        // The file server leaves them out of a shared folder that is around them.
        try DaemonPrivateFiles.refuse(
            in: .object(settings), allowsParents: type?.kind == .afpServer, privatePaths: privatePaths
        )
    }

    /// The vault keys that all other services use, whether they run or not.
    private func vaultKeys(exceptOf serviceID: String) -> Set<String> {
        let others = config.services.filter { $0.id != serviceID }.map(\.config)
            + services.filter { $0.key != serviceID }.map(\.value.config)
        return Set(others.flatMap { ServiceSecretSource.vaultKeys(in: .object($0)) })
    }

    /// Moves the callers of the dial-in servers that use router service `routerID`.
    private func moveDialIn(of routerID: String, to router: RouterService?) async {
        for case let dialIn as ARAPService in runningServices(of: .arap) where dialIn.routerServiceID == routerID {
            await dialIn.follow(router?.router)
        }
    }

    /// The router service `id`, or nil if it is in `daemon.json` but does not run.
    func router(_ id: String) throws -> RouterService? {
        if let router = runningService(id) as? RouterService { return router }
        guard runningService(id) == nil, config.services.contains(where: { $0.id == id && $0.kind == .router }) else {
            throw DaemonError.invalidArgument("There is no router service with the ID '\(id)' (router_service_id).")
        }
        return nil
    }

    private func managedServiceType(of kind: DaemonServiceKind) -> (any ManagedService.Type)? {
        managedServiceTypes.first { $0.kind == kind }
    }

    /// The running service with this ID.
    func runningService(_ id: String) -> (any ManagedService)? {
        services[id]?.service
    }

    func runningServices(of kind: DaemonServiceKind) -> [any ManagedService] {
        services.values.map(\.service).filter { type(of: $0).kind == kind }
    }

    /// The node of the running `p2p` service.
    public var peerManager: P2PManager? {
        runningServices(of: .p2p).lazy.compactMap { ($0 as? P2PService)?.manager }.first
    }

    public func stopService(
        serviceID: String,
        graceSeconds: Int? = nil,
        message: String? = nil
    ) async throws -> DaemonValue {
        let answer = try await endService(serviceID: serviceID, graceSeconds: graceSeconds, message: message)
        await peers.forget(serviceID, keeping: config.services.contains { $0.id == serviceID } ? nil : [])
        return answer
    }

    /// The volumes that a file server has in the settings, also while it is disabled. `nil` if they can't be read:
    /// then nothing is known about what was removed.
    private func sharedVolumes(ofConfigured serviceID: String, kind: DaemonServiceKind) -> [AFPSharedVolumeConfig]? {
        guard let stored = config.services.first(where: { $0.id == serviceID && $0.kind == kind }) else { return [] }
        guard kind == .afpServer else { return [] }
        return try? DaemonServiceConfigParser.parseAFPServer(
            stored.config, requireVolumes: false, secrets: .owner(credentialStore: credentialStore)
        ).volumes
    }

    /// Stops a service, also when it starts again right after. Peers then keep the file server they see.
    private func endService(
        serviceID: String,
        graceSeconds: Int? = nil,
        message: String? = nil
    ) async throws -> DaemonValue {
        if let grace = graceSeconds, grace > 0, let service = services[serviceID]?.service as? any WarningService {
            // It stays in the list during the countdown, for `cancel_shutdown` and so that nobody
            // takes its ID or wonders why its port is in use.
            let isStopped = await service.stop(grace: .seconds(min(grace, 86_400)), message: message)
            // Someone else may have stopped it at once meanwhile, and started another one.
            if isStopped, let entry = services[serviceID], entry.service === service {
                services.removeValue(forKey: serviceID)
                stoppedServiceIDs.insert(serviceID)
                // `stop(grace:)` ended the service itself. This ends what depends on it.
                await entry.parts.stop()
            }
            await onServiceChanged?(serviceID)
            return .object([
                "service_id": .string(serviceID), "kind": .string(type(of: service).kind.rawValue), "stopped": .bool(isStopped),
            ])
        }

        let retry = retries.removeValue(forKey: serviceID)
        retry?.cancel()
        if services[serviceID] == nil, let kind = startingServices[serviceID] {
            // A start can't be broken off. The service stops when it has ended.
            stoppedStarts.insert(serviceID)
            while startingServices[serviceID] != nil {
                await withCheckedContinuation { startWaiters.append($0) }
            }
            stoppedServiceIDs.insert(serviceID)
            failedServices[serviceID] = nil
            await onServiceChanged?(serviceID)
            return .object(["service_id": .string(serviceID), "kind": .string(kind.rawValue), "stopped": .bool(true)])
        }
        guard let entry = services.removeValue(forKey: serviceID) else {
            // Nothing runs, but it would have been started again.
            guard retry != nil, let failed = failedServices.removeValue(forKey: serviceID) else {
                throw DaemonError.serviceNotFound(serviceID)
            }
            stoppedServiceIDs.insert(serviceID)
            await onServiceChanged?(serviceID)
            return .object([
                "service_id": .string(serviceID), "kind": .string(failed.kind.rawValue), "stopped": .bool(true),
            ])
        }
        stoppedServiceIDs.insert(serviceID)
        if entry.service is RouterService { await moveDialIn(of: serviceID, to: nil) }
        await entry.parts.stop()
        await onServiceChanged?(serviceID)
        return .object(["service_id": .string(serviceID), "kind": .string(entry.kind.rawValue), "stopped": .bool(true)])
    }

    public func restartService(serviceID: String) async throws -> DaemonValue {
        guard let entry = services[serviceID] else {
            throw DaemonError.serviceNotFound(serviceID)
        }
        let kind = entry.kind.rawValue
        let rawConfig = entry.config
        let nextRestartCount = entry.restartCount + 1
        _ = try await endService(serviceID: serviceID)
        let status: DaemonValue
        do {
            status = try await startService(kind: kind, config: rawConfig, serviceID: serviceID, secrets: entry.secrets)
        } catch let error as StoppedWhileStarting {
            throw error
        } catch {
            // It is stopped now. Without this entry it would be gone from the list.
            failedServices[serviceID] = (kind: entry.kind, error: error.localizedDescription)
            stoppedServiceIDs.remove(serviceID)
            if let stored = config.services.first(where: { $0.id == serviceID }), stored.enabled,
               // Not if it was started with other settings than those in the file.
               entry.request == .init(kind: stored.kind.rawValue, config: stored.config) {
                startRetries(of: stored, after: error)
            }
            throw error
        }
        if var restarted = services[serviceID] {
            restarted.restartCount = nextRestartCount
            restarted.request = entry.request
            services[serviceID] = restarted
        }
        return status
    }

    public func serviceStatus(serviceID: String) async throws -> DaemonValue {
        guard let entry = services[serviceID] else {
            throw DaemonError.serviceNotFound(serviceID)
        }
        return await entry.service.status()
    }

    /// Runs an action on a running service.
    ///
    /// - Parameter secrets: Where the passwords named in `params` may come from, as in
    ///   ``startService(kind:config:serviceID:secrets:)``.
    public func serviceAction(
        serviceID: String,
        action: String,
        params: [String: DaemonValue]? = nil,
        secrets: ServiceSecretSource? = nil
    ) async throws -> DaemonValue {
        var request = ServiceAction(
            name: action.lowercased(),
            params: params ?? [:],
            secrets: secrets ?? .owner(credentialStore: credentialStore)
        )
        let running = services[serviceID]
        let kindOfService = running.map { type(of: $0.service) }
            ?? DaemonServiceKind(rawValue: serviceID.lowercased()).flatMap(managedServiceType(of:))
        try refusePrivateFiles(in: request.params, for: kindOfService, from: request.secrets)
        if request.secrets.isRemote {
            for (name, folder) in kindOfService?.defaultFolders(for: request.name) ?? [:] where request.params[name]?.stringValue == nil {
                request.params[name] = .string(folder)
            }
            for name in kindOfService?.fileParameters ?? [] {
                guard let path = request.params[name]?.stringValue else { continue }
                request.params[name] = .string(try ChunkedFileTransfer.validatePath(
                    path, config: config, configURL: options.configURL, keyFiles: options.keyFiles
                ).path)
            }
        }
        if let answer = try await running?.service.perform(request) { return answer }
        // Some actions need no running service. They take the kind of service in place of an ID.
        guard let kind = running?.kind ?? DaemonServiceKind(rawValue: serviceID.lowercased()) else {
            throw DaemonError.serviceNotFound(serviceID)
        }
        if let answer = try await managedServiceType(of: kind)?.performWithoutService(request) { return answer }
        guard running != nil else { throw DaemonError.serviceNotFound(serviceID) }
        throw DaemonError.invalidArgument("Unsupported action '\(action)' for service kind '\(kind.rawValue)'.")
    }

    // MARK: - Snapshots for Clients

    public func packetBufferSnapshot() async -> PacketBufferSnapshot {
        await packets.snapshot
    }

    public func packetsResourceSnapshot() async -> DaemonValue {
        DaemonServiceSnapshots.encodePacketBuffer(await packets.snapshot)
    }

    public func routerSnapshots() async -> [DaemonValue] {
        await statuses(of: .router)
    }

    public func macipSnapshots() async -> [DaemonValue] {
        await statuses(of: .macip)
    }

    private func statuses(of kind: DaemonServiceKind) async -> [DaemonValue] {
        var statuses: [DaemonValue] = []
        for service in runningServices(of: kind) { statuses.append(await service.status()) }
        return statuses
    }

    // MARK: - Shutdown

    public func shutdown() async {
        isShuttingDown = true
        for retry in retries.values { retry.cancel() }
        retries.removeAll()
        let serviceIDs = Array(services.keys)
        for sid in serviceIDs {
            _ = try? await stopService(serviceID: sid)
        }
    }

    // MARK: - Internal Helpers

    func appendBufferedPacket(_ packet: DecodedAppleTalkPacket) async {
        await packets.append(packet)
        await onPacketCaptured?(packet)
    }
}

#endif
