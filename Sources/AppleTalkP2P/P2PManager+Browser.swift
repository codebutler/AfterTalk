// P2PManager+Browser.swift
// AppleTalkP2P
//
// `P2PManager` in the browser build. The page's JavaScript owns signaling and WebRTC.

#if os(WASI)
import AFPServer
public import AppleTalkCore
import AppleTalkRouter
public import Foundation

/// The browser part of `P2PManager`, orchestrating the full AfterTalk P2P lifecycle inside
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
extension P2PManager {
    struct PeerSession {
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
        /// Trust when the session was attached. The service, the router port and AFP sessions keep
        /// what they were given then, so a change means attaching again.
        var isTrusted: Bool
        var serviceLink: (any PeerChannelLink)?
        var routerPort: P2PRouterPort?
        let remoteVirtualNetwork: UInt16

        /// Whether the router treats the peer as a guest. Room peers never are.
        var isBridgedAsGuest: Bool { !isTrusted && !isLocalDemoRoomPeer }
    }

    /// Synchronous O(1) cache of standalone (non-router-bridged) peers' local
    /// AppleTalk networks so `WASIVirtualEnvironment.frameDevice`'s synchronous TX path can
    /// intercept packets targeting standalone peers without ever sending them onto `wasm0`.
    final class StandaloneNetworkCache: @unchecked Sendable {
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

    /// Connected peers always find the bridge running: tabs and room peers use it without trust.
    var wantsAutoBridge: Bool { true }

    /// Short, because the in-browser switch answers in less than a millisecond.
    var autoBridgeSoftSeedTimeout: Duration { .milliseconds(120) }

    func makeAutoBridgeRouter(_ config: AppleTalkRouterConfig) async throws -> P2PAutoBridgeRouter {
        guard let make = Self.browserHooks?.makeAutoBridgeRouter else {
            throw P2PBrowserBridgeUnavailable()
        }
        return try await make(config)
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
            notifCont.yield(.snapshotChanged)
        }
        return result
    }

