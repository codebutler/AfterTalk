// AFPServerCore.swift
// AFPServer
//
// Main AFP server orchestrator that coordinates transport, sessions, and volumes.

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
public import AppleTalkCore
import Logging
import AFPProtocol
import Utilities

/// A server session as the host sees it (`AFPServerCore.sessions()`).
public struct AFPServerSessionInfo: Sendable, Equatable {
    /// The server's own ID for the session: never reused while it runs.
    public var id: UInt32
    /// The ASP session ID (one byte, reused).
    public var aspSessionID: UInt8
    /// The workstation session socket (nil for TCP/DSI sessions).
    public var client: AppleTalkAddress?
    /// Human-readable client endpoint (AppleTalk `net.node.socket` or TCP `ip:port`).
    public var clientDescription: String
    /// Verified P2P peer ID (nil for local LAN sessions).
    public var peerID: String?
    /// Verified P2P peer display name (nil for local LAN sessions).
    public var peerDisplayName: String?
    /// The user logged in, "" before login.
    public var userName: String
    public var isLoggedIn: Bool
    public var isGuest: Bool
    public var openForks: Int
    /// Names of the volumes the session has open.
    public var openVolumes: [String]
    public var connectedSince: Date

    public init(
        id: UInt32, aspSessionID: UInt8, client: AppleTalkAddress?, clientDescription: String = "",
        peerID: String? = nil, peerDisplayName: String? = nil,
        userName: String = "", isLoggedIn: Bool = false,
        isGuest: Bool = false, openForks: Int = 0, openVolumes: [String] = [], connectedSince: Date
    ) {
        self.id = id
        self.aspSessionID = aspSessionID
        self.client = client
        self.clientDescription = clientDescription
        self.peerID = peerID
        self.peerDisplayName = peerDisplayName
        self.userName = userName
        self.isLoggedIn = isLoggedIn
        self.isGuest = isGuest
        self.openForks = openForks
        self.openVolumes = openVolumes
        self.connectedSince = connectedSince
    }
}

/// A server session starting or ending.
public enum AFPServerSessionEvent: Sendable, Equatable {
    case opened(AFPServerSessionInfo)
    case closed(id: UInt32, reason: AFPServerSessionEndReason)
}

/// Public snapshot of a currently shared volume on ``AFPServerCore``.
public struct AFPServerVolumeSnapshot: Sendable, Equatable {
    /// Server-assigned AFP volume identifier (`VolumeID`, *Inside AppleTalk, 2nd Ed.* Ch. 13 p. 13-10).
    public var volumeID: UInt16
    /// Current advertised AFP volume name (returned in `FPGetSrvrParms` and `FPGetVolParms`).
    public var name: String
    /// Current live read-only status (enforced as `kFPVolLocked` `-5031` on AFP 2.0+ writes).
    public var isReadOnly: Bool
    /// Current per-volume access rules (guest, volume password, P2P audience, overrides).
    public var access: AFPVolumeAccess
    /// Whether this volume is advertised as a native Apple Time Machine AFP target (`_adisk._tcp.`).
    public var isTimeMachineTarget: Bool
    /// Optional volume size cap in megabytes (1 MiB = 1,048,576 bytes).
    public var quotaMegabytes: UInt64?
    /// Whether this volume is backed by a read-only classic Mac disk image.
    public var isDiskImage: Bool
    /// Whether this volume bridges an upstream AFP-over-TCP (DSI) server.
    public var isRemoteAFP: Bool
    /// Non-secret upstream proxy metadata when ``isRemoteAFP`` is `true`.
    public var remoteAFPConfig: RemoteAFPProxyConfig?
    /// Per-volume legacy free/total space cap for vintage Macintosh clients (`Netatalk #3038`).
    public var legacyVolumeSizeCap: AFPLegacyVolumeSizeCap
    /// Whether Fix-a-Fork automatic HFS Type/Creator restoration is enabled on this volume.
    public var autoRestoreTypeCreator: Bool

    public init(
        volumeID: UInt16,
        name: String,
        isReadOnly: Bool,
        access: AFPVolumeAccess,
        isTimeMachineTarget: Bool = false,
        quotaMegabytes: UInt64? = nil,
        isDiskImage: Bool = false,
        isRemoteAFP: Bool = false,
        remoteAFPConfig: RemoteAFPProxyConfig? = nil,
        legacyVolumeSizeCap: AFPLegacyVolumeSizeCap = .none,
        autoRestoreTypeCreator: Bool = false
    ) {
        self.volumeID = volumeID
        self.name = name
        self.isReadOnly = isDiskImage ? true : isReadOnly
        self.access = access
        self.isTimeMachineTarget = (isDiskImage || isRemoteAFP) ? false : isTimeMachineTarget
        self.quotaMegabytes = (isDiskImage || isRemoteAFP) ? nil : quotaMegabytes
        self.isDiskImage = isDiskImage
        self.isRemoteAFP = isRemoteAFP
        self.remoteAFPConfig = isRemoteAFP ? remoteAFPConfig?.withoutSecrets() : nil
        self.legacyVolumeSizeCap = legacyVolumeSizeCap
        self.autoRestoreTypeCreator = (isDiskImage || isRemoteAFP) ? false : autoRestoreTypeCreator
    }
}

/// AFP attention codes (*AFP Version 2.1* pp. 10–12, "New AFPUserBytes definitions")
/// and authentic AppleShare 4.0.2 / AppleShare IP 6.2.0 shutdown countdown helpers.
///
/// Verified directly from Apple's original binaries:
/// - **AppleShare 4.0.2** (`File Server Extension` `CODE 16 :: FUN_00000a12`): rounds remaining
///   seconds to nearest whole minute via `(seconds + 30) / 60`.
/// - **AppleShare IP 6.2.0** (`ServerControlTimer::TimerProc @ 10137064`, `UpdateTimer @ 10137270`,
///   `SendMessage @ 10137460`, `ShutOffTimer @ 10136cfc`):
///   - Cadence: hourly (`> 60m`) → every 10m (`60..10m`) → `5m` (blocks new logins `-5027`) →
///     `2m` → `1m` → `0m` (drain pause → close).
///   - Cancellation: **always sends `0x8FFF` or `0xAFFF` (bit 12 clear)** even when cancelling a
///     targeted `0x9xxx`/`0xBxxx` user disconnect.
public enum AFPAttention {
    public static let shutDown: UInt16 = 0x8000
    public static let serverCrash: UInt16 = 0x4000
    public static let serverMessage: UInt16 = 0x2000
    public static let disconnect: UInt16 = 0x1000
    public static let serverNotification: UInt16 = 0x3001
    public static let maxMinutes: UInt16 = 4094
    public static let cancel: UInt16 = 0x0FFF
    /// ASIP 6.2.0 (`ServerControlTimer::TimerProc @ 10137064`): at `<= 5` minutes remaining,
    /// the server blocks new logins with `kFPServerGoingDown (-5027)` while existing sessions drain.
    public static let loginBlockThresholdMinutes: UInt16 = 5

    /// Convert a remaining duration to AFP shutdown minutes using AppleShare 4.0.2's
    /// nearest-minute rounding (`(seconds + 30) / 60`, clamped to `0...4094`;
    /// `File Server Extension` `CODE 16 :: FUN_00000a12`).
    public static func shutdownMinutes(for grace: Duration) -> UInt16 {
        let seconds = max(0, grace.components.seconds)
        let rounded = (seconds + 30) / 60
        return UInt16(clamping: min(Int64(maxMinutes), rounded))
    }

    /// Encode a server shutdown attention code (`0x8000` or `0xA000` | `minutes`)
    /// using AppleShare 4.0.2 `(seconds + 30) / 60` rounding (`CODE 16 :: FUN_00000a12`).
    public static func shutdown(in grace: Duration, withMessage: Bool) -> UInt16 {
        shutdown(minutes: shutdownMinutes(for: grace), withMessage: withMessage)
    }

    /// Encode a server shutdown attention code (`0x8xxx` / `0xAxxx`) for an explicit minute count.
    public static func shutdown(minutes: UInt16, withMessage: Bool) -> UInt16 {
        let clamped = min(minutes, maxMinutes)
        return shutDown | (withMessage ? serverMessage : 0) | clamped
    }

    /// Encode a targeted user disconnect attention code (`0x9xxx` / `0xBxxx`;
    /// `ASIP 6.2.0 ServerControlTimer::SendMessage @ 10137460`, types `2`/`3`).
    public static func disconnect(minutes: UInt16, withMessage: Bool) -> UInt16 {
        let clamped = min(minutes, maxMinutes)
        return shutDown | disconnect | (withMessage ? serverMessage : 0) | clamped
    }

