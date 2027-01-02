// P2PManager+Links.swift
// AppleTalkP2P
//
// Native WebRTC links to peers: offers, answers, sessions, and recovery of lost links.

#if !os(WASI)
import AfterTalkChat
import AFPServer
import AppleTalkCore
import AppleTalkRouter
import Foundation
import HybridCrypto
import Logging

extension P2PManager {
    /// Replaces every trusted link that is down now, without waiting for its next scheduled
    /// attempt (called on sleep/wake or network switch). Links that survived the change are kept;
    /// ICE consent checks (RFC 7675) report the others as failed within about 30 seconds, and
    /// `recoverLinks` then replaces those too.
    public func restartAllTransports() async {
        retryFailedLinksNow()
        await recoverLinks(grace: .zero)
    }

    /// Forgets the pauses between attempts, as something has changed that can make the next one succeed.
    func retryFailedLinksNow() {
        linkFailures = linkFailures.mapValues { _ in LinkFailure(nextAttempt: .now) }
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
        // A guest whose offer could not be made or answered has no session to expire below, but would
        // keep its place among the few there are for guests.
        for (key, guest) in publicGuests where activeSessions[key] == nil && pendingWebRTCTransports[key] == nil {
            if ContinuousClock.now - guest.admittedAt > guestTimeout { await endSession(peerID: key) }
        }
        // Nor has a trusted peer for which no offer could be made, for example with a wrong TURN server.
        for (key, failure) in linkFailures where activeSessions[key] == nil && pendingWebRTCTransports[key] == nil {
            if isRunning, ContinuousClock.now >= failure.nextAttempt { await offerAgain(to: key, after: failure) }
        }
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
                    if now - session.startedAt > guestTimeout { await endSession(peerID: key) }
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
                    await endSession(peerID: key)
                } else {
                    await offerAgain(to: key, after: failure)
                }
            }
        }
    }

    /// Replaces the link to a trusted peer that is down or was never answered, and sets the time
    /// before which that is not done again: 10 s, 20 s, 40 s ... up to 5 minutes.
    func offerAgain(to key: String, after previous: LinkFailure) async {
        guard let peer = trustStore.trustedPeer(for: key) else {
            await endSession(peerID: key)
            return
        }
        var failure = previous
        failure.attempts += 1
        failure.nextAttempt = .now + .seconds(min(300, 5 << min(failure.attempts, 6)))
        linkFailures[key] = failure
        p2pLogger.info("Link to \(key.prefix(12)) is not up; offering again (attempt \(failure.attempts))")
        await replaceLink(
            peerID: key,
            displayName: peer.displayName,
            isPublicGuest: false
        )
    }

    /// Discards a peer's link and sends a fresh offer.
    func replaceLink(
        peerID key: String,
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
            displayName: displayName,
            isPublicGuest: isPublicGuest
        )
    }

    // MARK: - Connection Establishment & Teardown

    /// Starts connecting to a peer. Creating a WebRTC offer takes up to 2.5 seconds, so it runs in
    /// its own task and does not hold up the caller, usually the signaling loop.
    func launchPeerConnection(
        peerID: String,
        displayName: String,
        isPublicGuest: Bool
    ) async {
        let connect: @Sendable () async -> Void = { [weak self] in
            await self?.initiatePeerConnection(
                peerID: peerID,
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
    func endGuestSession(peerID key: String) async {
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

    func initiatePeerConnection(
        peerID: String,
        displayName: String,
        isPublicGuest: Bool
    ) async {
        let key = peerID.lowercased()
        guard isRunning, linksToPeers else { return }
        if !isPublicGuest {
            await endGuestSession(peerID: key)
        }
        guard isRunning, activeSessions[key] == nil, !disconnectedPeers.contains(key) else { return }
        guard let keys = publicKeys(of: key) else {
            // The link is opened once they arrive.
            await requestKeys(of: key)
            return
        }

        if inMemoryPeerNetwork != nil {
            let nonce = "mem-\(TrysteroTopics.pairwiseTopicHash(identity.peerID, key).prefix(12))"
            await establishInMemorySession(
                peerID: key,
                displayName: displayName,
                isPublicGuest: isPublicGuest,
                sessionNonce: nonce
            )
            // Also emit pairwise offer signal so the counterpart opens its side
            await publishSignal(
                PairwiseSignal(kind: .offer, sessionNonce: nonce), to: key
            )
            return
        }

        // Standard WebRTC DataChannel offer over Nostr (libdatachannel)
        guard pendingWebRTCTransports[key] == nil else { return }
        let sessionNonce = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16))
        let transport = WebRTCDataChannelTransport(
            localPeerID: identity.peerID,
            remotePeerID: key,
            sessionNonce: sessionNonce,
            turnConfig: config.turnServer.forConnections,
            enableSTUN: enableSTUN
        )
        pendingWebRTCTransports[key] = PendingWebRTC(
            nonce: sessionNonce,
            transport: transport,
            isOfferer: true,
            answered: false
        )

        do {
            let offerSDP = try await transport.createOfferSDP(gatherTimeoutMs: enableSTUN ? 2500 : 800)
            // Ensure we weren't superseded by a polite-peer yield while gathering ICE
            guard var cur = pendingWebRTCTransports[key], cur.nonce == sessionNonce else {
                await transport.close()
                return
            }
            let offerKey = try XWingPrivateKey()
            let offer = try PairwiseSignal(
                kind: .offer, sessionNonce: sessionNonce, sdp: offerSDP, keyExchange: offerKey.publicKey
            ).signed(by: identity, to: keys)
            cur.offer = offer
            cur.offerKey = offerKey
            pendingWebRTCTransports[key] = cur
            // Publishing without a relay succeeds silently; `recoverLinks` sends a new offer once
            // one is connected.
            if await signaling.connectedRelayCount() == 0, pendingWebRTCTransports[key]?.nonce == sessionNonce {
                pendingWebRTCTransports[key]?.reachedRelay = false
            }
            // Sent after our answer to the peer's offer, this offer would end the link just made.
            guard pendingWebRTCTransports[key]?.nonce == sessionNonce else {
                await transport.close()
                return
            }

            await publishSignal(offer, to: key)

            await activateSession(
                peerID: key,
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
                if !isPublicGuest, linkFailures[key] == nil {
                    linkFailures[key] = LinkFailure(nextAttempt: .now + Self.linkFailureGrace)
                }
            }
        }
    }

    func establishInMemorySession(
        peerID: String,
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
            displayName: displayName,
            isPublicGuest: isPublicGuest,
            sessionNonce: sessionNonce,
            link: link
        )
    }

    /// Whether this node still wants a link with the peer: with a trusted one until it is revoked, with a
    /// guest for as long as it is listed in ``publicGuests``.
    func mayLink(to key: String, isPublicGuest: Bool) -> Bool {
        !trustStore.isBlocked(key) && (isPublicGuest ? publicGuests[key] != nil : trustStore.isTrusted(key))
    }

    /// Makes `link` the session of a peer: attaches it to the service and, if allowed, the router.
    func activateSession(
        peerID: String,
        displayName: String,
        isPublicGuest: Bool,
        sessionNonce: String,
        link: any PeerChannelLink
    ) async {
        let key = peerID.lowercased()
        // When both sides offer at once, the link that lost can still be setting up here while the
        // other one starts. The service, the router and the origin table know a peer only by its
        // ID, so tearing down the first link would detach the second: connected, but deaf.
        let generation = currentGeneration(of: key)
        await taking(.activation(peerID: key)) {
            await setUpSession(
                peerID: key, displayName: displayName, isPublicGuest: isPublicGuest,
                sessionNonce: sessionNonce, link: link, generation: generation
            )
        }
    }

    private func setUpSession(
        peerID key: String,
        displayName: String,
        isPublicGuest: Bool,
        sessionNonce: String,
        link: any PeerChannelLink,
        generation: SessionGeneration
    ) async {
        func isStillWanted() -> Bool {
            isCurrent(generation, for: key) && mayLink(to: key, isPublicGuest: isPublicGuest)
                // A newer offer, ours or the peer's, has replaced this link.
                && (inMemoryPeerNetwork != nil || pendingWebRTCTransports[key]?.nonce == sessionNonce)
        }
        guard isStillWanted() else {
            await link.close()
            return
        }

        // Tear down any superseded existing session for this peer before activating the replacement.
        if let superseded = activeSessions.removeValue(forKey: key) {
            await teardownSession(superseded)
        }

        guard isStillWanted() else {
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

        var session = PeerSession(
            peerID: key,
            displayName: displayName,
            isPublicGuest: isPublicGuest,
            sessionNonce: sessionNonce,
            linkFanout: fanout,
            serviceLink: serviceLink,
            routerPort: nil,
            remoteVirtualNetwork: remoteVNet,
            state: await fanout.connectionState()
        )

        guard isStillWanted() else {
            await teardownSession(session)
            return
        }

        // Ensure safe `.softSeed` auto-LAN bridge is ready if this peer requires bridging and no router is running yet
        if !isPublicGuest, perms.allowRouterBridge, effectiveRouter == nil, config.autoLANBridge.enabled {
            await reconcileAutoLANBridge()
        }

        guard isStillWanted() else {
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
                generation: generation
            ) {
                session.routerPort = port
            }
        }

        guard isStillWanted() else {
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

        guard isStillWanted() else {
            await teardownSession(session)
            return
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
    func announceLinkIfUp(peerID key: String) async {
        guard let session = activeSessions[key], !session.isAnnounced,
              case let state = await session.linkFanout.connectionState(), state.isConnected,
              activeSessions[key]?.sessionNonce == session.sessionNonce,
              activeSessions[key]?.isAnnounced == false else { return }
        activeSessions[key]?.isAnnounced = true
        await joinLobby(peerID: key)
        // The path that was found. `isRelayed` of the link says only whether another one was allowed.
        let relayed = if case .connectedRelayed = state { true } else { false }
        notifCont.yield(.peerConnected(peerID: key, displayName: session.displayName, relayed: relayed))
        notifCont.yield(.snapshotChanged)
    }

    /// Watches a new link closely while it is being set up. After that, `recoverLinks` finds a link
    /// that comes up late, for example when an offline peer returns.
    func awaitLink(peerID key: String, sessionNonce: String) async {
        let deadline = ContinuousClock.now + Self.guestConnectTimeout
        while isRunning, ContinuousClock.now < deadline,
              let session = activeSessions[key], session.sessionNonce == sessionNonce, !session.isAnnounced {
            try? await Task.sleep(for: .milliseconds(250))
            await announceLinkIfUp(peerID: key)
        }
    }

    func endSession(peerID: String) async {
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

    func teardownSession(_ session: PeerSession) async {
        peerOriginTable.remove(peerID: session.peerID)
        if let link = session.lobbyLink {
            await lobby.disconnect(link)
            await files.disconnect(link)
        }
        await datagramService.detachPeer(peerID: session.peerID)
        if let port = session.routerPort {
            await detachPeerRouterPort(port)
        }
        await session.serviceLink.close()
        await session.linkFanout.close()
    }
}
#endif
