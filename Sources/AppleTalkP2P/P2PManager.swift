// P2PManager.swift
// AppleTalkP2P
//
// High-level actor orchestrating the entire AfterTalk P2P Trusted Peers lifecycle:
// - Persistent Ed25519/X25519 NodeIdentity + TrustStore
// - Optional Public Directory presence (Unlisted / Discoverable / Public) with 180s TTL & 500-entry cap
// - Sealed X25519 Trust Inbox (live + offline delivery for trust_request, trust_accepted, trust_revoked, public_hello)
// - Pairwise ECDH-encrypted signaling & automatic direct/relayed encrypted UDP hole-punching
// - Live hot-plug into `AppleTalkRouter` (`attachPort`/`detachPort`/`updatePortPolicy`)
// - Live standalone `P2PAppleTalkService` datagram I/O + `AFPServerCore` dynamic ACL & instant revocation

#if !os(WASI)
public import Foundation
import Crypto
import Logging
public import AppleTalkCore
public import AppleTalkRouter
public import AFPServer

#if canImport(Network)
import Network
#endif

private let p2pLogger = Logger(label: "com.codebutler.aftertalk.p2p.manager")
#else
public import Foundation
public import AppleTalkCore
public import AppleTalkRouter
public import AFPServer
#endif

// MARK: - Configuration & Notifications

public struct P2PNodeConfig: Equatable, Sendable {
    public var displayName: String
    public var zoneName: String
    public var note: String
    public var visibility: PeerVisibility
    public var privacyPolicy: RequestPrivacyPolicy
    public var relays: [String]
    public var turnServer: TURNServerConfig
    public var advertisedServices: [String]
    public var powDifficulty: Int
    /// Configuration for automatic safe `.softSeed` local AppleTalk LAN bridging when one or
    /// more Trusted Peers have `allowRouterBridge == true` (Issue #399).
    public var autoLANBridge: P2PAutoLANBridgeConfig

    /// Non-blocking local host name suitable for calling from any Swift cooperative context
    /// without invoking deprecated `Host.current()` Mach/DNS lookups.
    public static var defaultLocalHostName: String {
        let raw = ProcessInfo.processInfo.hostName
        if raw.lowercased().hasSuffix(".local") {
            return String(raw.dropLast(6))
        }
        return raw
    }

    public init(
        displayName: String = P2PNodeConfig.defaultLocalHostName,
        zoneName: String = "AfterTalk",
        note: String = "",
        visibility: PeerVisibility = .unlisted,
        privacyPolicy: RequestPrivacyPolicy = .directoryAndCodes,
        relays: [String] = TrysteroTopics.defaultRelays,
        turnServer: TURNServerConfig = TURNServerConfig(),
        advertisedServices: [String] = ["AppleShare"],
        powDifficulty: Int = 12,
        autoLANBridge: P2PAutoLANBridgeConfig = P2PAutoLANBridgeConfig()
    ) {
        self.displayName = displayName
        self.zoneName = zoneName
        self.note = note
        self.visibility = visibility
        self.privacyPolicy = privacyPolicy
        self.relays = relays.isEmpty ? TrysteroTopics.defaultRelays : relays
        self.turnServer = turnServer
        self.advertisedServices = advertisedServices
        self.powDifficulty = powDifficulty
        self.autoLANBridge = autoLANBridge
    }
}

public enum P2PNotificationEvent: Equatable, Sendable {
    case incomingTrustRequest(PendingTrustRequest)
    case trustAutoApproved(TrustedPeerRecord)
    case trustAccepted(TrustedPeerRecord)
    case peerConnected(peerID: String, displayName: String, relayed: Bool)
    case peerDisconnected(peerID: String, displayName: String)
    case peerRevoked(peerID: String, displayName: String)
    /// A peer this side wants to reach is on another protocol version.
    case peerIncompatible(peerID: String, displayName: String, problem: P2PVersionProblem)
    case snapshotChanged
}

public struct P2PSnapshot: Equatable, Sendable {
    public let isRunning: Bool
    public let peerID: String
    public let peerCode: String
    public let fingerprint: String
    public let virtualNetwork: UInt16
    public let visibility: PeerVisibility
    public let connectedRelayCount: Int
    public let relayStatuses: [SignalingRelayStatus]
    public let trustedPeers: [TrustedPeerRecord]
    public let incomingRequests: [PendingTrustRequest]
    public let outgoingRequests: [PendingTrustRequest]
    public let blockedPeers: [BlockedPeerRecord]
    public let directoryPeers: [DirectoryPeerCard]
    public let connectionStates: [String: PeerConnectionState]
    public let activeAliases: [String: [NetworkRangeAlias]]
    public let activeGuestPeerIDs: [String]
    /// Per-peer monotonic RX+TX frame counters keyed by peer ID (populated from browser P2P
    /// bridge `rxFrames + txFrames` on WASI and P2P port counters when available natively).
    public let peerPacketCounts: [String: UInt64]
    /// Cumulative always-on low-latency DDP priority queue telemetry across P2P links.
    public let ddpPriorityStats: P2PGameModeQueueStats
    /// Live status of the automatic safe `.softSeed` local AppleTalk LAN bridge.
    public let autoLANBridgeStatus: P2PAutoLANBridgeStatus

    public var pendingRequestCount: Int { incomingRequests.count }
    public var directoryCount: Int { directoryPeers.count }
    public var onlineTrustedCount: Int {
        trustedPeers.filter { connectionStates[$0.peerID]?.isConnected == true }.count
    }
    /// Total currently connected peers, counting both trusted peers and active public/browser guest peers.
    public var onlinePeerCount: Int {
        var connectedIDs = Set(trustedPeers.compactMap { peer in
            connectionStates[peer.peerID]?.isConnected == true ? peer.peerID : nil
        })
        for guestID in activeGuestPeerIDs {
            if connectionStates[guestID]?.isConnected ?? true {
                connectedIDs.insert(guestID)
            }
        }
        return connectedIDs.count
    }

    public init(
        isRunning: Bool = false,
        peerID: String = "",
        peerCode: String = "",
        fingerprint: String = "",
        virtualNetwork: UInt16 = 0,
        visibility: PeerVisibility = .unlisted,
        connectedRelayCount: Int = 0,
        relayStatuses: [SignalingRelayStatus] = [],
        trustedPeers: [TrustedPeerRecord] = [],
        incomingRequests: [PendingTrustRequest] = [],
        outgoingRequests: [PendingTrustRequest] = [],
        blockedPeers: [BlockedPeerRecord] = [],
        directoryPeers: [DirectoryPeerCard] = [],
        connectionStates: [String: PeerConnectionState] = [:],
        activeAliases: [String: [NetworkRangeAlias]] = [:],
        activeGuestPeerIDs: [String] = [],
        peerPacketCounts: [String: UInt64] = [:],
        ddpPriorityStats: P2PGameModeQueueStats = P2PGameModeQueueStats(),
        autoLANBridgeStatus: P2PAutoLANBridgeStatus = .standby
    ) {
        self.isRunning = isRunning
        self.peerID = peerID
        self.peerCode = peerCode
        self.fingerprint = fingerprint
        self.virtualNetwork = virtualNetwork
        self.visibility = visibility
        self.connectedRelayCount = connectedRelayCount
        self.relayStatuses = relayStatuses
        self.trustedPeers = trustedPeers
        self.incomingRequests = incomingRequests
        self.outgoingRequests = outgoingRequests
        self.blockedPeers = blockedPeers
        self.directoryPeers = directoryPeers
        self.connectionStates = connectionStates
        self.activeAliases = activeAliases
        self.activeGuestPeerIDs = activeGuestPeerIDs
        self.peerPacketCounts = peerPacketCounts
        self.ddpPriorityStats = ddpPriorityStats
        self.autoLANBridgeStatus = autoLANBridgeStatus
    }
}

// MARK: - Shared Peer Origin Resolution Table

/// Thread-safe synchronous map from the AppleTalk networks each peer owns on this host to its
/// verified ``AFPSessionOrigin``, so `AFPServerConfig.sessionOriginResolver` can resolve origins
/// synchronously inside `ASPGetStatus` and `FPLogin` on both native and WASI builds
/// (`docs/P2P_PROTOCOL.md` §7.3 Invariant 4).
///
/// The ranges are the collision-free local ones reported by `P2PAppleTalkService` and
/// `P2PRouterPort`. Both drop datagrams from any other source network, so an address outside
/// the table did not come from a peer.
final class PeerOriginTable: @unchecked Sendable {
    private struct Entry {
        var origin: AFPSessionOrigin?
        var serviceRanges: [AppleTalkNetworkRange] = []
        var portRanges: [AppleTalkNetworkRange] = []
        /// Set once the peer's link has been torn down.
        var departedAt: ContinuousClock.Instant?

        func owns(_ network: UInt16) -> Bool {
            serviceRanges.contains { $0.contains(network) } || portRanges.contains { $0.contains(network) }
        }
    }

    /// How long a departed peer's networks stay attributed to it. An ASP session outlives the
    /// link by up to its two-minute tickle timeout (*Inside AppleTalk, 2nd Ed.*, Ch. 11), and
    /// must not turn into a local-LAN session in that time.
    private static let departedRetention: Duration = .seconds(600)

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]

    func setOrigin(_ origin: AFPSessionOrigin, for peerID: String) {
        updateLive(peerID) { $0.origin = origin }
    }

    /// Ranges the standalone datagram service assigned to the peer.
    func setServiceRanges(_ ranges: [AppleTalkNetworkRange], for peerID: String) {
        updateLive(peerID, isRelease: ranges.isEmpty) { $0.serviceRanges = ranges }
    }

    /// Ranges the peer's router port assigned to it.
    func setPortRanges(_ ranges: [AppleTalkNetworkRange], for peerID: String) {
        updateLive(peerID, isRelease: ranges.isEmpty) { $0.portRanges = ranges }
    }

    /// `isRelease` marks the empty-range notice of a closing link, which must not erase what a
    /// departed peer owned.
    private func updateLive(_ peerID: String, isRelease: Bool = false, _ change: (inout Entry) -> Void) {
        let key = peerID.lowercased()
        lock.lock()
        defer { lock.unlock() }
        var entry = entries[key]
        if entry == nil || entry?.departedAt != nil {
            if isRelease { return }
            entry = Entry()
        }
        guard var updated = entry else { return }
        change(&updated)
        entries[key] = updated
    }

    func remove(peerID: String) {
        let now = ContinuousClock.now
        lock.lock()
        defer { lock.unlock() }
        entries = entries.filter { _, entry in
            entry.departedAt.map { now - $0 < Self.departedRetention } ?? true
        }
        entries[peerID.lowercased()]?.departedAt = now
    }

    func resolve(_ address: AppleTalkAddress?) -> AFPSessionOrigin {
        guard let net = address?.network, net != 0 else { return .localLAN }
        lock.lock()
        let owners = entries.filter { $0.value.owns(net) }
        lock.unlock()
        let live = owners.filter { $0.value.departedAt == nil }
        let candidates = live.isEmpty ? owners : live
        guard let owner = candidates.first else { return .localLAN }
        // A network that a peer owns while its session is still being set up, or that two peers
        // own (which remapping prevents), gets the least access rather than a guess.
        guard candidates.count == 1, let origin = owner.value.origin else {
            return .p2pPublicGuest(peerID: owner.key, displayName: "Guest")
        }
        return origin
    }
}

/// ASCII whitespace trimmer compatible with both full `Foundation` and `FoundationEssentials` on WASI.
private func p2pTrimASCII(_ raw: String) -> String {
    var start = raw.startIndex
    var end = raw.endIndex
    while start < end && (raw[start] == " " || raw[start] == "\t" || raw[start] == "\n" || raw[start] == "\r") {
        start = raw.index(after: start)
    }
    while end > start {
        let prev = raw.index(before: end)
        if raw[prev] == " " || raw[prev] == "\t" || raw[prev] == "\n" || raw[prev] == "\r" {
            end = prev
        } else {
            break
        }
    }
    return String(raw[start..<end])
}

// MARK: - P2PManager Actor