    /// Encode a shutdown or disconnect cancellation attention code (`0x8FFF` / `0xAFFF`).
    ///
    /// Verified from `ASIP 6.2.0` (`ShutOffTimer @ 10136cfc`, `SendMessage @ 10137460`):
    /// bit 12 (`0x1000`) is ALWAYS cleared on cancellation, even when cancelling a `0x9xxx`
    /// targeted user disconnect (clients use latched disconnect mode per `DRVR 41 @ 0x103e`).
    public static func cancelShutdown(withMessage: Bool = false) -> UInt16 {
        shutDown | (withMessage ? serverMessage : 0) | cancel
    }

    /// Compute the next announcement milestone in the authentic AppleShare IP 6.2.0 shutdown
    /// countdown cadence (`ServerControlTimer::TimerProc @ 10137064`, `UpdateTimer @ 10137270`):
    /// - `minutes >= 61` → previous multiple of 60 (e.g. `135 → 120 → 60`)
    /// - `11 <= minutes <= 60` → previous multiple of 10 (e.g. `60 → 50 → … → 10`)
    /// - `6 <= minutes <= 10` → `5`
    /// - `3 <= minutes <= 5` → `2`
    /// - `minutes == 2` → `1`
    /// - `minutes == 1` → `0`
    /// - `minutes == 0` → `nil` (final announcement already reached)
    public static func nextShutdownStep(from minutes: UInt16) -> UInt16? {
        guard minutes > 0 else { return nil }
        if minutes >= 61 {
            return ((minutes - 1) / 60) * 60
        }
        if minutes >= 11 {
            return ((minutes - 1) / 10) * 10
        }
        if minutes >= 6 {
            return 5
        }
        if minutes >= 3 {
            return 2
        }
        if minutes == 2 {
            return 1
        }
        return 0
    }

    /// Return the full sequence of minute milestones announced from `startingMinutes` down to `0`
    /// (inclusive) under the authentic ASIP 6.2.0 countdown cadence.
    public static func shutdownCadenceSchedule(startingMinutes: UInt16) -> [UInt16] {
        var current = min(startingMinutes, maxMinutes)
        var schedule = [current]
        while let next = nextShutdownStep(from: current) {
            schedule.append(next)
            current = next
        }
        return schedule
    }
}