    func waitForLocalBridgeSeeded(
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

    /// Passes every change on to the page, which announces it.
    func configChanged(from _: P2PNodeConfig, to _: P2PNodeConfig, announce _: Bool) async {
        guard isRunning else { return }
        Self.browserHooks?.onUpdateConfig(
            config.displayName,
            config.zoneName,
            config.note,
            config.effectiveVisibility.rawValue,
            config.advertisedServices,
            config.relays
        )
    }

    public func start() async {
        guard !isRunning else { return }
        isRunning = true
        disconnectedPeers.removeAll()

        let table = peerOriginTable
        let netCache = standaloneNetworkCache
        await datagramService.setPeerRangesCallback { peerID, ranges, ownRange in
            table.setServiceRanges(ranges, for: peerID)
            netCache.setRanges(ranges, own: ownRange, for: peerID)
        }
        await datagramService.setArrivalCallback { table.noteArrival(of: $1, from: $0) }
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
            (peerID: $0.peerID, displayName: $0.displayName)
        }
        Self.browserHooks?.onStart(
            config.displayName,
            config.zoneName,
            config.note,
            config.effectiveVisibility.rawValue,
            config.advertisedServices,
            config.relays,
            trusted
        )
        // The page forgets these when it is closed.
        for request in trustStore.outgoingRequests where request.sentAt == nil {
            try? await signalTrustRequest(request)
        }
        for (peerID, kind) in trustStore.unsentNotices {
            if let peer = trustStore.trustedPeer(for: peerID) {
                if kind == .trustAccepted { emitAction("approve_request", for: peer) }
            } else {
                emitAction(["action": "revoke_peer", "peerID": peerID, "notify": "true"])
            }
        }

        notifCont.yield(.snapshotChanged)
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
        directoryCards.removeAll()
        for session in sessions {
            await teardownBrowserSession(session)
        }
        standaloneNetworkCache.removeAll()

        await stopBridge()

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
        notifCont.yield(.snapshotChanged)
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

    func scheduleControlSnapshotRefresh() {
        controlSnapshotRefreshTask?.cancel()
        controlSnapshotRefreshTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(80))
            guard !Task.isCancelled, let self else { return }
            await self.emitControlSnapshotChangedIfRunning()
        }
    }

    func emitControlSnapshotChangedIfRunning() {
        guard isRunning else { return }
        notifCont.yield(.snapshotChanged)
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
        // One after the other. An update that had to wait could otherwise bring back a peer that a newer one removed.
        await taking(.browserUpdate) {
            await applyUpdate(
                peers: peers, directoryPeers: directoryPeers, relayStatuses: relayStatuses,
                broadcastChannelAvailable: broadcastChannelAvailable, webrtcAvailable: webrtcAvailable
            )
        }
    }

    private func applyUpdate(
        peers: [WASIBrowserPeerInfo],
        directoryPeers: [DirectoryPeerCard],
        relayStatuses: [SignalingRelayStatus],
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
        let newCards = nextDir.values.filter { directoryCards[$0.peerID] != $0 }
        self.directoryCards = nextDir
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
                notifCont.yield(.peerDisconnected(peerID: oldID, displayName: removed.displayName))
            } else {
                notifCont.yield(.peerDisconnected(peerID: oldID, displayName: oldID))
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
                        updateOrigin(of: existing)
                    }
                } else {
                    await activateBrowserSession(for: info)
                }
            }
        }

        notifCont.yield(.snapshotChanged)
    }

    // MARK: - Trust Signaling (used by `P2PManager+Trust.swift`)

    /// Processes an unsealed incoming Nostr Trust Inbox message pushed from JS. JS has verified
    /// it.
    public func applyBrowserInboxMessage(_ msg: WASIIncomingInboxMessage) async {
        guard isRunning, msg.fromPeerID != identity.peerID, !trustStore.isBlocked(msg.fromPeerID) else { return }
        switch msg.kind {
        case "other_version":
            if msg.isFresh { recordPeerVersion(msg.protocolVersion, peerID: msg.fromPeerID) }
            if versionNoticeLimiter.allows(peerID: msg.fromPeerID, peerVersion: msg.protocolVersion) {
                emitAction(["action": "send_version_notice", "peerID": msg.fromPeerID])
            }
        case "trust_request_sent":
            // Not from the peer: the page has found its keys and sent our request.
            trustStore.markRequestSent(peerID: msg.fromPeerID)
            notifCont.yield(.snapshotChanged)
        case "trust_accepted_sent", "trust_revoked_sent":
            // From the page as well.
            trustStore.removeUnsentNotice(
                msg.kind == "trust_accepted_sent" ? .trustAccepted : .trustRevoked, peerID: msg.fromPeerID
            )
        case "unsupported_version":
            await handleVersionNotice(version: msg.protocolVersion, from: msg.fromPeerID)
        default:
            guard let kind = TrustInboxKind(rawValue: msg.kind) else { return }
            recordPeerVersion(P2PProtocol.version, peerID: msg.fromPeerID)
            await handleTrustMessage(IncomingTrustMessage(
                kind: kind,
                fromPeerID: msg.fromPeerID,
                displayName: msg.displayName,
                zoneName: msg.zoneName,
                note: msg.note,
                inviteToken: msg.inviteToken,
                viaDirectory: msg.viaDirectory
            ))
        }
    }

    /// Accepts a WebRTC offer or answer that the user copied from another browser by hand.
    /// - Returns: nil if `reference` is not one.
    /// - Throws: if it is one but cannot be read or has another protocol version. The browser reads
    ///   the code later and cannot report back to this call.
    func acceptManualSignal(
        _ reference: String, note: String, permissions: PeerPermissions
    ) throws -> PendingTrustRequest? {
        guard let pairingCode = P2PManualPairingCode(reference) else { return nil }
        // A code that the user enters counts as Connect.
        let peerID = try pairingCode.checkVersion()
        disconnectedPeers.remove(peerID)
        Self.browserHooks?.onAcceptSignal(reference)
        // It goes away when the peer connects (``activateBrowserSession(for:)``).
        let request = trustStore.recordOutgoingRequest(
            peerID: peerID,
            displayName: "WebRTC Peer",
            zoneName: config.zoneName,
            note: note,
            permissions: permissions,
            isForVisit: true
        )
        // The code carries the keys, and the user carries the code.
        trustStore.markRequestSent(peerID: request.peerID)
        notifCont.yield(.snapshotChanged)
        return request
    }

    func signalTrustRequest(_ request: PendingTrustRequest) async throws {
        var action = [
            "action": "send_trust_request",
            "peerID": request.peerID,
            "displayName": request.displayName,
            "zoneName": request.zoneName,
            "note": request.note,
        ]
        if let inviteToken = request.inviteToken, !inviteToken.isEmpty {
            action["inviteToken"] = inviteToken
        }
        if request.viaDirectory {
            action["viaDirectory"] = "true"
        }
        emitAction(action)
    }

    /// The page sends `trust_accepted` and connects, whatever `link` says; it keeps a link that is up.
    func signalApproval(of peer: TrustedPeerRecord, link _: PeerLinkStart) async {
        // The page waits for a relay and the peer's keys if it has to, and reports when it is sent.
        // The peer may have been revoked while the bridge was made ready.
        guard trustStore.addUnsentNotice(.trustAccepted, peerID: peer.peerID) else { return }
        emitAction("approve_request", for: peer)
        await syncSessionBridging(for: peer.peerID)
    }

    func openTrustedLink(to peer: TrustedPeerRecord) async {
        guard !disconnectedPeers.contains(peer.peerID) else { return }
        emitAction("connect_trusted", for: peer)
        await syncSessionBridging(for: peer.peerID)
    }

    func visitPublicPeer(_ card: DirectoryPeerCard) async throws {
        visitedPeerIDs.insert(card.peerID)
        emitAction([
            "action": "connect_public_guest",
            "peerID": card.peerID,
            "displayName": card.displayName,
            "zoneName": card.zoneName,
        ])
    }

    /// The page limits the number of guests.
    func admitGuest(_ hello: IncomingTrustMessage) async {
        emitAction([
            "action": "accept_public_guest",
            "peerID": hello.fromPeerID,
            "displayName": hello.displayName.isEmpty ? "Guest" : hello.displayName,
            "zoneName": hello.zoneName,
        ])
        notifCont.yield(.snapshotChanged)
    }

    func cutOff(peerID key: String, revoked: TrustedPeerRecord?) async {
        if revoked != nil { trustStore.addUnsentNotice(.trustRevoked, peerID: key) }
        emitAction(["action": "revoke_peer", "peerID": key, "notify": revoked == nil ? "false" : "true"])
        await dropSession(peerID: key)
    }

    func endSession(peerID key: String) async {
        // The page makes and answers the offers, so it has to know when the peer is to stay away.
        emitAction([
            "action": "disconnect_peer", "peerID": key,
            "stay": disconnectedPeers.contains(key) ? "true" : "false",
        ])
        await dropSession(peerID: key)
    }

    private func dropSession(peerID key: String) async {
        if let removed = activeSessions.removeValue(forKey: key) {
            await teardownBrowserSession(removed)
        }
        await attachedAFPServer?.disconnectPeer(peerID: key)
    }

    /// `disconnect_peer` already tells the peer.
    func sayGoodbye(to _: String) async {}

    func applyBridging(for peer: TrustedPeerRecord) async {
        await syncSessionBridging(for: peer.peerID)
    }

    func isVisiting(_ peerID: String) -> Bool {
        visitedPeerIDs.contains(peerID)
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
        var mergedDir: [String: DirectoryPeerCard] = directoryCards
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

        await refreshBridgeStatus()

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

    func shouldBridgeToRouter(for session: PeerSession) -> Bool {
        if session.isLocalDemoRoomPeer {
            return true
        }
        if let trusted = trustStore.trustedPeer(for: session.peerID) {
            return trusted.permissions.allowRouterBridge
        }
        // Public Internet WebRTC Guests NEVER bridge into local `wasm0` Classic Macs.
        return false
    }

    func effectivePolicy(for session: PeerSession) -> PortForwardingPolicy {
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

    func activateBrowserSession(for info: WASIBrowserPeerInfo) async {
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
        // The pairing code has been used: nobody answers the request that stands for it.
        if info.transport == "webrtc-manual" { trustStore.cancelOutgoingRequest(peerID: key) }

        let session = PeerSession(
            peerID: key,
            displayName: info.displayName,
            zoneName: info.zoneName,
            transport: info.transport,
            isLocalDemoRoomPeer: isLocalRoom,
            rawLink: rawLink,
            linkFanout: fanout,
            isTrusted: trustStore.isTrusted(key),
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

        await syncSessionBridging(for: key)
        trustStore.touchLastSeen(peerID: key, displayName: info.displayName, zoneName: info.zoneName)
        notifCont.yield(.peerConnected(peerID: key, displayName: info.displayName, relayed: info.relayed))
    }

    func attachBridgedSessions() async {
        for key in Array(activeSessions.keys) {
            await syncSessionBridging(for: key)
        }
    }

    /// Attributes AFP sessions that arrive from the peer's networks.
    private func updateOrigin(of session: PeerSession) {
        peerOriginTable.setOrigin(
            session.isTrusted
                ? .p2pTrusted(peerID: session.peerID, displayName: session.displayName)
                : .p2pPublicGuest(peerID: session.peerID, displayName: session.displayName),
            for: session.peerID
        )
    }

    /// Detaches a peer that became trusted, or stopped being so, since it was attached.
    private func reattachIfTrustChanged(peerID key: String) async {
        guard var session = activeSessions[key], session.isTrusted != trustStore.isTrusted(key) else { return }
        session.isTrusted.toggle()
        activeSessions[key] = session
        // A login from now on gets the new rights. Open AFP sessions keep the old ones, so they
        // end, and before the detach below: it releases the peer's networks, and without those
        // the server takes its sessions for local ones.
        updateOrigin(of: session)
        await attachedAFPServer?.disconnectPeer(peerID: key)

        guard var latest = activeSessions[key] else { return }
        let service = latest.serviceLink
        let port = latest.routerPort
        latest.serviceLink = nil
        latest.routerPort = nil
        activeSessions[key] = latest
        if let service {
            standaloneNetworkCache.removePeer(key)
            await datagramService.detachPeer(peerID: key)
            await service.close()
        }
        if let port {
            if let router = effectiveRouter {
                await router.detachPort(id: port.id)
            } else {
                await port.close()
            }
        }
    }

    /// Synchronizes one connected browser peer between router-bridged (`P2PRouterPort` on
    /// `AppleTalkRouter`) and standalone (`P2PAppleTalkService`) modes so there are NEVER
    /// duplicate DDP packets delivered to `WASIVirtualEnvironment.node`.
    func syncSessionBridging(for key: String) async {
        await taking(.routerPort(peerID: key)) { await bridgeOrServe(peerID: key) }
    }

    private func bridgeOrServe(peerID key: String) async {
        await reattachIfTrustChanged(peerID: key)
        guard var session = activeSessions[key] else { return }
        updateOrigin(of: session)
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
                let port = makeRouterPort(for: session, policy: policy, router: router)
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

    func teardownBrowserSession(_ session: PeerSession) async {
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

    func detachAllSessionPorts(from router: AppleTalkRouter) async {
        for key in Array(activeSessions.keys) {
            guard var session = activeSessions[key], let port = session.routerPort else { continue }
            session.routerPort = nil
            activeSessions[key] = session
            await router.detachPort(id: port.id)
        }
    }

    private func emitAction(_ action: String, for peer: TrustedPeerRecord) {
        emitAction([
            "action": action,
            "peerID": peer.peerID,
            "displayName": peer.displayName,
        ])
    }

    func emitAction(_ dict: [String: String]) {
        guard let data = try? JSONSerialization.data(withJSONObject: dict, options: []),
              let json = String(data: data, encoding: .utf8) else {
            return
        }
        Self.browserHooks?.onActionJSON(json)
    }
}
#endif