#if !os(WASI)
public actor P2PManager {
    private struct ActivePeerSession {
        let peerID: String
        let displayName: String
        let encryptionPublicKeyHex: String
        let isPublicGuest: Bool
        let sessionNonce: String
        let linkFanout: PeerChannelLinkFanout
        let serviceLink: any PeerChannelLink
        var routerPort: P2PRouterPort?
        var remoteVirtualNetwork: UInt16
        var state: PeerConnectionState
        let startedAt = ContinuousClock.now
        /// Whether `.peerConnected` was sent for this session. A session exists while its link is
        /// still being set up, also for a peer that is offline.
        var isAnnounced = false
    }

    /// A peer connected, or connecting, without mutual trust.
    private struct PublicGuest {
        let encryptionPublicKeyHex: String
        let displayName: String
        /// True for a peer that sent us `public_hello`, false for one we chose to visit.
        let isInbound: Bool
    }

    /// A trusted link that is down and being offered again.
    private struct LinkFailure {
        var nextAttempt: ContinuousClock.Instant
        var attempts = 0
    }

    public nonisolated let identity: NodeIdentity
    public nonisolated let trustStore: TrustStore
    private nonisolated let peerOriginTable = PeerOriginTable()
    public nonisolated let datagramService: P2PAppleTalkService

    /// Injectable factory creating an `AppleTalkRouter` for automatic `.softSeed` local LAN
    /// bridging (defaults to live `AppleTalkRouter(config:)`; tests can inject in-memory ports).
    public typealias AutoLANBridgeRouterFactory = @Sendable (AppleTalkRouterConfig) async throws -> AppleTalkRouter

    /// Shared by every `P2PRouterPort` this manager attaches, so simultaneous peers never get the
    /// same network alias (`docs/P2P_PROTOCOL.md` §7.1).
    private let aliasRegistry = NetworkAliasRegistry()
    private var config: P2PNodeConfig
    private let signaling: any SignalingTransport
    private let inMemoryPeerNetwork: InMemoryPeerNetwork?
    /// Explicitly user-managed `AppleTalkRouter` attached via `attachRouter(_:)`.
    /// `P2PManager` never modifies its ports or stops it when P2P disconnects or stops.
    private weak var userAttachedRouter: AppleTalkRouter?
    /// Internally auto-started safe `.softSeed` `AppleTalkRouter` owned by `P2PManager` when
    /// `config.autoLANBridge.enabled == true` and at least one trusted peer has `allowRouterBridge`.
    private var autoManagedRouter: AppleTalkRouter?
    private var autoManagedBridgeSignature: String?
    private var autoBridgeStatus: P2PAutoLANBridgeStatus
    private var bridgeReconcileGeneration: UInt64 = 0
    private var isReconcilingAutoBridge = false
    private var needsAnotherAutoBridgeReconcile = false
    private var autoBridgeProbeNotifyTask: Task<Void, Never>?
    private let localInterfacesProvider: @Sendable () async -> [String]
    private let autoLANBridgeRouterFactory: AutoLANBridgeRouterFactory
    private let autoLANBridgeSoftSeedTimeout: Duration
    private weak var attachedAFPServer: AFPServerCore?
    private var shareAudienceProvider: (@Sendable (String) -> AFPP2PAudience)?

    /// Active router currently hosting bridged `P2PRouterPort`s (user-managed takes precedence).
    private var effectiveRouter: AppleTalkRouter? {
        userAttachedRouter ?? autoManagedRouter
    }

    private struct PendingWebRTC {
        let nonce: String
        let transport: WebRTCDataChannelTransport
        let isOfferer: Bool
        var localOfferSDP: String?
        var answered: Bool
        /// False for an own offer published while no relay was connected: nobody can have seen it.
        var reachedRelay = true
        let createdAt = ContinuousClock.now
    }

    private struct TrackedRouterPort {
        let peerKey: String
        let portID: String
        let router: AppleTalkRouter
    }

    private var isRunning = false
    private var activeGameLobbySockets: Set<UInt8> = []
    private var lastPresencePublishAt: Date = .distantPast
    private var pendingPresenceReplyTask: Task<Void, Never>?
    private var directoryCards: [String: DirectoryPeerCard] = [:]
    private var activeSessions: [String: ActivePeerSession] = [:]
    private var publicGuests: [String: PublicGuest] = [:]
    private var versionTracker = P2PVersionTracker()
    private var versionNoticeLimiter = P2PVersionNoticeLimiter()
    private var linkFailures: [String: LinkFailure] = [:]
    /// Digests of signals already handled, per peer, with the time each may be forgotten.
    private var handledSignals: [String: [Data: ContinuousClock.Instant]] = [:]
    private var pendingWebRTCTransports: [String: PendingWebRTC] = [:]
    private var inMemoryEstablishingPeers: Set<String> = []
    /// Per-peer monotonic generation bumped on every disconnect/revoke/stop so an in-flight
    /// `activateSession` or `attachPeerRouterPort` cannot resurrect a port after disconnect returns.
    private var peerLifecycleGenerations: [String: UInt64] = [:]
    /// All `P2PRouterPort` attachments currently in-flight or attached, keyed by `port.id`.
    /// Registered synchronously *before* `await router.attachPort(port)` so concurrent
    /// `disconnectPeer`, `attachRouter`, or `stop()` always detaches ports from the exact
    /// router instance even while `attachPort` or `activateSession` is still suspended.
    private var trackedRouterPorts: [String: TrackedRouterPort] = [:]
    private var subscribedTopics: Set<String> = []
    private let enableSTUN: Bool

    private var eventLoopTask: Task<Void, Never>?
    private var heartbeatTask: Task<Void, Never>?

    #if canImport(Network)
    private var pathMonitor: NWPathMonitor?
    private var lastPathSignature: String?
    #endif

    public nonisolated let notifications: AsyncStream<P2PNotificationEvent>
    private let notifCont: AsyncStream<P2PNotificationEvent>.Continuation

    private static let directoryTTLSeconds: TimeInterval = 180
    private static let directoryMaxEntries = 500
    /// Most guests served at once while visibility is Public.
    static let maxInboundGuests = 16
    /// A guest whose link is not up by then is dropped.
    private static let guestConnectTimeout: Duration = .seconds(60)
    /// An own offer older than this is replaced, not sent again: its ICE candidates are stale.
    private static let offerLifetime: Duration = .seconds(60)
    /// Time a failed link gets to recover by itself, or to be closed by the peer's `bye`.
    private static let linkFailureGrace: Duration = .seconds(10)
    private static let maxHandledSignalsPerPeer = 1024

    public init(
        identity: NodeIdentity,
        trustStore: TrustStore = TrustStore(),
        config: P2PNodeConfig = P2PNodeConfig(),
        signaling: (any SignalingTransport)? = nil,
        inMemoryPeerNetwork: InMemoryPeerNetwork? = nil,
        enableSTUN: Bool = true,
        localInterfacesProvider: (@Sendable () async -> [String])? = nil,
        autoLANBridgeRouterFactory: AutoLANBridgeRouterFactory? = nil,
        autoLANBridgeSoftSeedTimeout: Duration = AppleTalkRouterConfig.Defaults.softSeedProbeTimeout
    ) {
        self.identity = identity
        self.trustStore = trustStore
        self.config = config
        self.signaling = signaling ?? NostrRelayPool(relayURLs: config.relays)
        self.inMemoryPeerNetwork = inMemoryPeerNetwork
        self.enableSTUN = enableSTUN
        self.localInterfacesProvider = localInterfacesProvider ?? { P2PAutoLANBridgeBuilder.defaultLocalInterfaces() }
        self.autoLANBridgeRouterFactory = autoLANBridgeRouterFactory ?? { routerConfig in
            AppleTalkRouter(config: routerConfig)
        }
        self.autoLANBridgeSoftSeedTimeout = autoLANBridgeSoftSeedTimeout
        self.autoBridgeStatus = config.autoLANBridge.enabled ? .standby : .disabled
        self.datagramService = P2PAppleTalkService(
            virtualNetwork: identity.defaultVirtualNetwork,
            localNode: identity.defaultVirtualNode,
            localZone: config.zoneName
        )

        let (stream, cont) = AsyncStream.makeStream(of: P2PNotificationEvent.self)
        self.notifications = stream
        self.notifCont = cont
    }

    // MARK: - Attachment Hooks (Router + AFPServer + Auto-LAN Bridge)

    /// Tears down any P2P-auto-started `.softSeed` bridge BEFORE a user-configured
    /// `AppleTalkRouter` opens its local ports, preventing USB serial (`TashTalk`) or
    /// interface contention while never touching user router state.
    public func prepareForUserRouterStart() async {
        bridgeReconcileGeneration &+= 1
        await stopAutoManagedRouter()
    }

    /// Attaches or detaches an explicitly user-managed `AppleTalkRouter`.
    ///
    /// - When `router != nil`: tears down any auto-started `.softSeed` bridge, attaches to the
    ///   user's router without modifying its ports, and hot-plugs all currently connected bridged
    ///   trusted peer sessions onto `router`.
    /// - When `router == nil`: detaches P2P ports from the previous user router and reconciles
    ///   the automatic `.softSeed` LAN bridge if any trusted peer still requires bridging.
    public func attachRouter(_ router: AppleTalkRouter?) async {
        let oldUserRouter = userAttachedRouter
        if oldUserRouter === router {
            if let router {
                await attachAllBridgedSessions(to: router)
            }
            return
        }

        // Detach existing P2P ports from whichever router previously hosted them.
        if let prev = effectiveRouter {
            await detachAllSessionPorts(from: prev)
        }

        userAttachedRouter = router
        if let router {
            // User router takes ownership; stop any auto-started bridge so ports don't conflict.
            bridgeReconcileGeneration &+= 1
            await stopAutoManagedRouter()
            await attachAllBridgedSessions(to: router)
            let snap = await router.snapshot()
            let localIfaces = snap.ports.filter { !$0.kind.isExterior }.map(\.interface)
            autoBridgeStatus = P2PAutoLANBridgeStatus(
                state: .usingUserRouter,
                autoEnabled: config.autoLANBridge.enabled,
                bridgedInterfaces: localIfaces,
                joinedExistingRouter: false,
                detail: nil
            )
            notifCont.yield(.snapshotChanged)
        } else {
            await reconcileAutoLANBridge()
        }
    }

    /// Returns the currently active bridge router (user-managed if attached, else auto-started).
    public func activeBridgeRouter() -> AppleTalkRouter? {
        effectiveRouter
    }

    /// Returns `true` when `P2PManager` is currently running an auto-started `.softSeed` bridge.
    public func isAutoManagedBridgeActive() -> Bool {
        autoManagedRouter != nil
    }

    /// Returns a live `RouterSnapshot` of the auto-started `.softSeed` LAN bridge when active
    /// (returns `nil` when using a user-managed router or when no auto-bridge is running).
    public func activeBridgeRouterSnapshot() async -> RouterSnapshot? {
        guard let autoRouter = autoManagedRouter else { return nil }
        return await autoRouter.snapshot()
    }

    /// Updates the local interface discovery closure at runtime (for example, when GUI active
    /// AppleTalk browsing interfaces change) and reconciles the auto-LAN bridge if active.
    public func reconcileAutoLANBridgeNow() async {
        await reconcileAutoLANBridge()
    }

    private var hasAnyBridgedTrustedPeer: Bool {
        trustStore.trustedPeers.contains { $0.permissions.allowRouterBridge }
    }

    /// Reconciles the automatic safe `.softSeed` local AppleTalk LAN bridge against current
    /// `isRunning`, `userAttachedRouter`, `config.autoLANBridge`, and trusted peer permissions.
    ///
    /// Safety invariants:
    /// - Never modifies or stops `userAttachedRouter`.
    /// - Always constructs local ports in `RouterSeedMode.softSeed` mode via
    ///   `P2PAutoLANBridgeBuilder.buildRouterConfig(...)` so an existing LAN seed router is
    ///   joined non-seed without conflicting broadcasts.
    /// - On interface open failure (e.g., no BPF permission or no active interface), falls back
    ///   gracefully to standalone `P2PAppleTalkService` without breaking P2P.
    private func reconcileAutoLANBridge() async {
        bridgeReconcileGeneration &+= 1
        if isReconcilingAutoBridge {
            needsAnotherAutoBridgeReconcile = true
            return
        }
        isReconcilingAutoBridge = true
        defer { isReconcilingAutoBridge = false }
        repeat {
            needsAnotherAutoBridgeReconcile = false
            await performSingleAutoLANBridgeReconcile(generation: bridgeReconcileGeneration)
        } while needsAnotherAutoBridgeReconcile
    }

    private func performSingleAutoLANBridgeReconcile(generation gen: UInt64) async {

        // 1. User-managed router always takes precedence; never start a competing auto-bridge.
        if let userRouter = userAttachedRouter {
            await stopAutoManagedRouter()
            if isRunning {
                await attachAllBridgedSessions(to: userRouter)
            }
            let snap = await userRouter.snapshot()
            let localIfaces = snap.ports.filter { !$0.kind.isExterior }.map(\.interface)
            autoBridgeStatus = P2PAutoLANBridgeStatus(
                state: .usingUserRouter,
                autoEnabled: config.autoLANBridge.enabled,
                bridgedInterfaces: localIfaces,
                joinedExistingRouter: false,
                detail: nil
            )
            notifCont.yield(.snapshotChanged)
            return
        }

        // 2. Opted out -> tear down any auto-started bridge cleanly.
        guard config.autoLANBridge.enabled else {
            await stopAutoManagedRouter()
            autoBridgeStatus = .disabled
            notifCont.yield(.snapshotChanged)
            return
        }

        // 3. P2P stopped or no trusted peer has Bridge enabled -> tear down auto-bridge to standby.
        guard isRunning, hasAnyBridgedTrustedPeer else {
            await stopAutoManagedRouter()
            autoBridgeStatus = .standby
            notifCont.yield(.snapshotChanged)
            return
        }

        // 4. Resolve candidate local AppleTalk interfaces (explicit override or host discovery).
        let explicitIfaces = P2PAutoLANBridgeBuilder.normalizeLocalInterfaces(config.autoLANBridge.interfaces)
        let resolvedIfaces: [String]
        if !explicitIfaces.isEmpty {
            resolvedIfaces = explicitIfaces
        } else {
            let discovered = await localInterfacesProvider()
            guard gen == bridgeReconcileGeneration, isRunning, userAttachedRouter == nil,
                  config.autoLANBridge.enabled, hasAnyBridgedTrustedPeer else {
                return
            }
            resolvedIfaces = P2PAutoLANBridgeBuilder.normalizeLocalInterfaces(discovered)
        }

        guard !resolvedIfaces.isEmpty else {
            await stopAutoManagedRouter()
            autoBridgeStatus = P2PAutoLANBridgeStatus(
                state: .fallbackStandalone,
                autoEnabled: true,
                bridgedInterfaces: [],
                joinedExistingRouter: false,
                detail: "no active local AppleTalk interface available."
            )
            p2pLogger.info("Auto-LAN bridge fell back to standalone P2P: no active local AppleTalk interface")
            notifCont.yield(.snapshotChanged)
            return
        }

        let fallbackZone = config.autoLANBridge.fallbackZoneName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? config.zoneName
            : config.autoLANBridge.fallbackZoneName
        let desiredSignature = "\(resolvedIfaces.map { $0.lowercased() }.joined(separator: ","))|\(fallbackZone.lowercased())|\(config.autoLANBridge.fallbackNetworkBase)"

        // 5. Already running with matching interfaces & fallback zone -> ensure bridged sessions attached.
        if let existing = autoManagedRouter, autoManagedBridgeSignature == desiredSignature {
            await attachAllBridgedSessions(to: existing)
            await refreshAutoBridgeStatusFromRouter(existing)
            notifCont.yield(.snapshotChanged)
            return
        }

        // 6. Start (or restart for new interface set) a safe `.softSeed` AppleTalkRouter.
        await stopAutoManagedRouter()
        autoBridgeStatus = P2PAutoLANBridgeStatus(
            state: .starting,
            autoEnabled: true,
            bridgedInterfaces: resolvedIfaces,
            joinedExistingRouter: false,
            detail: nil
        )
        notifCont.yield(.snapshotChanged)

        do {
            let routerConfig = try P2PAutoLANBridgeBuilder.buildRouterConfig(
                interfaces: resolvedIfaces,
                fallbackZone: fallbackZone,
                fallbackNetworkBase: config.autoLANBridge.fallbackNetworkBase,
                softSeedProbeTimeout: autoLANBridgeSoftSeedTimeout
            )
            let candidate = try await autoLANBridgeRouterFactory(routerConfig)
            try await candidate.start()

            // Re-check actor state after suspension points so racing stop()/attachRouter() wins cleanly.
            guard gen == bridgeReconcileGeneration, isRunning, userAttachedRouter == nil,
                  config.autoLANBridge.enabled, hasAnyBridgedTrustedPeer else {
                await candidate.stop()
                return
            }

            autoManagedRouter = candidate
            autoManagedBridgeSignature = desiredSignature
            await attachAllBridgedSessions(to: candidate)
            await refreshAutoBridgeStatusFromRouter(candidate)
            scheduleAutoBridgeProbeRefresh(generation: gen)
            p2pLogger.info("Auto-started safe soft-seed P2P LAN bridge on \(resolvedIfaces.joined(separator: ", "))")
            notifCont.yield(.snapshotChanged)
        } catch {
            guard gen == bridgeReconcileGeneration else { return }
            let reason = error.localizedDescription
            autoBridgeStatus = P2PAutoLANBridgeStatus(
                state: .fallbackStandalone,
                autoEnabled: true,
                bridgedInterfaces: [],
                joinedExistingRouter: false,
                detail: "could not open \(resolvedIfaces.joined(separator: ", ")) (\(reason))."
            )
            p2pLogger.warning("Auto-LAN bridge fell back to standalone P2P on \(resolvedIfaces.joined(separator: ", ")): \(reason)")
            notifCont.yield(.snapshotChanged)
        }
    }

    private func scheduleAutoBridgeProbeRefresh(generation: UInt64) {
        autoBridgeProbeNotifyTask?.cancel()
        let delay = autoLANBridgeSoftSeedTimeout + .milliseconds(150)
        autoBridgeProbeNotifyTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            await self.refreshAutoBridgeAfterProbe(expectedGeneration: generation)
        }
    }

    private func refreshAutoBridgeAfterProbe(expectedGeneration: UInt64) async {
        guard expectedGeneration == bridgeReconcileGeneration,
              let router = autoManagedRouter else {
            return
        }
        await refreshAutoBridgeStatusFromRouter(router)
        notifCont.yield(.snapshotChanged)
    }

    private func refreshAutoBridgeStatusFromRouter(_ router: AppleTalkRouter) async {
        let snap = await router.snapshot()
        let localPorts = snap.ports.filter { !$0.kind.isExterior }
        let ifaces = localPorts.map(\.interface)
        let joinedExisting = localPorts.contains { $0.joinedExistingRouter }
        autoBridgeStatus = P2PAutoLANBridgeStatus(
            state: .active,
            autoEnabled: config.autoLANBridge.enabled,
            bridgedInterfaces: ifaces,
            joinedExistingRouter: joinedExisting,
            detail: nil
        )
    }

    private func stopAutoManagedRouter() async {
        autoBridgeProbeNotifyTask?.cancel()
        autoBridgeProbeNotifyTask = nil
        guard let router = autoManagedRouter else {
            autoManagedBridgeSignature = nil
            return
        }
        autoManagedRouter = nil
        autoManagedBridgeSignature = nil
        await detachAllSessionPorts(from: router)
        await router.stop()
        p2pLogger.info("Stopped auto-started P2P soft-seed LAN bridge")
    }

    /// Attaches a `P2PRouterPort` to `router`, registering it in `trackedRouterPorts` before
    /// any suspension so a concurrent `disconnectPeer`, `attachRouter`, or `stop()` can
    /// immediately detach it from `router` even if `router.attachPort` has already added the
    /// port to `router.activePorts` before returning to this actor.
    private func attachPeerRouterPort(
        _ port: P2PRouterPort,
        forPeerKey key: String,
        to router: AppleTalkRouter,
        expectedLifecycleGen: UInt64,
        expectedPeerGen: UInt64
    ) async -> Bool {
        guard isRunning,
              lifecycleGeneration == expectedLifecycleGen,
              (peerLifecycleGenerations[key] ?? 0) == expectedPeerGen,
              effectiveRouter === router else {
            return false
        }

        trackedRouterPorts[port.id] = TrackedRouterPort(peerKey: key, portID: port.id, router: router)
        await port.updateGameLobbySockets(activeGameLobbySockets)

        guard isRunning,
              lifecycleGeneration == expectedLifecycleGen,
              (peerLifecycleGenerations[key] ?? 0) == expectedPeerGen,
              effectiveRouter === router,
              trackedRouterPorts[port.id]?.router === router else {
            if trackedRouterPorts[port.id]?.router === router {
                trackedRouterPorts.removeValue(forKey: port.id)
            }
            return false
        }

        do {
            try await router.attachPort(port)
        } catch {
            if trackedRouterPorts[port.id]?.router === router {
                trackedRouterPorts.removeValue(forKey: port.id)
            }
            return false
        }

        guard isRunning,
              lifecycleGeneration == expectedLifecycleGen,
              (peerLifecycleGenerations[key] ?? 0) == expectedPeerGen,
              effectiveRouter === router,
              trackedRouterPorts[port.id]?.router === router else {
            if trackedRouterPorts[port.id]?.router === router {
                trackedRouterPorts.removeValue(forKey: port.id)
            }
            await router.detachPort(id: port.id)
            return false
        }
        // The service can now see the router's cable ranges; keep its aliases clear of them.
        await datagramService.refreshPeerMappings(peerID: key)
        return true
    }

    private func detachPeerRouterPort(portID: String, fallbackRouter: AppleTalkRouter? = nil) async {
        let router = trackedRouterPorts.removeValue(forKey: portID)?.router ?? fallbackRouter ?? effectiveRouter
        if let router {
            await router.detachPort(id: portID)
        }
    }

    private func detachTrackedRouterPorts(forPeerKey key: String) async {
        let matching = trackedRouterPorts.values.filter { $0.peerKey == key }
        for entry in matching {
            trackedRouterPorts.removeValue(forKey: entry.portID)
        }
        for entry in matching {
            await entry.router.detachPort(id: entry.portID)
        }
    }

    private func detachAllTrackedRouterPorts(on router: AppleTalkRouter? = nil) async {
        let matching: [TrackedRouterPort]
        if let router {
            matching = trackedRouterPorts.values.filter { $0.router === router }
        } else {
            matching = Array(trackedRouterPorts.values)
        }
        for entry in matching {
            trackedRouterPorts.removeValue(forKey: entry.portID)
        }
        for entry in matching {
            await entry.router.detachPort(id: entry.portID)
        }
    }

    private func attachAllBridgedSessions(to router: AppleTalkRouter) async {
        guard isRunning, effectiveRouter === router else { return }
        let gen = lifecycleGeneration
        for key in Array(activeSessions.keys) {
            guard isRunning,
                  lifecycleGeneration == gen,
                  effectiveRouter === router,
                  let session = activeSessions[key],
                  !session.isPublicGuest,
                  session.routerPort == nil,
                  let peer = trustStore.trustedPeer(for: key),
                  peer.permissions.allowRouterBridge else {
                continue
            }
            let peerGen = peerLifecycleGenerations[key] ?? 0
            let policy = peer.permissions.toRouterPolicy(isPublicGuest: false)
            let port = makeRouterPort(for: session, policy: policy, router: router)
            if await attachPeerRouterPort(
                port,
                forPeerKey: key,
                to: router,
                expectedLifecycleGen: gen,
                expectedPeerGen: peerGen
            ) {
                if var latest = activeSessions[key],
                   latest.sessionNonce == session.sessionNonce,
                   latest.routerPort == nil,
                   isRunning,
                   lifecycleGeneration == gen,
                   (peerLifecycleGenerations[key] ?? 0) == peerGen,
                   effectiveRouter === router {
                    latest.routerPort = port
                    activeSessions[key] = latest
                } else {
                    await detachPeerRouterPort(portID: port.id, fallbackRouter: router)
                }
            }
        }
    }

    private func detachAllSessionPorts(from router: AppleTalkRouter) async {
        for key in Array(activeSessions.keys) {
            guard var session = activeSessions[key], let port = session.routerPort else { continue }
            if let tracked = trackedRouterPorts[port.id], tracked.router !== router {
                continue
            }
            session.routerPort = nil
            activeSessions[key] = session
            await detachPeerRouterPort(portID: port.id, fallbackRouter: router)
        }
        await detachAllTrackedRouterPorts(on: router)
    }

    public func attachAFPServer(_ server: AFPServerCore?) {
        self.attachedAFPServer = server
    }

    /// Build a dynamic ACL resolver closure to plug directly into `AFPServerConfig.dynamicAccessResolver`.
    public nonisolated func makeAFPAccessResolver(
        shareNameForVolumeID: @escaping @Sendable (UInt16) -> (name: String, defaultAudience: AFPP2PAudience, isReadOnly: Bool)?
    ) -> @Sendable (UInt16, AFPSessionOrigin, String?, Bool) -> AFPShareAccessLevel? {
        let store = trustStore
        return { volumeID, origin, _, _ in
            guard origin != .localLAN else { return nil }
            guard let info = shareNameForVolumeID(volumeID) else { return .hidden }
            return store.effectiveShareAccess(
                origin: origin,
                shareName: info.name,
                defaultAudience: info.defaultAudience,
                volumeReadOnly: info.isReadOnly
            )
        }
    }

    /// Build a synchronous origin resolver closure to plug directly into
    /// ``AFPServerConfig/sessionOriginResolver``, enabling P2P Guest UAM bypass in both
    /// `ASPGetStatus` (`FPGetSrvrInfo`) and `FPLogin`, plus peer attribution in Activity monitors.
    public nonisolated func makeAFPSessionOriginResolver() -> @Sendable (AppleTalkAddress?) -> AFPSessionOrigin {
        let table = peerOriginTable
        return { address in
            table.resolve(address)
        }
    }

    /// Resolve an ASP workstation address back to `.p2pTrusted` or `.p2pPublicGuest` for `AFPServerConfig.sessionOriginResolver`.
    public func resolveAFPSessionOrigin(for address: AppleTalkAddress?) async -> AFPSessionOrigin {
        peerOriginTable.resolve(address)
    }

    // MARK: - Lifecycle

    private var lifecycleGeneration: UInt64 = 0

    public func start() async {
        guard !isRunning else { return }
        isRunning = true
        lifecycleGeneration &+= 1
        let gen = lifecycleGeneration

        let table = peerOriginTable
        await datagramService.setPeerRangesCallback { peerID, ranges, _ in
            table.setServiceRanges(ranges, for: peerID)
        }
        await datagramService.setOccupiedRangesProvider { [weak self] peerKey in
            await self?.routerRanges(excludingPeer: peerKey) ?? []
        }
        await propagateGameLobbySockets()
        await signaling.start()
        guard isRunning, lifecycleGeneration == gen else { return }

        // Always subscribe to our personal sealed Trust Inbox (last 7 days for offline request delivery!)
        let inboxTag = TrysteroTopics.inboxTag(for: identity.peerID)
        let sevenDaysAgo = Int64(Date().timeIntervalSince1970) - 7 * 24 * 3600
        await subscribeOnce(topicTag: inboxTag, since: sevenDaysAgo)
        guard isRunning, lifecycleGeneration == gen else { return }

        // Subscribe to public Directory (so user can browse Directory tab anytime)
        await subscribeOnce(topicTag: TrysteroTopics.directoryTopicHash, since: Int64(Date().timeIntervalSince1970) - 180)
        guard isRunning, lifecycleGeneration == gen else { return }

        // Subscribe to pairwise topics for every existing Trusted Peer
        for peer in trustStore.trustedPeers {
            await subscribeOnce(topicTag: TrysteroTopics.pairwiseTopicHash(identity.peerID, peer.peerID), since: nil)
            guard isRunning, lifecycleGeneration == gen else { return }
        }

        // Start signaling event listener
        let evStream = signaling.events
        eventLoopTask?.cancel()
        eventLoopTask = Task { [weak self] in
            for await event in evStream {
                if Task.isCancelled { break }
                guard let self else { break }
                await self.handleSignalingEvent(event)
            }
        }

        // Ensure safe `.softSeed` local LAN bridge is active if any trusted peer has Bridge enabled
        await reconcileAutoLANBridge()
        guard isRunning, lifecycleGeneration == gen else { return }

        // Publish initial presence if Discoverable/Public, and kick off trusted peer handshakes
        await publishPresenceIfVisible()
        guard isRunning, lifecycleGeneration == gen else { return }
        for peer in trustStore.trustedPeers {
            await launchPeerConnection(peerID: peer.peerID, encryptionPublicKeyHex: peer.encryptionPublicKeyHex, displayName: peer.displayName, isPublicGuest: false)
            guard isRunning, lifecycleGeneration == gen else { return }
        }

        // Periodic presence heartbeat (60s) + directory TTL pruning + connection state refresh
        heartbeatTask?.cancel()
        heartbeatTask = Task { [weak self] in
            var tick = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                guard !Task.isCancelled, let self else { break }
                tick += 1
                await self.periodicMaintenance(publishPresence: tick % 12 == 0)
            }
        }

        startNetworkPathMonitor()
        notifCont.yield(.snapshotChanged)
        p2pLogger.info("P2PManager started (fingerprint=\(identity.fingerprint), visibility=\(config.visibility.rawValue))")
    }

    public func stop() async {
        lifecycleGeneration &+= 1
        let wasRunning = isRunning
        isRunning = false
        stopNetworkPathMonitor()
        let hbTask = heartbeatTask
        heartbeatTask = nil
        hbTask?.cancel()
        let replyTask = pendingPresenceReplyTask
        pendingPresenceReplyTask = nil
        replyTask?.cancel()
        let evTask = eventLoopTask
        eventLoopTask = nil
        evTask?.cancel()

        guard wasRunning || !activeSessions.isEmpty || !trackedRouterPorts.isEmpty || autoManagedRouter != nil else {
            return
        }

        // Detach all tracked (including in-flight) router ports before awaiting tasks so
        // any port already visible in `userAttachedRouter` is removed immediately.
        await detachAllTrackedRouterPorts()

        let sessions = Array(activeSessions.values)
        activeSessions.removeAll()
        for s in sessions {
            await teardownSession(s)
        }
        // Tear down any auto-started `.softSeed` bridge cleanly; NEVER stop `userAttachedRouter`!
        bridgeReconcileGeneration &+= 1
        await stopAutoManagedRouter()
        if let userRouter = userAttachedRouter {
            let snap = await userRouter.snapshot()
            autoBridgeStatus = P2PAutoLANBridgeStatus(
                state: .usingUserRouter,
                autoEnabled: config.autoLANBridge.enabled,
                bridgedInterfaces: snap.ports.filter { !$0.kind.isExterior }.map(\.interface),
                joinedExistingRouter: false,
                detail: nil
            )
        } else {
            autoBridgeStatus = config.autoLANBridge.enabled ? .standby : .disabled
        }
        for (_, pending) in pendingWebRTCTransports {
            await pending.transport.close()
        }
        pendingWebRTCTransports.removeAll()
        inMemoryEstablishingPeers.removeAll()
        publicGuests.removeAll()
        linkFailures.removeAll()
        subscribedTopics.removeAll()
        await signaling.stop()
        // Wait for cancelled background tasks (especially any in-flight `handleSignalingEvent`)
        // to unwind completely, then sweep any router port that might have been registered mid-unwind.
        await evTask?.value
        await hbTask?.value
        await replyTask?.value
        await detachAllTrackedRouterPorts()
        notifCont.yield(.snapshotChanged)
    }

    // MARK: - Config & Visibility Updates

    public func updateConfig(_ mutate: @Sendable (inout P2PNodeConfig) -> Void) async {
        let oldVis = config.visibility
        let oldBridge = config.autoLANBridge
        let oldZone = config.zoneName
        mutate(&config)
        if config.zoneName != oldZone {
            await datagramService.setLocalZone(config.zoneName)
            for session in activeSessions.values where session.routerPort == nil {
                await sendStandaloneControlAnnouncement(on: session.linkFanout)
            }
        }
        if isRunning && config.visibility != oldVis {
            await dropInboundGuestsUnlessPublic()
            await publishPresenceIfVisible()
        }
        if config.autoLANBridge != oldBridge || config.zoneName != oldZone {
            await reconcileAutoLANBridge()
        } else {
            notifCont.yield(.snapshotChanged)
        }
    }

    /// Registers the active LAN game lobby DDP sockets so the always-on low-latency
    /// egress priority scheduler promotes traffic on those sockets ahead of background chatter.
    public func setActiveGameLobbies(count: Int, sockets: Set<UInt8> = []) async {
        _ = count
        guard activeGameLobbySockets != sockets else { return }
        activeGameLobbySockets = sockets
        await propagateGameLobbySockets()
    }

    private func propagateGameLobbySockets() async {
        let sockets = activeGameLobbySockets
        await datagramService.updateGameLobbySockets(sockets)
        for session in activeSessions.values {
            if let port = session.routerPort {
                await port.updateGameLobbySockets(sockets)
            }
        }
    }

    public func setVisibility(_ visibility: PeerVisibility) async {
        config.visibility = visibility
        if isRunning {
            await dropInboundGuestsUnlessPublic()
            await publishPresenceIfVisible()
        }
        notifCont.yield(.snapshotChanged)
    }

    /// Ends all guest sessions once this node no longer offers Public access.
    private func dropInboundGuestsUnlessPublic() async {
        guard config.visibility != .publicOpen else { return }
        for key in publicGuests.filter({ $0.value.isInbound }).keys {
            await disconnectPeerImmediately(peerID: key)
        }
    }

    public func currentConfig() -> P2PNodeConfig {
        config
    }

    // MARK: - Trust Actions (User-Initiated)

    /// Create a single-use auto-approve invite URI (`aftertalk://peer/aft1...?invite=<token>`).
    public func createInviteURI(
        permissions: PeerPermissions = .defaultTrusted,
        shareOverrides: [String: AFPShareAccessLevel] = [:],
        expiresIn: TimeInterval = 7 * 24 * 3600
    ) -> (uri: String, token: OneTimeInviteToken) {
        let token = trustStore.createOneTimeInvite(
            permissions: permissions,
            shareOverrides: shareOverrides,
            expiresIn: expiresIn
        )
        let uri = identity.inviteURI(token: token.token, displayName: config.displayName)
        return (uri, token)
    }

    /// Send a signed, sealed Trust Request to a peer specified by Peer Code (`aft1...`), Invite URI, or Directory card.
    @discardableResult
    public func sendTrustRequest(
        peerReference: String,
        note: String = "",
        permissions: PeerPermissions = .defaultTrusted
    ) async throws -> PendingTrustRequest {
        let parsed = try NodeIdentity.parsePeerReference(peerReference)
        guard parsed.peerID != identity.peerID else {
            throw P2PIdentityError.invalidPeerCode("Cannot add your own peer code.")
        }

        // Look up encryption public key from parsed code, directory card, or trusted store
        let encPubHex: String
        let displayNameHint: String
        let zoneHint: String
        if let enc = parsed.encryptionPublicKey {
            encPubHex = enc.p2pHexString
            let card = directoryCards[parsed.peerID]
            displayNameHint = parsed.displayNameHint ?? card?.displayName ?? NodeIdentity.fingerprint(forPeerID: parsed.peerID)
            zoneHint = card?.zoneName ?? ""
        } else if let card = directoryCards[parsed.peerID] {
            encPubHex = card.encryptionPublicKeyHex
            displayNameHint = parsed.displayNameHint ?? card.displayName
            zoneHint = card.zoneName
        } else {
            throw P2PIdentityError.invalidPeerCode("Peer code must include encryption key (use full aft1... code or Directory entry).")
        }

        return try await sendTrustRequest(
            peerID: parsed.peerID,
            encryptionPublicKeyHex: encPubHex,
            displayName: displayNameHint,
            zoneName: zoneHint,
            note: note,
            permissions: permissions,
            inviteToken: parsed.inviteToken,
            // A bare peer ID only works for peers listed in the Directory.
            viaDirectory: parsed.encryptionPublicKey == nil
        )
    }

    /// Sends a Trust Request to a peer known by its keys. `viaDirectory` tells the recipient that
    /// it was picked from the public Directory, which `.codesAndInvitesOnly` nodes refuse.
    @discardableResult
    public func sendTrustRequest(
        peerID: String,
        encryptionPublicKeyHex: String,
        displayName: String,
        zoneName: String = "",
        note: String = "",
        permissions: PeerPermissions = .defaultTrusted,
        inviteToken: String? = nil,
        viaDirectory: Bool = true
    ) async throws -> PendingTrustRequest {
        try requireSameVersion(peerID: peerID.lowercased())
        let req = trustStore.recordOutgoingRequest(
            peerID: peerID,
            encryptionPublicKeyHex: encryptionPublicKeyHex,
            displayName: displayName,
            zoneName: zoneName,
            note: note,
            permissions: permissions,
            inviteToken: inviteToken
        )

        // Subscribe to pairwise topic in anticipation of approval
        await subscribeOnce(topicTag: TrysteroTopics.pairwiseTopicHash(identity.peerID, peerID), since: nil)

        try await sendSealedInboxMessage(
            kind: .trustRequest,
            toPeerID: peerID,
            recipientEncPubHex: encryptionPublicKeyHex,
            note: note,
            inviteToken: inviteToken,
            viaDirectory: viaDirectory
        )
        notifCont.yield(.snapshotChanged)
        return req
    }

    /// Connect immediately to a Public directory peer as a restricted guest (no trust approval required).
    public func connectPublicGuest(peerID: String) async throws {
        let key = peerID.lowercased()
        try requireSameVersion(peerID: key)
        guard let card = directoryCards[key], card.isPublicOpen else {
            throw P2PIdentityError.invalidPeerCode("Peer is not advertising Public access.")
        }
        publicGuests[key] = PublicGuest(
            encryptionPublicKeyHex: card.encryptionPublicKeyHex,
            displayName: card.displayName,
            isInbound: false
        )
        await subscribeOnce(topicTag: TrysteroTopics.pairwiseTopicHash(identity.peerID, key), since: nil)
        try await sendSealedInboxMessage(
            kind: .publicHello,
            toPeerID: key,
            recipientEncPubHex: card.encryptionPublicKeyHex,
            note: "",
            inviteToken: nil
        )
        await initiatePeerConnection(
            peerID: key,
            encryptionPublicKeyHex: card.encryptionPublicKeyHex,
            displayName: card.displayName,
            isPublicGuest: true
        )
        notifCont.yield(.snapshotChanged)
    }

    /// Approve a pending incoming Trust Request, notify the requester, and open the encrypted P2P tunnel.
    @discardableResult
    public func approveRequest(
        peerID: String,
        permissions: PeerPermissions? = nil,
        shareOverrides: [String: AFPShareAccessLevel] = [:]
    ) async throws -> TrustedPeerRecord? {
        guard let peer = trustStore.approveIncoming(peerID: peerID, permissions: permissions, shareOverrides: shareOverrides) else {
            return nil
        }
        await subscribeOnce(topicTag: TrysteroTopics.pairwiseTopicHash(identity.peerID, peer.peerID), since: nil)
        if peer.permissions.allowRouterBridge {
            await reconcileAutoLANBridge()
        }
        try? await sendSealedInboxMessage(
            kind: .trustAccepted,
            toPeerID: peer.peerID,
            recipientEncPubHex: peer.encryptionPublicKeyHex,
            note: "",
            inviteToken: nil
        )
        await initiatePeerConnection(
            peerID: peer.peerID,
            encryptionPublicKeyHex: peer.encryptionPublicKeyHex,
            displayName: peer.displayName,
            isPublicGuest: false
        )
        notifCont.yield(.snapshotChanged)
        return peer
    }

    public func ignoreRequest(peerID: String) {
        trustStore.ignoreIncoming(peerID: peerID)
        notifCont.yield(.snapshotChanged)
    }

    public func cancelOutgoingRequest(peerID: String) {
        trustStore.cancelOutgoingRequest(peerID: peerID)
        notifCont.yield(.snapshotChanged)
    }

    /// Disconnects an active P2P session without revoking trust, tearing down
    /// its WebRTC transport, router port, and active AFP sessions cleanly.
    public func disconnectPeer(peerID: String) async {
        let key = peerID.lowercased()
        if inMemoryPeerNetwork == nil, let session = activeSessions[key] {
            // Tell the peer this is deliberate; it would otherwise try to reconnect.
            await publishSignal(
                PairwiseSignalMessage(kind: .bye, fromPeerID: identity.peerID, sessionNonce: session.sessionNonce),
                to: key,
                encryptionPublicKeyHex: session.encryptionPublicKeyHex
            )
        }
        await disconnectPeerImmediately(peerID: key)
        notifCont.yield(.snapshotChanged)
    }

    /// Revoke trust for a peer: immediately closes P2P tunnel, detaches router port,
    /// disconnects active AFP sessions, and sends a sealed `trust_revoked` notice.
    public func revokePeer(peerID: String) async {
        let key = peerID.lowercased()
        let existing = trustStore.trustedPeer(for: key)
        trustStore.removeTrustedPeer(peerID: key)
        await disconnectPeerImmediately(peerID: key)
        if existing?.permissions.allowRouterBridge == true {
            await reconcileAutoLANBridge()
        }
        if let existing {
            try? await sendSealedInboxMessage(
                kind: .trustRevoked,
                toPeerID: key,
                recipientEncPubHex: existing.encryptionPublicKeyHex,
                note: "",
                inviteToken: nil
            )
            notifCont.yield(.peerRevoked(peerID: key, displayName: existing.displayName))
        }
        notifCont.yield(.snapshotChanged)
    }

    /// Permanently block a peer: revokes + drops all future requests/packets silently.
    public func blockPeer(peerID: String, displayName: String = "") async {
        let key = peerID.lowercased()
        let existing = trustStore.trustedPeer(for: key)
        trustStore.blockPeer(peerID: key, displayName: displayName)
        await disconnectPeerImmediately(peerID: key)
        if existing?.permissions.allowRouterBridge == true {
            await reconcileAutoLANBridge()
        }
        if let existing {
            try? await sendSealedInboxMessage(
                kind: .trustRevoked,
                toPeerID: key,
                recipientEncPubHex: existing.encryptionPublicKeyHex,
                note: "",
                inviteToken: nil
            )
        }
        notifCont.yield(.snapshotChanged)
    }

    public func unblockPeer(peerID: String) {
        trustStore.unblockPeer(peerID: peerID)
        notifCont.yield(.snapshotChanged)
    }

    /// Live-update per-peer permissions (AppleShare, Printing, Router Bridge)
    /// without restarting the router or dropping other peers!
    public func updatePeerPermissions(peerID: String, _ mutate: @Sendable (inout PeerPermissions) -> Void) async {
        let key = peerID.lowercased()
        trustStore.updatePermissions(peerID: key, mutate)
        guard let updated = trustStore.trustedPeer(for: key) else { return }

        // If AppleShare was turned off, disconnect any active AFP sessions for this peer immediately
        if !updated.permissions.allowAppleShare, let server = attachedAFPServer {
            await server.disconnectPeer(peerID: key)
        }

        let newPolicy = updated.permissions.toRouterPolicy(isPublicGuest: false)
        await datagramService.updatePeerPolicy(peerID: key, policy: newPolicy)

        // Ensure auto-LAN bridge starts when first peer enables Bridge, or tears down when last disables it.
        if updated.permissions.allowRouterBridge {
            await reconcileAutoLANBridge()
        }

        if let session = activeSessions[key] {
            let expectedNonce = session.sessionNonce
            let gen = lifecycleGeneration
            let peerGen = peerLifecycleGenerations[key] ?? 0
            if let routerPort = session.routerPort {
                await routerPort.updatePolicy(newPolicy)
                if let router = effectiveRouter {
                    if updated.permissions.allowRouterBridge {
                        await router.updatePortPolicy(id: routerPort.id, policy: newPolicy)
                    } else {
                        await detachPeerRouterPort(portID: routerPort.id, fallbackRouter: router)
                        if var latest = activeSessions[key], latest.sessionNonce == expectedNonce {
                            latest.routerPort = nil
                            activeSessions[key] = latest
                        }
                    }
                }
            } else if updated.permissions.allowRouterBridge, let router = effectiveRouter {
                let port = makeRouterPort(for: session, policy: newPolicy, router: router)
                if await attachPeerRouterPort(
                    port,
                    forPeerKey: key,
                    to: router,
                    expectedLifecycleGen: gen,
                    expectedPeerGen: peerGen
                ) {
                    // Re-read `activeSessions[key]` after `await` so a concurrent disconnect,
                    // revoke, or reconnect is never resurrected or clobbered.
                    if var latest = activeSessions[key],
                       latest.sessionNonce == expectedNonce,
                       latest.routerPort == nil,
                       isRunning,
                       lifecycleGeneration == gen,
                       (peerLifecycleGenerations[key] ?? 0) == peerGen {
                        latest.routerPort = port
                        activeSessions[key] = latest
                    } else {
                        await detachPeerRouterPort(portID: port.id, fallbackRouter: router)
                    }
                }
            }
        }

        if !updated.permissions.allowRouterBridge {
            await reconcileAutoLANBridge()
        } else {
            notifCont.yield(.snapshotChanged)
        }
    }

    /// Set a per-share override (`Default`/nil, `Hidden`, `Read-Only`, `Read & Write`) for a Trusted Peer.
    public func setShareOverride(peerID: String, shareName: String, level: AFPShareAccessLevel?) async {
        let key = peerID.lowercased()
        trustStore.setShareOverride(peerID: key, shareName: shareName, level: level)
        // If downgraded to Hidden, drop active AFP sessions for this peer so open handles don't linger
        if level == .hidden, let server = attachedAFPServer {
            await server.disconnectPeer(peerID: key)
        }
        notifCont.yield(.snapshotChanged)
    }

    /// Replaces every trusted link that is down now, without waiting for its next scheduled
    /// attempt (called on sleep/wake or network switch). Links that survived the change are kept;
    /// ICE consent checks (RFC 7675) report the others as failed within about 30 seconds, and
    /// `recoverLinks` then replaces those too.
    public func restartAllTransports() async {
        linkFailures.removeAll()
        await recoverLinks(grace: .zero)
    }

    /// Looks after links that are not up: replaces failed trusted ones and those whose offer
    /// nobody answered, with growing pauses, and drops guests that failed or never connected.
    /// In-memory links have no failure state.
    func recoverLinks(
        grace: Duration = P2PManager.linkFailureGrace,
        guestTimeout: Duration = P2PManager.guestConnectTimeout,
        offerLifetime: Duration = P2PManager.offerLifetime
    ) async {
        guard inMemoryPeerNetwork == nil else { return }
        for key in Array(activeSessions.keys) {
            guard isRunning, let session = activeSessions[key] else { continue }
            let state = await session.linkFanout.connectionState()
            guard activeSessions[key]?.sessionNonce == session.sessionNonce else { continue }
            let now = ContinuousClock.now
            switch state {
            case .connectedDirect, .connectedRelayed:
                linkFailures.removeValue(forKey: key)
                await announceLinkIfUp(peerID: key)
            case .connecting:
                if session.isPublicGuest {
                    if now - session.startedAt > guestTimeout { await disconnectPeerImmediately(peerID: key) }
                    continue
                }
                // Relays do not store offers (kind 20000 is ephemeral, NIP-01), and ICE starts its
                // failure timer only once an answer arrives. An offer that got lost, or that a peer
                // missed because it was offline, would leave this link connecting forever.
                guard let offer = pendingWebRTCTransports[key], offer.nonce == session.sessionNonce,
                      offer.isOfferer, !offer.answered else { continue }
                if offer.reachedRelay {
                    guard now - offer.createdAt > offerLifetime,
                          now >= linkFailures[key]?.nextAttempt ?? now else { continue }
                } else {
                    guard await signaling.connectedRelayCount() > 0,
                          activeSessions[key]?.sessionNonce == session.sessionNonce,
                          pendingWebRTCTransports[key]?.answered == false else { continue }
                }
                await offerAgain(to: key, after: linkFailures[key] ?? LinkFailure(nextAttempt: now))
            case .offline, .natBlockedTurnNeeded, .incompatible:
                let failure = linkFailures[key] ?? LinkFailure(nextAttempt: now + grace)
                if now < failure.nextAttempt {
                    linkFailures[key] = failure
                } else if session.isPublicGuest {
                    await disconnectPeerImmediately(peerID: key)
                } else {
                    await offerAgain(to: key, after: failure)
                }
            }
        }
    }

    /// Replaces the link to a trusted peer that is down or was never answered, and sets the time
    /// before which that is not done again: 10 s, 20 s, 40 s ... up to 5 minutes.
    private func offerAgain(to key: String, after previous: LinkFailure) async {
        guard let peer = trustStore.trustedPeer(for: key) else {
            await disconnectPeerImmediately(peerID: key)
            return
        }
        var failure = previous
        failure.attempts += 1
        failure.nextAttempt = .now + .seconds(min(300, 5 << min(failure.attempts, 6)))
        linkFailures[key] = failure
        p2pLogger.info("Link to \(key.prefix(12)) is not up; offering again (attempt \(failure.attempts))")
        await replaceLink(
            peerID: key,
            encryptionPublicKeyHex: peer.encryptionPublicKeyHex,
            displayName: peer.displayName,
            isPublicGuest: false
        )
    }

    /// Discards a peer's link and sends a fresh offer.
    private func replaceLink(
        peerID key: String,
        encryptionPublicKeyHex: String,
        displayName: String,
        isPublicGuest: Bool
    ) async {
        if let pending = pendingWebRTCTransports.removeValue(forKey: key) {
            await pending.transport.close()
        }
        if let session = activeSessions.removeValue(forKey: key) {
            await teardownSession(session)
        }
        await launchPeerConnection(
            peerID: key,
            encryptionPublicKeyHex: encryptionPublicKeyHex,
            displayName: displayName,
            isPublicGuest: isPublicGuest
        )
    }

    // MARK: - Snapshot

    public func snapshot() async -> P2PSnapshot {
        var states: [String: PeerConnectionState] = [:]
        var aliases: [String: [NetworkRangeAlias]] = [:]
        var guests: [String] = []
        var priorityStats = await datagramService.gameModeQueueStats()

        for (pid, session) in activeSessions {
            states[pid] = await session.linkFanout.connectionState()
            if let port = session.routerPort {
                aliases[pid] = await port.activeAliases()
                priorityStats = priorityStats + (await port.gameModeQueueStats())
            }
            let origin: AFPSessionOrigin = session.isPublicGuest
                ? .p2pPublicGuest(peerID: session.peerID, displayName: session.displayName)
                : .p2pTrusted(peerID: session.peerID, displayName: session.displayName)
            peerOriginTable.setOrigin(origin, for: pid)
            if session.isPublicGuest {
                guests.append(pid)
            }
        }
        for (pid, pending) in pendingWebRTCTransports where states[pid] == nil {
            states[pid] = await pending.transport.connectionState()
        }
        for (pid, problem) in versionTracker.problems where states[pid]?.isConnected != true {
            states[pid] = .incompatible(problem)
        }

        let now = Date()
        let freshDir = directoryCards.values
            .filter { now.timeIntervalSince($0.seenAt) <= Self.directoryTTLSeconds && $0.peerID != identity.peerID }
            .sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }

        if let autoRouter = autoManagedRouter {
            await refreshAutoBridgeStatusFromRouter(autoRouter)
        } else if let userRouter = userAttachedRouter {
            let rSnap = await userRouter.snapshot()
            autoBridgeStatus = P2PAutoLANBridgeStatus(
                state: .usingUserRouter,
                autoEnabled: config.autoLANBridge.enabled,
                bridgedInterfaces: rSnap.ports.filter { !$0.kind.isExterior }.map(\.interface),
                joinedExistingRouter: false,
                detail: nil
            )
        }

        let relays = await signaling.relayStatuses()
        let connectedCount = await signaling.connectedRelayCount()
        return P2PSnapshot(
            isRunning: isRunning,
            peerID: identity.peerID,
            peerCode: identity.peerCode,
            fingerprint: identity.fingerprint,
            virtualNetwork: identity.defaultVirtualNetwork,
            visibility: config.visibility,
            connectedRelayCount: connectedCount,
            relayStatuses: relays,
            trustedPeers: trustStore.trustedPeers,
            incomingRequests: trustStore.incomingRequests,
            outgoingRequests: trustStore.outgoingRequests,
            blockedPeers: trustStore.blockedPeers,
            directoryPeers: freshDir,
            connectionStates: states,
            activeAliases: aliases,
            activeGuestPeerIDs: guests,
            ddpPriorityStats: priorityStats,
            autoLANBridgeStatus: autoBridgeStatus
        )
    }

    // MARK: - Signaling Event Handling

    private func handleSignalingEvent(_ event: SignalingEvent) async {
        guard isRunning else { return }

        // 1. Public Directory presence card
        if event.topicTag == TrysteroTopics.directoryTopicHash {
            await handleDirectoryEvent(event.content)
            return
        }

        // 2. Personal Sealed Trust Inbox
        if event.topicTag == TrysteroTopics.inboxTag(for: identity.peerID) {
            await handleInboxEvent(event.content)
            return
        }

        // 3. Pairwise signaling topic (Trusted Peer or active Public Guest)
        for peer in trustStore.trustedPeers {
            if event.topicTag == TrysteroTopics.pairwiseTopicHash(identity.peerID, peer.peerID) {
                await handlePairwiseEvent(
                    peerID: peer.peerID,
                    encryptionPublicKeyHex: peer.encryptionPublicKeyHex,
                    displayName: peer.displayName,
                    isPublicGuest: false,
                    content: event.content
                )
                return
            }
        }

        for session in activeSessions.values where session.isPublicGuest {
            if event.topicTag == TrysteroTopics.pairwiseTopicHash(identity.peerID, session.peerID) {
                await handlePairwiseEvent(
                    peerID: session.peerID,
                    encryptionPublicKeyHex: session.encryptionPublicKeyHex,
                    displayName: session.displayName,
                    isPublicGuest: true,
                    content: event.content
                )
                return
            }
        }

        for (guestPeerID, info) in publicGuests where activeSessions[guestPeerID] == nil {
            if event.topicTag == TrysteroTopics.pairwiseTopicHash(identity.peerID, guestPeerID) {
                await handlePairwiseEvent(
                    peerID: guestPeerID,
                    encryptionPublicKeyHex: info.encryptionPublicKeyHex,
                    displayName: info.displayName,
                    isPublicGuest: true,
                    content: event.content
                )
                return
            }
        }
    }

    private func handleDirectoryEvent(_ content: String) async {
        guard let data = content.data(using: .utf8),
              let card = try? JSONDecoder().decode(SignedDirectoryCard.self, from: data) else {
            return
        }
        guard card.peerID != identity.peerID else { return }
        guard !trustStore.isBlocked(card.peerID) else { return }
        guard card.verify(minPowDifficulty: min(config.powDifficulty, 8), maxAgeSeconds: 300) else { return }

        let dirCard = card.toDirectoryPeerCard(seenAt: Date())
        let isNewPeer = (directoryCards[dirCard.peerID] == nil)
        directoryCards[dirCard.peerID] = dirCard
        recordPeerVersion(card.version, peerID: dirCard.peerID)
        if directoryCards.count > Self.directoryMaxEntries {
            let sorted = directoryCards.values.sorted { $0.seenAt > $1.seenAt }
            directoryCards = Dictionary(uniqueKeysWithValues: sorted.prefix(Self.directoryMaxEntries).map { ($0.peerID, $0) })
        }

        // Ephemeral NIP-01 kind 20000 events are not retained by relays, so when a
        // brand-new peer joins the Directory, reply once (rate-limited to 0.5s, or
        // deferred once if we just published) so late-joining peers discover each
        // other immediately regardless of startup ordering.
        if isNewPeer, (config.visibility == .discoverable || config.visibility == .publicOpen) {
            let elapsed = Date().timeIntervalSince(lastPresencePublishAt)
            if elapsed >= 0.5 {
                await publishPresenceIfVisible()
            } else if pendingPresenceReplyTask == nil {
                let delayMs = max(50, Int((0.55 - elapsed) * 1000))
                pendingPresenceReplyTask = Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(delayMs))
                    guard !Task.isCancelled, let self else { return }
                    await self.flushPendingPresenceReply()
                }
            }
        }

        // Update lastSeen for trusted peers and initiate connection if offline
        if let trusted = trustStore.trustedPeer(for: dirCard.peerID) {
            trustStore.touchLastSeen(peerID: trusted.peerID, displayName: dirCard.displayName, zoneName: dirCard.zoneName)
            if activeSessions[trusted.peerID] == nil, dirCard.versionProblem == nil {
                await launchPeerConnection(
                    peerID: trusted.peerID,
                    encryptionPublicKeyHex: trusted.encryptionPublicKeyHex,
                    displayName: trusted.displayName,
                    isPublicGuest: false
                )
            }
        }
        notifCont.yield(.snapshotChanged)
    }

    private func handleInboxEvent(_ content: String) async {
        guard let sealed = Data(base64Encoded: content),
              let plaintext = try? identity.unseal(sealed),
              let envelope = try? JSONDecoder().decode(P2PInboxEnvelope.self, from: plaintext),
              envelope.fromPeerID != identity.peerID, !trustStore.isBlocked(envelope.fromPeerID) else {
            return
        }
        if envelope.kind == P2PVersionNotice.kind {
            await handleVersionNotice(plaintext)
            return
        }
        guard envelope.version == P2PProtocol.version else {
            // Unauthenticated: answer it, but believe nothing it says.
            if let encHex = envelope.fromEncryptionPublicKeyHex {
                await sendVersionNotice(to: envelope.fromPeerID, encryptionPublicKeyHex: encHex, peerVersion: envelope.version)
            }
            return
        }
        guard let msg = try? JSONDecoder().decode(SignedInboxMessage.self, from: plaintext) else { return }
        guard msg.verify(recipientPeerID: identity.peerID, minRequestPowDifficulty: min(config.powDifficulty, 8)) else {
            return
        }
        recordPeerVersion(msg.version, peerID: msg.fromPeerID)
        // Handle each message once (§3.4). A `public_hello` is short-lived and never stored, so
        // memory is enough for it.
        if msg.kind == .publicHello {
            guard markSignalHandled(Data(msg.signatureHex.lowercased().utf8), from: msg.fromPeerID) else { return }
        } else {
            guard trustStore.markInboxMessageHandled(
                peerID: msg.fromPeerID,
                timestamp: msg.timestamp,
                signatureHex: msg.signatureHex
            ) else { return }
        }

        switch msg.kind {
        case .trustRequest:
            let outcome = trustStore.recordIncomingRequest(
                peerID: msg.fromPeerID,
                encryptionPublicKeyHex: msg.fromEncryptionPublicKeyHex,
                displayName: msg.displayName,
                zoneName: msg.zoneName,
                note: msg.note,
                inviteToken: msg.inviteToken,
                privacyPolicy: config.privacyPolicy,
                viaDirectory: msg.viaDirectory == true
            )
            switch outcome {
            case .queued(let req):
                notifCont.yield(.incomingTrustRequest(req))
                notifCont.yield(.snapshotChanged)
            case .autoApprovedByInvite(let peer):
                await subscribeOnce(topicTag: TrysteroTopics.pairwiseTopicHash(identity.peerID, peer.peerID), since: nil)
                if peer.permissions.allowRouterBridge {
                    await reconcileAutoLANBridge()
                }
                try? await sendSealedInboxMessage(
                    kind: .trustAccepted,
                    toPeerID: peer.peerID,
                    recipientEncPubHex: peer.encryptionPublicKeyHex,
                    note: "",
                    inviteToken: nil
                )
                await launchPeerConnection(
                    peerID: peer.peerID,
                    encryptionPublicKeyHex: peer.encryptionPublicKeyHex,
                    displayName: peer.displayName,
                    isPublicGuest: false
                )
                notifCont.yield(.trustAutoApproved(peer))
                notifCont.yield(.snapshotChanged)
            case .alreadyTrusted(let peer):
                try? await sendSealedInboxMessage(
                    kind: .trustAccepted,
                    toPeerID: peer.peerID,
                    recipientEncPubHex: peer.encryptionPublicKeyHex,
                    note: "",
                    inviteToken: nil
                )
            case .ignored:
                break
            }

        case .trustAccepted:
            if let peer = trustStore.markOutgoingAccepted(
                peerID: msg.fromPeerID,
                encryptionPublicKeyHex: msg.fromEncryptionPublicKeyHex,
                displayName: msg.displayName,
                zoneName: msg.zoneName
            ) {
                await subscribeOnce(topicTag: TrysteroTopics.pairwiseTopicHash(identity.peerID, peer.peerID), since: nil)
                if peer.permissions.allowRouterBridge {
                    await reconcileAutoLANBridge()
                }
                await launchPeerConnection(
                    peerID: peer.peerID,
                    encryptionPublicKeyHex: peer.encryptionPublicKeyHex,
                    displayName: peer.displayName,
                    isPublicGuest: false
                )
                notifCont.yield(.trustAccepted(peer))
                notifCont.yield(.snapshotChanged)
            }

        case .trustRevoked:
            if let existing = trustStore.trustedPeer(for: msg.fromPeerID) {
                await disconnectPeerImmediately(peerID: msg.fromPeerID)
                notifCont.yield(.peerRevoked(peerID: existing.peerID, displayName: existing.displayName))
                notifCont.yield(.snapshotChanged)
            }

        case .publicHello:
            guard config.visibility == .publicOpen else { return }
            let key = msg.fromPeerID
            if let trusted = trustStore.trustedPeer(for: key) {
                // Never downgrade a trusted peer to a guest.
                await launchPeerConnection(
                    peerID: key,
                    encryptionPublicKeyHex: trusted.encryptionPublicKeyHex,
                    displayName: trusted.displayName,
                    isPublicGuest: false
                )
                return
            }
            guard publicGuests[key] != nil
                    || publicGuests.values.count(where: \.isInbound) < Self.maxInboundGuests else {
                p2pLogger.info("Refusing guest \(key.prefix(12)): \(Self.maxInboundGuests) guests are connected")
                return
            }
            let guestName = msg.displayName.isEmpty ? "Guest" : msg.displayName
            publicGuests[key] = PublicGuest(
                encryptionPublicKeyHex: msg.fromEncryptionPublicKeyHex,
                displayName: guestName,
                isInbound: true
            )
            await subscribeOnce(topicTag: TrysteroTopics.pairwiseTopicHash(identity.peerID, key), since: nil)
            await launchPeerConnection(
                peerID: key,
                encryptionPublicKeyHex: msg.fromEncryptionPublicKeyHex,
                displayName: guestName,
                isPublicGuest: true
            )
            notifCont.yield(.snapshotChanged)
        }
    }

    // MARK: - Protocol Version Check (`docs/P2P_PROTOCOL.md` §3.0)

    /// Records the version a peer proved to have, and reports a mismatch once if this side wants
    /// to reach the peer.
    private func recordPeerVersion(_ version: Int, peerID: String) {
        let trusted = trustStore.trustedPeer(for: peerID)
        let request = trustStore.outgoingRequests.first { $0.peerID == peerID }
        guard version != P2PProtocol.version else {
            versionTracker.forget(peerID: peerID)
            return
        }
        guard trusted != nil || request != nil || publicGuests[peerID]?.isInbound == false,
              let problem = versionTracker.record(version: version, peerID: peerID) else { return }
        let name = trusted?.displayName ?? request?.displayName ?? directoryCards[peerID]?.displayName
            ?? NodeIdentity.fingerprint(forPeerID: peerID)
        notifCont.yield(.peerIncompatible(peerID: peerID, displayName: name, problem: problem))
        notifCont.yield(.snapshotChanged)
    }

    /// Called before each attempt to reach a peer. Refuses one that is listed with another
    /// version, and lets an earlier answer from an unlisted one be reported again.
    private func requireSameVersion(peerID: String) throws {
        if let problem = directoryCards[peerID]?.versionProblem {
            throw P2PIdentityError.incompatibleVersion(problem)
        }
        versionTracker.forget(peerID: peerID)
    }

    /// Learns from a peer's notice that it could not read a message of ours.
    private func handleVersionNotice(_ plaintext: Data) async {
        guard let notice = try? JSONDecoder().decode(P2PVersionNotice.self, from: plaintext),
              notice.verify(recipientPeerID: identity.peerID),
              notice.version != P2PProtocol.version,
              // A relay may deliver a notice again; it must not end a later visit.
              markSignalHandled(Data(notice.signatureHex.lowercased().utf8), from: notice.fromPeerID) else { return }
        recordPeerVersion(notice.version, peerID: notice.fromPeerID)
        // A visit to a Public peer ends here. Requests and trust stay: the peer may update.
        if publicGuests[notice.fromPeerID]?.isInbound == false {
            await disconnectPeerImmediately(peerID: notice.fromPeerID)
        }
    }

    /// Tells a peer on another version why its message had no effect.
    private func sendVersionNotice(to peerID: String, encryptionPublicKeyHex: String, peerVersion: Int) async {
        guard Data(canonicalPeerID: peerID) != nil,
              let encryptionKey = Data(p2pHexString: encryptionPublicKeyHex), encryptionKey.count == 32,
              versionNoticeLimiter.allows(peerID: peerID, peerVersion: peerVersion) else { return }
        do {
            let notice = try P2PVersionNotice(identity: identity, recipientPeerID: peerID)
            let sealed = try NodeIdentity.seal(
                plaintext: JSONEncoder().encode(notice), toRecipientEncryptionKey: encryptionKey
            )
            try await signaling.publish(
                topicTag: TrysteroTopics.inboxTag(for: peerID), content: sealed.base64EncodedString(), ephemeral: true
            )
        } catch {
            p2pLogger.warning("Failed to send a version notice to \(peerID.prefix(12)): \(error.localizedDescription)")
        }
    }

    /// Remembers a signal or hello from `peerID`.
    /// - Returns: false if it was handled before.
    private func markSignalHandled(_ identifier: Data, from peerID: String) -> Bool {
        let now = ContinuousClock.now
        var handled = (handledSignals[peerID] ?? [:]).filter { $0.value > now }
        let digest = Data(SHA256.hash(data: identifier))
        guard handled[digest] == nil, handled.count < Self.maxHandledSignalsPerPeer else { return false }
        // A signal dated up to the tolerance ahead stays acceptable for twice the tolerance.
        handled[digest] = now + .seconds(2 * PairwiseSignalMessage.maxAgeSeconds)
        handledSignals[peerID] = handled
        return true
    }

    private func publishSignal(
        _ signal: PairwiseSignalMessage,
        to peerID: String,
        encryptionPublicKeyHex: String
    ) async {
        guard let theirEnc = Data(p2pHexString: encryptionPublicKeyHex),
              let pairKey = try? identity.derivePairwiseKey(peerEncryptionPublicKey: theirEnc),
              let encrypted = try? signal.encrypt(with: pairKey) else { return }
        try? await signaling.publish(
            topicTag: TrysteroTopics.pairwiseTopicHash(identity.peerID, peerID),
            content: encrypted,
            ephemeral: true
        )
    }

    private func handlePairwiseEvent(
        peerID: String,
        encryptionPublicKeyHex: String,
        displayName: String,
        isPublicGuest: Bool,
        content: String
    ) async {
        guard let theirEncPub = Data(p2pHexString: encryptionPublicKeyHex),
              let pairKey = try? identity.derivePairwiseKey(peerEncryptionPublicKey: theirEncPub),
              let signal = try? PairwiseSignalMessage.decrypt(content, with: pairKey),
              signal.fromPeerID == peerID.lowercased(),
              signal.isFresh(),
              let sealed = Data(base64Encoded: content),
              // Every signal is sealed with a new AES-GCM nonce, so the same ciphertext twice is
              // a replay. The base64 text itself is not unique.
              markSignalHandled(sealed, from: peerID) else {
            return
        }
        recordPeerVersion(signal.version, peerID: signal.fromPeerID)
        guard signal.version == P2PProtocol.version else {
            await sendVersionNotice(
                to: signal.fromPeerID, encryptionPublicKeyHex: encryptionPublicKeyHex, peerVersion: signal.version
            )
            return
        }
        p2pLogger.debug("Pairwise signal \(signal.kind.rawValue) nonce=\(signal.sessionNonce) from \(peerID.prefix(12))")

        switch signal.kind {
        case .offer, .iceRestart:
            if inMemoryPeerNetwork != nil {
                if activeSessions[peerID] == nil {
                    await establishInMemorySession(
                        peerID: peerID,
                        encryptionPublicKeyHex: encryptionPublicKeyHex,
                        displayName: displayName,
                        isPublicGuest: isPublicGuest,
                        sessionNonce: signal.sessionNonce
                    )
                }
                return
            }

            guard let remoteSDP = signal.sdp, !remoteSDP.isEmpty else {
                p2pLogger.debug("Ignoring pairwise offer without SDP from \(peerID.prefix(12))")
                return
            }

            // Standard WebRTC glare resolution: higher peerID (impolite initiator) wins;
            // lower peerID (polite peer) yields and answers the initiator's offer.
            if let existing = pendingWebRTCTransports[peerID] {
                if existing.nonce == signal.sessionNonce && existing.answered {
                    return
                }
                if existing.isOfferer && !existing.answered {
                    let iAmInitiator = TrysteroTopics.isInitiator(localPeerID: identity.peerID, remotePeerID: peerID)
                    if iAmInitiator {
                        if ContinuousClock.now - existing.createdAt > Self.offerLifetime {
                            // The peer was offline when this offer was made.
                            await replaceLink(
                                peerID: peerID,
                                encryptionPublicKeyHex: encryptionPublicKeyHex,
                                displayName: displayName,
                                isPublicGuest: isPublicGuest
                            )
                            return
                        }
                        if let myOffer = existing.localOfferSDP {
                            let reOffer = PairwiseSignalMessage(
                                kind: .offer,
                                fromPeerID: identity.peerID,
                                sessionNonce: existing.nonce,
                                sdp: myOffer
                            )
                            if let enc = try? reOffer.encrypt(with: pairKey) {
                                try? await signaling.publish(
                                    topicTag: TrysteroTopics.pairwiseTopicHash(identity.peerID, peerID),
                                    content: enc,
                                    ephemeral: true
                                )
                            }
                        }
                        // Ignore polite peer's offer while our impolite offer is ready or still gathering ICE.
                        return
                    }
                }
                // Tear down superseded transport before answering the new offer
                await existing.transport.close()
                pendingWebRTCTransports.removeValue(forKey: peerID)
                if let old = activeSessions.removeValue(forKey: peerID) {
                    await teardownSession(old)
                }
            }

            let transport = WebRTCDataChannelTransport(
                localPeerID: identity.peerID,
                remotePeerID: peerID,
                sessionNonce: signal.sessionNonce,
                turnConfig: config.turnServer.isConfigured ? config.turnServer : nil,
                enableSTUN: enableSTUN
            )
            pendingWebRTCTransports[peerID] = PendingWebRTC(
                nonce: signal.sessionNonce,
                transport: transport,
                isOfferer: false,
                localOfferSDP: nil,
                answered: true
            )

            // Gathering ICE candidates can take seconds. Do it outside the signaling loop, so
            // that other peers' messages are not held up.
            Task {
                await self.answerOffer(
                    remoteSDP,
                    sessionNonce: signal.sessionNonce,
                    transport: transport,
                    peerID: peerID,
                    encryptionPublicKeyHex: encryptionPublicKeyHex,
                    displayName: displayName,
                    isPublicGuest: isPublicGuest
                )
            }

        case .answer:
            if inMemoryPeerNetwork != nil {
                if activeSessions[peerID] == nil {
                    await establishInMemorySession(
                        peerID: peerID,
                        encryptionPublicKeyHex: encryptionPublicKeyHex,
                        displayName: displayName,
                        isPublicGuest: isPublicGuest,
                        sessionNonce: signal.sessionNonce
                    )
                }
                return
            }

            guard let remoteSDP = signal.sdp, !remoteSDP.isEmpty,
                  var existing = pendingWebRTCTransports[peerID],
                  existing.nonce == signal.sessionNonce,
                  existing.isOfferer,
                  !existing.answered else {
                return
            }
            existing.answered = true
            pendingWebRTCTransports[peerID] = existing
            do {
                try await existing.transport.applyAnswerSDP(remoteSDP)
            } catch {
                p2pLogger.warning("Failed to apply WebRTC answer from \(peerID.prefix(12)): \(error.localizedDescription)")
            }

        case .candidate:
            if let cand = signal.candidate, let mid = signal.mid,
               let existing = pendingWebRTCTransports[peerID],
               existing.nonce == signal.sessionNonce {
                await existing.transport.addRemoteCandidate(candidate: cand, mid: mid)
            }

        case .bye:
            // Only for the session it was sent in; a late one must not end its successor.
            let current = activeSessions[peerID]?.sessionNonce ?? pendingWebRTCTransports[peerID]?.nonce
            guard signal.sessionNonce == current else { return }
            await disconnectPeerImmediately(peerID: peerID)
            notifCont.yield(.snapshotChanged)
        }
    }

    /// Answers a peer's offer on a transport already registered as pending.
    private func answerOffer(
        _ remoteSDP: String,
        sessionNonce: String,
        transport: WebRTCDataChannelTransport,
        peerID: String,
        encryptionPublicKeyHex: String,
        displayName: String,
        isPublicGuest: Bool
    ) async {
        do {
            let answerSDP = try await transport.acceptOfferAndCreateAnswerSDP(
                remoteSDP,
                gatherTimeoutMs: enableSTUN ? 2500 : 800
            )
            guard isRunning,
                  !trustStore.isBlocked(peerID),
                  (isPublicGuest || trustStore.trustedPeer(for: peerID) != nil),
                  pendingWebRTCTransports[peerID]?.nonce == sessionNonce else {
                await transport.close()
                if pendingWebRTCTransports[peerID]?.nonce == sessionNonce {
                    pendingWebRTCTransports.removeValue(forKey: peerID)
                }
                return
            }
            let reply = PairwiseSignalMessage(
                kind: .answer,
                fromPeerID: identity.peerID,
                sessionNonce: sessionNonce,
                sdp: answerSDP
            )
            await publishSignal(reply, to: peerID, encryptionPublicKeyHex: encryptionPublicKeyHex)
            guard isRunning,
                  !trustStore.isBlocked(peerID),
                  (isPublicGuest || trustStore.trustedPeer(for: peerID) != nil),
                  pendingWebRTCTransports[peerID]?.nonce == sessionNonce else {
                await transport.close()
                if pendingWebRTCTransports[peerID]?.nonce == sessionNonce {
                    pendingWebRTCTransports.removeValue(forKey: peerID)
                }
                return
            }
            await activateSession(
                peerID: peerID,
                encryptionPublicKeyHex: encryptionPublicKeyHex,
                displayName: displayName,
                isPublicGuest: isPublicGuest,
                sessionNonce: sessionNonce,
                link: transport
            )
        } catch {
            p2pLogger.warning("Failed to answer WebRTC offer from \(peerID.prefix(12)): \(error.localizedDescription)")
            await transport.close()
            if pendingWebRTCTransports[peerID]?.nonce == sessionNonce {
                pendingWebRTCTransports.removeValue(forKey: peerID)
            }
        }
    }

    // MARK: - Connection Establishment & Teardown

    /// Starts connecting to a peer. Creating a WebRTC offer takes up to 2.5 seconds, so it runs in
    /// its own task and does not hold up the caller, usually the signaling loop.
    private func launchPeerConnection(
        peerID: String,
        encryptionPublicKeyHex: String,
        displayName: String,
        isPublicGuest: Bool
    ) async {
        let connect: @Sendable () async -> Void = { [weak self] in
            await self?.initiatePeerConnection(
                peerID: peerID,
                encryptionPublicKeyHex: encryptionPublicKeyHex,
                displayName: displayName,
                isPublicGuest: isPublicGuest
            )
        }
        if inMemoryPeerNetwork != nil {
            await connect()
        } else {
            Task { await connect() }
        }
    }

    /// Ends the session of a guest that has become a trusted peer, so that the next one carries the
    /// trusted peer's permissions, bridge and AFP origin. All of them are fixed when a session starts.
    private func endGuestSession(peerID key: String) async {
        let wasGuest = publicGuests.removeValue(forKey: key) != nil
        guard wasGuest || activeSessions[key]?.isPublicGuest == true else { return }
        if let session = activeSessions[key], !session.isPublicGuest { return }
        if let pending = pendingWebRTCTransports.removeValue(forKey: key) {
            await pending.transport.close()
        }
        if let session = activeSessions[key], session.isPublicGuest {
            activeSessions.removeValue(forKey: key)
            await teardownSession(session)
        }
        await attachedAFPServer?.disconnectPeer(peerID: key)
    }

    private func initiatePeerConnection(
        peerID: String,
        encryptionPublicKeyHex: String,
        displayName: String,
        isPublicGuest: Bool
    ) async {
        let key = peerID.lowercased()
        guard isRunning else { return }
        if !isPublicGuest {
            await endGuestSession(peerID: key)
        }
        guard isRunning, activeSessions[key] == nil else { return }

        if inMemoryPeerNetwork != nil {
            let nonce = "mem-\(TrysteroTopics.pairwiseTopicHash(identity.peerID, key).prefix(12))"
            await establishInMemorySession(
                peerID: key,
                encryptionPublicKeyHex: encryptionPublicKeyHex,
                displayName: displayName,
                isPublicGuest: isPublicGuest,
                sessionNonce: nonce
            )
            // Also emit pairwise offer signal so the counterpart opens its side
            if let theirEnc = Data(p2pHexString: encryptionPublicKeyHex),
               let pairKey = try? identity.derivePairwiseKey(peerEncryptionPublicKey: theirEnc) {
                let sig = PairwiseSignalMessage(kind: .offer, fromPeerID: identity.peerID, sessionNonce: nonce)
                if let enc = try? sig.encrypt(with: pairKey) {
                    try? await signaling.publish(
                        topicTag: TrysteroTopics.pairwiseTopicHash(identity.peerID, key),
                        content: enc,
                        ephemeral: true
                    )
                }
            }
            return
        }

        // Standard WebRTC DataChannel offer over Nostr (libdatachannel)
        guard pendingWebRTCTransports[key] == nil else { return }
        let sessionNonce = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16))
        let transport = WebRTCDataChannelTransport(
            localPeerID: identity.peerID,
            remotePeerID: key,
            sessionNonce: sessionNonce,
            turnConfig: config.turnServer.isConfigured ? config.turnServer : nil,
            enableSTUN: enableSTUN
        )
        pendingWebRTCTransports[key] = PendingWebRTC(
            nonce: sessionNonce,
            transport: transport,
            isOfferer: true,
            localOfferSDP: nil,
            answered: false
        )

        do {
            let offerSDP = try await transport.createOfferSDP(gatherTimeoutMs: enableSTUN ? 2500 : 800)
            // Ensure we weren't superseded by a polite-peer yield while gathering ICE
            guard var cur = pendingWebRTCTransports[key], cur.nonce == sessionNonce else {
                await transport.close()
                return
            }
            cur.localOfferSDP = offerSDP
            pendingWebRTCTransports[key] = cur
            // Publishing without a relay succeeds silently; `recoverLinks` sends a new offer once
            // one is connected.
            if await signaling.connectedRelayCount() == 0, pendingWebRTCTransports[key]?.nonce == sessionNonce {
                pendingWebRTCTransports[key]?.reachedRelay = false
            }

            if let theirEnc = Data(p2pHexString: encryptionPublicKeyHex),
               let pairKey = try? identity.derivePairwiseKey(peerEncryptionPublicKey: theirEnc) {
                let offer = PairwiseSignalMessage(
                    kind: .offer,
                    fromPeerID: identity.peerID,
                    sessionNonce: sessionNonce,
                    sdp: offerSDP
                )
                if let enc = try? offer.encrypt(with: pairKey) {
                    try? await signaling.publish(
                        topicTag: TrysteroTopics.pairwiseTopicHash(identity.peerID, key),
                        content: enc,
                        ephemeral: true
                    )
                }
            }

            await activateSession(
                peerID: key,
                encryptionPublicKeyHex: encryptionPublicKeyHex,
                displayName: displayName,
                isPublicGuest: isPublicGuest,
                sessionNonce: sessionNonce,
                link: transport
            )
        } catch {
            p2pLogger.warning("Failed to create WebRTC offer for \(key.prefix(12)): \(error.localizedDescription)")
            await transport.close()
            if pendingWebRTCTransports[key]?.nonce == sessionNonce {
                pendingWebRTCTransports.removeValue(forKey: key)
            }
        }
    }

    private func establishInMemorySession(
        peerID: String,
        encryptionPublicKeyHex: String,
        displayName: String,
        isPublicGuest: Bool,
        sessionNonce: String
    ) async {
        let key = peerID.lowercased()
        guard let net = inMemoryPeerNetwork,
              isRunning,
              activeSessions[key] == nil,
              !inMemoryEstablishingPeers.contains(key) else { return }
        inMemoryEstablishingPeers.insert(key)
        defer { inMemoryEstablishingPeers.remove(key) }
        let link = await net.connect(localPeerID: identity.peerID, remotePeerID: key)
        await activateSession(
            peerID: key,
            encryptionPublicKeyHex: encryptionPublicKeyHex,
            displayName: displayName,
            isPublicGuest: isPublicGuest,
            sessionNonce: sessionNonce,
            link: link
        )
    }

    private func activateSession(
        peerID: String,
        encryptionPublicKeyHex: String,
        displayName: String,
        isPublicGuest: Bool,
        sessionNonce: String,
        link: any PeerChannelLink
    ) async {
        let key = peerID.lowercased()
        let gen = lifecycleGeneration
        let peerGen = peerLifecycleGenerations[key] ?? 0
        guard isRunning,
              !trustStore.isBlocked(key),
              (isPublicGuest || trustStore.trustedPeer(for: key) != nil) else {
            await link.close()
            return
        }

        // Tear down any superseded existing session for this peer before activating the replacement.
        if let superseded = activeSessions.removeValue(forKey: key) {
            await teardownSession(superseded)
        }

        guard isRunning,
              lifecycleGeneration == gen,
              (peerLifecycleGenerations[key] ?? 0) == peerGen,
              !trustStore.isBlocked(key),
              (isPublicGuest || trustStore.trustedPeer(for: key) != nil) else {
            await link.close()
            return
        }

        let perms = isPublicGuest
            ? PeerPermissions.publicGuest
            : (trustStore.trustedPeer(for: key)?.permissions ?? .defaultTrusted)
        let policy = perms.toRouterPolicy(isPublicGuest: isPublicGuest)

        let remotePub = Data(p2pHexString: key) ?? Data()
        let remoteVNet = remotePub.count == 32 ? NodeIdentity.defaultVirtualNetwork(for: remotePub) : 40001

        // Multiplex the single PeerChannelLink safely between P2PAppleTalkService and
        // dynamically attached/detached P2PRouterPort instances without AsyncStream contention.
        let fanout = PeerChannelLinkFanout(upstream: link)
        let serviceLink = fanout.makeSubscriber(replayControl: true)

        // Attach to standalone P2PAppleTalkService (always active for direct Chooser/AFP/PAP!)
        await datagramService.attachPeer(
            peerID: key,
            displayName: displayName,
            isPublicGuest: isPublicGuest,
            remoteVirtualNetwork: remoteVNet,
            policy: policy,
            link: serviceLink
        )

        var session = ActivePeerSession(
            peerID: key,
            displayName: displayName,
            encryptionPublicKeyHex: encryptionPublicKeyHex,
            isPublicGuest: isPublicGuest,
            sessionNonce: sessionNonce,
            linkFanout: fanout,
            serviceLink: serviceLink,
            routerPort: nil,
            remoteVirtualNetwork: remoteVNet,
            state: await fanout.connectionState()
        )

        guard isRunning,
              lifecycleGeneration == gen,
              (peerLifecycleGenerations[key] ?? 0) == peerGen,
              !trustStore.isBlocked(key),
              (isPublicGuest || trustStore.trustedPeer(for: key) != nil) else {
            await teardownSession(session)
            return
        }

        // Ensure safe `.softSeed` auto-LAN bridge is ready if this peer requires bridging and no router is running yet
        if !isPublicGuest, perms.allowRouterBridge, effectiveRouter == nil, config.autoLANBridge.enabled {
            await reconcileAutoLANBridge()
        }

        guard isRunning,
              lifecycleGeneration == gen,
              (peerLifecycleGenerations[key] ?? 0) == peerGen,
              !trustStore.isBlocked(key),
              (isPublicGuest || trustStore.trustedPeer(for: key) != nil) else {
            await teardownSession(session)
            return
        }

        // Dynamically hot-plug into AppleTalkRouter (user-managed or auto-started soft-seed) if Bridge Local Macs is enabled!
        if !isPublicGuest, perms.allowRouterBridge, let router = effectiveRouter {
            let port = makeRouterPort(for: session, policy: policy, router: router)
            if await attachPeerRouterPort(
                port,
                forPeerKey: key,
                to: router,
                expectedLifecycleGen: gen,
                expectedPeerGen: peerGen
            ) {
                session.routerPort = port
            }
        }

        guard isRunning,
              lifecycleGeneration == gen,
              (peerLifecycleGenerations[key] ?? 0) == peerGen,
              !trustStore.isBlocked(key),
              (isPublicGuest || trustStore.trustedPeer(for: key) != nil) else {
            await teardownSession(session)
            return
        }

        // If this peer session is running in standalone mode (no local P2PRouterPort attached),
        // announce our virtual network and AppleTalk zone on the reliable "ctrl" channel so a
        // remote peer with Local LAN Bridging enabled immediately advertises our zone and routes
        // Classic Mac Chooser/NBP/AFP/PAP traffic to our hosted services!
        if session.routerPort == nil {
            await sendStandaloneControlAnnouncement(on: fanout)
        }

        guard isRunning,
              lifecycleGeneration == gen,
              (peerLifecycleGenerations[key] ?? 0) == peerGen,
              !trustStore.isBlocked(key),
              (isPublicGuest || trustStore.trustedPeer(for: key) != nil) else {
            await teardownSession(session)
            return
        }

        if let racing = activeSessions.removeValue(forKey: key) {
            await teardownSession(racing)
        }

        activeSessions[key] = session
        let origin: AFPSessionOrigin = isPublicGuest
            ? .p2pPublicGuest(peerID: key, displayName: displayName)
            : .p2pTrusted(peerID: key, displayName: displayName)
        peerOriginTable.setOrigin(origin, for: key)
        trustStore.touchLastSeen(peerID: key)
        notifCont.yield(.snapshotChanged)
        await announceLinkIfUp(peerID: key)
        if activeSessions[key]?.isAnnounced == false {
            Task { [weak self] in await self?.awaitLink(peerID: key, sessionNonce: sessionNonce) }
        }
    }

    /// Sends `.peerConnected` once per session, as soon as its link carries data.
    private func announceLinkIfUp(peerID key: String) async {
        guard let session = activeSessions[key], !session.isAnnounced,
              await session.linkFanout.connectionState().isConnected,
              activeSessions[key]?.sessionNonce == session.sessionNonce,
              activeSessions[key]?.isAnnounced == false else { return }
        activeSessions[key]?.isAnnounced = true
        notifCont.yield(.peerConnected(
            peerID: key, displayName: session.displayName, relayed: session.linkFanout.isRelayed
        ))
        notifCont.yield(.snapshotChanged)
    }

    /// Watches a new link closely while it is being set up. After that, `recoverLinks` finds a link
    /// that comes up late, for example when an offline peer returns.
    private func awaitLink(peerID key: String, sessionNonce: String) async {
        let deadline = ContinuousClock.now + Self.guestConnectTimeout
        while isRunning, ContinuousClock.now < deadline,
              let session = activeSessions[key], session.sessionNonce == sessionNonce, !session.isAnnounced {
            try? await Task.sleep(for: .milliseconds(250))
            await announceLinkIfUp(peerID: key)
        }
    }

    /// Announces this standalone P2P node's virtual network and AppleTalk zone over the
    /// reliable `"ctrl"` channel so remote peers whose local AppleTalk LAN is bridged via
    /// `AppleTalkRouter` learn our zone and virtual network even when we do not bridge a LAN.
    private func sendStandaloneControlAnnouncement(on fanout: PeerChannelLinkFanout) async {
        let zone = config.zoneName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? RouterPortConfig.defaultZoneName
            : config.zoneName
        let hello = P2PControlMessage.hello(
            peerID: identity.peerID,
            displayName: config.displayName,
            zoneName: zone,
            virtualNetwork: identity.defaultVirtualNetwork,
            localNode: identity.defaultVirtualNode
        )
        let routeSync = P2PControlMessage.routesSync(routes: [
            P2PRouteAdvertisement(
                networkStart: identity.defaultVirtualNetwork,
                networkEnd: identity.defaultVirtualNetwork,
                distance: 1,
                zones: [zone]
            ),
        ])
        if let helloData = try? JSONEncoder().encode(hello) {
            try? await fanout.upstream.sendControl(helloData)
        }
        if let syncData = try? JSONEncoder().encode(routeSync) {
            try? await fanout.upstream.sendControl(syncData)
        }
    }

    private func makeRouterPort(
        for session: ActivePeerSession,
        policy: PortForwardingPolicy,
        router: AppleTalkRouter? = nil
    ) -> P2PRouterPort {
        let routerRef = router ?? effectiveRouter
        let portLink = session.linkFanout.makeSubscriber(replayControl: true)
        let selfPortID = "p2p-\(session.peerID.prefix(12).lowercased())"
        let peerKey = session.peerID.lowercased()
        let table = peerOriginTable
        let service = datagramService
        return P2PRouterPort(
            peerID: session.peerID,
            displayName: session.displayName,
            isPublicGuest: session.isPublicGuest,
            policy: policy,
            link: portLink,
            localPeerID: identity.peerID,
            localDisplayName: config.displayName,
            localZoneName: config.zoneName,
            localVirtualNetwork: identity.defaultVirtualNetwork,
            closesLinkOnClose: false,
            aliasRegistry: aliasRegistry,
            occupiedRangesProvider: {
                guard let routerRef else { return [] }
                // Exclude this P2PRouterPort's own previously installed ranges so repeated
                // `routesSync`/`routesDelta` updates never self-collide and ping-pong aliases
                // (`docs/P2P_PROTOCOL.md` §7.1).
                // Networks the standalone service gave other peers are taken as well.
                return await routerRef.usedNetworkRanges(excludingPortID: selfPortID)
                    + service.occupiedRanges(excludingPeer: peerKey)
            },
            onOwnedRangesChanged: { ranges in
                table.setPortRanges(ranges, for: peerKey)
            }
        )
    }

    /// Ranges routed by the active router, except those of `peerKey`'s own port.
    private func routerRanges(excludingPeer peerKey: String) async -> [AppleTalkNetworkRange] {
        guard let router = effectiveRouter else { return [] }
        return await router.usedNetworkRanges(excludingPortID: "p2p-\(peerKey.prefix(12))")
    }

    private func disconnectPeerImmediately(peerID: String) async {
        let key = peerID.lowercased()
        // Bump synchronously before any `await` so in-flight `activateSession` or
        // `attachPeerRouterPort` calls for this peer abort and never resurrect a port.
        peerLifecycleGenerations[key, default: 0] &+= 1
        linkFailures.removeValue(forKey: key)
        if publicGuests.removeValue(forKey: key) != nil, trustStore.trustedPeer(for: key) == nil {
            let topic = TrysteroTopics.pairwiseTopicHash(identity.peerID, key)
            if subscribedTopics.remove(topic) != nil {
                await signaling.unsubscribe(topicTag: topic)
            }
        }
        if let pending = pendingWebRTCTransports.removeValue(forKey: key) {
            await pending.transport.close()
        }
        // Detach any router ports already registered (including mid-attach) for this peer.
        await detachTrackedRouterPorts(forPeerKey: key)
        if let session = activeSessions.removeValue(forKey: key) {
            await teardownSession(session)
            notifCont.yield(.peerDisconnected(peerID: key, displayName: session.displayName))
        }
        if let server = attachedAFPServer {
            await server.disconnectPeer(peerID: key)
        }
        if let net = inMemoryPeerNetwork {
            await net.disconnect(localPeerID: identity.peerID, remotePeerID: key)
        }
    }

    private func teardownSession(_ session: ActivePeerSession) async {
        peerOriginTable.remove(peerID: session.peerID)
        await datagramService.detachPeer(peerID: session.peerID)
        if let port = session.routerPort {
            await detachPeerRouterPort(portID: port.id)
        }
        await session.serviceLink.close()
        await session.linkFanout.close()
    }

    // MARK: - Signaling Helpers

    private func subscribeOnce(topicTag: String, since: Int64?) async {
        if subscribedTopics.insert(topicTag).inserted {
            await signaling.subscribe(topicTag: topicTag, since: since)
        }
    }

    private func flushPendingPresenceReply() async {
        pendingPresenceReplyTask = nil
        await publishPresenceIfVisible()
    }

    private func publishPresenceIfVisible() async {
        guard isRunning else { return }
        // Unlisted nodes NEVER publish anything to the public Directory!
        guard config.visibility == .discoverable || config.visibility == .publicOpen else { return }
        lastPresencePublishAt = Date()
        let mode = config.visibility == .publicOpen ? "public" : "approval"
        do {
            let card = try SignedDirectoryCard(
                identity: identity,
                displayName: config.displayName,
                zoneName: config.zoneName,
                note: config.note,
                accessMode: mode,
                services: config.advertisedServices,
                powDifficulty: config.powDifficulty
            )
            let data = try JSONEncoder().encode(card)
            if let str = String(data: data, encoding: .utf8) {
                try await signaling.publish(topicTag: TrysteroTopics.directoryTopicHash, content: str, ephemeral: true)
            }
        } catch {
            p2pLogger.warning("Failed to publish directory presence: \(error.localizedDescription)")
        }
    }

    private func sendSealedInboxMessage(
        kind: TrustInboxKind,
        toPeerID: String,
        recipientEncPubHex: String,
        note: String,
        inviteToken: String?,
        viaDirectory: Bool = false
    ) async throws {
        guard let recipientEncPub = Data(p2pHexString: recipientEncPubHex), recipientEncPub.count == 32 else {
            throw P2PIdentityError.invalidKeyLength
        }
        let msg = try SignedInboxMessage(
            kind: kind,
            identity: identity,
            recipientPeerID: toPeerID,
            displayName: config.displayName,
            zoneName: config.zoneName,
            note: note,
            inviteToken: inviteToken,
            viaDirectory: viaDirectory,
            powDifficulty: config.powDifficulty
        )
        let plaintext = try JSONEncoder().encode(msg)
        let sealed = try NodeIdentity.seal(plaintext: plaintext, toRecipientEncryptionKey: recipientEncPub)
        let b64 = sealed.base64EncodedString()
        // Retained (non-ephemeral) for trust requests & approvals so offline peers receive them on wake!
        let ephemeral = (kind == .publicHello)
        try await signaling.publish(topicTag: TrysteroTopics.inboxTag(for: toPeerID), content: b64, ephemeral: ephemeral)
    }

    private func periodicMaintenance(publishPresence: Bool) async {
        let now = Date()
        directoryCards = directoryCards.filter { now.timeIntervalSince($0.value.seenAt) <= Self.directoryTTLSeconds }
        let instant = ContinuousClock.now
        handledSignals = handledSignals.filter { _, signals in signals.values.contains { $0 > instant } }
        await recoverLinks()
        if publishPresence {
            await publishPresenceIfVisible()
        }
        notifCont.yield(.snapshotChanged)
    }

    // MARK: - Network Change / Sleep-Wake ICE Restart

    private func startNetworkPathMonitor() {
        #if canImport(Network)
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let sig = "\(path.status)-\(path.availableInterfaces.map(\.name).sorted().joined(separator: ","))"
            Task { await self?.handleNetworkPathChange(sig) }
        }
        monitor.start(queue: DispatchQueue(label: "com.codebutler.aftertalk.p2p.path"))
        self.pathMonitor = monitor
        #endif
    }

    private func stopNetworkPathMonitor() {
        #if canImport(Network)
        pathMonitor?.cancel()
        pathMonitor = nil
        #endif
    }

    private func handleNetworkPathChange(_ signature: String) async {
        #if canImport(Network)
        if let prev = lastPathSignature, prev != signature {
            p2pLogger.info("Network path changed (\(prev) -> \(signature)); checking peer links")
            await restartAllTransports()
        }
        lastPathSignature = signature
        #endif
    }
}