/// Main AFP server actor
public actor AFPServerCore {
    private let logger = Logger(label: "com.codebutler.aftertalk.afpserver")

    public let config: AFPServerConfig
    /// The networks to serve, each on a listener of its own.
    private let networks: AppleTalkNetworks?
    private var networkService: AppleTalkNetworkService<NetworkListener>?
    private struct NetworkListener {
        let id: UUID
        let socket: any AppleTalkServerSocket
    }
    /// The listener on the link of `ioFactory`.
    private let aspTransport: ASPServer?
    /// AppleTalk listeners added while the server runs (``addListener(on:)``).
    private var addedListeners: [UUID: ASPServer] = [:]
    private var aspListeners: [ASPServer] { (aspTransport.map { [$0] } ?? []) + addedListeners.values }
    #if !os(WASI)
    private let dsiTransport: DSIServer?
    private var slpAgent: SLPServiceAgent?
    #endif
    #if os(macOS)
    private var bonjourAdvertiser: DSIBonjourAdvertiser?
    #elseif os(Linux)
    private var avahiAdvertiser: LinuxAvahiAdvertiser?
    #endif
    private let serverSignature: Data
    private let advertisedMACAddress: String

    private struct Running {
        let handler: AFPSessionHandler
        let task: Task<Void, Never>
        /// The AppleTalk listener that the session came in on. Nil for DSI.
        let listener: ASPServer?
    }
    private var sessionHandlers: [UInt32: Running] = [:]
    private var nextSessionID: UInt32 = 0
    private var observer: (@Sendable (AFPServerSessionEvent) -> Void)?
    private let shared: AFPServerSharedState

    private var isRunning = false
    private var stopping = false
    private var inGraceCountdown = false
    private var shutdownCancelled = false
    private var stopped = false
    /// False after a `stop(grace:)` that `cancelShutdown(message:)` ended.
    public var isStopped: Bool { stopped }
    /// Whether new logins are refused because the server stops in a few minutes.
    var isGoingDown: Bool { shared.isGoingDown }
    private var graceWaiter: CheckedContinuation<Void, Never>?
    private var graceCut = false
    /// Callers of ``stop(grace:message:)``. They go on when the server has stopped, or when
    /// ``cancelShutdown(message:)`` ends the countdown.
    private var stopWaiters: [CheckedContinuation<Void, Never>] = []
    /// Callers of ``run()``. They go on only when the server has really stopped.
    private var endWaiters: [CheckedContinuation<Void, Never>] = []
    private var readyWaiters: [CheckedContinuation<Void, Never>] = []
    private var transportsStarted = false
    /// ``addListener(on:)`` works.
    private var acceptsListeners = false
    /// The last ``start()`` threw.
    private var startFailed = false
    /// Active per-session targeted disconnect countdowns (session ID → wake continuations + cancelled flag).
    private var disconnectWaiters: [UInt32: [CheckedContinuation<Bool, Never>]] = [:]
    private var disconnectCancelled: Set<UInt32> = []

    /// - Parameters:
    ///   - networks: The AppleTalk networks to serve on, if `config.enableAppleTalk` is set.
    ///   - ioFactory: Without `networks`, the one link that the AppleTalk server runs on. Nil opens
    ///     `config.interface` with the platform's raw Ethernet device (NIO).
    public init(
        config: AFPServerConfig,
        volumes: [any AFPServerVolume],
        networks: AppleTalkNetworks? = nil,
        ioFactory: (@Sendable () throws -> any AppleTalkDatagramIO)? = nil
    ) async throws {
        self.config = config
        self.serverSignature = Self.makeServerSignature(name: config.serverName)
        #if !os(WASI)
        self.advertisedMACAddress = AFPTimeMachineAdvertisement.resolveHostMACAddress(
            preferredInterface: config.interface.isEmpty ? nil : config.interface,
            serverName: config.serverName,
            serverSignature: self.serverSignature
        )
        #else
        self.advertisedMACAddress = AFPTimeMachineAdvertisement.deterministicStableMAC(
            serverName: config.serverName,
            serverSignature: self.serverSignature
        )
        #endif
        self.shared = AFPServerSharedState(
            users: config.users,
            volumes: volumes,
            volumeAccess: config.volumeAccess
        )
        self.shared.loginMessage = config.loginMessage

        self.networks = config.enableAppleTalk ? networks : nil
        if config.enableAppleTalk, networks == nil {
            self.aspTransport = try await ASPServer(
                name: config.serverName,
                interface: config.interface,
                localNode: config.localNode,
                network: config.network,
                timing: config.sessionTiming,
                ioFactory: ioFactory
            )
        } else {
            self.aspTransport = nil
        }

        #if !os(WASI)
        if config.enableTCP {
            self.dsiTransport = DSIServer(
                name: config.serverName,
                host: config.tcpHost,
                port: config.tcpPort,
                timing: config.sessionTiming
            )
        } else {
            self.dsiTransport = nil
        }
        #endif

        logger.info("AFPServer '\(config.serverName)' initialized (AppleTalk=\(config.enableAppleTalk), TCP=\(config.enableTCP))")
    }

    /// The bound TCP/DSI listening port, once `start()` has bound the listener.
    public var boundTCPPort: UInt16? {
        get async {
            #if !os(WASI)
            guard let dsiTransport else { return nil }
            let p = await dsiTransport.boundPort
            return p > 0 ? p : nil
            #else
            return nil
            #endif
        }
    }

    #if !os(WASI)
    /// The active SLP Service Agent (if `enableTCP && enableSLP` succeeded in starting).
    /// Additional services such as LPR (`service:lpr://`) may register on this agent.
    public var activeSLPAgent: SLPServiceAgent? {
        slpAgent
    }

    /// True if the SLP Service Agent is actively bound and responding on UDP.
    public var isSLPActive: Bool {
        get async {
            guard let slpAgent else { return false }
            return await slpAgent.isRunning
        }
    }
    #endif

    /// Wait until all configured transports have bound and begun listening.
    ///
    /// - Returns: `false` when the server is not listening, because it could not start or has stopped. The
    ///   task that called ``start()`` gets the reason.
    @discardableResult
    public func waitUntilListening() async -> Bool {
        if !transportsStarted, !stopped, !startFailed {
            await withCheckedContinuation { readyWaiters.append($0) }
        }
        return transportsStarted && !stopped
    }

    /// Allocate a fresh non-colliding AFP `VolumeID` for a new volume to be added live.
    public func allocateVolumeID() -> UInt16 {
        shared.allocateVolumeID()
    }

    /// Return snapshots of all currently advertised volumes in order.
    public func activeVolumes() -> [AFPServerVolumeSnapshot] {
        shared.allVolumes().map(\.snapshot)
    }

    /// Return the `_adisk._tcp.` TXT records currently computed for this server's writable
    /// Time Machine target volumes (empty when no volume is a writable Time Machine target).
    public func timeMachineTXTRecords() -> [(key: String, value: String)] {
        AFPTimeMachineAdvertisement.txtRecords(
            macAddress: advertisedMACAddress,
            volumes: currentTimeMachineTargets(),
            fallbackServerName: config.serverName,
            fallbackSignature: serverSignature
        )
    }

    private func currentTimeMachineTargets() -> [AFPTimeMachineVolumeTarget] {
        shared.allVolumes()
            .filter { $0.isTimeMachineTarget && !$0.isReadOnly }
            .map { AFPTimeMachineVolumeTarget(volumeName: $0.name, supportsUUIDs: false) }
    }

    private func refreshTimeMachineAdvertisement() {
        #if os(macOS)
        bonjourAdvertiser?.updateTimeMachineVolumes(
            currentTimeMachineTargets(),
            macAddress: advertisedMACAddress
        )
        #elseif os(Linux)
        avahiAdvertiser?.updateTimeMachineVolumes(
            currentTimeMachineTargets(),
            macAddress: advertisedMACAddress
        )
        #endif
    }

    /// Add a volume to the live server registry. Newly added volumes appear immediately in
    /// `FPGetSrvrParms` and become mountable via `FPOpenVol` for both existing and new sessions.
    ///
    /// - Parameters:
    ///   - volume: Backend volume implementation to advertise.
    ///   - access: Optional per-volume access policy; defaults to `config.access(for: volume.volumeID)`.
    /// - Returns: The registered `volumeID`.
    @discardableResult
    public func addVolume(_ volume: any AFPServerVolume, access: AFPVolumeAccess? = nil) async -> UInt16 {
        let effectiveAccess = access ?? config.access(for: volume.volumeID)
        // `start()` does this for the volumes it finds.
        if isRunning, !stopping, let directory = config.volumeStateDirectory {
            // A new object for a volume already served (its settings changed) takes over its store.
            if let old = shared.volume(id: volume.volumeID)?.volume, (old as AnyObject) !== (volume as AnyObject) {
                await old.closeStateStore()
            }
            await volume.openStateStore(in: directory)
        }
        let vid = shared.addVolume(volume, access: effectiveAccess)
        refreshTimeMachineAdvertisement()
        logger.info("Live added AFP volume '\(volume.name)' (id=\(vid), readOnly=\(volume.isReadOnly), timeMachine=\(volume.isTimeMachineTarget))")
        return vid
    }

    /// Remove a volume from the live server registry while the server is running.
    ///
    /// Immediately stops advertising the volume in `FPGetSrvrParms`, rejects new `FPOpenVol`
    /// requests with `kFPParamErr (-5019)` (*Inside AppleTalk, 2nd Ed.* Ch. 13 p. 13-121),
    /// releases all byte-range locks on the volume, and cleanly closes/invalidates open forks,
    /// Desktop DB references, and `openVolumes` entries referencing `volumeID` across all active
    /// sessions without affecting other mounted volumes.
    ///
    /// - Parameter volumeID: The `VolumeID` to unshare.
    /// - Returns: `true` if a volume with `volumeID` existed and was removed.
    @discardableResult
    public func removeVolume(volumeID: UInt16) async -> Bool {
        guard let removed = shared.removeVolume(volumeID: volumeID) else {
            return false
        }
        shared.byteRangeLocks.release(volumeID: volumeID)
        refreshTimeMachineAdvertisement()
        let activeHandlers = Array(sessionHandlers.values.map(\.handler))
        await withTaskGroup(of: Void.self) { group in
            for handler in activeHandlers {
                group.addTask {
                    await handler.invalidateVolume(volumeID)
                }
            }
        }
        #if !os(WASI)
        if let proxy = removed.volume as? RemoteAFPProxyVolume {
            await proxy.disconnect()
        }
        #endif
        await removed.volume.closeStateStore()
        logger.info("Live removed AFP volume '\(removed.name)' (id=\(volumeID)) across \(activeHandlers.count) session(s)")
        return true
    }

    /// Update a live volume's advertised name, read-only flag, access rules, Time Machine
    /// target flag, and/or volume quota without dropping active sessions.
    ///
    /// Active sessions immediately observe the updated read-only policy on subsequent write
    /// commands (`kFPVolLocked -5031`, *Inside AppleTalk, 2nd Ed.* Ch. 13 pp. 13-65–13-145),
    /// updated quota caps in `FPGetVolParms`/`FPWrite`, and updated `_adisk._tcp.` TXT records.
    ///
    /// - Returns: `true` if `volumeID` was found and updated.
    @discardableResult
    public func updateVolume(
        volumeID: UInt16,
        name: String? = nil,
        isReadOnly: Bool? = nil,
        access: AFPVolumeAccess? = nil,
        isTimeMachineTarget: Bool? = nil,
        quotaMegabytes: UInt64?? = nil,
        legacyVolumeSizeCap: AFPLegacyVolumeSizeCap? = nil,
        autoRestoreTypeCreator: Bool? = nil
    ) -> Bool {
        guard let updated = shared.updateVolume(
            volumeID: volumeID,
            name: name,
            isReadOnly: isReadOnly,
            access: access,
            isTimeMachineTarget: isTimeMachineTarget,
            quotaMegabytes: quotaMegabytes,
            legacyVolumeSizeCap: legacyVolumeSizeCap,
            autoRestoreTypeCreator: autoRestoreTypeCreator
        ) else {
            return false
        }
        refreshTimeMachineAdvertisement()
        logger.info("Live updated AFP volume id=\(volumeID) -> name='\(updated.name)', readOnly=\(updated.isReadOnly), timeMachine=\(updated.isTimeMachineTarget)")
        return true
    }

    /// Called for every session opened (ASP OpenSess) and closed. Set it
    /// before `start()`.
    public func setSessionObserver(_ observer: (@Sendable (AFPServerSessionEvent) -> Void)?) {
        self.observer = observer
    }

    /// The open sessions, in the order they opened.
    public func sessions() async -> [AFPServerSessionInfo] {
        var result: [AFPServerSessionInfo] = []
        for (_, running) in sessionHandlers.sorted(by: { $0.key < $1.key }) {
            result.append(await running.handler.snapshot())
        }
        return result
    }

    /// The server message clients read with FPGetSrvrMsg (type 1).
    public var serverMessage: String { shared.serverMessage }

    /// The login greeting clients read with FPGetSrvrMsg (type 0).
    public var loginMessage: String { shared.loginMessage }

    /// Update the login greeting returned by `FPGetSrvrMsg(type: .login)`.
    public func setLoginMessage(_ message: String) {
        shared.loginMessage = message
    }

    /// Set the server message and tell every logged-in client one is
    /// available (attention code: Server Message `0x2000`). An empty message clears
    /// it and sends nothing. Returns how many logged-in sessions acknowledged.
    @discardableResult
    public func sendServerMessage(_ message: String) async -> Int {
        shared.serverMessage = message
        guard !message.isEmpty else { return 0 }
        return await sendAttentionToLoggedIn(AFPAttention.serverMessage)
    }

    /// Cancel an in-progress graceful server shutdown countdown, restoring login acceptance
    /// (`isGoingDown = false`) and sending `0x8FFF` (or `0xAFFF` when `message` is non-empty;
    /// bit 12 ALWAYS clear per `ASIP 6.2.0 ShutOffTimer @ 10136cfc`) to every logged-in session.
    ///
    /// Returns the number of sessions that acknowledged the cancellation, or `0` if no grace
    /// countdown is currently active.
    @discardableResult
    public func cancelShutdown(message: String? = nil) async -> Int {
        guard stopping, inGraceCountdown, !stopped else { return 0 }
        shutdownCancelled = true
        inGraceCountdown = false
        stopping = false
        graceCut = false
        shared.isGoingDown = false
        if let message, !message.isEmpty {
            shared.serverMessage = message
        }
        graceWaiter?.resume()
        graceWaiter = nil
        let hasMessage = !(message ?? "").isEmpty
        let code = AFPAttention.cancelShutdown(withMessage: hasMessage)
        logger.info("Server shutdown cancelled; sending attention 0x\(code.hex(4))")
        return await sendAttentionToLoggedIn(code)
    }

    /// Gracefully disconnect a single user session (`id` from `sessions()`), sending authentic
    /// `0x9xxx` / `0xBxxx` targeted user disconnect attentions (`ASIP 6.2.0 @ 10137460`, types 2/3)
    /// along the ASIP 6.2.0 cadence down to `0m` before draining and closing only that session.
    ///
    /// Unlike `stop(grace:)`, this does NOT block new logins server-wide. Can be cancelled while
    /// counting down via `cancelDisconnect(sessionID:message:)`.
    /// Returns `true` if the session was disconnected, `false` if not found or cancelled.
    @discardableResult
    public func disconnectSession(
        id: UInt32,
        grace: Duration = .zero,
        message: String? = nil,
        replyTimeout: Duration = .seconds(10)
    ) async -> Bool {
        guard let running = sessionHandlers[id] else { return false }
        let hasMessage = !(message ?? "").isEmpty
        if let message, !message.isEmpty {
            shared.serverMessage = message
        }
        disconnectCancelled.remove(id)

        if grace > .zero {
            let initialMinutes = AFPAttention.shutdownMinutes(for: grace)
            let deadline = ContinuousClock.now + grace
            if initialMinutes == 0 {
                let code = AFPAttention.disconnect(minutes: 0, withMessage: hasMessage)
                try? await running.handler.session.sendAttention(code)
                let cancelled = await waitForSessionDisconnect(id: id, duration: grace)
                if cancelled { return false }
            } else {
                var currentMinutes = initialMinutes
                while true {
                    let code = AFPAttention.disconnect(minutes: currentMinutes, withMessage: hasMessage)
                    try? await running.handler.session.sendAttention(code)
                    guard let nextMinutes = AFPAttention.nextShutdownStep(from: currentMinutes) else { break }
                    let targetInstant = deadline - .seconds(Int64(nextMinutes) * 60)
                    let sleepDuration = max(.zero, targetInstant - ContinuousClock.now)
                    let cancelled = await waitForSessionDisconnect(id: id, duration: sleepDuration)
                    if cancelled { return false }
                    currentMinutes = nextMinutes
                }
            }
        } else {
            let code = AFPAttention.disconnect(minutes: 0, withMessage: hasMessage)
            try? await running.handler.session.sendAttention(code)
        }

        if disconnectCancelled.remove(id) != nil {
            return false
        }
        guard let stillRunning = sessionHandlers[id] else { return false }
        await stillRunning.handler.drain(replyTimeout: replyTimeout)
        sessionEnded(id, reason: await stillRunning.handler.session.closeReason())
        return true
    }

    /// Cancel an active targeted user disconnect countdown for session `sessionID` and notify
    /// the client with `0x8FFF` / `0xAFFF` (bit 12 ALWAYS clear per `ASIP 6.2.0 ShutOffTimer @ 10136cfc`).
    @discardableResult
    public func cancelDisconnect(sessionID: UInt32, message: String? = nil) async -> Bool {
        guard let running = sessionHandlers[sessionID] else { return false }
        disconnectCancelled.insert(sessionID)
        if let waiters = disconnectWaiters.removeValue(forKey: sessionID) {
            for waiter in waiters {
                waiter.resume(returning: true)
            }
        }
        let hasMessage = !(message ?? "").isEmpty
        if let message, !message.isEmpty {
            shared.serverMessage = message
        }
        let code = AFPAttention.cancelShutdown(withMessage: hasMessage)
        try? await running.handler.session.sendAttention(code)
        return true
    }

    private func waitForSessionDisconnect(id: UInt32, duration: Duration) async -> Bool {
        guard duration > .zero else { return disconnectCancelled.contains(id) }
        if disconnectCancelled.contains(id) { return true }
        let sleeper = Task { [weak self] in
            try? await Task.sleep(for: duration)
            await self?.finishSessionDisconnectWait(id: id)
        }
        let cancelled = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            if disconnectCancelled.contains(id) {
                cont.resume(returning: true)
            } else {
                disconnectWaiters[id, default: []].append(cont)
            }
        }
        sleeper.cancel()
        return cancelled
    }

    private func finishSessionDisconnectWait(id: UInt32) {
        if let waiters = disconnectWaiters.removeValue(forKey: id) {
            let cancelled = disconnectCancelled.contains(id)
            for waiter in waiters {
                waiter.resume(returning: cancelled)
            }
        }
    }

    /// Send an attention code to every currently logged-in session (ignoring pre-login sessions).
    private func sendAttentionToLoggedIn(_ code: UInt16) async -> Int {
        var loggedInASP: [ASPSessionTarget] = []
        var loggedInDSI = Set<UInt8>()
        for running in sessionHandlers.values {
            let snap = await running.handler.snapshot()
            guard snap.isLoggedIn else { continue }
            if let listener = running.listener {
                loggedInASP.append((listener, snap.aspSessionID))
            } else {
                loggedInDSI.insert(snap.aspSessionID)
            }
        }
        return await sendAttentionToSessions(code, asp: loggedInASP, dsiIDs: loggedInDSI)
    }

    /// Session IDs are unique only within one listener.
    private typealias ASPSessionTarget = (listener: ASPServer, sessionID: UInt8)

    private func sendAttentionToAll(_ code: UInt16) async -> Int {
        var targets: [ASPSessionTarget] = []
        var dsiIDs = Set<UInt8>()
        for listener in aspListeners {
            targets += await listener.sessionIDs.map { (listener, $0) }
        }
        #if !os(WASI)
        if let dsiTransport {
            dsiIDs = Set(await dsiTransport.sessionIDs)
        }
        #endif
        return await sendAttentionToSessions(code, asp: targets, dsiIDs: dsiIDs)
    }

    private func sendAttentionToSessions(_ code: UInt16, asp: [ASPSessionTarget], dsiIDs: Set<UInt8>) async -> Int {
        var acknowledged = 0
        if !asp.isEmpty {
            acknowledged += await withTaskGroup(of: Bool.self) { group in
                for (listener, id) in asp { group.addTask { await listener.sendAttention(sessionID: id, code: code) } }
                var count = 0
                for await ok in group where ok { count += 1 }
                return count
            }
        }
        #if !os(WASI)
        if let dsiTransport, !dsiIDs.isEmpty {
            acknowledged += await withTaskGroup(of: Bool.self) { group in
                for id in dsiIDs { group.addTask { await dsiTransport.sendAttention(sessionID: id, code: code) } }
                var count = 0
                for await ok in group where ok { count += 1 }
                return count
            }
        }
        #endif
        return acknowledged
    }

    /// Start the AFP server on all configured transports (AppleTalk/ASP, TCP/DSI, or both).
    ///
    /// Returns when the server has stopped. Throws when a transport cannot start; nothing is left
    /// open then, and ``waitUntilListening()`` returns `false`.
    public func start() async throws {
        guard !isRunning, !stopping else { return }
        isRunning = true
        startFailed = false
        do {
            try await run()
        } catch {
            isRunning = false
            transportsStarted = false
            startFailed = true
            await closeStateStores()
            resumeReadyWaiters()
            throw error
        }
    }

    private func resumeReadyWaiters() {
        for waiter in readyWaiters { waiter.resume() }
        readyWaiters.removeAll()
    }

    private func run() async throws {
        logger.info("AFP Server '\(config.serverName)' starting...")

        // Before anyone can connect: a client must not see an ID that loading would replace.
        if let directory = config.volumeStateDirectory {
            for entry in shared.allVolumes() { await entry.volume.openStateStore(in: directory) }
            if stopping || stopped {
                await closeStateStores()
                isRunning = false
                return
            }
        }

        // Start TCP/DSI listener first so ephemeral port 0 resolves before building FPGetSrvrInfo
        let tcpPort = try await startTCPListener()
        if stopping || stopped { return await endInterruptedStart() }
        prepareSharedState(tcpPort: tcpPort)

        do {
            if let aspTransport {
                await prepare(aspTransport, tcpPort: tcpPort)
                if stopping || stopped { return await endInterruptedStart() }
                try await aspTransport.startListening()
            }
            try await startNetworkService()
        } catch {
            await stopTCPListener()
            throw error
        }
        if stopping || stopped {
            await aspTransport?.stopListening()
            return await endInterruptedStart()
        }

        #if !os(WASI)
        await dsiTransport?.setServerInfo { [shared] in shared.serverInfo(on: .tcp, isP2P: false) ?? Data() }
        if let tcpPort, tcpPort > 0 {
            startBonjour(port: tcpPort)
            await startSLPAgent(port: tcpPort)
        }
        #endif

        transportsStarted = true
        acceptsListeners = true
        resumeReadyWaiters()
        logger.info("AFP Server '\(config.serverName)' ready - listening for connections")
        await acceptSessionsUntilStopped()
    }

    /// Listens for TCP connections, if the server has TCP, and returns the port that it got.
    private func startTCPListener() async throws -> UInt16? {
        #if !os(WASI)
        guard let dsiTransport else { return nil }
        try await dsiTransport.startListening()
        return await dsiTransport.boundPort
        #else
        return nil
        #endif
    }

    private func stopTCPListener() async {
        #if !os(WASI)
        await dsiTransport?.stopListening()
        #endif
    }

    /// Ends ``run()`` after `stop()` was called while the server was still starting.
    private func endInterruptedStart() async {
        await stopTCPListener()
        isRunning = false
    }

    /// Gives the sessions what they need from the server: its status reply for TCP, and a way to end an old session.
    private func prepareSharedState(tcpPort: UInt16?) {
        // Built for each request, because it has this computer's addresses, and these can change while the server runs.
        shared.setServerInfo(on: .tcp) { [weak self] _ in
            self?.buildServerInfo(
                forTCP: true,
                tcpPort: tcpPort,
                origin: .localLAN,
                transportKind: .tcp
            ) ?? Data()
        }
        shared.setDisconnectSessionHandler { [weak self] oldSessionID in
            await self?.disconnectSession(id: oldSessionID, grace: .zero, replyTimeout: .seconds(2))
        }
    }

    /// Serves every network in `networks`, and those that appear later.
    private func startNetworkService() async throws {
        guard let networks else { return }
        acceptsListeners = true
        let service = AppleTalkNetworkService(on: networks) { [weak self] network in
            guard let self else { throw CancellationError() }
            return try await self.serve(on: network)
        } stop: { [weak self] in
            await self?.removeListener($0.id)
        }
        networkService = service
        do {
            try await service.start()
        } catch where !stopping && !stopped {
            acceptsListeners = false
            networkService = nil
            throw error
        } catch {}
    }

    #if !os(WASI)
    /// Announces the server with Bonjour, or through Avahi on Linux.
    private func startBonjour(port: UInt16) {
        guard config.enableTCP && config.enableBonjour, !stopping, !stopped else { return }
        #if os(macOS)
        let advertiser = DSIBonjourAdvertiser()
        bonjourAdvertiser = advertiser
        #elseif os(Linux)
        let advertiser = LinuxAvahiAdvertiser()
        avahiAdvertiser = advertiser
        #endif
        advertiser.start(
            name: config.serverName,
            port: port,
            timeMachineVolumes: currentTimeMachineTargets(),
            macAddress: advertisedMACAddress
        )
    }

    /// Start SLPv1 (RFC 2165, 224.0.1.22:427) + SLPv2 (RFC 2608, 239.255.255.253:427) Service Agent
    /// alongside Bonjour so Mac OS 8.5–9 Network Browser & Mac OS X 10.0–10.1 discover this DSI server.
    ///
    /// Uses `startGracefully()` so an unprivileged or busy UDP port 427 never aborts TCP/DSI serving.
    private func startSLPAgent(port: UInt16) async {
        guard config.enableTCP && config.enableSLP, !stopping, !stopped else { return }
        // Without fixed addresses, the agent uses those that this computer has when it is asked.
        let agent = SLPServiceAgent(port: config.slpPort, localAddresses: config.advertisedTCPAddresses)
        let name = config.serverName
        // Registers `service:afpovertcp://` plus legacy `afp://` alias for Mac OS 8.5–9 / Netatalk UAs.
        await agent.registerOnEveryAddress { .afpOverTCP(name: name, host: $0, port: port) }
        // Don't start the agent when the server was stopped while it registered.
        guard !stopping, !stopped, await agent.startGracefully() else { return }
        if stopping || stopped {
            // Shutdown raced with `startGracefully()`; stop immediately so the socket is not leaked.
            await agent.stop()
        } else {
            slpAgent = agent
        }
    }
    #endif

    /// Serves the sessions of every listener, and returns when the server has stopped.
    private func acceptSessionsUntilStopped() async {
        var streams: [(sessions: AsyncStream<any AFPServerSession>, listener: ASPServer?)] = []
        if let aspTransport {
            streams.append((aspTransport.incomingSessions, aspTransport))
        }
        #if !os(WASI)
        if let dsiTransport {
            streams.append((dsiTransport.incomingSessions, nil))
        }
        #endif

        await withTaskGroup(of: Void.self) { group in
            for stream in streams {
                group.addTask {
                    for await session in stream.sessions {
                        await self.acceptSession(session, on: stream.listener)
                    }
                }
            }
        }

        // Without a stream of its own the server runs on added listeners until it is stopped. Otherwise the
        // listeners end before `stop()` has saved the volumes' state. A program that exits when this method
        // returns must not cut that short.
        if streams.isEmpty || stopping, !stopped {
            await withCheckedContinuation { endWaiters.append($0) }
        }
    }

    /// Gives a listener its status replies and registers the server's name on it.
    private func prepare(_ listener: ASPServer, tcpPort: UInt16?) async {
        // Which login methods are offered can depend on the kind of network.
        let kind = listener.transportKind
        let build: @Sendable (_ isP2P: Bool) -> Data = { [weak self] isP2P in
            self?.buildServerInfo(
                forTCP: false, tcpPort: tcpPort, origin: isP2P ? .p2pTrusted(peerID: "", displayName: "") : .localLAN,
                transportKind: kind
            ) ?? Data()
        }
        shared.setServerInfo(on: kind, build)
        // Advertise "No User Authent" (Guest) in ASPGetStatus/FPGetSrvrInfo to verified
        // P2P peer networks even when LAN allowGuest == false, while continuing to omit
        // Guest for local LAN requesters. Built for each request: this computer's addresses can change.
        let originResolver = config.sessionOriginResolver
        if let originResolver {
            await listener.setPeerChecks(origin: originResolver, arrivedOverLink: config.peerLinkVerifier)
        }
        await listener.setServerInfoProvider { requester in
            build(originResolver?(requester).isVerifiedP2PPeer ?? false)
        }
        await listener.registerNBP(object: config.serverName, type: "AFPServer", zone: "*")
    }

    /// Serves the volumes on one more AppleTalk socket, next to the transports in ``config``, for example
    /// on the links to peers. Clients there find the server by NBP as an `AFPServer` (*Inside AppleTalk,
    /// 2nd Ed.*, Ch. 7 & Ch. 13 p. 13-9).
    ///
    /// The server must be listening. It closes `socket` when it stops, when the listener is removed, or
    /// when this method throws.
    /// - Returns: The ID for ``removeListener(_:)``. The listener also goes when its socket is closed.
    public func addListener(on socket: any AppleTalkServerSocket) async throws -> UUID {
        let address = socket.boundAddress
        let listener: ASPServer
        do {
            listener = try await ASPServer(
                name: config.serverName, interface: "", localNode: address.node, network: address.network,
                timing: config.sessionTiming, ioFactory: { socket }
            )
        } catch {
            await socket.close()
            throw error
        }
        await prepare(listener, tcpPort: await boundListenerPort())
        guard acceptsListeners, !stopping, !stopped else {
            await listener.stopListening()
            throw CancellationError()
        }
        let id = UUID()
        addedListeners[id] = listener
        do {
            try await listener.startListening()
        } catch {
            await removeListener(id)
            throw error
        }
        Task {
            for await session in listener.incomingSessions { await self.acceptSession(session, on: listener) }
            await self.removeListener(id)
        }
        return id
    }

    /// The AppleTalk networks that the server is on.
    public func servedNetworks() async -> [AppleTalkServedNetwork] {
        await networkService?.places.map { AppleTalkServedNetwork($0, address: $0.server?.socket.boundAddress) } ?? []
    }

    /// Serves one of ``networks``, on socket 250 if that is free there.
    private func serve(on network: AppleTalkNetwork) async throws -> NetworkListener {
        let socket: any AppleTalkServerSocket
        do {
            socket = try await network.bindSocket(ASPServer.defaultSocket)
        } catch AppleTalkNodeError.socketInUse {
            socket = try await network.bindSocket(nil)
        }
        return NetworkListener(id: try await addListener(on: socket), socket: socket)
    }

    /// Ends the listener's sessions, each after the reply it still owes (``AFPSessionHandler/drain(replyTimeout:)``,
    /// *Inside AppleTalk, 2nd Ed.*, Ch. 11 p. 11-36), and closes its socket. Other listeners carry on.
    public func removeListener(_ id: UUID) async {
        guard let listener = addedListeners.removeValue(forKey: id) else { return }
        await listener.stopAcceptingSessions()
        await endSessions(replyTimeout: .seconds(1)) { $0.listener === listener }
        await listener.stopListening()
    }

    private func boundListenerPort() async -> UInt16? {
        #if os(WASI)
        nil
        #else
        await boundTCPPort
        #endif
    }

    /// Expose the pre-built DSI `FPGetSrvrInfo` payload for external TCP/DSI transports
    /// (such as the browser virtual TCP/IP listener on `10.0.2.1:548`) and accept sessions from them.
    public func dsiServerInfo(tcpPort: UInt16? = nil) -> Data {
        buildServerInfo(forTCP: true, tcpPort: tcpPort ?? config.tcpPort, origin: .localLAN)
    }

    /// Accept an inbound `AFPServerSession` from an external transport (e.g. a virtual TCP/DSI listener).
    public func acceptExternalSession(_ session: any AFPServerSession) async {
        await acceptSession(session, on: nil)
    }

    /// - Parameter listener: The AppleTalk listener that the session came in on. Nil for DSI.
    private func acceptSession(_ session: any AFPServerSession, on listener: ASPServer?) async {
        nextSessionID = nextSessionID == UInt32.max ? 1 : nextSessionID + 1
        let id = nextSessionID
        let handler = AFPSessionHandler(
            session: session, id: id, config: config, shared: shared
        )
        let opened = await handler.snapshot()
        let task = Task {
            await handler.run()
            await handler.waitForDrain()
            let reason = await session.closeReason()
            self.sessionEnded(id, reason: reason)
        }
        sessionHandlers[id] = Running(handler: handler, task: task, listener: listener)
        observer?(.opened(opened))
    }

    /// Immediately terminate all active AFP sessions belonging to a revoked/blocked P2P peer.
    public func disconnectPeer(peerID: String) async {
        var matching: [Running] = []
        for entry in sessionHandlers.values {
            let snap = await entry.handler.snapshot()
            if snap.peerID == peerID {
                matching.append(entry)
            }
        }
        for entry in matching {
            await entry.handler.drain(replyTimeout: .seconds(1))
        }
    }

    /// Stop the server. With a grace period, runs the authentic AppleShare IP 6.2.0
    /// `ServerControlTimer` countdown cadence (`10137064`): hourly (`> 60m`) → every 10m
    /// (`60..10m`) → `5m` (blocks new logins with `-5027 kFPServerGoingDown`) → `2m` → `1m` →
    /// `0m` (final attention → drain → `CloseSess`). May be cancelled during the grace countdown
    /// via `cancelShutdown(message:)`, which sends `0x8FFF`/`0xAFFF` and returns cleanly without
    /// stopping the server.
    ///
    /// Then every session is ended in the order ASP needs (`AFPSessionHandler.drain`; Inside
    /// AppleTalk 11-36): new commands are answered `ServerGoingDown`; the command in progress
    /// finishes and sends its reply; open forks close in order; only then `CloseSess`.
    /// A second `stop()` call during the grace period cuts the countdown short at once; every
    /// call returns once the server has stopped (or shutdown was cancelled).
    public func stop(grace: Duration = .zero, message: String? = nil, replyTimeout: Duration = .seconds(10)) async {
        if stopped { return }
        if stopping {
            graceCut = true
            graceWaiter?.resume()
            graceWaiter = nil
            await withCheckedContinuation { stopWaiters.append($0) }
            return
        }
        stopping = true
        shutdownCancelled = false
        graceCut = false

        if isRunning {
            if let message, !message.isEmpty { shared.serverMessage = message }
            if grace > .zero {
                await countDown(grace, withMessage: !(message ?? "").isEmpty)
                // If cancelShutdown() aborted this countdown, leave the server running cleanly.
                if shutdownCancelled {
                    shutdownCancelled = false
                    for waiter in stopWaiters { waiter.resume() }
                    stopWaiters.removeAll()
                    return
                }
            }
            // Without a grace period no attention is sent: it could only
            // race the replies the sessions still owe (a workstation that
            // took "shutting down now" as the end of the session would drop
            // them). CloseSess follows those replies instead.
        }
        shared.isGoingDown = true
        await stopAnnouncing()
        await closeEverything(replyTimeout: replyTimeout)

        isRunning = false
        stopped = true
        resumeReadyWaiters()
        for waiter in stopWaiters + endWaiters { waiter.resume() }
        stopWaiters.removeAll()
        endWaiters.removeAll()
        logger.info("AFPServer stopped")
    }

    /// Warns the users until the grace period is over, cut short or cancelled.
    private func countDown(_ grace: Duration, withMessage hasMessage: Bool) async {
        inGraceCountdown = true
        defer { inGraceCountdown = false }
        let deadline = ContinuousClock.now + grace
        var minutes = AFPAttention.shutdownMinutes(for: grace)

        if minutes == 0 {
            // Sub-30s grace (rounds to 0m): block new logins immediately and send 0m warning
            shared.isGoingDown = true
            announceShutdown(in: 0, withMessage: hasMessage)
            await waitForGraceStep(grace)
            return
        }
        while !shutdownCancelled && !graceCut && !stopped {
            // ASIP 6.2.0 @ 10137064: block new logins once <= 5 minutes remain
            if minutes <= AFPAttention.loginBlockThresholdMinutes {
                shared.isGoingDown = true
            }
            announceShutdown(in: minutes, withMessage: hasMessage)

            guard let nextMinutes = AFPAttention.nextShutdownStep(from: minutes) else {
                // Final 0m step reached: brief drain pause (ASIP 3 * 15 ticks) before closing
                if !graceCut && !shutdownCancelled {
                    await waitForGraceStep(.milliseconds(50))
                }
                return
            }
            let nextStep = deadline - .seconds(Int64(nextMinutes) * 60)
            await waitForGraceStep(max(.zero, nextStep - ContinuousClock.now))
            minutes = nextMinutes
        }
    }

    /// Tells every client how long the server still runs, without waiting for their answers.
    private func announceShutdown(in minutes: UInt16, withMessage hasMessage: Bool) {
        let code = AFPAttention.shutdown(minutes: minutes, withMessage: hasMessage)
        Task { await self.sendAttentionToAll(code) }
    }

    /// Takes the server out of Bonjour and SLP.
    private func stopAnnouncing() async {
        #if os(macOS)
        bonjourAdvertiser?.stop()
        bonjourAdvertiser = nil
        #elseif os(Linux)
        if let advertiser = avahiAdvertiser {
            avahiAdvertiser = nil
            await advertiser.stop()
        }
        #endif

        #if !os(WASI)
        if let agent = slpAgent {
            slpAgent = nil
            await agent.stop()
        }
        #endif
    }

    /// Ends the sessions, closes the listeners, and saves the volumes' state.
    private func closeEverything(replyTimeout: Duration) async {
        for listener in aspListeners { await listener.stopAcceptingSessions() }
        #if !os(WASI)
        await dsiTransport?.stopAcceptingSessions()
        #endif

        await endSessions(replyTimeout: replyTimeout) { _ in true }
        // Sessions that opened while the stop began.
        for listener in aspListeners {
            await listener.closeAllSessions(reason: .serverStopped)
            await listener.stopListening()
        }
        addedListeners.removeAll()
        await networkService?.stop()
        networkService = nil
        #if !os(WASI)
        await dsiTransport?.closeAllSessions(reason: .serverStopped)
        await dsiTransport?.stopListening()
        for entry in shared.allVolumes() {
            if let proxy = entry.volume as? RemoteAFPProxyVolume {
                await proxy.disconnect()
            }
        }
        #endif
        await closeStateStores()
    }

    /// Has every volume save its state, for at most ten seconds each way out: a volume stuck in a
    /// host file system call (a dead network mount) must not keep the server from stopping.
    private func closeStateStores() async {
        guard config.volumeStateDirectory != nil else { return }
        let volumes = shared.allVolumes().map(\.volume)
        let gate = OnceGate()
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            let limit = Task {
                try? await Task.sleep(for: .seconds(10))
                if gate.claim() { done.resume() }
            }
            Task {
                for volume in volumes { await volume.closeStateStore() }
                limit.cancel()
                if gate.claim() { done.resume() }
            }
        }
    }

    private func waitForGraceStep(_ duration: Duration) async {
        guard duration > .zero, !stopped, !graceCut, !shutdownCancelled else { return }
        let sleeper = Task { [weak self] in
            try? await Task.sleep(for: duration)
            await self?.endGrace()
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            if stopped || graceCut || shutdownCancelled {
                continuation.resume()
            } else {
                graceWaiter = continuation
            }
        }
        sleeper.cancel()
    }

    private func endGrace() {
        graceWaiter?.resume()
        graceWaiter = nil
    }

    /// Ends the chosen sessions, each after the reply it still owes (``AFPSessionHandler/drain(replyTimeout:)``,
    /// *Inside AppleTalk, 2nd Ed.*, Ch. 11 p. 11-36). When this returns they are gone from ``sessions()``, even if a
    /// command that the volume never answered is still pending inside one: its own run loop ends later.
    private func endSessions(replyTimeout: Duration, where isChosen: (Running) -> Bool) async {
        let ending = sessionHandlers.filter { isChosen($0.value) }.sorted { $0.key < $1.key }
        await withTaskGroup(of: Void.self) { group in
            for (_, session) in ending {
                group.addTask { await session.handler.drain(replyTimeout: replyTimeout) }
            }
        }
        for (id, session) in ending {
            sessionEnded(id, reason: await session.handler.session.closeReason())
        }
    }

    /// Reported once per session (``endSessions(replyTimeout:where:)`` reports a drained session itself;
    /// its run loop ending later reports nothing).
    private func sessionEnded(_ id: UInt32, reason: AFPServerSessionEndReason) {
        guard sessionHandlers.removeValue(forKey: id) != nil else { return }
        logger.debug("Session \(id) removed (\(reason))")
        observer?(.closed(id: id, reason: reason))
    }

    // MARK: - Server Info Building

    /// The `FPGetSrvrInfo` Flags word:
    /// - Sets `supportsChangePassword` (`0x0002`) iff backed by a mutable `userStore` or `passwordChangeHandler`.
    /// - Sets `supportsServerSignature | supportsTCP` (`0x0030`) iff `config.enableTCP` is enabled;
    ///   when `enableTCP == false` (`includeTCPMeta == false`), explicitly clears both bits so the
    ///   server never advertises `supportsServerSignature` without writing the 16-byte signature
    ///   (verified against `ASIP 6.2.0 SetupGetStatus @ 1006ff9c`).
    nonisolated var advertisedFlags: UInt16 {
        var flags = config.serverFlags
        if config.supportsPasswordChange {
            flags |= AFPServerFlags.supportsChangePassword
        } else {
            flags &= ~AFPServerFlags.supportsChangePassword
        }
        if config.enableTCP {
            flags |= AFPServerFlags.supportsServerSignature | AFPServerFlags.supportsTCP
        } else {
            flags &= ~(AFPServerFlags.supportsServerSignature | AFPServerFlags.supportsTCP)
        }
        return flags
    }

    /// Clean-room 256-byte Classic Mac `ICN#` volume icon (128-byte 32×32 1-bit icon bitmap
    /// followed by 128-byte 32×32 1-bit mask) advertised in `FPGetSrvrInfo` (*Inside AppleTalk,
    /// 2nd Ed.* Ch. 13 p. 13-97).
    ///
    /// **Why this MUST be present and non-zero (`volumeIconOffset >= 0x2a`):**
    /// Verified by decompiling `AppleShare Client 3.7.4` (Mac OS 8.1) and `3.8.8` (Mac OS 8.6/9):
    /// - `PACK -4096` (`0x00000db8`): reads `volumeIconOffset` at offset `6` of `FPGetSrvrInfo`.
    ///   If `0`, stores `NULL` (`0x00000000`) in `(0x24, A4)`.
    /// - `PACK -4096` (`0x000039c0`): loads `A2 = *(A4 + 0x24)` before calling `FSMT 1801`
    ///   selector `0x17` (`0x0388`, `MountVolume`).
    /// - `FSMT 1801` (`3.7.4 @ 0x00000516..0x0000054c`; `3.8.8 @ 0x00000600..0x0000062a` & `0x000006a6`):
    ///   after `FPOpenVol(0x01FF)` succeeds, when negotiated AFP version >= 4 (`"AFP2.2"`),
    ///   Apple's 68k code has a register typo `lea (-0x2a, A2), A1` (intended `A6`, stack frame)
    ///   followed immediately by `move.w #0x1100, (A1)+` to build `FPGetVolParms(0x0600)`.
    ///   When `volumeIconOffset == 0`, `A2 == 0x00000000`, so `A1 == 0xFFFFFFD6`, causing an
    ///   immediate **68040 Bus Error (Error Type 1)** in Chooser!
    /// - Authentic Apple servers (`ASIP 6.2.0` `SetupGetStatus__9AFPServerFP6FPName @ 1006ff9c`)
    ///   always write a 256-byte `ICN#` immediately after the UAM list (`volumeIconOffset >= 0x2a`),
    ///   so `(-0x2a, A2)` lands safely inside the already-parsed `FPGetSrvrInfo` RAM buffer.
    static let defaultVolumeIcon: Data = {
        // Original 32×32 1-bit networked server volume icon (128B bitmap + 128B mask):
        // rounded desktop server enclosure with front bay slot, status LED, and network bus stem.
        let iconRows: [UInt32] = [
            0x0000_0000, 0x0000_0000, 0x0000_0000, 0x0000_0000,
            0x0FFF_FFF0, 0x1000_0008, 0x2000_0004, 0x2000_0004,
            0x2000_0004, 0x2000_0004, 0x2000_0004, 0x2000_0004,
            0x2000_0004, 0x2000_0004, 0x2000_0004, 0x2000_0004,
            0x27FF_FFE4, 0x2400_0024, 0x247F_FE24, 0x2400_0024,
            0x27FF_FFE4, 0x2000_0004, 0x2000_0304, 0x2000_0304,
            0x1FFF_FFF8, 0x0001_8000, 0x0001_8000, 0x0007_E000,
            0xFFFF_FFFF, 0xFFFF_FFFF, 0x0007_E000, 0x0000_0000,
        ]
        let maskRows: [UInt32] = [
            0x0000_0000, 0x0000_0000, 0x0000_0000, 0x0000_0000,
            0x0FFF_FFF0, 0x1FFF_FFF8, 0x3FFF_FFFC, 0x3FFF_FFFC,
            0x3FFF_FFFC, 0x3FFF_FFFC, 0x3FFF_FFFC, 0x3FFF_FFFC,
            0x3FFF_FFFC, 0x3FFF_FFFC, 0x3FFF_FFFC, 0x3FFF_FFFC,
            0x3FFF_FFFC, 0x3FFF_FFFC, 0x3FFF_FFFC, 0x3FFF_FFFC,
            0x3FFF_FFFC, 0x3FFF_FFFC, 0x3FFF_FFFC, 0x3FFF_FFFC,
            0x1FFF_FFF8, 0x0001_8000, 0x0001_8000, 0x0007_E000,
            0xFFFF_FFFF, 0xFFFF_FFFF, 0x0007_E000, 0x0000_0000,
        ]
        var bytes = Data(capacity: 256)
        for row in iconRows { bytes.append(contentsOf: row.bigEndianBytes) }
        for row in maskRows { bytes.append(contentsOf: row.bigEndianBytes) }
        return bytes
    }()

    /// Minimum safe `volumeIconOffset` in `FPGetSrvrInfo` (`0x2a` = 42 bytes) so AppleShare
    /// 3.7.4/3.8.8 `FSMT 1801`'s `lea (-0x2a, A2), A1` register typo always stays inside the
    /// client's writable `FPGetSrvrInfo` buffer rather than underflowing before offset 0.
    static let minimumSafeVolumeIconOffset: Int = 0x2A

    /// Build the `FPGetSrvrInfo` payload for `ASPGetStatus` / `DSIGetStatus`.
    ///
    /// Wire layout matches *Inside AppleTalk, 2nd Ed.* Ch. 13 pp. 13-95–13-97, *AFP Version 2.1*
    /// p. 7, *AFP 2.2*, *Apple Filing Protocol Reference* (AFP 3.0–3.2 `FPGetSrvrInfo`), and
    /// `ASIP 6.2.0` (`SetupGetStatus__9AFPServerFP6FPName @ 1006ff9c`):
    /// - Fixed 10-byte header (`machineTypeOffset`, `versionsOffset`, `uamOffset`,
    ///   `volumeIconOffset`, `flags`) + Pascal `serverName` + even pad + positional optional
    ///   offset slots:
    ///   - AFP 2.2 TCP (`forTCP == false` with `enableTCP`, or AFP 2.x-only TCP): 2 slots
    ///     (`signatureOffset`, `networkAddressesOffset`).
    ///   - AFP 3.0+ TCP (`forTCP == true` with AFP 3.x versions): 4 slots (`signatureOffset`,
    ///     `networkAddressesOffset`, `directoryNamesOffset = 0`, `utf8ServerNameOffset`) and
    ///     `AFPServerFlags.supportsUTF8ServerName` (`0x0200`) set in `flags`.
    /// - **Per-transport version gating (Apple AFP 3.x spec):**
    ///   - Over **DSI/TCP** (`forTCP == true`): advertises `"AFP3.2"`, `"AFP3.1"`, `"AFPX03"`
    ///     alongside `"AFP2.2"`, `"AFPVersion 2.1"`, `"AFPVersion 2.0"`, `"AFPVersion 1.1"`
    ///     when using default `config.supportedVersions` (or preserves caller's custom list verbatim).
    ///   - Over **ASP/AppleTalk** (`forTCP == false`): strictly filters out AFP 3.x strings so
    ///     Classic AppleTalk Macs never see `AFPX03`/`AFP3.1`/`AFP3.2`, while still including
    ///     `"AFP2.2"` when `config.enableTCP` is enabled for AppleTalk-to-TCP auto-upgrade.
    /// - Variable sections in authentic ASIP 6.2.0 order:
    ///   `machineType` → `afpVersions` → `uams` → `volumeIcon` (256B `ICN#`, always non-zero
    ///   and `>= 0x2a`) → `serverSignature` (16B, TCP) → `networkAddresses` (tags `0x01`/`0x02`, TCP)
    ///   → `utf8ServerName` (`UInt16 BE len + UTF-8`, AFP 3.x TCP only).
    /// - Parameter origin: Session origin used to select advertised UAMs via
    ///   ``AFPServerConfig/advertisedUAMs(for:)`` (verified P2P peers always see `"No User Authent"`
    ///   even when local LAN `allowGuest == false`). They never see the TCP address, and are told the
    ///   same as by a server without TCP.
    nonisolated func buildServerInfo(
        forTCP: Bool,
        tcpPort: UInt16?,
        origin: AFPSessionOrigin = .localLAN,
        transportKind: AFPTransportKind? = nil
    ) -> Data {
        // The TCP address belongs to this computer's own network. A peer cannot reach it, or reaches
        // another computer that has the same private address on the peer's network.
        let includeTCPMeta = config.enableTCP && !origin.isVerifiedP2PPeer
        let versions = statusVersions(forTCP: forTCP, includeTCPMeta: includeTCPMeta)
        // Netatalk #3280; verified P2P peers always see "No User Authent" even when local LAN
        // allowGuest == false.
        let uams = config.advertisedUAMs(for: origin, transport: transportKind ?? (forTCP ? .tcp : .etherTalk))

        let serverName = Self.pascalString(config.macEncoding.encodeTruncated(config.serverName, maxBytes: 31))
        let machineType = Self.pascalString(config.macEncoding.encodeTruncated(config.machineType, maxBytes: 31))
        let versionList = Self.pascalStrings(versions)
        let uamList = Self.pascalStrings(uams)

        // AFP 3.0+ UTF-8 server name is advertised exclusively on DSI/TCP when AFP 3.x versions are listed.
        let includeUTF8ServerName = includeTCPMeta && forTCP
            && versions.contains(where: { AFPServerProtocolVersion(wireString: $0)?.isAFP3 == true })
        let headerSize = 10
        let nameEnd = headerSize + serverName.count
        let padBytes = (includeTCPMeta && nameEnd % 2 != 0) ? 1 : 0
        // Positional optional offset slots after serverName + evenPad (AFP 2.2 = 2 slots, AFP 3.0+ UTF8ServerName = 4 slots):
        //   slot 0: signatureOffset
        //   slot 1: networkAddressesOffset
        //   slot 2: directoryNamesOffset (0 when supportsOpenDirectory is unset)
        //   slot 3: utf8ServerNameOffset
        let optionalOffsetsSize: Int = includeUTF8ServerName ? 8 : (includeTCPMeta ? 4 : 0)

        let machineTypeOffset = UInt16(nameEnd + padBytes + optionalOffsetsSize)
        let versionsOffset = machineTypeOffset + UInt16(machineType.count)
        let uamOffset = versionsOffset + UInt16(versionList.count)
        // Always include the 256-byte ICN# volume icon immediately after the UAM list
        // (matching ASIP 6.2.0 SetupGetStatus @ 1006ff9c) and guarantee offset >= 0x2a so
        // AppleShare 3.7.4/3.8.8 FSMT 1801's `lea (-0x2a, A2), A1` bug never underflows or
        // dereferences NULL (0xFFFFFFD6).
        let uamEnd = Int(uamOffset) + uamList.count
        let iconPadBytes = max(0, Self.minimumSafeVolumeIconOffset - uamEnd)
        let volumeIconOffset = UInt16(uamEnd + iconPadBytes)

        // Fixed header (10 bytes)
        var data = Data()
        data.append(contentsOf: machineTypeOffset.bigEndianBytes)
        data.append(contentsOf: versionsOffset.bigEndianBytes)
        data.append(contentsOf: uamOffset.bigEndianBytes)
        data.append(contentsOf: volumeIconOffset.bigEndianBytes)
        data.append(contentsOf: statusFlags(tcp: includeTCPMeta, utf8ServerName: includeUTF8ServerName).bigEndianBytes)
        data.append(serverName)

        // Variable sections (exact ASIP 6.2.0 order: machineType -> versions -> uams -> icon -> sig -> netAddrs -> utf8Name)
        let sections = machineType + versionList + uamList + Data(count: iconPadBytes) + Self.defaultVolumeIcon
        guard includeTCPMeta else { return data + sections }

        let signatureOffset = volumeIconOffset + UInt16(Self.defaultVolumeIcon.count)
        let networkAddressesOffset = signatureOffset + 16
        let addresses = networkAddressBlock(
            forTCP: forTCP, port: tcpPort ?? config.tcpPort, offset: Int(networkAddressesOffset)
        )
        data.append(Data(count: padBytes))
        data.append(contentsOf: signatureOffset.bigEndianBytes)
        data.append(contentsOf: networkAddressesOffset.bigEndianBytes)
        if includeUTF8ServerName {
            data.append(contentsOf: UInt16(0).bigEndianBytes) // directoryNamesOffset (unused)
            data.append(contentsOf: (networkAddressesOffset + UInt16(addresses.count)).bigEndianBytes)
        }
        data.append(sections)
        data.append(serverSignature)
        data.append(addresses)
        if includeUTF8ServerName {
            // UInt16 BE byte length + UTF-8 bytes (no encoding hint).
            let utf8Name = Array(config.serverName.utf8.prefix(Int(UInt16.max)))
            data.append(contentsOf: UInt16(utf8Name.count).bigEndianBytes)
            data.append(contentsOf: utf8Name)
        }
        return data
    }

    /// The AFP versions in a status reply, which depend on the transport.
    ///
    /// - DSI/TCP: with the default `supportedVersions`, AFP3.2 / AFP3.1 / AFPX03 / AFP2.2 come first. A
    ///   custom list (such as AFP 3.x-only, or AFP 2.2-only for NetBoot) is used as it is.
    /// - ASP/AppleTalk: no AFP 3.x (the Apple AFP spec forbids it over ASP), and "AFP2.2" when TCP is enabled.
    private nonisolated func statusVersions(forTCP: Bool, includeTCPMeta: Bool) -> [String] {
        if forTCP {
            guard config.supportedVersions == AFPServerConfig.Defaults.supportedVersions else {
                return config.supportedVersions
            }
            return ["AFP3.2", "AFP3.1", "AFPX03", "AFP2.2"] + config.supportedVersions
        }
        var versions = config.supportedVersions.filter {
            !(AFPServerProtocolVersion(wireString: $0)?.isAFP3 ?? false)
        }
        if versions.isEmpty {
            versions = AFPServerConfig.Defaults.supportedVersions
        }
        if includeTCPMeta && !versions.contains("AFP2.2") {
            versions.insert("AFP2.2", at: 0)
        }
        return versions
    }

    /// The server's flags, without those for parts that the reply leaves out.
    private nonisolated func statusFlags(tcp: Bool, utf8ServerName: Bool) -> UInt16 {
        var flags = advertisedFlags
        if !tcp {
            flags &= ~(AFPServerFlags.supportsServerSignature | AFPServerFlags.supportsTCP)
        }
        if utf8ServerName {
            flags |= AFPServerFlags.supportsUTF8ServerName
        } else {
            flags &= ~AFPServerFlags.supportsUTF8ServerName
        }
        return flags
    }

    /// The server's TCP addresses: a count, then one entry for each (AFP 2.2).
    ///
    /// - Parameter offset: Where the block starts in the reply.
    private nonisolated func networkAddressBlock(forTCP: Bool, port: UInt16, offset: Int) -> Data {
        var ipStrings = config.advertisedTCPAddresses
        #if !os(WASI)
        if ipStrings.isEmpty {
            ipStrings = DSINetworkAddressHelper.localIPv4Addresses()
        }
        #endif
        let addresses = ipStrings.compactMap { IPv4Text.octets($0.trimmingWhitespace()) }

        // AppleShare 3.7.4 ASP single-packet GetStatus framing guard (*Inside AppleTalk* Ch. 9 p. 9-4,
        // Ch. 11 p. 11-28, `docs/reverse-engineering/06-afp-appleshare.md` §5.5):
        // Keep ASP FPGetSrvrInfo <= kATPMaxPayloadSize (578 bytes) so single-packet ATP GetStatus
        // replies never fragment or truncate on AppleShare 3.7.4 while preserving the 256B ICN#.
        let usesDefaultPort = port == 548
        var maxEntries = 8
        if !forTCP {
            let remaining = max(1, kATPMaxPayloadSize - offset)
            maxEntries = min(maxEntries, max(0, (remaining - 1) / (usesDefaultPort ? 6 : 8)))
        }

        let listed = addresses.prefix(maxEntries)
        var block = Data([UInt8(listed.count)])
        for octets in listed {
            // Length of the entry, then tag 0x01: IPv4 address, or tag 0x02: IPv4 address and port.
            block.append(contentsOf: usesDefaultPort ? [0x06, 0x01] : [0x08, 0x02])
            block.append(contentsOf: octets)
            if !usesDefaultPort { block.append(contentsOf: port.bigEndianBytes) }
        }
        return block
    }

    private static func pascalString(_ bytes: Data) -> Data {
        Data([UInt8(bytes.count)]) + bytes
    }

    /// A count, then each string with its length, cut to 31 bytes.
    private static func pascalStrings(_ strings: [String]) -> Data {
        var list = Data([UInt8(strings.count)])
        for string in strings {
            list.append(pascalString((MacRomanCodec.encode(string) ?? Data()).prefix(31)))
        }
        return list
    }

    private static func makeServerSignature(name: String) -> Data {
        // Deterministic 16-byte signature derived from server name
        var sig = [UInt8](repeating: 0, count: 16)
        let prefix = Array("AFT2".utf8)
        for i in 0..<prefix.count { sig[i] = prefix[i] }
        let nameBytes = Array(name.utf8)
        for (idx, b) in nameBytes.enumerated() {
            sig[4 + (idx % 12)] ^= b &+ UInt8(truncatingIfNeeded: idx &* 31)
        }
        return Data(sig)
    }
}
