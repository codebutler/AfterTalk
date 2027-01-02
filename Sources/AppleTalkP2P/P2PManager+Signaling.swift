// P2PManager+Signaling.swift
// AppleTalkP2P
//
// Native signaling over Nostr relays: Directory cards, the sealed Trust Inbox and pairwise signals.

#if !os(WASI)
import Crypto
import Foundation
import HybridCrypto
import Logging

extension P2PManager {
    // MARK: - Signaling Event Handling

    func handleSignalingEvent(_ event: SignalingEvent) async {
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

        // 3. The keys of a peer that was asked for
        if let peerID = keyRequests[event.topicTag] {
            await handleKeyCard(event.content, of: peerID, topicTag: event.topicTag)
            return
        }

        // 4. Pairwise signaling topic of a Trusted Peer or a guest
        func isFrom(_ peerID: String) -> Bool {
            event.topicTag == TrysteroTopics.pairwiseTopicHash(identity.peerID, peerID)
        }
        if let peer = trustStore.trustedPeers.first(where: { isFrom($0.peerID) }) {
            await handlePairwiseEvent(
                peerID: peer.peerID, displayName: peer.displayName, isPublicGuest: false, content: event.content
            )
        } else if let (guestID, guest) = publicGuests.first(where: { isFrom($0.key) }) {
            await handlePairwiseEvent(
                peerID: guestID, displayName: guest.displayName, isPublicGuest: true, content: event.content
            )
        }
    }

    // MARK: - Peer Keys (`docs/P2P_PROTOCOL.md` §3.2.1)

    /// The keys of a peer, if they are known.
    func publicKeys(of peerID: String) -> NodePublicKeys? {
        publicGuests[peerID]?.keys ?? trustStore.publicKeys(for: peerID)
    }

    /// Looks for the keys of a peer known only by its peer code. Relays store them, and also deliver
    /// them once the peer publishes them later.
    func requestKeys(of peerID: String) async {
        let topic = TrysteroTopics.keyCardTag(for: peerID)
        keyRequests[topic] = peerID
        await subscribeOnce(topicTag: topic, since: nil)
    }

    private func handleKeyCard(_ content: String, of peerID: String, topicTag: String) async {
        // Anybody can publish to the topic, but only the right keys have the peer's ID.
        guard let id = Data(canonicalPeerID: peerID), let keys = KeyCard.open(content, id: id) else { return }
        keyRequests[topicTag] = nil
        if subscribedTopics.remove(topicTag) != nil { await signaling.unsubscribe(topicTag: topicTag) }
        trustStore.rememberKeys(keys)
        await sendWaitingRequests()
        await sendWaitingNotices()
        if let peer = trustStore.trustedPeer(for: peerID), activeSessions[peerID] == nil {
            await openTrustedLink(to: peer)
        }
        notifCont.yield(.snapshotChanged)
    }

    func publishKeyCardIfNeeded() async {
        guard keyCardSchedule.isDue(connectedRelays: await signaling.connectedRelayCount()) else { return }
        do {
            try await signaling.publishKeyCard(of: identity)
        } catch {
            p2pLogger.warning("Failed to publish the key card: \(error.localizedDescription)")
        }
    }

    // MARK: - Directory