#else

/// Browser/WASI peer snapshot pushed from `scripts/wasm/demo/p2p-bridge.mjs`
/// (`NostrRelayPool` + `RTCPeerConnection` DataChannel + optional `BroadcastChannel`).
public struct WASIBrowserPeerInfo: Sendable, Equatable {
    public let peerID: String
    public let encryptionPublicKeyHex: String
    public let displayName: String
    public let zoneName: String
    public let transport: String
    public let relayed: Bool
    public let latencyMs: Int?
    public let txFrames: Int
    public let rxFrames: Int

    public init(
        peerID: String,
        encryptionPublicKeyHex: String = "",
        displayName: String,
        zoneName: String,
        transport: String,
        relayed: Bool = false,
        latencyMs: Int? = nil,
        txFrames: Int = 0,
        rxFrames: Int = 0
    ) {
        self.peerID = peerID.lowercased()
        self.encryptionPublicKeyHex = encryptionPublicKeyHex.lowercased()
        self.displayName = displayName
        self.zoneName = zoneName
        self.transport = transport
        self.relayed = relayed
        self.latencyMs = latencyMs
        self.txFrames = txFrames
        self.rxFrames = rxFrames
    }
}

/// Verified incoming Nostr Trust Inbox message delivered from `p2p-bridge.mjs` to WASI `P2PManager`.
public struct WASIIncomingInboxMessage: Sendable, Equatable {
    public let kind: String
    public let fromPeerID: String
    public let fromEncryptionPublicKeyHex: String
    public let displayName: String
    public let zoneName: String
    public let note: String
    public let inviteToken: String?
    /// The sender says it found this node in the public Directory.
    public let viaDirectory: Bool
    /// The version the peer is on, for `other_version` and `unsupported_version`.
    public let protocolVersion: Int
    /// For `other_version`: the message was pairwise encrypted, so it is from `fromPeerID`.
    public let isAuthenticated: Bool

