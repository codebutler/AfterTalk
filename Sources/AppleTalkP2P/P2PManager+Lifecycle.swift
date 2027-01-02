// P2PManager+Lifecycle.swift
// AppleTalkP2P
//
// Native `P2PManager`: what it keeps per peer, start and stop, snapshot, and network changes.

#if !os(WASI)
import AfterTalkChat
import AFPServer
import AppleTalkCore
import AppleTalkRouter
import Foundation
import HybridCrypto
import Logging
#if canImport(Network)
import Network
#endif

extension P2PManager {
    /// A linked peer: who it is, its link and its port on the router.
    struct PeerSession {
        let peerID: String
        let displayName: String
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
        /// The link in the ``P2PManager/lobby``. Only trusted peers have one.
        var lobbyLink: UUID?
        /// Whether the peer was told the Lobby ID of this computer.
        var hasSentLobbyID = false

        /// Whether the router treats the peer as a guest.
        var isBridgedAsGuest: Bool { isPublicGuest }
    }

    /// Identifies the time between two changes that end a peer's session: a stop, a disconnect, a
    /// revoke. Work that spans a suspension takes it before, and gives up after if it has passed.
    struct SessionGeneration {
        let lifecycle: UInt64
        let peer: UInt64
    }

    func currentGeneration(of key: String) -> SessionGeneration {
        SessionGeneration(lifecycle: lifecycleGeneration, peer: peerLifecycleGenerations[key] ?? 0)
    }

    func isCurrent(_ generation: SessionGeneration, for key: String) -> Bool {
        isRunning && lifecycleGeneration == generation.lifecycle
            && (peerLifecycleGenerations[key] ?? 0) == generation.peer
    }

    /// A peer connected, or connecting, without mutual trust.
    struct PublicGuest {
        let keys: NodePublicKeys
        let displayName: String
        /// True for a peer that sent us `public_hello`, false for one we chose to visit.
        let isInbound: Bool
        let admittedAt = ContinuousClock.now
    }

    /// A trusted link that is down and being offered again.
    struct LinkFailure {
        var nextAttempt: ContinuousClock.Instant
        var attempts = 0
    }

    /// A connection to a peer that is still being set up.
    struct PendingWebRTC {
        let nonce: String
        let transport: WebRTCDataChannelTransport
        let isOfferer: Bool
        /// The own offer, once made, and the one-time key whose public half it holds.
        var offer: PairwiseSignal.Signed?
        var offerKey: XWingPrivateKey?
        var answered: Bool
        /// Unix time, by the peer's clock, of its answer to our offer.
        var answerTimestamp: Int64?
        /// False for an own offer published while no relay was connected: nobody can have seen it.
        var reachedRelay = true
        let createdAt = ContinuousClock.now
    }

    /// The port that a peer has on a router, so that it can be taken off again.
    struct TrackedRouterPort {
        let peerKey: String
        let port: P2PRouterPort
        let router: AppleTalkRouter
    }

    /// Three times the interval between a peer's cards.
    static let directoryTTLSeconds: TimeInterval = 540
    static let directoryMaxEntries = 500
    /// Most guests served at once while visibility is Public.
    static let maxInboundGuests = 16
    /// A guest whose link is not up by then is dropped.
    static let guestConnectTimeout: Duration = .seconds(60)
    /// An own offer older than this is replaced, not sent again: its ICE candidates are stale.
    static let offerLifetime: Duration = .seconds(60)
    /// Time a failed link gets to recover by itself, or to be closed by the peer's `bye`.
    static let linkFailureGrace: Duration = .seconds(10)
    static let maxHandledSignalsPerPeer = 1024
    /// Most peers whose handled signals are remembered at once, not counting trusted ones and guests.
    static let maxSignalSenders = 4096

    // MARK: - Lifecycle

