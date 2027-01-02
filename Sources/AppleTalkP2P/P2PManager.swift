// P2PManager.swift
// AppleTalkP2P
//
// Declares `P2PManager`: its state, how it is created, and its settings. Shared by both builds:
// - `P2PManager+Trust.swift`: invites, trust requests, permissions, blocking
// - `P2PManager+LANBridge.swift`: attachment to a router and to the AFP server
// Native, over Nostr relays and libdatachannel:
// - `P2PManager+Lifecycle.swift`, `P2PManager+Signaling.swift`, `P2PManager+Links.swift`,
//   `P2PManager+RouterPorts.swift`, `P2PManager+Lobby.swift`
// Browser, where the page does the signaling and WebRTC:
// - `P2PManager+Browser.swift`, `P2PBrowserLink.swift`

import AFPServer
import AppleTalkCore
public import AppleTalkRouter
import Foundation
import Logging
#if canImport(Network) && !os(WASI)
import Network
#endif
public import AfterTalkChat

let p2pLogger = Logger(label: "com.codebutler.aftertalk.p2p.manager")

/// The router of the automatic LAN bridge, not started yet, with what releases its ports afterwards
/// (the `wasm0` frame tap in the browser).
public struct P2PAutoBridgeRouter: Sendable {
    public let router: AppleTalkRouter
    public let cleanup: @Sendable () -> Void

    public init(router: AppleTalkRouter, cleanup: @escaping @Sendable () -> Void = {}) {
        self.router = router
        self.cleanup = cleanup
    }
}