    public init(
        kind: String,
        fromPeerID: String,
        fromEncryptionPublicKeyHex: String,
        displayName: String,
        zoneName: String,
        note: String = "",
        inviteToken: String? = nil,
        viaDirectory: Bool = false,
        protocolVersion: Int = P2PProtocol.version,
        isAuthenticated: Bool = false
    ) {
        self.protocolVersion = protocolVersion
        self.isAuthenticated = isAuthenticated
        self.viaDirectory = viaDirectory
        self.kind = kind
        self.fromPeerID = fromPeerID.lowercased()
        self.fromEncryptionPublicKeyHex = fromEncryptionPublicKeyHex.lowercased()
        self.displayName = displayName
        self.zoneName = zoneName
        self.note = note
        self.inviteToken = inviteToken
    }
}

/// Result returned by a WASI auto-bridge router factory pairing the started-ready
/// `AppleTalkRouter` with a cleanup closure that releases its `wasm0` frame tap.
public struct WASIAutoBridgeRouterHandle: Sendable {
    public let router: AppleTalkRouter
    public let cleanup: @Sendable () -> Void

    public init(router: AppleTalkRouter, cleanup: @escaping @Sendable () -> Void = {}) {
        self.router = router
        self.cleanup = cleanup
    }
}

/// Host bridge hooks installed by `WASIVNetBridge` on WASI so `P2PManager` drives
/// the real browser Nostr + WebRTC / `BroadcastChannel` P2P fabric and bridges `wasm0`
/// into `AppleTalkRouter` + `P2PRouterPort` with zero `#if os(WASI)` inside
/// `AfterTalkGUI/Services/P2PService.swift` (`docs/P2P_PROTOCOL.md` §4.3, §7.2).
public struct WASIP2PBridgeHooks: Sendable {
    public let onStart: @Sendable (String, String, String, String, [String], [String], [(peerID: String, encPubHex: String, displayName: String)]) -> Void
    public let onStop: @Sendable () -> Void
    public let onUpdateConfig: @Sendable (String, String, String, String, [String], [String]) -> Void
    public let onAcceptSignal: @Sendable (String) -> Void
    public let onActionJSON: @Sendable (String) -> Void
    /// Sends one raw Long-Header AppleTalk DDP datagram (`13...599` bytes) to `peerID`
    /// over its WebRTC `"ddp"` DataChannel or same-browser `BroadcastChannel` link.
    public let onSendDDP: @Sendable (String, Data) -> Void
    /// Sends one UTF-8 JSON `P2PControlMessage` payload to `peerID` over its reliable
    /// `"ctrl"` DataChannel or same-browser `BroadcastChannel` control stream.
    public let onSendControl: @Sendable (String, Data) -> Void
    /// Constructs an `AppleTalkRouter` bridging `wasm0` (`EtherTalkRouterPort` over a
    /// dedicated `QueuedFrameDevice` tap) for automatic safe `.softSeed` local LAN bridging.
    public let makeAutoBridgeRouter: (@Sendable (AppleTalkRouterConfig) async throws -> WASIAutoBridgeRouterHandle)?