    /// - Parameter linksToPeers: False for a node that only sends a message, such as one
    ///   `aft p2p approve`. It may run next to the node that has the same identity and serves the
    ///   peers, so it makes no links and no LAN bridge and leaves incoming requests to that one.
    public func start(linksToPeers: Bool = true) async {
        guard !isRunning else { return }
        isRunning = true
        self.linksToPeers = linksToPeers
        disconnectedPeers.removeAll()
        // Everything below reads the current state.
        _ = trustStore.takeOutsideChanges()
        lifecycleGeneration &+= 1
        let gen = lifecycleGeneration

        let table = peerOriginTable
        await datagramService.setPeerRangesCallback { peerID, ranges, _ in
            table.setServiceRanges(ranges, for: peerID)
        }
        await datagramService.setArrivalCallback { table.noteArrival(of: $1, from: $0) }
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
        await subscribeOnce(topicTag: TrysteroTopics.directoryTopicHash, since: Int64(Date().timeIntervalSince1970 - Self.directoryTTLSeconds))
        guard isRunning, lifecycleGeneration == gen else { return }

        // Subscribe to pairwise topics for every existing Trusted Peer
        for peer in trustStore.trustedPeers {
            await subscribePairwise(with: peer.peerID)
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

        // Before the links, which join it.
        if linksToPeers {
            await watchLobby()
            await applyLobbySettings()
        }
        guard isRunning, lifecycleGeneration == gen else { return }

        // Ensure safe `.softSeed` local LAN bridge is active if any trusted peer has Bridge enabled
        await reconcileAutoLANBridge()
        guard isRunning, lifecycleGeneration == gen else { return }

        // Publish the own keys, and look for those that waiting Trust Requests need.
        await publishKeyCardIfNeeded()
        for request in trustStore.outgoingRequests where request.sentAt == nil {
            await subscribePairwise(with: request.peerID)
            if publicKeys(of: request.peerID) == nil { await requestKeys(of: request.peerID) }
            guard isRunning, lifecycleGeneration == gen else { return }
        }
        // A relay can take seconds to answer, which the links below don't wait for.
        Task { [weak self] in await self?.sendWaitingRequests() }

        // Publish initial presence if Discoverable/Public, and kick off trusted peer handshakes
        await publishPresenceIfVisible()
        guard isRunning, lifecycleGeneration == gen else { return }
        for peer in trustStore.trustedPeers {
            await launchPeerConnection(peerID: peer.peerID, displayName: peer.displayName, isPublicGuest: false)
            guard isRunning, lifecycleGeneration == gen else { return }
        }

        // Periodic presence heartbeat (180s) + directory TTL pruning + connection state refresh
        heartbeatTask?.cancel()
        heartbeatTask = Task { [weak self] in
            var tick = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                guard !Task.isCancelled, let self else { break }
                tick += 1
                await self.periodicMaintenance(publishPresence: tick % 36 == 0)
            }
        }

        trustWatchTask?.cancel()
        trustWatchTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self else { break }
                await self.applyOutsideTrustChanges()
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
        // While the links still are there, so that the others see that everybody here has left.
        await lobby.stop()
        let room = lobbyRoom
        lobbyRoom = nil
        await room?.stop()
        lobbyWatchTask?.cancel()
        lobbyWatchTask = nil
        await lobbyMail.flush()
        // Before the peers' networks are released: without them their file sessions count as local.
        await stopAppleTalkNode()
        let hbTask = heartbeatTask
        heartbeatTask = nil
        hbTask?.cancel()
        let watchTask = trustWatchTask
        trustWatchTask = nil
        watchTask?.cancel()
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
        await stopBridge()
        for (_, pending) in pendingWebRTCTransports {
            await pending.transport.close()
        }
        pendingWebRTCTransports.removeAll()
        inMemoryEstablishingPeers.removeAll()
        publicGuests.removeAll()
        linkFailures.removeAll()
        subscribedTopics.removeAll()
        keyRequests.removeAll()
        keyCardSchedule = KeyCardSchedule()
        await signaling.stop()
        // Wait for cancelled background tasks (especially any in-flight `handleSignalingEvent`)
        // to unwind completely, then sweep any router port that might have been registered mid-unwind.
        await evTask?.value
        await hbTask?.value
        await watchTask?.value
        await replyTask?.value
        await detachAllTrackedRouterPorts()
        notifCont.yield(.snapshotChanged)
    }

    // MARK: - Visibility

    /// Moves to the relays in the settings if those in `new` are not those in `old`. Announces the
    /// settings if the relays or the visibility changed, or if `announce` is set. `config` can already
    /// be newer than `new`, and is what is applied.
    func configChanged(from old: P2PNodeConfig, to new: P2PNodeConfig, announce: Bool) async {
        // First, because connecting to new relays can take seconds.
        if isRunning { await dropInboundGuestsUnlessPublic() }
        let relaysChanged = old.relays != new.relays
        if relaysChanged {
            // Peers that were seen only on relays this node has left cannot be reached any more.
            let relays = Set(TrysteroTopics.effectiveRelays(config.relays))
            if relays.isDisjoint(with: TrysteroTopics.effectiveRelays(old.relays)) {
                directoryCards.removeAll()
            }
            await signaling.setRelays(config.relays)
            relayChangesInProgress -= 1
            keyCardSchedule.relaysChanged()
            if isRunning { await publishKeyCardIfNeeded() }
        }
        if old.turnServer != new.turnServer { retryFailedLinksNow() }
        if isRunning, linksToPeers { await applyLobbySettings() }
        guard isRunning, announce || relaysChanged || new.effectiveVisibility != old.effectiveVisibility else { return }
        await publishPresenceIfVisible()
    }

    /// Ends all guest sessions once this node no longer offers Public access, also when it now takes
    /// requests only by peer code or invite link.
    func dropInboundGuestsUnlessPublic() async {
        guard config.effectiveVisibility != .publicOpen else { return }
        for (key, guest) in publicGuests {
            if guest.isInbound {
                await endSession(peerID: key)
            } else {
                // The user's own visit goes on, without access to the files here.
                await attachedAFPServer?.disconnectPeer(peerID: key)
            }
        }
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

        await refreshBridgeStatus()
        trustStore.reloadIfReplaced()

        let relays = await signaling.relayStatuses()
        let connectedCount = await signaling.connectedRelayCount()
        let lobby = await lobby.status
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
            autoLANBridgeStatus: autoBridgeStatus,
            lobby: lobby
        )
    }

    // MARK: - Network Change / Sleep-Wake ICE Restart

    func startNetworkPathMonitor() {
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

    func stopNetworkPathMonitor() {
        #if canImport(Network)
        pathMonitor?.cancel()
        pathMonitor = nil
        #endif
    }

    func handleNetworkPathChange(_ signature: String) async {
        #if canImport(Network)
        if let prev = lastPathSignature, prev != signature {
            p2pLogger.info("Network path changed (\(prev) -> \(signature)); checking peer links")
            await restartAllTransports()
        }
        lastPathSignature = signature
        #endif
    }
}
#endif
