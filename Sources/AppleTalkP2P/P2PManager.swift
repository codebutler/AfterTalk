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
import Foundation
public import AppleTalkRouter
public import AFPServer
#endif

// MARK: - Configuration & Notifications

public struct P2PNodeConfig: Codable, Equatable, Sendable {
    public var displayName: String
    public var zoneName: String
    public var note: String
    public var visibility: PeerVisibility
    public var privacyPolicy: RequestPrivacyPolicy
    public var relays: [String]
    public var turnServer: TURNServerConfig
    public var advertisedServices: [String]
    public var powDifficulty: Int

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
        powDifficulty: Int = 12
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
    }
}

public enum P2PNotificationEvent: Equatable, Sendable {
    case incomingTrustRequest(PendingTrustRequest)
    case trustAutoApproved(TrustedPeerRecord)
    case trustAccepted(TrustedPeerRecord)
    case peerConnected(peerID: String, displayName: String, relayed: Bool)
    case peerDisconnected(peerID: String, displayName: String)
    case peerRevoked(peerID: String, displayName: String)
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
        activeGuestPeerIDs: [String] = []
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
    }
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
        let link: any PeerChannelLink
        var routerPort: P2PRouterPort?
        var remoteVirtualNetwork: UInt16
        var state: PeerConnectionState
    }

    /// Thread-safe synchronous map from P2P virtual/aliased AppleTalk networks to verified
    /// ``AFPSessionOrigin`` so `AFPServerConfig.sessionOriginResolver` can resolve origins
    /// synchronously inside `ASPGetStatus` and `FPLogin`.
    private final class PeerOriginTable: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [String: (networks: Set<UInt16>, ranges: [AppleTalkNetworkRange], origin: AFPSessionOrigin)] = [:]

        func set(peerID: String, networks: Set<UInt16>, ranges: [AppleTalkNetworkRange], origin: AFPSessionOrigin) {
            lock.lock()
            entries[peerID.lowercased()] = (networks, ranges, origin)
            lock.unlock()
        }

        func remove(peerID: String) {
            lock.lock()
            entries.removeValue(forKey: peerID.lowercased())
            lock.unlock()
        }

        func resolve(_ address: AppleTalkAddress?) -> AFPSessionOrigin {
            guard let net = address?.network, net != 0 else { return .localLAN }
            lock.lock()
            defer { lock.unlock() }
            for entry in entries.values {
                if entry.networks.contains(net) || entry.ranges.contains(where: { $0.contains(net) }) {
                    return entry.origin
                }
            }
            return .localLAN
        }
    }

    public nonisolated let identity: NodeIdentity
    public nonisolated let trustStore: TrustStore
    private nonisolated let peerOriginTable = PeerOriginTable()
    public nonisolated let datagramService: P2PAppleTalkService

    private var config: P2PNodeConfig
    private let signaling: any SignalingTransport
    private let inMemoryPeerNetwork: InMemoryPeerNetwork?
    private weak var attachedRouter: AppleTalkRouter?
    private weak var attachedAFPServer: AFPServerCore?
    private var shareAudienceProvider: (@Sendable (String) -> AFPP2PAudience)?

    private var isRunning = false
    private var directoryCards: [String: DirectoryPeerCard] = [:]
    private var activeSessions: [String: ActivePeerSession] = [:]
    private var pendingUDPTransports: [String: (nonce: String, transport: EncryptedUDPPeerTransport)] = [:]
    private var subscribedTopics: Set<String> = []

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

    public init(
        identity: NodeIdentity,
        trustStore: TrustStore = TrustStore(),
        config: P2PNodeConfig = P2PNodeConfig(),
        signaling: (any SignalingTransport)? = nil,
        inMemoryPeerNetwork: InMemoryPeerNetwork? = nil
    ) {
        self.identity = identity
        self.trustStore = trustStore
        self.config = config
        self.signaling = signaling ?? NostrRelayPool(relayURLs: config.relays)
        self.inMemoryPeerNetwork = inMemoryPeerNetwork
        self.datagramService = P2PAppleTalkService(
            virtualNetwork: identity.defaultVirtualNetwork,
            localNode: identity.defaultVirtualNode
        )

        let (stream, cont) = AsyncStream.makeStream(of: P2PNotificationEvent.self)
        self.notifications = stream
        self.notifCont = cont
    }

    // MARK: - Attachment Hooks (Router + AFPServer)

    public func attachRouter(_ router: AppleTalkRouter?) {
        self.attachedRouter = router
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
        if let hit = await datagramService.resolveOrigin(for: address) {
            return hit.isPublicGuest
                ? .p2pPublicGuest(peerID: hit.peerID, displayName: hit.displayName)
                : .p2pTrusted(peerID: hit.peerID, displayName: hit.displayName)
        }
        guard let net = address?.network, net != 0 else { return .localLAN }
        for session in activeSessions.values {
            if let port = session.routerPort, await port.ownsLocalNetwork(net) {
                return session.isPublicGuest
                    ? .p2pPublicGuest(peerID: session.peerID, displayName: session.displayName)
                    : .p2pTrusted(peerID: session.peerID, displayName: session.displayName)
            }
            if session.remoteVirtualNetwork == net {
                return session.isPublicGuest
                    ? .p2pPublicGuest(peerID: session.peerID, displayName: session.displayName)
                    : .p2pTrusted(peerID: session.peerID, displayName: session.displayName)
            }
        }
        return .localLAN
    }

    // MARK: - Lifecycle

    public func start() async {
        guard !isRunning else { return }
        isRunning = true

        await signaling.start()

        // Always subscribe to our personal sealed Trust Inbox (last 7 days for offline request delivery!)
        let inboxTag = TrysteroTopics.inboxTag(for: identity.peerID)
        let sevenDaysAgo = Int64(Date().timeIntervalSince1970) - 7 * 24 * 3600
        await subscribeOnce(topicTag: inboxTag, since: sevenDaysAgo)

        // Subscribe to public Directory (so user can browse Directory tab anytime)
        await subscribeOnce(topicTag: TrysteroTopics.directoryTopicHash, since: Int64(Date().timeIntervalSince1970) - 180)

        // Subscribe to pairwise topics for every existing Trusted Peer
        for peer in trustStore.trustedPeers {
            await subscribeOnce(topicTag: TrysteroTopics.pairwiseTopicHash(identity.peerID, peer.peerID), since: nil)
        }

        // Start signaling event listener
        let evStream = signaling.events
        eventLoopTask = Task { [weak self] in
            for await event in evStream {
                guard let self else { break }
                await self.handleSignalingEvent(event)
            }
        }

        // Publish initial presence if Discoverable/Public, and kick off trusted peer handshakes
        await publishPresenceIfVisible()
        for peer in trustStore.trustedPeers {
            await initiatePeerConnection(peerID: peer.peerID, encryptionPublicKeyHex: peer.encryptionPublicKeyHex, displayName: peer.displayName, isPublicGuest: false)
        }

        // Periodic presence heartbeat (60s) + directory TTL pruning + connection state refresh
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
        guard isRunning else { return }
        isRunning = false
        stopNetworkPathMonitor()
        heartbeatTask?.cancel()
        heartbeatTask = nil
        eventLoopTask?.cancel()
        eventLoopTask = nil

        let sessions = Array(activeSessions.values)
        activeSessions.removeAll()
        for s in sessions {
            await teardownSession(s)
        }
        for (_, pending) in pendingUDPTransports {
            await pending.transport.close()
        }
        pendingUDPTransports.removeAll()
        subscribedTopics.removeAll()
        await signaling.stop()
        notifCont.yield(.snapshotChanged)
    }

    // MARK: - Config & Visibility Updates

    public func updateConfig(_ mutate: @Sendable (inout P2PNodeConfig) -> Void) async {
        let oldVis = config.visibility
        mutate(&config)
        if isRunning && config.visibility != oldVis {
            await publishPresenceIfVisible()
        }
        notifCont.yield(.snapshotChanged)
    }

    public func setVisibility(_ visibility: PeerVisibility) async {
        config.visibility = visibility
        if isRunning {
            await publishPresenceIfVisible()
        }
        notifCont.yield(.snapshotChanged)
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
            inviteToken: parsed.inviteToken
        )
    }

    @discardableResult
    public func sendTrustRequest(
        peerID: String,
        encryptionPublicKeyHex: String,
        displayName: String,
        zoneName: String = "",
        note: String = "",
        permissions: PeerPermissions = .defaultTrusted,
        inviteToken: String? = nil
    ) async throws -> PendingTrustRequest {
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
            inviteToken: inviteToken
        )
        notifCont.yield(.snapshotChanged)
        return req
    }

    /// Connect immediately to a Public directory peer as a restricted guest (no trust approval required).
    public func connectPublicGuest(peerID: String) async throws {
        let key = peerID.lowercased()
        guard let card = directoryCards[key], card.isPublicOpen else {
            throw P2PIdentityError.invalidPeerCode("Peer is not advertising Public access.")
        }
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

    /// Revoke trust for a peer: immediately closes P2P tunnel, detaches router port,
    /// disconnects active AFP sessions, and sends a sealed `trust_revoked` notice.
    public func revokePeer(peerID: String) async {
        let key = peerID.lowercased()
        let existing = trustStore.trustedPeer(for: key)
        trustStore.removeTrustedPeer(peerID: key)
        await disconnectPeerImmediately(peerID: key)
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

        if var session = activeSessions[key] {
            if let routerPort = session.routerPort {
                await routerPort.updatePolicy(newPolicy)
                if let router = attachedRouter {
                    if updated.permissions.allowRouterBridge {
                        await router.updatePortPolicy(id: routerPort.id, policy: newPolicy)
                    } else {
                        await router.detachPort(id: routerPort.id)
                        session.routerPort = nil
                        activeSessions[key] = session
                    }
                }
            } else if updated.permissions.allowRouterBridge, let router = attachedRouter {
                let port = makeRouterPort(for: session, policy: newPolicy)
                if (try? await router.attachPort(port)) != nil {
                    session.routerPort = port
                    activeSessions[key] = session
                }
            }
        }
        notifCont.yield(.snapshotChanged)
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

    /// Trigger ICE restart on all active peer links (called automatically on sleep/wake or network switch).
    public func restartAllTransports() async {
        for session in activeSessions.values {
            await session.link.restartICE()
        }
    }

    // MARK: - Snapshot

    public func snapshot() async -> P2PSnapshot {
        var states: [String: PeerConnectionState] = [:]
        var aliases: [String: [NetworkRangeAlias]] = [:]
        var guests: [String] = []

        for (pid, session) in activeSessions {
            states[pid] = await session.link.connectionState()
            var aliasRanges: [AppleTalkNetworkRange] = []
            if let port = session.routerPort {
                let portAliases = await port.activeAliases()
                aliases[pid] = portAliases
                aliasRanges = portAliases.map(\.localAliasRange)
            }
            let origin: AFPSessionOrigin = session.isPublicGuest
                ? .p2pPublicGuest(peerID: session.peerID, displayName: session.displayName)
                : .p2pTrusted(peerID: session.peerID, displayName: session.displayName)
            peerOriginTable.set(peerID: pid, networks: [session.remoteVirtualNetwork], ranges: aliasRanges, origin: origin)
            if session.isPublicGuest {
                guests.append(pid)
            }
        }
        for (pid, pending) in pendingUDPTransports where states[pid] == nil {
            states[pid] = await pending.transport.connectionState()
        }

        let now = Date()
        let freshDir = directoryCards.values
            .filter { now.timeIntervalSince($0.seenAt) <= Self.directoryTTLSeconds && $0.peerID != identity.peerID }
            .sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }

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
            activeGuestPeerIDs: guests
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
        directoryCards[dirCard.peerID] = dirCard
        if directoryCards.count > Self.directoryMaxEntries {
            let sorted = directoryCards.values.sorted { $0.seenAt > $1.seenAt }
            directoryCards = Dictionary(uniqueKeysWithValues: sorted.prefix(Self.directoryMaxEntries).map { ($0.peerID, $0) })
        }

        // Update lastSeen for trusted peers and initiate connection if offline
        if let trusted = trustStore.trustedPeer(for: dirCard.peerID) {
            trustStore.touchLastSeen(peerID: trusted.peerID, displayName: dirCard.displayName, zoneName: dirCard.zoneName)
            if activeSessions[trusted.peerID] == nil {
                await initiatePeerConnection(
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
              let msg = try? JSONDecoder().decode(SignedInboxMessage.self, from: plaintext) else {
            return
        }
        guard msg.fromPeerID != identity.peerID else { return }
        guard msg.verify(minRequestPowDifficulty: min(config.powDifficulty, 8)) else { return }

        switch msg.kind {
        case .trustRequest:
            let outcome = trustStore.recordIncomingRequest(
                peerID: msg.fromPeerID,
                encryptionPublicKeyHex: msg.fromEncryptionPublicKeyHex,
                displayName: msg.displayName,
                zoneName: msg.zoneName,
                note: msg.note,
                inviteToken: msg.inviteToken,
                privacyPolicy: config.privacyPolicy
            )
            switch outcome {
            case .queued(let req):
                notifCont.yield(.incomingTrustRequest(req))
                notifCont.yield(.snapshotChanged)
            case .autoApprovedByInvite(let peer):
                await subscribeOnce(topicTag: TrysteroTopics.pairwiseTopicHash(identity.peerID, peer.peerID), since: nil)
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
                await initiatePeerConnection(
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
            guard config.visibility == .publicOpen, !trustStore.isBlocked(msg.fromPeerID) else { return }
            let key = msg.fromPeerID.lowercased()
            await subscribeOnce(topicTag: TrysteroTopics.pairwiseTopicHash(identity.peerID, key), since: nil)
            await initiatePeerConnection(
                peerID: key,
                encryptionPublicKeyHex: msg.fromEncryptionPublicKeyHex,
                displayName: msg.displayName.isEmpty ? "Guest" : msg.displayName,
                isPublicGuest: true
            )
            notifCont.yield(.snapshotChanged)
        }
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
              signal.fromPeerID == peerID.lowercased() else {
            return
        }

        switch signal.kind {
        case .offer, .answer, .candidate, .iceRestart:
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

            // Real encrypted UDP transport with deterministic polite/impolite glare resolution
            let transport: EncryptedUDPPeerTransport
            var replaceExistingSession = false
            if let existing = pendingUDPTransports[peerID], existing.nonce == signal.sessionNonce {
                transport = existing.transport
            } else if signal.kind == .offer, let existing = pendingUDPTransports[peerID] {
                // Glare: both sides sent an offer with different nonces simultaneously.
                // Higher peerID (initiator) wins; polite peer yields and adopts the initiator's nonce!
                let iAmInitiator = TrysteroTopics.isInitiator(localPeerID: identity.peerID, remotePeerID: peerID)
                if iAmInitiator {
                    // Ignore polite peer's competing offer; re-send our own offer so they adopt ours
                    let myCandidates = (try? await existing.transport.openAndGatherCandidates(performSTUN: false)) ?? []
                    let reOffer = PairwiseSignalMessage(
                        kind: .offer,
                        fromPeerID: identity.peerID,
                        sessionNonce: existing.nonce,
                        ephemeralPublicKeyHex: await existing.transport.ephemeralPublicKeyHex(),
                        candidates: myCandidates
                    )
                    if let enc = try? reOffer.encrypt(with: pairKey) {
                        try? await signaling.publish(
                            topicTag: TrysteroTopics.pairwiseTopicHash(identity.peerID, peerID),
                            content: enc,
                            ephemeral: true
                        )
                    }
                    return
                } else {
                    // Polite peer yields: close stale transport and adopt the initiator's sessionNonce!
                    await existing.transport.close()
                    let fresh = EncryptedUDPPeerTransport(
                        localPeerID: identity.peerID,
                        remotePeerID: peerID,
                        sessionNonce: signal.sessionNonce,
                        turnConfig: config.turnServer.isConfigured ? config.turnServer : nil
                    )
                    pendingUDPTransports[peerID] = (signal.sessionNonce, fresh)
                    transport = fresh
                    replaceExistingSession = true
                }
            } else {
                let fresh = EncryptedUDPPeerTransport(
                    localPeerID: identity.peerID,
                    remotePeerID: peerID,
                    sessionNonce: signal.sessionNonce,
                    turnConfig: config.turnServer.isConfigured ? config.turnServer : nil
                )
                pendingUDPTransports[peerID] = (signal.sessionNonce, fresh)
                transport = fresh
                replaceExistingSession = (activeSessions[peerID]?.sessionNonce != signal.sessionNonce)
            }

            let localCandidates = (try? await transport.openAndGatherCandidates(performSTUN: true)) ?? []
            await transport.applyRemoteSignal(
                ephemeralPublicKeyHex: signal.ephemeralPublicKeyHex,
                candidates: signal.candidates
            )

            if signal.kind == .offer || signal.kind == .iceRestart {
                let reply = PairwiseSignalMessage(
                    kind: .answer,
                    fromPeerID: identity.peerID,
                    sessionNonce: signal.sessionNonce,
                    ephemeralPublicKeyHex: await transport.ephemeralPublicKeyHex(),
                    candidates: localCandidates
                )
                if let enc = try? reply.encrypt(with: pairKey) {
                    try? await signaling.publish(
                        topicTag: TrysteroTopics.pairwiseTopicHash(identity.peerID, peerID),
                        content: enc,
                        ephemeral: true
                    )
                }
            }

            if activeSessions[peerID] == nil || replaceExistingSession {
                if let old = activeSessions.removeValue(forKey: peerID), old.sessionNonce != signal.sessionNonce {
                    await datagramService.detachPeer(peerID: old.peerID)
                    if let oldPort = old.routerPort, let router = attachedRouter {
                        await router.detachPort(id: oldPort.id)
                    }
                }
                await activateSession(
                    peerID: peerID,
                    encryptionPublicKeyHex: encryptionPublicKeyHex,
                    displayName: displayName,
                    isPublicGuest: isPublicGuest,
                    sessionNonce: signal.sessionNonce,
                    link: transport
                )
            }

        case .bye:
            await disconnectPeerImmediately(peerID: peerID)
        }
    }

    // MARK: - Connection Establishment & Teardown

    private func initiatePeerConnection(
        peerID: String,
        encryptionPublicKeyHex: String,
        displayName: String,
        isPublicGuest: Bool
    ) async {
        let key = peerID.lowercased()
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

        // Real encrypted UDP hole-punching
        let nonce = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16)
        let sessionNonce = String(nonce)
        let transport = EncryptedUDPPeerTransport(
            localPeerID: identity.peerID,
            remotePeerID: key,
            sessionNonce: sessionNonce,
            turnConfig: config.turnServer.isConfigured ? config.turnServer : nil
        )
        pendingUDPTransports[key] = (sessionNonce, transport)
        let candidates = (try? await transport.openAndGatherCandidates(performSTUN: true)) ?? []

        if let theirEnc = Data(p2pHexString: encryptionPublicKeyHex),
           let pairKey = try? identity.derivePairwiseKey(peerEncryptionPublicKey: theirEnc) {
            let offer = PairwiseSignalMessage(
                kind: .offer,
                fromPeerID: identity.peerID,
                sessionNonce: sessionNonce,
                ephemeralPublicKeyHex: await transport.ephemeralPublicKeyHex(),
                candidates: candidates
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
    }

    private func establishInMemorySession(
        peerID: String,
        encryptionPublicKeyHex: String,
        displayName: String,
        isPublicGuest: Bool,
        sessionNonce: String
    ) async {
        guard let net = inMemoryPeerNetwork else { return }
        let link = await net.connect(localPeerID: identity.peerID, remotePeerID: peerID)
        await activateSession(
            peerID: peerID,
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
        let perms = isPublicGuest
            ? PeerPermissions.publicGuest
            : (trustStore.trustedPeer(for: key)?.permissions ?? .defaultTrusted)
        let policy = perms.toRouterPolicy(isPublicGuest: isPublicGuest)

        let remotePub = Data(p2pHexString: key) ?? Data()
        let remoteVNet = remotePub.count == 32 ? NodeIdentity.defaultVirtualNetwork(for: remotePub) : 40001

        // Attach to standalone P2PAppleTalkService (always active for direct Chooser/AFP/PAP!)
        await datagramService.attachPeer(
            peerID: key,
            displayName: displayName,
            isPublicGuest: isPublicGuest,
            remoteVirtualNetwork: remoteVNet,
            policy: policy,
            link: link
        )

        var session = ActivePeerSession(
            peerID: key,
            displayName: displayName,
            encryptionPublicKeyHex: encryptionPublicKeyHex,
            isPublicGuest: isPublicGuest,
            sessionNonce: sessionNonce,
            link: link,
            routerPort: nil,
            remoteVirtualNetwork: remoteVNet,
            state: await link.connectionState()
        )

        // Dynamically hot-plug into AppleTalkRouter if Bridge Local Macs is enabled!
        if !isPublicGuest, perms.allowRouterBridge, let router = attachedRouter {
            let port = makeRouterPort(for: session, policy: policy)
            if (try? await router.attachPort(port)) != nil {
                session.routerPort = port
            }
        }

        activeSessions[key] = session
        let origin: AFPSessionOrigin = isPublicGuest
            ? .p2pPublicGuest(peerID: key, displayName: displayName)
            : .p2pTrusted(peerID: key, displayName: displayName)
        peerOriginTable.set(peerID: key, networks: [remoteVNet], ranges: [], origin: origin)
        trustStore.touchLastSeen(peerID: key)
        notifCont.yield(.peerConnected(peerID: key, displayName: displayName, relayed: link.isRelayed))
        notifCont.yield(.snapshotChanged)
    }

    private func makeRouterPort(for session: ActivePeerSession, policy: PortForwardingPolicy) -> P2PRouterPort {
        let routerRef = attachedRouter
        return P2PRouterPort(
            peerID: session.peerID,
            displayName: session.displayName,
            isPublicGuest: session.isPublicGuest,
            policy: policy,
            link: session.link,
            localPeerID: identity.peerID,
            localDisplayName: config.displayName,
            localZoneName: config.zoneName,
            localVirtualNetwork: identity.defaultVirtualNetwork,
            occupiedRangesProvider: {
                guard let routerRef else { return [] }
                return await routerRef.usedNetworkRanges()
            }
        )
    }

    private func disconnectPeerImmediately(peerID: String) async {
        let key = peerID.lowercased()
        if let pending = pendingUDPTransports.removeValue(forKey: key) {
            await pending.transport.close()
        }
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
        if let port = session.routerPort, let router = attachedRouter {
            await router.detachPort(id: port.id)
        }
        await session.link.close()
    }

    // MARK: - Signaling Helpers

    private func subscribeOnce(topicTag: String, since: Int64?) async {
        if subscribedTopics.insert(topicTag).inserted {
            await signaling.subscribe(topicTag: topicTag, since: since)
        }
    }

    private func publishPresenceIfVisible() async {
        guard isRunning else { return }
        // Unlisted nodes NEVER publish anything to the public Directory!
        guard config.visibility == .discoverable || config.visibility == .publicOpen else { return }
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
        inviteToken: String?
    ) async throws {
        guard let recipientEncPub = Data(p2pHexString: recipientEncPubHex), recipientEncPub.count == 32 else {
            throw P2PIdentityError.invalidKeyLength
        }
        let msg = try SignedInboxMessage(
            kind: kind,
            identity: identity,
            displayName: config.displayName,
            zoneName: config.zoneName,
            note: note,
            inviteToken: inviteToken,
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
            p2pLogger.info("Network path changed (\(prev) -> \(signature)); triggering ICE restart on active peers")
            await restartAllTransports()
        }
        lastPathSignature = signature
        #endif
    }
}

#else

/// Browser/WASI peer snapshot pushed from `scripts/wasm/demo/p2p-bridge.mjs`
/// (`BroadcastChannel` multi-tab peering + WebRTC `RTCPeerConnection` data channels).
public struct WASIBrowserPeerInfo: Sendable, Equatable {
    public let peerID: String
    public let displayName: String
    public let zoneName: String
    public let transport: String
    public let txFrames: Int
    public let rxFrames: Int

    public init(
        peerID: String,
        displayName: String,
        zoneName: String,
        transport: String,
        txFrames: Int = 0,
        rxFrames: Int = 0
    ) {
        self.peerID = peerID
        self.displayName = displayName
        self.zoneName = zoneName
        self.transport = transport
        self.txFrames = txFrames
        self.rxFrames = rxFrames
    }
}

/// Host bridge hooks installed by `WASIVNetBridge` on WASI so `P2PManager` drives
/// the real browser `BroadcastChannel` + WebRTC P2P fabric with zero `#if os(WASI)`
/// inside `AfterTalkGUI/Services/P2PService.swift`.
public struct WASIP2PBridgeHooks: Sendable {
    public let onStart: @Sendable (String, String) -> Void
    public let onStop: @Sendable () -> Void
    public let onAcceptSignal: @Sendable (String) -> Void
    public let onCreateOffer: @Sendable () -> String?

    public init(
        onStart: @escaping @Sendable (String, String) -> Void,
        onStop: @escaping @Sendable () -> Void,
        onAcceptSignal: @escaping @Sendable (String) -> Void,
        onCreateOffer: @escaping @Sendable () -> String?
    ) {
        self.onStart = onStart
        self.onStop = onStop
        self.onAcceptSignal = onAcceptSignal
        self.onCreateOffer = onCreateOffer
    }
}

/// Browser/WASI `P2PManager` actor exposing the same trust store, relay status,
/// invite links, and live snapshot API for the Platinum Peers UI and browser WebRTC bridge.
public actor P2PManager {
    public nonisolated(unsafe) static var browserHooks: WASIP2PBridgeHooks?
    public nonisolated(unsafe) static weak var activeInstance: P2PManager?

    public let identity: NodeIdentity
    private let trustStore: TrustStore
    private var config: P2PNodeConfig
    private var isRunning = false
    private var browserPeers: [String: WASIBrowserPeerInfo] = [:]
    private var broadcastChannelReady = true
    private var webrtcReady = true
    private let notifContinuation: AsyncStream<P2PNotificationEvent>.Continuation
    public nonisolated let notifications: AsyncStream<P2PNotificationEvent>

    public init(identity: NodeIdentity, trustStore: TrustStore, config: P2PNodeConfig) {
        self.identity = identity
        self.trustStore = trustStore
        self.config = config
        var cont: AsyncStream<P2PNotificationEvent>.Continuation!
        self.notifications = AsyncStream { cont = $0 }
        self.notifContinuation = cont
        Self.activeInstance = self
    }

    public func updateConfig(_ mutate: @Sendable (inout P2PNodeConfig) -> Void) {
        mutate(&config)
    }

    public func setVisibility(_ visibility: PeerVisibility) {
        config.visibility = visibility
    }

    public func start() {
        isRunning = true
        Self.browserHooks?.onStart(config.displayName, config.zoneName)
        notifContinuation.yield(.snapshotChanged)
    }

    public func stop() {
        isRunning = false
        browserPeers.removeAll()
        Self.browserHooks?.onStop()
        notifContinuation.yield(.snapshotChanged)
    }

    /// Updates live browser P2P peer list pushed from `p2p-bridge.mjs` via `aftertalk_p2p_on_event`.
    public func applyBrowserBridgeUpdate(
        peers: [WASIBrowserPeerInfo],
        broadcastChannelAvailable: Bool,
        webrtcAvailable: Bool
    ) {
        self.broadcastChannelReady = broadcastChannelAvailable
        self.webrtcReady = webrtcAvailable

        let previousIDs = Set(browserPeers.keys)
        var nextMap: [String: WASIBrowserPeerInfo] = [:]
        for p in peers {
            nextMap[p.peerID] = p
            if !previousIDs.contains(p.peerID) {
                notifContinuation.yield(.peerConnected(
                    peerID: p.peerID,
                    displayName: p.displayName,
                    relayed: false
                ))
            }
        }
        for oldID in previousIDs where nextMap[oldID] == nil {
            let name = browserPeers[oldID]?.displayName ?? oldID
            notifContinuation.yield(.peerDisconnected(peerID: oldID, displayName: name))
        }
        browserPeers = nextMap
        notifContinuation.yield(.snapshotChanged)
    }

    public func attachRouter(_ router: AppleTalkRouter?) {}
    public func attachAFPServer(_ server: AFPServerCore?) {}

    public func createInviteURI(
        permissions: PeerPermissions = .defaultTrusted,
        shareOverrides: [String: AFPShareAccessLevel] = [:]
    ) -> (uri: String, token: OneTimeInviteToken) {
        let token = trustStore.createOneTimeInvite(
            permissions: permissions,
            shareOverrides: shareOverrides
        )
        let uri = "aftertalk://peer/\(identity.peerCode)?invite=\(token.token)"
        return (uri, token)
    }

    public func sendTrustRequest(
        peerID: String,
        encryptionPublicKeyHex: String,
        displayName: String,
        zoneName: String,
        note: String = ""
    ) throws -> PendingTrustRequest {
        let req = trustStore.recordOutgoingRequest(
            peerID: peerID,
            encryptionPublicKeyHex: encryptionPublicKeyHex,
            displayName: displayName,
            zoneName: zoneName,
            note: note
        )
        notifContinuation.yield(.snapshotChanged)
        return req
    }

    public func sendTrustRequest(peerReference: String, note: String = "") throws -> PendingTrustRequest {
        let trimmed = peerReference.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw P2PIdentityError.unavailableOnWASI("Enter a peer code, invite URI, or WebRTC offer/answer code.")
        }
        if trimmed.hasPrefix("aftertalk-offer:") || trimmed.hasPrefix("aftertalk-answer:") {
            Self.browserHooks?.onAcceptSignal(trimmed)
        }
        let req = trustStore.recordOutgoingRequest(
            peerID: trimmed,
            encryptionPublicKeyHex: trimmed,
            displayName: trimmed.hasPrefix("aftertalk-") ? "WebRTC Peer" : NodeIdentity.fingerprint(forPeerID: trimmed),
            zoneName: config.zoneName,
            note: note
        )
        notifContinuation.yield(.snapshotChanged)
        return req
    }

    public func connectPublicGuest(peerID: String) throws {
        _ = peerID
    }

    public func approveRequest(
        peerID: String,
        permissions: PeerPermissions = .defaultTrusted,
        shareOverrides: [String: AFPShareAccessLevel] = [:]
    ) throws -> TrustedPeerRecord? {
        let peer = trustStore.approveIncoming(
            peerID: peerID,
            permissions: permissions,
            shareOverrides: shareOverrides
        )
        if let peer { notifContinuation.yield(.trustAccepted(peer)) }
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

    public func revokePeer(peerID: String) {
        trustStore.removeTrustedPeer(peerID: peerID)
        notifContinuation.yield(.snapshotChanged)
    }

    public func blockPeer(peerID: String, displayName: String = "") {
        trustStore.blockPeer(peerID: peerID, displayName: displayName)
        notifContinuation.yield(.snapshotChanged)
    }

    public func updatePeerPermissions(peerID: String, _ mutate: @Sendable (inout PeerPermissions) -> Void) {
        trustStore.updatePermissions(peerID: peerID, mutate)
        notifContinuation.yield(.snapshotChanged)
    }

    public func setShareOverride(peerID: String, shareName: String, level: AFPShareAccessLevel?) {
        trustStore.setShareOverride(peerID: peerID, shareName: shareName, level: level)
        notifContinuation.yield(.snapshotChanged)
    }

    public func snapshot() -> P2PSnapshot {
        var relays: [SignalingRelayStatus] = []
        if broadcastChannelReady {
            relays.append(SignalingRelayStatus(
                url: "broadcast-channel://aftertalk-lan",
                state: isRunning ? .connected : .disconnected,
                lastConnectedAt: isRunning ? Date() : nil,
                eventsReceived: browserPeers.values.reduce(0) { $0 + $1.rxFrames },
                eventsPublished: browserPeers.values.reduce(0) { $0 + $1.txFrames }
            ))
        }
        if webrtcReady {
            relays.append(SignalingRelayStatus(
                url: "webrtc://yorenet-p2p (STUN/TURN)",
                state: isRunning ? .connected : .disconnected,
                lastConnectedAt: isRunning ? Date() : nil
            ))
        }
        for url in config.relays {
            relays.append(SignalingRelayStatus(
                url: url,
                state: isRunning ? .connected : .disconnected,
                lastConnectedAt: isRunning ? Date() : nil
            ))
        }

        var connStates: [String: PeerConnectionState] = [:]
        var guestPeerIDs: [String] = []
        var dirCards: [DirectoryPeerCard] = []
        let trustedIDs = Set(trustStore.trustedPeers.map(\.peerID))

        for peer in browserPeers.values {
            connStates[peer.peerID] = .connectedDirect(latencyMs: 1)
            if !trustedIDs.contains(peer.peerID) {
                guestPeerIDs.append(peer.peerID)
            }
            dirCards.append(DirectoryPeerCard(
                peerID: peer.peerID,
                encryptionPublicKeyHex: peer.peerID,
                displayName: peer.displayName,
                zoneName: peer.zoneName,
                note: peer.transport == "webrtc" ? "WebRTC DataChannel Peer" : "Same-Browser Tab Peer",
                accessMode: "public",
                services: ["AppleShare", "EtherTalk L2"]
            ))
        }

        return P2PSnapshot(
            isRunning: isRunning,
            peerID: identity.peerID,
            peerCode: identity.peerCode,
            fingerprint: identity.fingerprint,
            virtualNetwork: identity.defaultVirtualNetwork,
            visibility: config.visibility,
            connectedRelayCount: isRunning ? relays.filter { $0.state == .connected }.count : 0,
            relayStatuses: relays,
            trustedPeers: trustStore.trustedPeers,
            incomingRequests: trustStore.incomingRequests,
            outgoingRequests: trustStore.outgoingRequests,
            blockedPeers: trustStore.blockedPeers,
            directoryPeers: dirCards,
            connectionStates: connStates,
            activeAliases: [:],
            activeGuestPeerIDs: guestPeerIDs
        )
    }
}

#endif