    public init(
        onStart: @escaping @Sendable (String, String, String, String, [String], [String], [(peerID: String, encPubHex: String, displayName: String)]) -> Void,
        onStop: @escaping @Sendable () -> Void,
        onUpdateConfig: @escaping @Sendable (String, String, String, String, [String], [String]) -> Void,
        onAcceptSignal: @escaping @Sendable (String) -> Void,
        onActionJSON: @escaping @Sendable (String) -> Void,
        onSendDDP: @escaping @Sendable (String, Data) -> Void = { _, _ in },
        onSendControl: @escaping @Sendable (String, Data) -> Void = { _, _ in },
        makeAutoBridgeRouter: (@Sendable (AppleTalkRouterConfig) async throws -> WASIAutoBridgeRouterHandle)? = nil
    ) {
        self.onStart = onStart
        self.onStop = onStop
        self.onUpdateConfig = onUpdateConfig
        self.onAcceptSignal = onAcceptSignal
        self.onActionJSON = onActionJSON
        self.onSendDDP = onSendDDP
        self.onSendControl = onSendControl
        self.makeAutoBridgeRouter = makeAutoBridgeRouter
    }
}

/// `PeerChannelLink` implementation bridging one browser WebRTC DataChannel (`"ddp"` + `"ctrl"`)
/// or same-browser `BroadcastChannel` peer into WASI `PeerChannelLinkFanout`, `P2PRouterPort`,
/// and `P2PAppleTalkService` (`docs/P2P_PROTOCOL.md` §4.2, §4.3, §5, §6).
private final class WASIBrowserPeerChannelLink: PeerChannelLink, @unchecked Sendable {
    let peerID: String
    private let lock = NSLock()
    private var _isRelayed: Bool
    private var _latencyMs: Int?
    private var _isClosed = false