    func handleDirectoryEvent(_ content: String) async {
        guard let (card, sender) = DirectoryCard.open(content, minPowDifficulty: min(config.powDifficulty, 8)),
              sender.peerID != identity.peerID, !trustStore.isBlocked(sender.peerID) else { return }
        trustStore.rememberKeys(sender)

        let dirCard = card.directoryPeerCard(of: sender)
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
        if isNewPeer, (config.effectiveVisibility == .discoverable || config.effectiveVisibility == .publicOpen) {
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
                    displayName: trusted.displayName,
                    isPublicGuest: false
                )
            }
        }
        notifCont.yield(.snapshotChanged)
    }

    func handleInboxEvent(_ content: String) async {
        guard let (message, sender, digest) = InboxMessage.open(
            content, recipient: identity, minPowDifficulty: min(config.powDifficulty, 8)
        ) else { return }
        let peerID = sender.peerID
        guard peerID != identity.peerID, !trustStore.isBlocked(peerID) else { return }

        if message.kind == InboxMessage.versionNotice {
            guard message.version != P2PProtocol.version,
                  // A relay may deliver a notice again; it must not end a later visit.
                  markSignalHandled(digest, from: peerID) else { return }
            await handleVersionNotice(version: message.version, from: peerID)
            return
        }
        guard message.version == P2PProtocol.version, let kind = TrustInboxKind(rawValue: message.kind) else {
            // Relays keep messages for a week. An old one says nothing about the peer's version now.
            if message.isFresh() { recordPeerVersion(message.version, peerID: peerID) }
            await answerOtherVersion(message.version, from: sender)
            return
        }
        // The node that serves the peers handles it, now or when it starts.
        guard linksToPeers else { return }
        // Handle each message once (§3.4). A `public_hello` is short-lived and never stored, so
        // memory is enough for it. So it is for an answer nobody waits for: everybody can send those
        // without proof of work, and they must not make this node write its file.
        let isExpected = switch kind {
        case .trustRequest, .publicHello: true
        case .trustAccepted, .trustRevoked:
            trustStore.isTrusted(peerID) || trustStore.hasOutgoingRequest(to: peerID)
                || message.inviteToken.map { trustStore.hasInvite($0) } == true
        }
        guard message.isStored
                ? trustStore.markInboxMessageHandled(
                    peerID: peerID, timestamp: message.timestamp, digest: digest, isSaved: isExpected
                )
                : markSignalHandled(digest, from: peerID) else { return }
        if message.isFresh() { recordPeerVersion(message.version, peerID: peerID) }
        guard isExpected else { return }
        trustStore.rememberKeys(sender)

        await handleTrustMessage(IncomingTrustMessage(
            kind: kind,
            fromPeerID: peerID,
            displayName: message.displayName,
            zoneName: message.zoneName,
            note: message.note,
            inviteToken: message.inviteToken,
            viaDirectory: message.viaDirectory
        ))
    }

    // MARK: - Trust Signaling (used by `P2PManager+Trust.swift`)

    func signalTrustRequest(_ request: PendingTrustRequest) async throws {
        // The approval leads to a pairwise offer, so listen for it now.
        await subscribePairwise(with: request.peerID)
        guard let keys = publicKeys(of: request.peerID) else {
            await requestKeys(of: request.peerID)
            return
        }
        try await sendTrustRequest(request, to: keys)
    }

    /// Sends a Trust Request, which counts as sent once a relay has taken it.
    private func sendTrustRequest(_ request: PendingTrustRequest, to keys: NodePublicKeys) async throws {
        // Without a relay it would be lost.
        guard await signaling.connectedRelayCount() > 0 else { return }
        // Also keeps the next round from sending it again meanwhile.
        requestRetries[request.attempt] = .now + noticeRetryDelay
        let message = InboxMessage(
            kind: TrustInboxKind.trustRequest.rawValue, displayName: config.displayName,
            zoneName: config.zoneName, note: request.note, inviteToken: request.inviteToken,
            viaDirectory: request.viaDirectory
        )
        let isTaken = try await signaling.publishConfirmed(
            topicTag: TrysteroTopics.inboxTag(for: keys.peerID),
            content: message.content(from: identity, to: keys, powDifficulty: config.powDifficulty)
        )
        if isTaken {
            requestRetries[request.attempt] = nil
            trustStore.markRequestSent(peerID: request.peerID, attempt: request.attempt)
            notifCont.yield(.snapshotChanged)
        } else {
            p2pLogger.debug("No relay took the Trust Request for \(request.peerID.prefix(12)) yet")
        }
    }

    /// Sends the Trust Requests that waited for the peer's keys or for a relay. Each is kept until a relay
    /// has taken it.
    func sendWaitingRequests() async {
        let waiting = trustStore.outgoingRequests.filter { $0.sentAt == nil }
        requestRetries = requestRetries.filter { retry in waiting.contains { $0.attempt == retry.key } }
        await withTaskGroup(of: Void.self) { group in
            for request in waiting {
                guard let keys = publicKeys(of: request.peerID),
                      requestRetries[request.attempt].map({ $0 <= .now }) ?? true else { continue }
                group.addTask { try? await self.sendTrustRequest(request, to: keys) }
            }
        }
    }

    func signalApproval(of peer: TrustedPeerRecord, link: PeerLinkStart) async {
        // Getting the bridge ready takes a while, and so does asking the relay. The peer may have been
        // revoked meanwhile.
        guard trustStore.isTrusted(peer.peerID) else { return }
        await subscribePairwise(with: peer.peerID)
        await notify(peerID: peer.peerID, of: .trustAccepted)
        guard trustStore.isTrusted(peer.peerID) else { return }
        switch link {
        case .none:
            break
        case .inBackground:
            await openTrustedLink(to: peer)
        case .waitForOffer:
            await initiatePeerConnection(
                peerID: peer.peerID,
                displayName: peer.displayName,
                isPublicGuest: false
            )
        }
    }

    func openTrustedLink(to peer: TrustedPeerRecord) async {
        await subscribePairwise(with: peer.peerID)
        await launchPeerConnection(
            peerID: peer.peerID,
            displayName: peer.displayName,
            isPublicGuest: false
        )
    }

    func visitPublicPeer(_ card: DirectoryPeerCard) async throws {
        guard let keys = trustStore.publicKeys(for: card.peerID) else { throw P2PIdentityError.missingPeerKeys }
        // A peer that is a guest here as well stays one, so that it goes when this node is no longer Public.
        let isInbound = publicGuests[card.peerID]?.isInbound ?? false
        publicGuests[card.peerID] = PublicGuest(keys: keys, displayName: card.displayName, isInbound: isInbound)
        await subscribePairwise(with: card.peerID)
        try await sendInboxMessage(kind: .publicHello, to: card.peerID)
        await initiatePeerConnection(
            peerID: card.peerID,
            displayName: card.displayName,
            isPublicGuest: true
        )
    }

    func admitGuest(_ hello: IncomingTrustMessage) async {
        let key = hello.fromPeerID
        guard let keys = trustStore.publicKeys(for: key) else { return }
        guard publicGuests[key] != nil
                || publicGuests.values.count(where: \.isInbound) < Self.maxInboundGuests else {
            p2pLogger.info("Refusing guest \(key.prefix(12)): \(Self.maxInboundGuests) guests are connected")
            return
        }
        let guestName = hello.displayName.isEmpty ? "Guest" : hello.displayName
        publicGuests[key] = PublicGuest(keys: keys, displayName: guestName, isInbound: true)
        await subscribePairwise(with: key)
        await launchPeerConnection(
            peerID: key,
            displayName: guestName,
            isPublicGuest: true
        )
        notifCont.yield(.snapshotChanged)
    }

    func cutOff(peerID key: String, revoked: TrustedPeerRecord?) async {
        await endSession(peerID: key)
        if revoked != nil {
            await notify(peerID: key, of: .trustRevoked)
        }
    }

    /// Tells a peer that it is trusted, or no longer. Waits for a relay and the peer's keys if it has to,
    /// also over a restart (``TrustStore/unsentNotices``).
    private func notify(peerID: String, of kind: TrustInboxKind) async {
        guard trustStore.addUnsentNotice(kind, peerID: peerID) else { return }
        noticeRetries[peerID] = nil
        if publicKeys(of: peerID) == nil { await requestKeys(of: peerID) }
        await sendWaitingNotices()
    }

    /// Sends the approvals and revocations that waited for a relay or for the peer's keys. Each is kept until
    /// a relay has taken it.
    func sendWaitingNotices() async {
        let notices = trustStore.unsentNotices
        noticeRetries = noticeRetries.filter { notices[$0.key] != nil }
        guard !notices.isEmpty, await signaling.connectedRelayCount() > 0 else { return }
        await withTaskGroup(of: Void.self) { group in
            for (peerID, kind) in notices {
                guard let keys = publicKeys(of: peerID), noticeRetries[peerID].map({ $0 <= .now }) ?? true else { continue }
                // Also keeps the next round from sending it again meanwhile.
                noticeRetries[peerID] = .now + noticeRetryDelay
                group.addTask { await self.sendNotice(kind, to: keys) }
            }
        }
    }

    private func sendNotice(_ kind: TrustInboxKind, to keys: NodePublicKeys) async {
        do {
            let message = InboxMessage(
                kind: kind.rawValue, displayName: config.displayName, zoneName: config.zoneName,
                // Shows who asked in the Lobby that the answer comes from the one they asked.
                inviteToken: kind == .trustAccepted ? trustStore.trustedPeer(for: keys.peerID)?.answerToken : nil
            )
            // Another decision may have replaced it since the round started.
            guard trustStore.unsentNotices[keys.peerID] == kind else { return }
            let isTaken = try await signaling.publishConfirmed(
                topicTag: TrysteroTopics.inboxTag(for: keys.peerID),
                content: message.content(from: identity, to: keys, powDifficulty: config.powDifficulty)
            )
            if isTaken {
                trustStore.removeUnsentNotice(kind, peerID: keys.peerID)
            } else {
                p2pLogger.debug("No relay took \(kind.rawValue) for \(keys.peerID.prefix(12)) yet")
            }
        } catch {
            p2pLogger.debug("\(kind.rawValue) for \(keys.peerID.prefix(12)) waits: \(error.localizedDescription)")
        }
    }

    func sayGoodbye(to key: String) async {
        guard inMemoryPeerNetwork == nil, let session = activeSessions[key] else { return }
        // The peer would otherwise try to reconnect.
        await publishSignal(
            PairwiseSignal(kind: .bye, sessionNonce: session.sessionNonce), to: key
        )
    }

    func isVisiting(_ peerID: String) -> Bool {
        publicGuests[peerID]?.isInbound == false
    }

    /// Tells a peer on another version why its message had no effect, within limits.
    private func answerOtherVersion(_ version: Int, from sender: NodePublicKeys) async {
        guard versionNoticeLimiter.allows(peerID: sender.peerID, peerVersion: version) else { return }
        do {
            try await sendInboxMessage(InboxMessage(kind: InboxMessage.versionNotice), to: sender)
        } catch {
            p2pLogger.warning("Failed to send a version notice to \(sender.peerID.prefix(12)): \(error.localizedDescription)")
        }
    }

    // MARK: - Pairwise Signals

    /// Remembers a signal or hello from `peerID`.
    /// - Returns: false if it was handled before.
    func markSignalHandled(_ identifier: Data, from peerID: String) -> Bool {
        let now = ContinuousClock.now
        // New identities cost nothing, so strangers share a limit. Peers this node deals with do not.
        guard handledSignals[peerID] != nil || handledSignals.count < Self.maxSignalSenders
                || trustStore.isTrusted(peerID) || publicGuests[peerID] != nil else { return false }
        var handled = (handledSignals[peerID] ?? [:]).filter { $0.value > now }
        let digest = Data(SHA256.hash(data: identifier))
        guard handled[digest] == nil, handled.count < Self.maxHandledSignalsPerPeer else { return false }
        // A signal dated up to the tolerance ahead stays acceptable for twice the tolerance.
        handled[digest] = now + .seconds(2 * P2PClock.toleranceSeconds)
        handledSignals[peerID] = handled
        return true
    }

    /// Signs a signal and publishes it.
    /// - Returns: the signed signal, or nil if the peer's keys are not known.
    @discardableResult
    func publishSignal(_ signal: PairwiseSignal, to peerID: String) async -> PairwiseSignal.Signed? {
        guard let keys = publicKeys(of: peerID), let signed = try? signal.signed(by: identity, to: keys) else {
            return nil
        }
        await publishSignal(signed, to: peerID)
        return signed
    }

    /// Publishes a signal that was signed before.
    func publishSignal(_ signed: PairwiseSignal.Signed, to peerID: String) async {
        guard let keys = publicKeys(of: peerID), let content = try? signed.content(to: keys) else { return }
        try? await signaling.publish(
            topicTag: TrysteroTopics.pairwiseTopicHash(identity.peerID, peerID), content: content, ephemeral: true
        )
    }

    func handlePairwiseEvent(
        peerID: String,
        displayName: String,
        isPublicGuest: Bool,
        content: String
    ) async {
        guard let keys = publicKeys(of: peerID),
              let (signal, signalHash) = PairwiseSignal.open(content, recipient: identity, sender: keys),
              let sealed = Data(base64Encoded: content),
              // Every signal is sealed anew, so the same ciphertext twice is a replay. The base64
              // text itself is not unique.
              markSignalHandled(sealed, from: peerID) else {
            return
        }
        recordPeerVersion(signal.version, peerID: peerID)
        guard signal.version == P2PProtocol.version else {
            await answerOtherVersion(signal.version, from: keys)
            return
        }
        p2pLogger.debug("Pairwise signal \(signal.kind.rawValue) nonce=\(signal.sessionNonce) from \(peerID.prefix(12))")
        // The peer may be disconnected, or stop being a guest, during any of the waits below.
        let generation = currentGeneration(of: peerID)
        guard mayLink(to: peerID, isPublicGuest: isPublicGuest) else { return }

        switch signal.kind {
        case .offer:
            if disconnectedPeers.contains(peerID) {
                // The user disconnected this peer. It learns that, and does not offer again on its own.
                await publishSignal(PairwiseSignal(kind: .bye, sessionNonce: signal.sessionNonce), to: peerID)
            } else if inMemoryPeerNetwork != nil {
                await linkInMemory(signal, peerID: peerID, displayName: displayName, isPublicGuest: isPublicGuest)
            } else {
                await handleOffer(
                    signal, offerHash: signalHash, peerID: peerID, displayName: displayName, isPublicGuest: isPublicGuest,
                    generation: generation
                )
            }
        case .answer:
            if inMemoryPeerNetwork != nil {
                await linkInMemory(signal, peerID: peerID, displayName: displayName, isPublicGuest: isPublicGuest)
            } else {
                await handleAnswer(signal, answerHash: signalHash, from: peerID)
            }

        case .bye:
            // Only for the session it was sent in; a late one must not end its successor.
            let current = activeSessions[peerID]?.sessionNonce ?? pendingWebRTCTransports[peerID]?.nonce
            guard signal.sessionNonce == current else { return }
            await endSession(peerID: peerID)
            notifCont.yield(.snapshotChanged)
        }
    }

    /// Links two peers of a test, which exchange no WebRTC descriptions.
    private func linkInMemory(
        _ signal: PairwiseSignal,
        peerID: String,
        displayName: String,
        isPublicGuest: Bool
    ) async {
        if activeSessions[peerID] == nil {
            await establishInMemorySession(
                peerID: peerID,
                displayName: displayName,
                isPublicGuest: isPublicGuest,
                sessionNonce: signal.sessionNonce
            )
        }
    }

    private func handleOffer(
        _ signal: PairwiseSignal,
        offerHash: Data,
        peerID: String,
        displayName: String,
        isPublicGuest: Bool,
        generation: SessionGeneration
    ) async {
        guard let remoteSDP = signal.sdp, !remoteSDP.isEmpty, let remoteKey = signal.keyExchange else {
            p2pLogger.debug("Ignoring incomplete pairwise offer from \(peerID.prefix(12))")
            return
        }

        if let existing = pendingWebRTCTransports[peerID] {
            guard await giveWay(
                existing, to: signal, peerID: peerID, displayName: displayName, isPublicGuest: isPublicGuest,
                generation: generation
            ) else { return }
        }

        let transport = WebRTCDataChannelTransport(
            localPeerID: identity.peerID,
            remotePeerID: peerID,
            sessionNonce: signal.sessionNonce,
            turnConfig: config.turnServer.forConnections,
            enableSTUN: enableSTUN
        )
        pendingWebRTCTransports[peerID] = PendingWebRTC(
            nonce: signal.sessionNonce,
            transport: transport,
            isOfferer: false,
            answered: true
        )

        // Gathering ICE candidates can take seconds. Do it outside the signaling loop, so
        // that other peers' messages are not held up.
        Task {
            await self.answerOffer(
                remoteSDP,
                remoteKey: remoteKey,
                offerHash: offerHash,
                sessionNonce: signal.sessionNonce,
                transport: transport,
                peerID: peerID,
                displayName: displayName,
                isPublicGuest: isPublicGuest,
                generation: generation
            )
        }
    }

    /// Decides whether a peer's offer replaces the connection that is already being made with it, and
    /// if so ends that one.
    ///
    /// This is WebRTC's usual way to settle two offers at once: the one of the peer with the higher
    /// ID counts, and the other peer gives up its own and answers.
    ///
    /// - Returns: Whether to answer the offer.
    private func giveWay(
        _ existing: PendingWebRTC,
        to signal: PairwiseSignal,
        peerID: String,
        displayName: String,
        isPublicGuest: Bool,
        generation: SessionGeneration
    ) async -> Bool {
        if existing.nonce == signal.sessionNonce && existing.answered {
            return false
        }
        // The peer gave this offer up when it answered ours; relays do not keep the order
        // (NIP-01). Both times are from the peer's clock.
        if let answered = existing.answerTimestamp, signal.timestamp <= answered {
            p2pLogger.debug("Ignoring an offer from \(peerID.prefix(12)) that is older than its answer")
            return false
        }
        if existing.isOfferer && !existing.answered {
            let iAmInitiator = TrysteroTopics.isInitiator(localPeerID: identity.peerID, remotePeerID: peerID)
            if iAmInitiator {
                if ContinuousClock.now - existing.createdAt > Self.offerLifetime {
                    // The peer was offline when this offer was made.
                    await replaceLink(
                        peerID: peerID,
                        displayName: displayName,
                        isPublicGuest: isPublicGuest
                    )
                    return false
                }
                if let myOffer = existing.offer {
                    await publishSignal(myOffer, to: peerID)
                }
                // Ignore polite peer's offer while our impolite offer is ready or still gathering ICE.
                return false
            }
        }
        // Tear down superseded transport before answering the new offer
        pendingWebRTCTransports.removeValue(forKey: peerID)
        await existing.transport.close()
        if let old = activeSessions.removeValue(forKey: peerID) {
            await teardownSession(old)
        }
        return isCurrent(generation, for: peerID) && mayLink(to: peerID, isPublicGuest: isPublicGuest)
            // Otherwise another offer came meanwhile.
            && pendingWebRTCTransports[peerID] == nil
    }

    private func handleAnswer(_ signal: PairwiseSignal, answerHash: Data, from peerID: String) async {
        guard let remoteSDP = signal.sdp, !remoteSDP.isEmpty,
              var existing = pendingWebRTCTransports[peerID],
              existing.nonce == signal.sessionNonce,
              existing.isOfferer,
              !existing.answered,
              let offer = existing.offer, let offerKey = existing.offerKey,
              signal.offerHash == offer.hash,
              let ciphertext = signal.keyExchange,
              let sharedSecret = try? offerKey.decapsulate(ciphertext) else {
            return
        }
        existing.answered = true
        existing.answerTimestamp = signal.timestamp
        // Needed only once. Without it, a later leak does not open this connection's traffic.
        existing.offerKey = nil
        pendingWebRTCTransports[peerID] = existing
        do {
            await existing.transport.secure(with: P2PKeyAgreement.secrets(
                sharedSecret: sharedSecret, offerHash: offer.hash, answerHash: answerHash
            ), as: .initiator)
            try await existing.transport.applyAnswerSDP(remoteSDP)
        } catch {
            p2pLogger.warning("Failed to apply WebRTC answer from \(peerID.prefix(12)): \(error.localizedDescription)")
            // Shows the link as down, so that `recoverLinks` makes a new one.
            await existing.transport.close()
        }
    }

    /// Answers a peer's offer on a transport already registered as pending.
    func answerOffer(
        _ remoteSDP: String,
        remoteKey: Data,
        offerHash: Data,
        sessionNonce: String,
        transport: WebRTCDataChannelTransport,
        peerID: String,
        displayName: String,
        isPublicGuest: Bool,
        generation: SessionGeneration
    ) async {
        func isStillWanted() -> Bool {
            isCurrent(generation, for: peerID) && mayLink(to: peerID, isPublicGuest: isPublicGuest)
                && pendingWebRTCTransports[peerID]?.nonce == sessionNonce
        }
        do {
            let answerSDP = try await transport.acceptOfferAndCreateAnswerSDP(
                remoteSDP,
                gatherTimeoutMs: enableSTUN ? 2500 : 800
            )
            guard isStillWanted() else {
                await transport.close()
                if pendingWebRTCTransports[peerID]?.nonce == sessionNonce {
                    pendingWebRTCTransports.removeValue(forKey: peerID)
                }
                return
            }
            guard let keys = publicKeys(of: peerID) else { throw P2PIdentityError.missingPeerKeys }
            let (ciphertext, sharedSecret) = try XWing.encapsulate(to: remoteKey)
            let answer = try PairwiseSignal(
                kind: .answer, sessionNonce: sessionNonce, sdp: answerSDP,
                keyExchange: ciphertext, offerHash: offerHash
            ).signed(by: identity, to: keys)
            // Before the answer is out: the peer may send as soon as it has it.
            await transport.secure(with: P2PKeyAgreement.secrets(
                sharedSecret: sharedSecret, offerHash: offerHash, answerHash: answer.hash
            ), as: .responder)
            await publishSignal(answer, to: peerID)
            guard isStillWanted() else {
                await transport.close()
                if pendingWebRTCTransports[peerID]?.nonce == sessionNonce {
                    pendingWebRTCTransports.removeValue(forKey: peerID)
                }
                return
            }
            await activateSession(
                peerID: peerID,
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

    // MARK: - Signaling Helpers

    func subscribeOnce(topicTag: String, since: Int64?) async {
        if subscribedTopics.insert(topicTag).inserted {
            await signaling.subscribe(topicTag: topicTag, since: since)
        }
    }

    func flushPendingPresenceReply() async {
        pendingPresenceReplyTask = nil
        await publishPresenceIfVisible()
    }

    func publishPresenceIfVisible() async {
        guard isRunning else { return }
        // Unlisted nodes NEVER publish anything to the public Directory! Nor do nodes that take
        // requests only by peer code or invite link: the card would give away the peer ID.
        let visibility = config.effectiveVisibility
        guard visibility == .discoverable || visibility == .publicOpen else { return }
        // A relay that the user removed must not get the new settings; `configChanged` publishes afterwards.
        guard relayChangesInProgress == 0 else { return }
        lastPresencePublishAt = Date()
        let mode = visibility == .publicOpen ? "public" : "approval"
        do {
            let content = try DirectoryCard(
                displayName: config.displayName,
                zoneName: config.zoneName,
                note: config.note,
                accessMode: mode,
                services: config.advertisedServices
            ).content(signedBy: identity, powDifficulty: config.powDifficulty)
            try await signaling.publish(topicTag: TrysteroTopics.directoryTopicHash, content: content, ephemeral: true)
        } catch {
            p2pLogger.warning("Failed to publish directory presence: \(error.localizedDescription)")
        }
    }

    /// Listens for offers from a peer that is, or may become, trusted, or that is a guest.
    func subscribePairwise(with peerID: String) async {
        guard linksToPeers else { return }
        await subscribeOnce(topicTag: TrysteroTopics.pairwiseTopicHash(identity.peerID, peerID), since: nil)
    }

    private func sendInboxMessage(kind: TrustInboxKind, to peerID: String) async throws {
        guard let keys = publicKeys(of: peerID) else { throw P2PIdentityError.missingPeerKeys }
        try await sendInboxMessage(
            InboxMessage(kind: kind.rawValue, displayName: config.displayName, zoneName: config.zoneName),
            to: keys
        )
    }

    private func sendInboxMessage(_ message: InboxMessage, to recipient: NodePublicKeys) async throws {
        try await signaling.publish(
            topicTag: TrysteroTopics.inboxTag(for: recipient.peerID),
            content: message.content(from: identity, to: recipient, powDifficulty: config.powDifficulty),
            ephemeral: !message.isStored
        )
    }

    func periodicMaintenance(publishPresence: Bool) async {
        let now = Date()
        directoryCards = directoryCards.filter { now.timeIntervalSince($0.value.seenAt) <= Self.directoryTTLSeconds }
        let instant = ContinuousClock.now
        handledSignals = handledSignals.filter { _, signals in signals.values.contains { $0 > instant } }
        await publishKeyCardIfNeeded()
        await sendWaitingRequests()
        await sendWaitingNotices()
        await recoverLinks()
        if publishPresence {
            await publishPresenceIfVisible()
        }
        notifCont.yield(.snapshotChanged)
    }
}
#endif