/// Runs AfterTalk's trusted peers (`docs/P2P_PROTOCOL.md`): persistent identity and `TrustStore`,
/// optional presence in the public Directory, the sealed Trust Inbox, encrypted links to peers, and
/// their live attachment to an `AppleTalkRouter`, the standalone `P2PAppleTalkService` and the AFP
/// server.
public actor P2PManager {
    public nonisolated let identity: NodeIdentity
    public nonisolated let trustStore: TrustStore
    public nonisolated let datagramService: P2PAppleTalkService
    nonisolated let peerOriginTable = PeerOriginTable()
    /// Shared by every `P2PRouterPort` this manager attaches, so simultaneous peers never get the
    /// same network alias (`docs/P2P_PROTOCOL.md` §7.1).
    let aliasRegistry = NetworkAliasRegistry()
    public nonisolated let notifications: AsyncStream<P2PNotificationEvent>
    let notifCont: AsyncStream<P2PNotificationEvent>.Continuation

    var config: P2PNodeConfig
    var isRunning = false
    var activeGameLobbySockets: Set<UInt8> = []
    var activeSessions: [String: PeerSession] = [:]
    var directoryCards: [String: DirectoryPeerCard] = [:]
    var versionTracker = P2PVersionTracker()
    var versionNoticeLimiter = P2PVersionNoticeLimiter()
    /// When an approval or revocation that no relay took may be sent again, by peer.
    var noticeRetries: [String: ContinuousClock.Instant] = [:]
    var noticeRetryDelay: Duration = .seconds(30)
    /// The same for Trust Requests, by request ID.
    var requestRetries: [String: ContinuousClock.Instant] = [:]
    /// Trusted peers that the user disconnected. They stay so until ``connectPeer(peerID:)`` or the next start.
    var disconnectedPeers: Set<String> = []
    weak var attachedAFPServer: AFPServerCore?
    /// This computer's AppleTalk node on the links to peers (``startAppleTalkNode()``).
    var appleTalkNode: AppleTalkSocketHost?
    /// Whether the attached file server is to listen on ``appleTalkNode``.
    var offersAFPServer = false
    var isOfferingAFPServer = false
    /// The file server that listens there, with the ID of its listener.
    var peerAFPListener: (server: AFPServerCore, id: UUID)?

    // MARK: LAN bridge

    /// Explicitly user-managed `AppleTalkRouter` attached via `attachRouter(_:)`.
    /// `P2PManager` never modifies its ports or stops it when P2P disconnects or stops.
    weak var userAttachedRouter: AppleTalkRouter?
    /// The safe `.softSeed` router that `P2PManager` started itself, and owns.
    var autoManagedRouter: AppleTalkRouter?
    var autoManagedRouterCleanup: (@Sendable () -> Void)?
    var autoManagedBridgeSignature: String?
    var autoBridgeStatus: P2PAutoLANBridgeStatus
    var bridgeReconcileGeneration: UInt64 = 0
    var isReconcilingAutoBridge = false
    var needsAnotherAutoBridgeReconcile = false
    var autoBridgeProbeNotifyTask: Task<Void, Never>?
    let localInterfacesProvider: @Sendable () async -> [String]

    /// Work that waits in between and must not run twice at once.
    enum Turn: Hashable {
        case activation(peerID: String)
        case routerPort(peerID: String)
        case browserUpdate
    }
    /// The work that is going on, with those waiting to do the same.
    private var turns: [Turn: [CheckedContinuation<Void, Never>]] = [:]

    /// The chat room that trusted peers share (section 11). On while the node runs, unless the settings
    /// turn it off.
    public nonisolated let lobby: LobbyService
    /// Messages between two people in the Lobby.
    public nonisolated let lobbyMail: LobbyMail
    /// The Lobby for the people at this computer and on its networks. See ``openLobbyRoom(on:)``.
    public internal(set) var lobbyRoom: LobbyRoom?
    /// Takes what others in the Lobby send to this node alone.
    var lobbyWatchTask: Task<Void, Never>?
    /// The invites sent to computers in the Lobby, by Lobby ID.
    var lobbyRequests: [Data: String] = [:]
    /// When a Lobby ID last asked to become a trusted peer.
    var lobbyRequestTimes: [Data: ContinuousClock.Instant] = [:]

    #if os(WASI)
    // MARK: Browser

    // `nonisolated(unsafe)`: the browser build has only one thread.
    public nonisolated(unsafe) static var browserHooks: WASIP2PBridgeHooks?
    public nonisolated(unsafe) static weak var activeInstance: P2PManager?

    nonisolated let standaloneNetworkCache = StandaloneNetworkCache()
    var browserPeers: [String: WASIBrowserPeerInfo] = [:]
    var preSessionDDP: [String: [Data]] = [:]
    var preSessionControl: [String: [Data]] = [:]
    /// Public peers the user chose to visit since the start.
    var visitedPeerIDs: Set<String> = []
    var nostrRelayStatuses: [SignalingRelayStatus] = []
    var broadcastChannelReady = true
    var webrtcReady = true
    var controlSnapshotRefreshTask: Task<Void, Never>?

    public init(
        identity: NodeIdentity,
        trustStore: TrustStore,
        config: P2PNodeConfig,
        localInterfacesProvider: (@Sendable () async -> [String])? = nil
    ) {
        self.identity = identity
        self.trustStore = trustStore
        self.config = config
        self.lobby = Self.makeLobby(identity: identity, trustStore: trustStore, nodeName: config.displayName)
        self.lobbyMail = LobbyMail(lobby, storage: Self.lobbyStorage(trustStore, file: "lobby-messages.json"), peers: Self.lobbyPeers(trustStore))
        self.localInterfacesProvider = localInterfacesProvider ?? { P2PAutoLANBridgeBuilder.defaultLocalInterfaces() }
        self.autoBridgeStatus = config.autoLANBridge.enabled ? .standby : .disabled
        peerOriginTable.acceptsGuests = config.effectiveVisibility == .publicOpen
        self.datagramService = P2PAppleTalkService(
            virtualNetwork: identity.defaultVirtualNetwork,
            localNode: identity.defaultVirtualNode,
            localZone: config.zoneName
        )
        var cont: AsyncStream<P2PNotificationEvent>.Continuation!
        self.notifications = AsyncStream { cont = $0 }
        self.notifCont = cont
        Self.activeInstance = self
    }
    #else
    // MARK: Native

    /// Makes the `AppleTalkRouter` of the automatic LAN bridge (tests inject in-memory ports).
    public typealias AutoLANBridgeRouterFactory = @Sendable (AppleTalkRouterConfig) async throws -> AppleTalkRouter

    let signaling: any SignalingTransport
    public nonisolated let files: PeerFiles
    let inMemoryPeerNetwork: InMemoryPeerNetwork?
    let enableSTUN: Bool
    let autoLANBridgeRouterFactory: AutoLANBridgeRouterFactory
    let autoBridgeSoftSeedTimeout: Duration

    var lastPresencePublishAt: Date = .distantPast
    /// Changes of the relay settings that are not in effect yet. The Directory card waits for them.
    var relayChangesInProgress = 0
    var pendingPresenceReplyTask: Task<Void, Never>?
    var publicGuests: [String: PublicGuest] = [:]
    var linkFailures: [String: LinkFailure] = [:]
    /// Digests of signals already handled, per peer, with the time each may be forgotten.
    var handledSignals: [String: [Data: ContinuousClock.Instant]] = [:]
    var pendingWebRTCTransports: [String: PendingWebRTC] = [:]
    var inMemoryEstablishingPeers: Set<String> = []
    /// Per-peer monotonic generation bumped on every disconnect/revoke/stop so an in-flight
    /// `activateSession` or `attachPeerRouterPort` cannot resurrect a port after disconnect returns.
    var peerLifecycleGenerations: [String: UInt64] = [:]
    /// All `P2PRouterPort` attachments currently in-flight or attached, keyed by `port.id`.
    /// Registered synchronously *before* `await router.attachPort(port)` so concurrent
    /// `disconnectPeer`, `attachRouter`, or `stop()` always detaches ports from the exact
    /// router instance even while `attachPort` or `activateSession` is still suspended.
    var trackedRouterPorts: [String: TrackedRouterPort] = [:]
    var subscribedTopics: Set<String> = []
    /// Peers whose keys are being looked for, by the topic of their key card.
    var keyRequests: [String: String] = [:]
    /// When this node publishes its own keys.
    var keyCardSchedule = KeyCardSchedule()
    /// Bumped on every start and stop, see `SessionGeneration`.
    var lifecycleGeneration: UInt64 = 0
    var eventLoopTask: Task<Void, Never>?
    var heartbeatTask: Task<Void, Never>?
    /// Looks for changes that `aft p2p` commands and other processes make to the trust store.
    var trustWatchTask: Task<Void, Never>?
    /// See `start(linksToPeers:)`.
    var linksToPeers = true

    #if canImport(Network)
    var pathMonitor: NWPathMonitor?
    var lastPathSignature: String?
    #endif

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
        self.lobby = Self.makeLobby(identity: identity, trustStore: trustStore, nodeName: config.displayName)
        self.lobbyMail = LobbyMail(lobby, storage: Self.lobbyStorage(trustStore, file: "lobby-messages.json"), peers: Self.lobbyPeers(trustStore))
        self.files = PeerFiles(mail: lobbyMail)
        self.inMemoryPeerNetwork = inMemoryPeerNetwork
        self.enableSTUN = enableSTUN
        self.localInterfacesProvider = localInterfacesProvider ?? { P2PAutoLANBridgeBuilder.defaultLocalInterfaces() }
        self.autoLANBridgeRouterFactory = autoLANBridgeRouterFactory ?? { routerConfig in
            AppleTalkRouter(config: routerConfig)
        }
        self.autoBridgeSoftSeedTimeout = autoLANBridgeSoftSeedTimeout
        self.autoBridgeStatus = config.autoLANBridge.enabled ? .standby : .disabled
        peerOriginTable.acceptsGuests = config.effectiveVisibility == .publicOpen
        self.datagramService = P2PAppleTalkService(
            virtualNetwork: identity.defaultVirtualNetwork,
            localNode: identity.defaultVirtualNode,
            localZone: config.zoneName
        )

        let (stream, cont) = AsyncStream.makeStream(of: P2PNotificationEvent.self)
        self.notifications = stream
        self.notifCont = cont
    }
    #endif

    // MARK: - Settings

    public func currentConfig() -> P2PNodeConfig {
        config
    }

    /// Changes the settings and announces the new relays and visibility together, so that a node that
    /// goes Unlisted is not announced on its new relays first. `announce` announces in any case.
    public func updateConfig(announce: Bool = false, _ mutate: @Sendable (inout P2PNodeConfig) -> Void) async {
        let old = config
        mutate(&config)
        let new = config
        peerOriginTable.acceptsGuests = config.effectiveVisibility == .publicOpen
        #if !os(WASI)
        // Set before the first `await`, so that no announcement with the new settings goes to the old relays.
        if new.relays != old.relays { relayChangesInProgress += 1 }
        #endif
        if config.zoneName != old.zoneName {
            await datagramService.setLocalZone(resolvedLocalZoneName())
            for session in activeSessions.values where session.routerPort == nil {
                await sendStandaloneControlAnnouncement(on: session.linkFanout)
            }
        }
        await configChanged(from: old, to: new, announce: announce)
        if config.autoLANBridge != old.autoLANBridge || config.zoneName != old.zoneName {
            await reconcileAutoLANBridge()
        } else {
            notifCont.yield(.snapshotChanged)
        }
    }

    /// Sets the visibility and announces it, also when it is the same as before.
    public func setVisibility(_ visibility: PeerVisibility) async {
        let old = config
        config.visibility = visibility
        peerOriginTable.acceptsGuests = config.effectiveVisibility == .publicOpen
        await configChanged(from: old, to: config, announce: true)
        notifCont.yield(.snapshotChanged)
    }

    /// Sets the DDP sockets of active LAN game lobbies, whose traffic is sent ahead of the rest
    /// (`docs/P2P_PROTOCOL.md` §6.2).
    public func setActiveGameLobbies(count _: Int, sockets: Set<UInt8> = []) async {
        guard activeGameLobbySockets != sockets else { return }
        activeGameLobbySockets = sockets
        await propagateGameLobbySockets()
    }

    /// Runs `work` once all earlier work with the same `turn` is done. It must not ask for that turn again.
    func taking(_ turn: Turn, _ work: () async -> Void) async {
        if turns[turn] == nil {
            turns[turn] = []
        } else {
            // The one before hands over directly, so the turn stays taken in between.
            await withCheckedContinuation { turns[turn]?.append($0) }
        }
        await work()
        if turns[turn]?.isEmpty == false {
            turns[turn]?.removeFirst().resume()
        } else {
            turns[turn] = nil
        }
    }

    func propagateGameLobbySockets() async {
        let sockets = activeGameLobbySockets
        await datagramService.updateGameLobbySockets(sockets)
        for session in activeSessions.values {
            await session.routerPort?.updateGameLobbySockets(sockets)
        }
    }
}