    let incomingDDP: AsyncStream<Data>
    let incomingControl: AsyncStream<Data>
    private let ddpCont: AsyncStream<Data>.Continuation
    private let ctrlCont: AsyncStream<Data>.Continuation

    var isRelayed: Bool {
        lock.withLock { _isRelayed }
    }

    init(peerID: String, isRelayed: Bool, latencyMs: Int?) {
        self.peerID = peerID.lowercased()
        self._isRelayed = isRelayed
        self._latencyMs = latencyMs
        let (dStream, dCont) = AsyncStream.makeStream(of: Data.self, bufferingPolicy: .bufferingNewest(2048))
        let (cStream, cCont) = AsyncStream.makeStream(of: Data.self)
        self.incomingDDP = dStream
        self.ddpCont = dCont
        self.incomingControl = cStream
        self.ctrlCont = cCont
    }

    /// Updates live direct/relayed and RTT telemetry pushed from `p2p-bridge.mjs`.
    func updateTelemetry(isRelayed: Bool, latencyMs: Int?) {
        lock.withLock {
            _isRelayed = isRelayed
            _latencyMs = latencyMs
        }
    }

    /// Feeds an inbound raw Long-Header DDP packet from JS into `incomingDDP`.
    func deliverDDP(_ payload: Data) {
        let closed = lock.withLock { _isClosed }
        guard !closed else { return }
        ddpCont.yield(payload)
    }

    /// Feeds an inbound UTF-8 JSON `P2PControlMessage` from JS into `incomingControl`.
    func deliverControl(_ payload: Data) {
        let closed = lock.withLock { _isClosed }
        guard !closed else { return }
        ctrlCont.yield(payload)
    }

    func connectionState() async -> PeerConnectionState {
        lock.withLock {
            if _isClosed { return .offline }
            return _isRelayed ? .connectedRelayed(latencyMs: _latencyMs) : .connectedDirect(latencyMs: _latencyMs)
        }
    }

    func sendDDP(_ payload: Data) async throws {
        let closed = lock.withLock { _isClosed }
        guard !closed else { throw PeerTransportError.closed }
        P2PManager.browserHooks?.onSendDDP(peerID, payload)
    }

    func sendControl(_ payload: Data) async throws {
        let closed = lock.withLock { _isClosed }
        guard !closed else { throw PeerTransportError.closed }
        P2PManager.browserHooks?.onSendControl(peerID, payload)
    }

    func restartICE() async {}

    func close() async {
        let shouldFinish = lock.withLock { () -> Bool in
            if _isClosed { return false }
            _isClosed = true
            return true
        }
        guard shouldFinish else { return }
        ddpCont.finish()
        ctrlCont.finish()
    }
}

/// Browser/WASI `P2PManager` actor orchestrating the full AfterTalk P2P lifecycle inside
/// WebAssembly:
/// - Real `TrustStore`, Nostr relay status, verified Directory cards, sealed Trust Inbox,
///   and single-use invite links
/// - Real `AppleTalkRouter` safe `.softSeed` local bridging on `wasm0` (`EtherTalkRouterPort`)
///   so booted System 6.0.8 / System 7.5.5 Classic Macs discover remote zones via ZIP/RTMP,
///   browse remote peers via NBP `BrRq -> FwdReq -> LkUp`, and exchange AFP/PAP/AEP/game DDP
///   with automatic `NetworkNumberRemapper` collision avoidance (Issue #397)
/// - Strict isolation invariants: `p2p <-> p2p` transit forbidden, `distance == 0 && nextIR == nil`
///   local-segment-only bridging, `P2PPacketPolicyFilter`, and strict `allowRouterBridge`
///   enforcement separating bridged trusted/room peers from standalone Public Guests
///   (`docs/P2P_PROTOCOL.md` §7.2, §7.3).
public actor P2PManager {
    private struct ActiveBrowserSession {
        let peerID: String
        var displayName: String
        var zoneName: String
        let transport: String
        /// `true` for same-browser `BroadcastChannel` tabs and explicit manual SDP room peers,
        /// which are local demo LAN peers allowed to bridge `wasm0` out of the box without
        /// relaxing Internet Nostr Public Guest isolation.
        let isLocalDemoRoomPeer: Bool
        let rawLink: WASIBrowserPeerChannelLink
        let linkFanout: PeerChannelLinkFanout
        var serviceLink: (any PeerChannelLink)?
        var routerPort: P2PRouterPort?
        let remoteVirtualNetwork: UInt16
    }

    public nonisolated(unsafe) static var browserHooks: WASIP2PBridgeHooks?
    public nonisolated(unsafe) static weak var activeInstance: P2PManager?

    public nonisolated let identity: NodeIdentity
    public nonisolated let trustStore: TrustStore
    public nonisolated let datagramService: P2PAppleTalkService
    private nonisolated let peerOriginTable = PeerOriginTable()

    /// Synchronous O(1) cache of standalone (non-router-bridged) peers' local
    /// AppleTalk networks so `WASIVirtualEnvironment.frameDevice`'s synchronous TX path can
    /// intercept packets targeting standalone peers without ever sending them onto `wasm0`.
    private final class StandaloneNetworkCache: @unchecked Sendable {
        private let lock = NSLock()
        private var peerRanges: [String: [AppleTalkNetworkRange]] = [:]
        /// Each peer's own network, which follows from its public key.
        private var ownRanges: [String: AppleTalkNetworkRange] = [:]

        /// Replaces the ranges a peer owns; an empty list removes the peer.
        func setRanges(_ ranges: [AppleTalkNetworkRange], own: AppleTalkNetworkRange?, for peerID: String) {
            lock.lock()
            peerRanges[peerID.lowercased()] = ranges.isEmpty ? nil : ranges
            ownRanges[peerID.lowercased()] = own
            lock.unlock()
        }

        func removePeer(_ peerID: String) {
            setRanges([], own: nil, for: peerID)
        }

        func removeAll() {
            lock.lock()
            peerRanges.removeAll()
            ownRanges.removeAll()
            lock.unlock()
        }

        var hasAnyPeers: Bool {
            lock.lock()
            defer { lock.unlock() }
            return !peerRanges.isEmpty
        }

        func contains(network: UInt16) -> Bool {
            guard network != 0 else { return false }
            lock.lock()
            defer { lock.unlock() }
            return peerRanges.values.contains { ranges in ranges.contains { $0.contains(network) } }
        }

        func containsOwn(network: UInt16) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return ownRanges.values.contains { $0.contains(network) }
        }
    }

    private nonisolated let standaloneNetworkCache = StandaloneNetworkCache()

    /// Shared by every `P2PRouterPort` this manager attaches, so simultaneous peers never get the
    /// same network alias (`docs/P2P_PROTOCOL.md` §7.1).
    private let aliasRegistry = NetworkAliasRegistry()
    private var config: P2PNodeConfig
    private let localInterfacesProvider: @Sendable () async -> [String]
    private var isRunning = false
    private var browserPeers: [String: WASIBrowserPeerInfo] = [:]
    private var activeSessions: [String: ActiveBrowserSession] = [:]
    private var preSessionDDP: [String: [Data]] = [:]
    private var preSessionControl: [String: [Data]] = [:]
    private var nostrDirectoryCards: [String: DirectoryPeerCard] = [:]
    private var versionTracker = P2PVersionTracker()
    private var versionNoticeLimiter = P2PVersionNoticeLimiter()
    /// Public peers the user chose to visit since the start.
    private var visitedPeerIDs: Set<String> = []
    private var nostrRelayStatuses: [SignalingRelayStatus] = []
    private var broadcastChannelReady = true
    private var webrtcReady = true
    private var activeGameLobbySockets: Set<UInt8> = []

    /// Explicitly user-managed `AppleTalkRouter` attached via `attachRouter(_:)`.
    /// `P2PManager` never modifies its ports or stops it when P2P disconnects or stops.
    private weak var userAttachedRouter: AppleTalkRouter?
    /// Internally auto-started safe `.softSeed` `AppleTalkRouter` bridging `wasm0` on WASI.
    private var autoManagedRouter: AppleTalkRouter?
    private var autoManagedRouterCleanup: (@Sendable () -> Void)?
    private var autoManagedBridgeSignature: String?
    private var autoBridgeStatus: P2PAutoLANBridgeStatus
    private var bridgeReconcileGeneration: UInt64 = 0
    private var isReconcilingAutoBridge = false
    private var needsAnotherAutoBridgeReconcile = false
    private var autoBridgeProbeNotifyTask: Task<Void, Never>?
    private var controlSnapshotRefreshTask: Task<Void, Never>?
    private weak var attachedAFPServer: AFPServerCore?
    /// Fast probe timeout on the sub-millisecond in-browser `L2EthernetSwitch`.
    private let autoBridgeSoftSeedTimeout: Duration = .milliseconds(120)

    private var effectiveRouter: AppleTalkRouter? {
        userAttachedRouter ?? autoManagedRouter
    }

    private let notifContinuation: AsyncStream<P2PNotificationEvent>.Continuation
    public nonisolated let notifications: AsyncStream<P2PNotificationEvent>

    public init(
        identity: NodeIdentity,
        trustStore: TrustStore,
        config: P2PNodeConfig,
        localInterfacesProvider: (@Sendable () async -> [String])? = nil
    ) {
        self.identity = identity
        self.trustStore = trustStore
        self.config = config
        self.localInterfacesProvider = localInterfacesProvider ?? { P2PAutoLANBridgeBuilder.defaultLocalInterfaces() }
        self.autoBridgeStatus = config.autoLANBridge.enabled ? .standby : .disabled
        self.datagramService = P2PAppleTalkService(
            virtualNetwork: identity.defaultVirtualNetwork,
            localNode: identity.defaultVirtualNode,
            localZone: config.zoneName
        )
        var cont: AsyncStream<P2PNotificationEvent>.Continuation!
        self.notifications = AsyncStream { cont = $0 }
        self.notifContinuation = cont
        Self.activeInstance = self
    }

    // MARK: - Attachment Hooks (Router + AFPServer + Auto-LAN Bridge)

    /// Tears down any P2P-auto-started `.softSeed` `wasm0` bridge BEFORE a user-configured
    /// `AppleTalkRouter` opens `wasm0` so ports never conflict.
    public func prepareForUserRouterStart() async {
        bridgeReconcileGeneration &+= 1
        await stopAutoManagedRouter()
    }

    /// Attaches or detaches an explicitly user-managed `AppleTalkRouter`.
    public func attachRouter(_ router: AppleTalkRouter?) async {
        let oldUserRouter = userAttachedRouter
        if oldUserRouter === router {
            if router != nil {
                await syncAllSessionsBridging()
            }
            return
        }
        if let prev = effectiveRouter {
            await detachAllSessionPorts(from: prev)
        }
        userAttachedRouter = router
        if let router {
            bridgeReconcileGeneration &+= 1
            await stopAutoManagedRouter()
            await syncAllSessionsBridging()
            let snap = await router.snapshot()
            let localIfaces = snap.ports.filter { !$0.kind.isExterior }.map(\.interface)
            autoBridgeStatus = P2PAutoLANBridgeStatus(
                state: .usingUserRouter,
                autoEnabled: config.autoLANBridge.enabled,
                bridgedInterfaces: localIfaces,
                joinedExistingRouter: false,
                detail: nil
            )
            notifContinuation.yield(.snapshotChanged)
        } else {
            await reconcileAutoLANBridge()
        }
    }

    /// Returns a live `RouterSnapshot` of the auto-started `.softSeed` `wasm0` bridge when active.
    public func activeBridgeRouterSnapshot() async -> RouterSnapshot? {
        guard let autoRouter = autoManagedRouter else { return nil }
        return await autoRouter.snapshot()
    }

    /// Returns the currently active bridge router (`userAttachedRouter` if set, else `autoManagedRouter`).
    public func activeBridgeRouter() -> AppleTalkRouter? {
        effectiveRouter
    }

    /// Returns `true` when P2P's internal auto-managed `.softSeed` `wasm0` router is running.
    public func isAutoManagedBridgeActive() -> Bool {
        autoManagedRouter != nil
    }

    /// Ensures the safe `.softSeed` `wasm0` bridge router is started and seeded before
    /// `WASIVirtualEnvironment.node` and booted Classic Mac VMs acquire addresses on `wasm0`,
    /// returning the seeded router address, cable range, and default zone if ready.
    public func ensureLocalBridgeReady(
        maxWait: Duration = .milliseconds(450)
    ) async -> (routerAddress: AppleTalkAddress, range: AppleTalkNetworkRange, defaultZone: String)? {
        if !isRunning {
            await start()
        } else {
            await reconcileAutoLANBridge()
        }
        let result = await waitForLocalBridgeSeeded(maxWait: maxWait)
        if result != nil {
            notifContinuation.yield(.snapshotChanged)
        }
        return result
    }

    private func waitForLocalBridgeSeeded(
        maxWait: Duration
    ) async -> (routerAddress: AppleTalkAddress, range: AppleTalkNetworkRange, defaultZone: String)? {
        guard let router = effectiveRouter else { return nil }
        let deadline = ContinuousClock.now + maxWait
        while ContinuousClock.now < deadline {
            let snap = await router.snapshot()
            if let port = snap.ports.first(where: { !$0.kind.isExterior && $0.isSeeded }),
               let addr = port.address,
               let range = port.networkRange {
                let zone = port.defaultZone ?? port.zones.first ?? resolvedLocalZoneName()
                return (addr, range, zone)
            }
            try? await Task.sleep(for: .milliseconds(25))
        }
        let snap = await router.snapshot()
        if let port = snap.ports.first(where: { !$0.kind.isExterior && $0.isSeeded }),
           let addr = port.address,
           let range = port.networkRange {
            let zone = port.defaultZone ?? port.zones.first ?? resolvedLocalZoneName()
            return (addr, range, zone)
        }
        return nil
    }

    public func reconcileAutoLANBridgeNow() async {
        await reconcileAutoLANBridge()
    }

    public func attachAFPServer(_ server: AFPServerCore?) {
        self.attachedAFPServer = server
    }

    /// Builds a dynamic ACL resolver closure to plug into `AFPServerConfig.dynamicAccessResolver`
    /// (`docs/P2P_PROTOCOL.md` §2.4).
    public nonisolated func makeAFPAccessResolver(
        shareNameForVolumeID: @escaping @Sendable (UInt16) -> (name: String, defaultAudience: AFPP2PAudience, isReadOnly: Bool)?
    ) -> @Sendable (UInt16, AFPSessionOrigin, String?, Bool) -> AFPShareAccessLevel? {
        let store = trustStore
        return { volumeID, origin, _, _ in
            guard origin != .localLAN else { return nil }
            guard let info = shareNameForVolumeID(volumeID) else { return .hidden }
            return store.effectiveShareAccess(
                origin: origin,
                shareName: info.name,
                defaultAudience: info.defaultAudience,
                volumeReadOnly: info.isReadOnly
            )
        }
    }

    /// Builds a synchronous origin resolver closure to plug into `AFPServerConfig.sessionOriginResolver`
    /// (`docs/P2P_PROTOCOL.md` §7.3 Invariant 4).
    public nonisolated func makeAFPSessionOriginResolver() -> @Sendable (AppleTalkAddress?) -> AFPSessionOrigin {
        let table = peerOriginTable
        return { address in
            table.resolve(address)
        }
    }

    /// Resolves an ASP workstation address back to `.p2pTrusted` or `.p2pPublicGuest`.
    public func resolveAFPSessionOrigin(for address: AppleTalkAddress?) async -> AFPSessionOrigin {
        peerOriginTable.resolve(address)
    }

    /// Returns `true` when at least one connected browser peer is operating in standalone
    /// `P2PAppleTalkService` mode (not bridged onto `AppleTalkRouter`).
    public func hasStandalonePeers() -> Bool {
        activeSessions.values.contains { $0.serviceLink != nil }
    }

    /// Synchronous nonisolated check used by `WASIVirtualEnvironment`'s frame TX path
    /// to test whether any standalone (non-router-bridged) P2P peers are active.
    public nonisolated var hasStandalonePeersSync: Bool {
        standaloneNetworkCache.hasAnyPeers
    }

    /// Synchronous nonisolated check used by `WASIVirtualEnvironment`'s frame TX path
    /// to route host-only unicast DDP frames directly to a standalone P2P peer without
    /// ever touching `wasm0` or local Classic Mac VMs.
    public nonisolated func isStandalonePeerNetwork(_ network: UInt16) -> Bool {
        standaloneNetworkCache.contains(network: network)
    }

    /// Whether `network` is the own network of a standalone peer that is connected now. Unlike
    /// `isStandalonePeerNetwork`, this leaves out networks that peers only advertise, so it can
    /// decide which servers are reached without the router (`AppleTalkNode`'s `isDirectNetwork`).
    public nonisolated func isStandalonePeerOwnNetwork(_ network: UInt16) -> Bool {
        standaloneNetworkCache.containsOwn(network: network)
    }

    // MARK: - Config & Lifecycle

    public func updateConfig(_ mutate: @Sendable (inout P2PNodeConfig) -> Void) async {
        let oldBridge = config.autoLANBridge
        let oldZone = config.zoneName
        mutate(&config)
        if config.zoneName != oldZone {
            await datagramService.setLocalZone(config.zoneName)
            for session in activeSessions.values where session.routerPort == nil {
                await sendStandaloneControlAnnouncement(on: session.linkFanout)
            }
        }
        if isRunning {
            Self.browserHooks?.onUpdateConfig(
                config.displayName,
                config.zoneName,
                config.note,
                config.visibility.rawValue,
                config.advertisedServices,
                config.relays
            )
        }
        if config.autoLANBridge != oldBridge || config.zoneName != oldZone {
            await reconcileAutoLANBridge()
        } else {
            notifContinuation.yield(.snapshotChanged)
        }
    }

    public func setVisibility(_ visibility: PeerVisibility) {
        config.visibility = visibility
        if isRunning {
            Self.browserHooks?.onUpdateConfig(
                config.displayName,
                config.zoneName,
                config.note,
                config.visibility.rawValue,
                config.advertisedServices,
                config.relays
            )
        }
        notifContinuation.yield(.snapshotChanged)
    }

    public func currentConfig() -> P2PNodeConfig {
        config
    }

    /// Updates active LAN game lobby DDP sockets promoted to `.realtimeGame` priority on both
    /// `datagramService` and all attached `P2PRouterPort`s (`docs/P2P_PROTOCOL.md` §6.2).
    public func setActiveGameLobbies(count: Int, sockets: Set<UInt8> = []) async {
        _ = count
        guard activeGameLobbySockets != sockets else { return }
        activeGameLobbySockets = sockets
        await datagramService.updateGameLobbySockets(sockets)
        for session in activeSessions.values {
            if let port = session.routerPort {
                await port.updateGameLobbySockets(sockets)
            }
        }
    }

    public func start() async {
        guard !isRunning else { return }
        isRunning = true

        let table = peerOriginTable
        let netCache = standaloneNetworkCache
        await datagramService.setPeerRangesCallback { peerID, ranges, ownRange in
            table.setServiceRanges(ranges, for: peerID)
            netCache.setRanges(ranges, own: ownRange, for: peerID)
        }
        await datagramService.setOccupiedRangesProvider { [weak self] peerKey in
            await self?.routerRanges(excludingPeer: peerKey) ?? []
        }
        await datagramService.setLocalZone(resolvedLocalZoneName())
        await datagramService.updateGameLobbySockets(activeGameLobbySockets)

        // Start and seed the safe `.softSeed` `wasm0` bridge router BEFORE opening browser
        // BroadcastChannel / Nostr peering (`onStart`), so `wasm0` (`100-105`, unique browser
        // zone) is already seeded and exported on the very first `routesSync` and never races
        // with an incoming colliding `100-105` advertisement from another tab.
        await reconcileAutoLANBridge()
        _ = await waitForLocalBridgeSeeded(maxWait: .milliseconds(350))
        guard isRunning else { return }

        let trusted = trustStore.trustedPeers.map {
            (peerID: $0.peerID, encPubHex: $0.encryptionPublicKeyHex, displayName: $0.displayName)
        }
        Self.browserHooks?.onStart(
            config.displayName,
            config.zoneName,
            config.note,
            config.visibility.rawValue,
            config.advertisedServices,
            config.relays,
            trusted
        )

        notifContinuation.yield(.snapshotChanged)
    }

    public func stop() async {
        guard isRunning else { return }
        isRunning = false
        controlSnapshotRefreshTask?.cancel()
        controlSnapshotRefreshTask = nil

        let sessions = Array(activeSessions.values)
        activeSessions.removeAll()
        preSessionDDP.removeAll()
        preSessionControl.removeAll()
        browserPeers.removeAll()
        nostrDirectoryCards.removeAll()
        for session in sessions {
            await teardownBrowserSession(session)
        }
        standaloneNetworkCache.removeAll()

        bridgeReconcileGeneration &+= 1
        await stopAutoManagedRouter()
        if let userRouter = userAttachedRouter {
            let snap = await userRouter.snapshot()
            autoBridgeStatus = P2PAutoLANBridgeStatus(
                state: .usingUserRouter,
                autoEnabled: config.autoLANBridge.enabled,
                bridgedInterfaces: snap.ports.filter { !$0.kind.isExterior }.map(\.interface),
                joinedExistingRouter: false,
                detail: nil
            )
        } else {
            autoBridgeStatus = config.autoLANBridge.enabled ? .standby : .disabled
        }

        nostrRelayStatuses = nostrRelayStatuses.map {
            SignalingRelayStatus(
                url: $0.url,
                state: .disconnected,
                lastError: nil,
                lastConnectedAt: $0.lastConnectedAt,
                eventsReceived: $0.eventsReceived,
                eventsPublished: $0.eventsPublished
            )
        }
        Self.browserHooks?.onStop()
        notifContinuation.yield(.snapshotChanged)
    }

    // MARK: - Inbound Browser Bridge State, DDP & Control Delivery

    /// Delivers an inbound raw Long-Header DDP datagram (`13...599` bytes) pushed from
    /// `p2p-bridge.mjs` via `aftertalk_p2p_on_ddp_rx` into the peer's `WASIBrowserPeerChannelLink`.
    public func receiveBrowserDDP(from peerID: String, payload: Data) {
        guard isRunning, payload.count >= 13 else { return }
        let key = peerID.lowercased()
        if let session = activeSessions[key] {
            session.rawLink.deliverDDP(payload)
        } else {
            var buf = preSessionDDP[key] ?? []
            if buf.count < 32 {
                buf.append(payload)
                preSessionDDP[key] = buf
            }
        }
    }

    /// Delivers an inbound UTF-8 JSON `P2PControlMessage` pushed from `p2p-bridge.mjs`
    /// via `aftertalk_p2p_on_ctrl_rx` into the peer's `WASIBrowserPeerChannelLink`.
    public func receiveBrowserControl(from peerID: String, payload: Data) {
        guard isRunning, !payload.isEmpty else { return }
        let key = peerID.lowercased()
        if let session = activeSessions[key] {
            session.rawLink.deliverControl(payload)
            // Schedule a debounced snapshot refresh so `P2PService.snapshot.activeAliases`,
            // `autoBridgeRouterSnapshot`, and the Network Map reflect newly synced routes/zones.
            scheduleControlSnapshotRefresh()
        } else {
            var buf = preSessionControl[key] ?? []
            if buf.count < 16 {
                buf.append(payload)
                preSessionControl[key] = buf
            }
        }
    }

    private func scheduleControlSnapshotRefresh() {
        controlSnapshotRefreshTask?.cancel()
        controlSnapshotRefreshTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(80))
            guard !Task.isCancelled, let self else { return }
            await self.emitControlSnapshotChangedIfRunning()
        }
    }

    private func emitControlSnapshotChangedIfRunning() {
        guard isRunning else { return }
        notifContinuation.yield(.snapshotChanged)
    }

    /// Updates live browser P2P peer list, Nostr relay statuses, and verified Directory cards
    /// pushed from `p2p-bridge.mjs` via `aftertalk_p2p_on_state_json`, activating or tearing
    /// down per-peer `PeerChannelLinkFanout` / `P2PRouterPort` / `P2PAppleTalkService` sessions.
    public func applyBrowserBridgeUpdate(
        peers: [WASIBrowserPeerInfo],
        directoryPeers: [DirectoryPeerCard] = [],
        relayStatuses: [SignalingRelayStatus] = [],
        broadcastChannelAvailable: Bool,
        webrtcAvailable: Bool
    ) async {
        self.broadcastChannelReady = broadcastChannelAvailable
        self.webrtcReady = webrtcAvailable
        if !relayStatuses.isEmpty {
            self.nostrRelayStatuses = relayStatuses
        }

        var nextDir: [String: DirectoryPeerCard] = [:]
        for card in directoryPeers where card.peerID != identity.peerID && !trustStore.isBlocked(card.peerID) {
            nextDir[card.peerID] = card
        }
        // Every snapshot repeats the cards received so far. Only a new one says something about the
        // peer's version now; an old one must not undo a version notice that came after it.
        let newCards = nextDir.values.filter { nostrDirectoryCards[$0.peerID] != $0 }
        self.nostrDirectoryCards = nextDir
        for card in newCards {
            recordPeerVersion(card.protocolVersion, peerID: card.peerID)
        }

        let previousIDs = Set(browserPeers.keys)
        var nextMap: [String: WASIBrowserPeerInfo] = [:]
        for p in peers where !trustStore.isBlocked(p.peerID) {
            nextMap[p.peerID] = p
        }
        browserPeers = nextMap
        for peer in nextMap.values where peer.transport == "webrtc" {
            versionTracker.forget(peerID: peer.peerID)
        }

        // Tear down disconnected peers first so network alias ranges free cleanly.
        for oldID in previousIDs where nextMap[oldID] == nil {
            preSessionDDP.removeValue(forKey: oldID)
            preSessionControl.removeValue(forKey: oldID)
            if let removed = activeSessions.removeValue(forKey: oldID) {
                await teardownBrowserSession(removed)
                notifContinuation.yield(.peerDisconnected(peerID: oldID, displayName: removed.displayName))
            } else {
                notifContinuation.yield(.peerDisconnected(peerID: oldID, displayName: oldID))
            }
        }

        // Activate newly connected peers or refresh telemetry on existing sessions.
        if isRunning {
            for (pid, info) in nextMap {
                if var existing = activeSessions[pid] {
                    if existing.transport != info.transport {
                        // Transport upgraded (e.g. BroadcastChannel -> WebRTC): rebuild cleanly.
                        activeSessions.removeValue(forKey: pid)
                        await teardownBrowserSession(existing)
                        await activateBrowserSession(for: info)
                    } else {
                        existing.displayName = info.displayName
                        existing.zoneName = info.zoneName
                        existing.rawLink.updateTelemetry(isRelayed: info.relayed, latencyMs: info.latencyMs)
                        activeSessions[pid] = existing
                    }
                } else {
                    await activateBrowserSession(for: info)
                }
            }
        }

        notifContinuation.yield(.snapshotChanged)
    }

    // MARK: - Protocol Version Check (`docs/P2P_PROTOCOL.md` §3.0)

    /// Records the version a peer proved to have, and reports a mismatch once if this side wants
    /// to reach the peer.
    private func recordPeerVersion(_ version: Int, peerID: String) {
        let trusted = trustStore.trustedPeer(for: peerID)
        let request = trustStore.outgoingRequests.first { $0.peerID == peerID }
        guard version != P2PProtocol.version else {
            versionTracker.forget(peerID: peerID)
            return
        }
        guard trusted != nil || request != nil || visitedPeerIDs.contains(peerID),
              let problem = versionTracker.record(version: version, peerID: peerID) else { return }
        let name = trusted?.displayName ?? request?.displayName ?? nostrDirectoryCards[peerID]?.displayName
            ?? NodeIdentity.fingerprint(forPeerID: peerID)
        notifContinuation.yield(.peerIncompatible(peerID: peerID, displayName: name, problem: problem))
        notifContinuation.yield(.snapshotChanged)
    }

    /// Called before each attempt to reach a peer. Refuses one that is listed with another
    /// version, and lets an earlier answer from an unlisted one be reported again.
    private func requireSameVersion(peerID: String) throws {
        if let problem = nostrDirectoryCards[peerID]?.versionProblem {
            throw P2PIdentityError.incompatibleVersion(problem)
        }
        versionTracker.forget(peerID: peerID)
    }

    /// Processes an unsealed incoming Nostr Trust Inbox message pushed from JS. It is verified,
    /// except for `other_version`.
    public func applyBrowserInboxMessage(_ msg: WASIIncomingInboxMessage) async {
        guard isRunning, msg.fromPeerID != identity.peerID, !trustStore.isBlocked(msg.fromPeerID) else { return }
        switch msg.kind {
        case "other_version":
            if msg.isAuthenticated {
                recordPeerVersion(msg.protocolVersion, peerID: msg.fromPeerID)
            }
            if versionNoticeLimiter.allows(peerID: msg.fromPeerID, peerVersion: msg.protocolVersion) {
                emitAction([
                    "action": "send_version_notice",
                    "peerID": msg.fromPeerID,
                    "encryptionPublicKeyHex": msg.fromEncryptionPublicKeyHex,
                ])
            }
            return
        case "unsupported_version":
            recordPeerVersion(msg.protocolVersion, peerID: msg.fromPeerID)
            // A visit to a Public peer ends here. Requests and trust stay: the peer may update.
            if visitedPeerIDs.contains(msg.fromPeerID), trustStore.trustedPeer(for: msg.fromPeerID) == nil {
                emitAction(["action": "disconnect_peer", "peerID": msg.fromPeerID])
            }
            return
        default:
            recordPeerVersion(P2PProtocol.version, peerID: msg.fromPeerID)
        }

        switch msg.kind {
        case "trust_request":
            let outcome = trustStore.recordIncomingRequest(
                peerID: msg.fromPeerID,
                encryptionPublicKeyHex: msg.fromEncryptionPublicKeyHex,
                displayName: msg.displayName,
                zoneName: msg.zoneName,
                note: msg.note,
                inviteToken: msg.inviteToken,
                privacyPolicy: config.privacyPolicy,
                viaDirectory: msg.viaDirectory
            )
            switch outcome {
            case .queued(let req):
                notifContinuation.yield(.incomingTrustRequest(req))
                notifContinuation.yield(.snapshotChanged)
            case .autoApprovedByInvite(let peer):
                emitAction([
                    "action": "approve_request",
                    "peerID": peer.peerID,
                    "encryptionPublicKeyHex": peer.encryptionPublicKeyHex,
                    "displayName": peer.displayName,
                ])
                await syncSessionBridging(for: peer.peerID)
                notifContinuation.yield(.trustAutoApproved(peer))
                notifContinuation.yield(.snapshotChanged)
            case .alreadyTrusted(let peer):
                emitAction([
                    "action": "approve_request",
                    "peerID": peer.peerID,
                    "encryptionPublicKeyHex": peer.encryptionPublicKeyHex,
                    "displayName": peer.displayName,
                ])
                await syncSessionBridging(for: peer.peerID)
            case .ignored:
                break
            }

        case "trust_accepted":
            if let peer = trustStore.markOutgoingAccepted(
                peerID: msg.fromPeerID,
                encryptionPublicKeyHex: msg.fromEncryptionPublicKeyHex,
                displayName: msg.displayName,
                zoneName: msg.zoneName
            ) {
                emitAction([
                    "action": "connect_trusted",
                    "peerID": peer.peerID,
                    "encryptionPublicKeyHex": peer.encryptionPublicKeyHex,
                    "displayName": peer.displayName,
                ])
                await syncSessionBridging(for: peer.peerID)
                notifContinuation.yield(.trustAccepted(peer))
                notifContinuation.yield(.snapshotChanged)
            }

        case "trust_revoked":
            if let existing = trustStore.trustedPeer(for: msg.fromPeerID) {
                emitAction([
                    "action": "disconnect_peer",
                    "peerID": existing.peerID,
                ])
                if let removed = activeSessions.removeValue(forKey: existing.peerID) {
                    await teardownBrowserSession(removed)
                }
                if let server = attachedAFPServer {
                    await server.disconnectPeer(peerID: existing.peerID)
                }
                notifContinuation.yield(.peerRevoked(peerID: existing.peerID, displayName: existing.displayName))
                notifContinuation.yield(.snapshotChanged)
            }

        case "public_hello":
            guard config.visibility == .publicOpen, !trustStore.isBlocked(msg.fromPeerID) else { return }
            emitAction([
                "action": "accept_public_guest",
                "peerID": msg.fromPeerID,
                "encryptionPublicKeyHex": msg.fromEncryptionPublicKeyHex,
                "displayName": msg.displayName.isEmpty ? "Guest" : msg.displayName,
                "zoneName": msg.zoneName,
            ])
            notifContinuation.yield(.snapshotChanged)

        default:
            break
        }
    }

    // MARK: - Trust Actions

    public func createInviteURI(
        permissions: PeerPermissions = .defaultTrusted,
        shareOverrides: [String: AFPShareAccessLevel] = [:],
        expiresIn: TimeInterval = 7 * 24 * 3600
    ) -> (uri: String, token: OneTimeInviteToken) {
        let token = trustStore.createOneTimeInvite(
            permissions: permissions,
            shareOverrides: shareOverrides,
            expiresIn: expiresIn
        )
        let uri = "aftertalk://peer/\(identity.peerCode)?invite=\(token.token)"
        return (uri, token)
    }

    public func sendTrustRequest(
        peerID: String,
        encryptionPublicKeyHex: String,
        displayName: String,
        zoneName: String,
        note: String = "",
        permissions: PeerPermissions = .defaultTrusted,
        inviteToken: String? = nil,
        viaDirectory: Bool = true
    ) throws -> PendingTrustRequest {
        try requireSameVersion(peerID: peerID.lowercased())
        let req = trustStore.recordOutgoingRequest(
            peerID: peerID,
            encryptionPublicKeyHex: encryptionPublicKeyHex,
            displayName: displayName,
            zoneName: zoneName,
            note: note,
            permissions: permissions,
            inviteToken: inviteToken
        )
        var payload: [String: String] = [
            "action": "send_trust_request",
            "peerID": req.peerID,
            "encryptionPublicKeyHex": req.encryptionPublicKeyHex,
            "displayName": req.displayName,
            "zoneName": req.zoneName,
            "note": note,
        ]
        if let inviteToken, !inviteToken.isEmpty {
            payload["inviteToken"] = inviteToken
        }
        if viaDirectory {
            payload["viaDirectory"] = "true"
        }
        emitAction(payload)
        notifContinuation.yield(.snapshotChanged)
        return req
    }

    public func sendTrustRequest(
        peerReference: String,
        note: String = "",
        permissions: PeerPermissions = .defaultTrusted
    ) throws -> PendingTrustRequest {
        let trimmed = p2pTrimASCII(peerReference)
        guard !trimmed.isEmpty else {
            throw P2PIdentityError.invalidPeerCode("Enter an AfterTalk peer code (aft1...) or invite link.")
        }
        if let pairingCode = P2PManualPairingCode(trimmed) {
            // The browser reads the code later and cannot report back to this call.
            try pairingCode.checkVersion()
            Self.browserHooks?.onAcceptSignal(trimmed)
            let req = trustStore.recordOutgoingRequest(
                peerID: trimmed,
                encryptionPublicKeyHex: trimmed,
                displayName: "WebRTC Peer",
                zoneName: config.zoneName,
                note: note,
                permissions: permissions
            )
            notifContinuation.yield(.snapshotChanged)
            return req
        }

        let parsed = try NodeIdentity.parsePeerReference(trimmed)
        guard parsed.peerID != identity.peerID else {
            throw P2PIdentityError.invalidPeerCode("Cannot add your own peer code.")
        }
        let card = nostrDirectoryCards[parsed.peerID]
        let encPubHex: String
        if let enc = parsed.encryptionPublicKey {
            encPubHex = enc.p2pHexString
        } else if let card {
            encPubHex = card.encryptionPublicKeyHex
        } else {
            throw P2PIdentityError.invalidPeerCode("Peer code must include encryption key (use full aft1... code or Directory entry).")
        }
        let name = parsed.displayNameHint ?? card?.displayName ?? NodeIdentity.fingerprint(forPeerID: parsed.peerID)
        let zone = card?.zoneName ?? ""
        return try sendTrustRequest(
            peerID: parsed.peerID,
            encryptionPublicKeyHex: encPubHex,
            displayName: name,
            zoneName: zone,
            note: note,
            permissions: permissions,
            inviteToken: parsed.inviteToken,
            viaDirectory: parsed.encryptionPublicKey == nil
        )
    }

    public func connectPublicGuest(peerID: String) throws {
        let key = peerID.lowercased()
        try requireSameVersion(peerID: key)
        guard let card = nostrDirectoryCards[key], card.isPublicOpen else {
            throw P2PIdentityError.invalidPeerCode("Peer is not advertising Public access.")
        }
        visitedPeerIDs.insert(key)
        emitAction([
            "action": "connect_public_guest",
            "peerID": key,
            "encryptionPublicKeyHex": card.encryptionPublicKeyHex,
            "displayName": card.displayName,
            "zoneName": card.zoneName,
        ])
        notifContinuation.yield(.snapshotChanged)
    }

    public func approveRequest(
        peerID: String,
        permissions: PeerPermissions = .defaultTrusted,
        shareOverrides: [String: AFPShareAccessLevel] = [:]
    ) async throws -> TrustedPeerRecord? {
        let peer = trustStore.approveIncoming(
            peerID: peerID,
            permissions: permissions,
            shareOverrides: shareOverrides
        )
        if let peer {
            emitAction([
                "action": "approve_request",
                "peerID": peer.peerID,
                "encryptionPublicKeyHex": peer.encryptionPublicKeyHex,
                "displayName": peer.displayName,
            ])
            if peer.permissions.allowRouterBridge {
                await reconcileAutoLANBridge()
            }
            await syncSessionBridging(for: peer.peerID)
            notifContinuation.yield(.trustAccepted(peer))
        }
        return peer
    }

    public func ignoreRequest(peerID: String) {
        trustStore.ignoreIncoming(peerID: peerID)
        notifContinuation.yield(.snapshotChanged)
    }

    public func cancelOutgoingRequest(peerID: String) {
        trustStore.cancelOutgoingRequest(peerID: peerID)
        notifContinuation.yield(.snapshotChanged)
    }

    public func disconnectPeer(peerID: String) async {
        let key = peerID.lowercased()
        emitAction([
            "action": "disconnect_peer",
            "peerID": key,
        ])
        if let removed = activeSessions.removeValue(forKey: key) {
            await teardownBrowserSession(removed)
        }
        if let server = attachedAFPServer {
            await server.disconnectPeer(peerID: key)
        }
        notifContinuation.yield(.snapshotChanged)
    }

    public func revokePeer(peerID: String) async {
        let key = peerID.lowercased()
        let existing = trustStore.trustedPeer(for: key)
        trustStore.removeTrustedPeer(peerID: key)
        emitAction([
            "action": "revoke_peer",
            "peerID": key,
            "encryptionPublicKeyHex": existing?.encryptionPublicKeyHex ?? "",
        ])
        if let removed = activeSessions.removeValue(forKey: key) {
            await teardownBrowserSession(removed)
        }
        if let server = attachedAFPServer {
            await server.disconnectPeer(peerID: key)
        }
        notifContinuation.yield(.snapshotChanged)
    }

    public func blockPeer(peerID: String, displayName: String = "") async {
        let key = peerID.lowercased()
        let existing = trustStore.trustedPeer(for: key)
        trustStore.blockPeer(peerID: key, displayName: displayName)
        emitAction([
            "action": "revoke_peer",
            "peerID": key,
            "encryptionPublicKeyHex": existing?.encryptionPublicKeyHex ?? "",
        ])
        if let removed = activeSessions.removeValue(forKey: key) {
            await teardownBrowserSession(removed)
        }
        if let server = attachedAFPServer {
            await server.disconnectPeer(peerID: key)
        }
        notifContinuation.yield(.snapshotChanged)
    }

    public func unblockPeer(peerID: String) {
        trustStore.unblockPeer(peerID: peerID)
        notifContinuation.yield(.snapshotChanged)
    }

    /// Live-updates per-peer permissions (`allowAppleShare`, `allowPrinting`, `allowRouterBridge`)
    /// and immediately hot-plugs or detaches `P2PRouterPort` on `AppleTalkRouter` without
    /// dropping the WebRTC connection.
    public func updatePeerPermissions(peerID: String, _ mutate: @Sendable (inout PeerPermissions) -> Void) async {
        let key = peerID.lowercased()
        trustStore.updatePermissions(peerID: key, mutate)
        guard let updated = trustStore.trustedPeer(for: key) else { return }

        if !updated.permissions.allowAppleShare, let server = attachedAFPServer {
            await server.disconnectPeer(peerID: key)
        }
        if updated.permissions.allowRouterBridge && effectiveRouter == nil && config.autoLANBridge.enabled {
            await reconcileAutoLANBridge()
        }
        await syncSessionBridging(for: key)
        notifContinuation.yield(.snapshotChanged)
    }

    public func setShareOverride(peerID: String, shareName: String, level: AFPShareAccessLevel?) async {
        let key = peerID.lowercased()
        trustStore.setShareOverride(peerID: key, shareName: shareName, level: level)
        if level == .hidden, let server = attachedAFPServer {
            await server.disconnectPeer(peerID: key)
        }
        notifContinuation.yield(.snapshotChanged)
    }

    public func restartAllTransports() async {
        for session in activeSessions.values {
            await session.linkFanout.restartICE()
        }
    }

    // MARK: - Snapshot

    public func snapshot() async -> P2PSnapshot {
        // Use real Nostr relay statuses reported by `p2p-nostr.mjs`; fall back to disconnected config list before first update.
        let effectiveNostrRelays: [SignalingRelayStatus] = nostrRelayStatuses.isEmpty
            ? config.relays.map { SignalingRelayStatus(url: $0, state: .disconnected) }
            : nostrRelayStatuses
        let connectedNostrCount = isRunning
            ? effectiveNostrRelays.filter { $0.state == .connected }.count
            : 0

        var relays: [SignalingRelayStatus] = effectiveNostrRelays
        if broadcastChannelReady {
            relays.append(SignalingRelayStatus(
                url: "broadcast-channel://aftertalk-lan",
                state: isRunning ? .connected : .disconnected,
                lastConnectedAt: isRunning ? Date() : nil,
                eventsReceived: browserPeers.values.filter { $0.transport == "broadcast-channel" }.reduce(0) { $0 + $1.rxFrames },
                eventsPublished: browserPeers.values.filter { $0.transport == "broadcast-channel" }.reduce(0) { $0 + $1.txFrames }
            ))
        }

        var connStates: [String: PeerConnectionState] = [:]
        var activeAliases: [String: [NetworkRangeAlias]] = [:]
        var guestPeerIDs: [String] = []
        var peerPackets: [String: UInt64] = [:]
        var mergedDir: [String: DirectoryPeerCard] = nostrDirectoryCards
        var priorityStats = await datagramService.gameModeQueueStats()
        let trustedIDs = Set(trustStore.trustedPeers.map(\.peerID))

        for (pid, session) in activeSessions {
            if let port = session.routerPort {
                let portAliases = await port.activeAliases()
                if !portAliases.isEmpty {
                    activeAliases[pid] = portAliases
                }
                priorityStats = priorityStats + (await port.gameModeQueueStats())
            }
            let origin: AFPSessionOrigin = trustedIDs.contains(pid)
                ? .p2pTrusted(peerID: pid, displayName: session.displayName)
                : .p2pPublicGuest(peerID: pid, displayName: session.displayName)
            peerOriginTable.setOrigin(origin, for: pid)
        }

        for peer in browserPeers.values {
            connStates[peer.peerID] = peer.relayed
                ? .connectedRelayed(latencyMs: peer.latencyMs)
                : .connectedDirect(latencyMs: peer.latencyMs ?? (peer.transport == "broadcast-channel" ? 1 : nil))
            peerPackets[peer.peerID] = UInt64(max(0, peer.rxFrames)) &+ UInt64(max(0, peer.txFrames))
            if !trustedIDs.contains(peer.peerID) {
                guestPeerIDs.append(peer.peerID)
            }
            if mergedDir[peer.peerID] == nil {
                mergedDir[peer.peerID] = DirectoryPeerCard(
                    peerID: peer.peerID,
                    encryptionPublicKeyHex: peer.encryptionPublicKeyHex.isEmpty ? peer.peerID : peer.encryptionPublicKeyHex,
                    displayName: peer.displayName,
                    zoneName: peer.zoneName,
                    note: peer.transport == "webrtc" ? "WebRTC DataChannel Peer" : "Same-Browser Tab Peer",
                    accessMode: "public",
                    services: ["AppleShare"]
                )
            }
        }

        for (pid, problem) in versionTracker.problems where connStates[pid]?.isConnected != true {
            connStates[pid] = .incompatible(problem)
        }

        if let autoRouter = autoManagedRouter {
            await refreshAutoBridgeStatusFromRouter(autoRouter)
        } else if let userRouter = userAttachedRouter {
            let rSnap = await userRouter.snapshot()
            autoBridgeStatus = P2PAutoLANBridgeStatus(
                state: .usingUserRouter,
                autoEnabled: config.autoLANBridge.enabled,
                bridgedInterfaces: rSnap.ports.filter { !$0.kind.isExterior }.map(\.interface),
                joinedExistingRouter: false,
                detail: nil
            )
        }

        let sortedDir = mergedDir.values.sorted {
            $0.displayName.lowercased() < $1.displayName.lowercased()
        }

        return P2PSnapshot(
            isRunning: isRunning,
            peerID: identity.peerID,
            peerCode: identity.peerCode,
            fingerprint: identity.fingerprint,
            virtualNetwork: identity.defaultVirtualNetwork,
            visibility: config.visibility,
            connectedRelayCount: connectedNostrCount,
            relayStatuses: relays,
            trustedPeers: trustStore.trustedPeers,
            incomingRequests: trustStore.incomingRequests,
            outgoingRequests: trustStore.outgoingRequests,
            blockedPeers: trustStore.blockedPeers,
            directoryPeers: sortedDir,
            connectionStates: connStates,
            activeAliases: activeAliases,
            activeGuestPeerIDs: guestPeerIDs,
            peerPacketCounts: peerPackets,
            ddpPriorityStats: priorityStats,
            autoLANBridgeStatus: autoBridgeStatus
        )
    }

    // MARK: - Internal Session & Auto-Bridge Management

    private func resolvedLocalZoneName() -> String {
        let trimmed = p2pTrimASCII(config.zoneName)
        return trimmed.isEmpty ? RouterPortConfig.defaultZoneName : trimmed
    }

    private func shouldBridgeToRouter(for session: ActiveBrowserSession) -> Bool {
        if session.isLocalDemoRoomPeer {
            return true
        }
        if let trusted = trustStore.trustedPeer(for: session.peerID) {
            return trusted.permissions.allowRouterBridge
        }
        // Public Internet WebRTC Guests NEVER bridge into local `wasm0` Classic Macs.
        return false
    }

    private func effectivePolicy(for session: ActiveBrowserSession) -> PortForwardingPolicy {
        if let trusted = trustStore.trustedPeer(for: session.peerID) {
            if session.isLocalDemoRoomPeer {
                return .trustedPeer(
                    allowAppleShare: trusted.permissions.allowAppleShare,
                    allowPrinting: trusted.permissions.allowPrinting,
                    allowLocalLANBridge: true
                )
            }
            return trusted.permissions.toRouterPolicy(isPublicGuest: false)
        }
        if session.isLocalDemoRoomPeer {
            // Same-browser tab or explicit manual SDP peer: bridge local virtual Macs cleanly
            // while remaining strictly pairwise-isolated from all other exterior P2P/AURP ports.
            return .trustedPeer(
                allowAppleShare: true,
                allowPrinting: true,
                allowLocalLANBridge: true
            )
        }
        return PeerPermissions.publicGuest.toRouterPolicy(isPublicGuest: true)
    }

    private func activateBrowserSession(for info: WASIBrowserPeerInfo) async {
        let key = info.peerID.lowercased()
        let rawLink = WASIBrowserPeerChannelLink(
            peerID: key,
            isRelayed: info.relayed,
            latencyMs: info.latencyMs
        )
        let fanout = PeerChannelLinkFanout(upstream: rawLink)
        let remotePub = Data(p2pHexString: key) ?? Data()
        let remoteVNet = remotePub.count == 32 ? NodeIdentity.defaultVirtualNetwork(for: remotePub) : 40001
        let isLocalRoom = (info.transport == "broadcast-channel" || info.transport == "webrtc-manual")

        let session = ActiveBrowserSession(
            peerID: key,
            displayName: info.displayName,
            zoneName: info.zoneName,
            transport: info.transport,
            isLocalDemoRoomPeer: isLocalRoom,
            rawLink: rawLink,
            linkFanout: fanout,
            serviceLink: nil,
            routerPort: nil,
            remoteVirtualNetwork: remoteVNet
        )
        activeSessions[key] = session

        // Replay any early control/DDP frames received between DataChannel open and state push.
        if let earlyCtrl = preSessionControl.removeValue(forKey: key) {
            for payload in earlyCtrl {
                rawLink.deliverControl(payload)
            }
        }
        if let earlyDDP = preSessionDDP.removeValue(forKey: key) {
            for payload in earlyDDP {
                rawLink.deliverDDP(payload)
            }
        }

        let origin: AFPSessionOrigin = trustStore.isTrusted(key)
            ? .p2pTrusted(peerID: key, displayName: info.displayName)
            : .p2pPublicGuest(peerID: key, displayName: info.displayName)
        peerOriginTable.setOrigin(origin, for: key)

        await syncSessionBridging(for: key)
        trustStore.touchLastSeen(peerID: key, displayName: info.displayName, zoneName: info.zoneName)
        notifContinuation.yield(.peerConnected(peerID: key, displayName: info.displayName, relayed: info.relayed))
    }

    private func syncAllSessionsBridging() async {
        for key in Array(activeSessions.keys) {
            await syncSessionBridging(for: key)
        }
    }

    /// Synchronizes one connected browser peer between router-bridged (`P2PRouterPort` on
    /// `AppleTalkRouter`) and standalone (`P2PAppleTalkService`) modes so there are NEVER
    /// duplicate DDP packets delivered to `WASIVirtualEnvironment.node`.
    private func syncSessionBridging(for key: String) async {
        guard var session = activeSessions[key] else { return }
        let wantsRouter = shouldBridgeToRouter(for: session)
        let policy = effectivePolicy(for: session)

        if wantsRouter, let router = effectiveRouter {
            // Detach standalone datagramService link before attaching routerPort (zero duplicates).
            if let oldSvc = session.serviceLink {
                session.serviceLink = nil
                activeSessions[key] = session
                standaloneNetworkCache.removePeer(key)
                await datagramService.detachPeer(peerID: key)
                await oldSvc.close()
            }

            if let existingPort = session.routerPort {
                await existingPort.updatePolicy(policy)
                await router.updatePortPolicy(id: existingPort.id, policy: policy)
            } else {
                let portLink = session.linkFanout.makeSubscriber(replayControl: true)
                let selfPortID = "p2p-\(session.peerID.prefix(12).lowercased())"
                let table = peerOriginTable
                let service = datagramService
                let port = P2PRouterPort(
                    peerID: session.peerID,
                    displayName: session.displayName,
                    isPublicGuest: !trustStore.isTrusted(key) && !session.isLocalDemoRoomPeer,
                    policy: policy,
                    link: portLink,
                    localPeerID: identity.peerID,
                    localDisplayName: config.displayName,
                    localZoneName: resolvedLocalZoneName(),
                    localVirtualNetwork: identity.defaultVirtualNetwork,
                    closesLinkOnClose: false,
                    aliasRegistry: aliasRegistry,
                    occupiedRangesProvider: {
                        await router.usedNetworkRanges(excludingPortID: selfPortID)
                            + service.occupiedRanges(excludingPeer: key)
                    },
                    onOwnedRangesChanged: { ranges in
                        table.setPortRanges(ranges, for: key)
                    }
                )
                await port.updateGameLobbySockets(activeGameLobbySockets)
                if (try? await router.attachPort(port)) != nil {
                    if var latest = activeSessions[key] {
                        latest.routerPort = port
                        activeSessions[key] = latest
                        scheduleControlSnapshotRefresh()
                    } else {
                        await router.detachPort(id: port.id)
                    }
                }
            }
        } else {
            // Not router-bridged: detach any existing routerPort and route strictly via standalone
            // `P2PAppleTalkService` (isolating local `wasm0` Classic Macs completely).
            if let oldPort = session.routerPort {
                session.routerPort = nil
                activeSessions[key] = session
                if let router = effectiveRouter {
                    await router.detachPort(id: oldPort.id)
                } else {
                    await oldPort.close()
                }
            }

            if session.serviceLink == nil {
                let svcLink = session.linkFanout.makeSubscriber(replayControl: true)
                session.serviceLink = svcLink
                activeSessions[key] = session
                await datagramService.attachPeer(
                    peerID: key,
                    displayName: session.displayName,
                    isPublicGuest: !trustStore.isTrusted(key),
                    remoteVirtualNetwork: session.remoteVirtualNetwork,
                    policy: policy,
                    link: svcLink
                )
                await sendStandaloneControlAnnouncement(on: session.linkFanout)
            } else {
                await datagramService.updatePeerPolicy(peerID: key, policy: policy)
            }
        }
    }

    /// Ranges routed by the active router, except those of `peerKey`'s own port.
    private func routerRanges(excludingPeer peerKey: String) async -> [AppleTalkNetworkRange] {
        guard let router = effectiveRouter else { return [] }
        return await router.usedNetworkRanges(excludingPortID: "p2p-\(peerKey.prefix(12))")
    }

    private func sendStandaloneControlAnnouncement(on fanout: PeerChannelLinkFanout) async {
        let zone = resolvedLocalZoneName()
        let hello = P2PControlMessage.hello(
            peerID: identity.peerID,
            displayName: config.displayName,
            zoneName: zone,
            virtualNetwork: identity.defaultVirtualNetwork,
            localNode: identity.defaultVirtualNode
        )
        let routeSync = P2PControlMessage.routesSync(routes: [
            P2PRouteAdvertisement(
                networkStart: identity.defaultVirtualNetwork,
                networkEnd: identity.defaultVirtualNetwork,
                distance: 1,
                zones: [zone]
            ),
        ])
        if let helloData = try? JSONEncoder().encode(hello) {
            try? await fanout.upstream.sendControl(helloData)
        }
        if let syncData = try? JSONEncoder().encode(routeSync) {
            try? await fanout.upstream.sendControl(syncData)
        }
    }

    private func teardownBrowserSession(_ session: ActiveBrowserSession) async {
        peerOriginTable.remove(peerID: session.peerID)
        standaloneNetworkCache.removePeer(session.peerID)
        if let svc = session.serviceLink {
            await datagramService.detachPeer(peerID: session.peerID)
            await svc.close()
        }
        if let port = session.routerPort {
            if let router = effectiveRouter {
                await router.detachPort(id: port.id)
            } else {
                await port.close()
            }
        }
        await session.linkFanout.close()
    }

    private func detachAllSessionPorts(from router: AppleTalkRouter) async {
        for key in Array(activeSessions.keys) {
            guard var session = activeSessions[key], let port = session.routerPort else { continue }
            session.routerPort = nil
            activeSessions[key] = session
            await router.detachPort(id: port.id)
        }
    }

    private func reconcileAutoLANBridge() async {
        bridgeReconcileGeneration &+= 1
        if isReconcilingAutoBridge {
            needsAnotherAutoBridgeReconcile = true
            return
        }
        isReconcilingAutoBridge = true
        defer { isReconcilingAutoBridge = false }
        repeat {
            needsAnotherAutoBridgeReconcile = false
            await performSingleAutoLANBridgeReconcile(generation: bridgeReconcileGeneration)
        } while needsAnotherAutoBridgeReconcile
    }

    private func performSingleAutoLANBridgeReconcile(generation gen: UInt64) async {
        if let userRouter = userAttachedRouter {
            await stopAutoManagedRouter()
            await syncAllSessionsBridging()
            let snap = await userRouter.snapshot()
            let localIfaces = snap.ports.filter { !$0.kind.isExterior }.map(\.interface)
            autoBridgeStatus = P2PAutoLANBridgeStatus(
                state: .usingUserRouter,
                autoEnabled: config.autoLANBridge.enabled,
                bridgedInterfaces: localIfaces,
                joinedExistingRouter: false,
                detail: nil
            )
            notifContinuation.yield(.snapshotChanged)
            return
        }

        guard config.autoLANBridge.enabled else {
            await stopAutoManagedRouter()
            await syncAllSessionsBridging()
            autoBridgeStatus = .disabled
            notifContinuation.yield(.snapshotChanged)
            return
        }

        guard isRunning else {
            await stopAutoManagedRouter()
            autoBridgeStatus = .standby
            notifContinuation.yield(.snapshotChanged)
            return
        }

        guard let factory = Self.browserHooks?.makeAutoBridgeRouter else {
            await stopAutoManagedRouter()
            autoBridgeStatus = P2PAutoLANBridgeStatus(
                state: .fallbackStandalone,
                autoEnabled: true,
                bridgedInterfaces: [],
                joinedExistingRouter: false,
                detail: "browser wasm0 router bridge is unavailable."
            )
            notifContinuation.yield(.snapshotChanged)
            return
        }

        let explicitIfaces = P2PAutoLANBridgeBuilder.normalizeLocalInterfaces(config.autoLANBridge.interfaces)
        let resolvedIfaces: [String]
        if !explicitIfaces.isEmpty {
            resolvedIfaces = explicitIfaces
        } else {
            let discovered = await localInterfacesProvider()
            guard gen == bridgeReconcileGeneration, isRunning, userAttachedRouter == nil,
                  config.autoLANBridge.enabled else {
                return
            }
            resolvedIfaces = P2PAutoLANBridgeBuilder.normalizeLocalInterfaces(discovered)
        }

        guard !resolvedIfaces.isEmpty else {
            await stopAutoManagedRouter()
            autoBridgeStatus = P2PAutoLANBridgeStatus(
                state: .fallbackStandalone,
                autoEnabled: true,
                bridgedInterfaces: [],
                joinedExistingRouter: false,
                detail: "no active local AppleTalk interface available."
            )
            notifContinuation.yield(.snapshotChanged)
            return
        }

        let fallbackZoneTrimmed = p2pTrimASCII(config.autoLANBridge.fallbackZoneName)
        let fallbackZone = fallbackZoneTrimmed.isEmpty ? resolvedLocalZoneName() : fallbackZoneTrimmed
        let desiredSignature = "\(resolvedIfaces.map { $0.lowercased() }.joined(separator: ","))|\(fallbackZone.lowercased())|\(config.autoLANBridge.fallbackNetworkBase)"

        if let existing = autoManagedRouter, autoManagedBridgeSignature == desiredSignature {
            await syncAllSessionsBridging()
            await refreshAutoBridgeStatusFromRouter(existing)
            notifContinuation.yield(.snapshotChanged)
            return
        }

        await stopAutoManagedRouter()
        autoBridgeStatus = P2PAutoLANBridgeStatus(
            state: .starting,
            autoEnabled: true,
            bridgedInterfaces: resolvedIfaces,
            joinedExistingRouter: false,
            detail: nil
        )
        notifContinuation.yield(.snapshotChanged)

        do {
            let routerConfig = try P2PAutoLANBridgeBuilder.buildRouterConfig(
                interfaces: resolvedIfaces,
                fallbackZone: fallbackZone,
                fallbackNetworkBase: config.autoLANBridge.fallbackNetworkBase,
                softSeedProbeTimeout: autoBridgeSoftSeedTimeout
            )
            let handle = try await factory(routerConfig)
            do {
                try await handle.router.start()
            } catch {
                handle.cleanup()
                throw error
            }

            guard gen == bridgeReconcileGeneration, isRunning, userAttachedRouter == nil,
                  config.autoLANBridge.enabled else {
                await handle.router.stop()
                handle.cleanup()
                return
            }

            autoManagedRouter = handle.router
            autoManagedRouterCleanup = handle.cleanup
            autoManagedBridgeSignature = desiredSignature
            await syncAllSessionsBridging()
            await refreshAutoBridgeStatusFromRouter(handle.router)
            scheduleAutoBridgeProbeRefresh(generation: gen)
            notifContinuation.yield(.snapshotChanged)
        } catch {
            guard gen == bridgeReconcileGeneration else { return }
            autoBridgeStatus = P2PAutoLANBridgeStatus(
                state: .fallbackStandalone,
                autoEnabled: true,
                bridgedInterfaces: [],
                joinedExistingRouter: false,
                detail: "could not open \(resolvedIfaces.joined(separator: ", ")) (\(String(describing: error)))."
            )
            notifContinuation.yield(.snapshotChanged)
        }
    }

    private func scheduleAutoBridgeProbeRefresh(generation: UInt64) {
        autoBridgeProbeNotifyTask?.cancel()
        let delay = autoBridgeSoftSeedTimeout + .milliseconds(100)
        autoBridgeProbeNotifyTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            await self.refreshAutoBridgeAfterProbe(expectedGeneration: generation)
        }
    }

    private func refreshAutoBridgeAfterProbe(expectedGeneration: UInt64) async {
        guard expectedGeneration == bridgeReconcileGeneration,
              let router = autoManagedRouter else {
            return
        }
        await refreshAutoBridgeStatusFromRouter(router)
        notifContinuation.yield(.snapshotChanged)
    }

    private func refreshAutoBridgeStatusFromRouter(_ router: AppleTalkRouter) async {
        let snap = await router.snapshot()
        let localPorts = snap.ports.filter { !$0.kind.isExterior }
        let ifaces = localPorts.map(\.interface)
        let joinedExisting = localPorts.contains { $0.joinedExistingRouter }
        autoBridgeStatus = P2PAutoLANBridgeStatus(
            state: .active,
            autoEnabled: config.autoLANBridge.enabled,
            bridgedInterfaces: ifaces,
            joinedExistingRouter: joinedExisting,
            detail: nil
        )
    }

    private func stopAutoManagedRouter() async {
        autoBridgeProbeNotifyTask?.cancel()
        autoBridgeProbeNotifyTask = nil
        guard let router = autoManagedRouter else {
            autoManagedBridgeSignature = nil
            return
        }
        let cleanup = autoManagedRouterCleanup
        autoManagedRouter = nil
        autoManagedRouterCleanup = nil
        autoManagedBridgeSignature = nil
        await detachAllSessionPorts(from: router)
        await router.stop()
        cleanup?()
    }

    private func emitAction(_ dict: [String: String]) {
        guard let data = try? JSONSerialization.data(withJSONObject: dict, options: []),
              let json = String(data: data, encoding: .utf8) else {
            return
        }
        Self.browserHooks?.onActionJSON(json)
    }
}

#endif
