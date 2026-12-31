// P2PManager+Signaling.swift
// AppleTalkP2P
//
// Native signaling over Nostr relays: Directory cards, the sealed Trust Inbox and pairwise signals.

#if !os(WASI)
import Crypto
import Foundation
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

    func handleDirectoryEvent(_ content: String) async {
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

    func handleInboxEvent(_ content: String) async {
        guard let sealed = Data(base64Encoded: content),
              let plaintext = try? identity.unseal(sealed),
              let envelope = try? JSONDecoder().decode(P2PInboxEnvelope.self, from: plaintext),
              envelope.fromPeerID != identity.peerID, !trustStore.isBlocked(envelope.fromPeerID) else {
            return
        }
        if envelope.kind == P2PVersionNotice.kind {
            guard let notice = try? JSONDecoder().decode(P2PVersionNotice.self, from: plaintext),
                  notice.verify(recipientPeerID: identity.peerID),
                  notice.version != P2PProtocol.version,
                  // A relay may deliver a notice again; it must not end a later visit.
                  markSignalHandled(Data(notice.signatureHex.lowercased().utf8), from: notice.fromPeerID) else { return }
            await handleVersionNotice(version: notice.version, from: notice.fromPeerID)
            return
        }
        guard envelope.version == P2PProtocol.version else {
            // Unauthenticated: answer it, but believe nothing it says.
            if let encHex = envelope.fromEncryptionPublicKeyHex {
                await answerOtherVersion(envelope.version, from: envelope.fromPeerID, encryptionPublicKeyHex: encHex)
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

        await handleTrustMessage(IncomingTrustMessage(
            kind: msg.kind,
            fromPeerID: msg.fromPeerID,
            fromEncryptionPublicKeyHex: msg.fromEncryptionPublicKeyHex,
            displayName: msg.displayName,
            zoneName: msg.zoneName,
            note: msg.note,
            inviteToken: msg.inviteToken,
            viaDirectory: msg.viaDirectory == true
        ))
    }

    // MARK: - Trust Signaling (used by `P2PManager+Trust.swift`)

    func signalTrustRequest(_ request: PendingTrustRequest, viaDirectory: Bool) async throws {
        // The approval leads to a pairwise offer, so listen for it now.
        await subscribePairwise(with: request.peerID)
        try await sendSealedInboxMessage(
            kind: .trustRequest,
            toPeerID: request.peerID,
            encryptionPublicKeyHex: request.encryptionPublicKeyHex,
            note: request.note,
            inviteToken: request.inviteToken,
            viaDirectory: viaDirectory
        )
    }

    func signalApproval(of peer: TrustedPeerRecord, link: PeerLinkStart) async {
        await subscribePairwise(with: peer.peerID)
        try? await sendSealedInboxMessage(
            kind: .trustAccepted, toPeerID: peer.peerID, encryptionPublicKeyHex: peer.encryptionPublicKeyHex
        )
        switch link {
        case .none:
            break
        case .inBackground:
            await openTrustedLink(to: peer)
        case .waitForOffer:
            await initiatePeerConnection(
                peerID: peer.peerID,
                encryptionPublicKeyHex: peer.encryptionPublicKeyHex,
                displayName: peer.displayName,
                isPublicGuest: false
            )
        }
    }

    func openTrustedLink(to peer: TrustedPeerRecord) async {
        await subscribePairwise(with: peer.peerID)
        await launchPeerConnection(
            peerID: peer.peerID,
            encryptionPublicKeyHex: peer.encryptionPublicKeyHex,
            displayName: peer.displayName,
            isPublicGuest: false
        )
    }

    func visitPublicPeer(_ card: DirectoryPeerCard) async throws {
        publicGuests[card.peerID] = PublicGuest(
            encryptionPublicKeyHex: card.encryptionPublicKeyHex,
            displayName: card.displayName,
            isInbound: false
        )
        await subscribePairwise(with: card.peerID)
        try await sendSealedInboxMessage(
            kind: .publicHello, toPeerID: card.peerID, encryptionPublicKeyHex: card.encryptionPublicKeyHex
        )
        await initiatePeerConnection(
            peerID: card.peerID,
            encryptionPublicKeyHex: card.encryptionPublicKeyHex,
            displayName: card.displayName,
            isPublicGuest: true
        )
    }

    func admitGuest(_ hello: IncomingTrustMessage) async {
        let key = hello.fromPeerID
        guard publicGuests[key] != nil
                || publicGuests.values.count(where: \.isInbound) < Self.maxInboundGuests else {
            p2pLogger.info("Refusing guest \(key.prefix(12)): \(Self.maxInboundGuests) guests are connected")
            return
        }
        let guestName = hello.displayName.isEmpty ? "Guest" : hello.displayName
        publicGuests[key] = PublicGuest(
            encryptionPublicKeyHex: hello.fromEncryptionPublicKeyHex,
            displayName: guestName,
            isInbound: true
        )
        await subscribePairwise(with: key)
        await launchPeerConnection(
            peerID: key,
            encryptionPublicKeyHex: hello.fromEncryptionPublicKeyHex,
            displayName: guestName,
            isPublicGuest: true
        )
        notifCont.yield(.snapshotChanged)
    }

    func cutOff(peerID key: String, revoked: TrustedPeerRecord?) async {
        await endSession(peerID: key)
        if let revoked {
            try? await sendSealedInboxMessage(
                kind: .trustRevoked, toPeerID: key, encryptionPublicKeyHex: revoked.encryptionPublicKeyHex
            )
        }
    }

    func sayGoodbye(to key: String) async {
        guard inMemoryPeerNetwork == nil, let session = activeSessions[key] else { return }
        // The peer would otherwise try to reconnect.
        await publishSignal(
            PairwiseSignalMessage(kind: .bye, fromPeerID: identity.peerID, sessionNonce: session.sessionNonce),
            to: key,
            encryptionPublicKeyHex: session.encryptionPublicKeyHex
        )
    }

    func isVisiting(_ peerID: String) -> Bool {
        publicGuests[peerID]?.isInbound == false
    }

    func sendVersionNotice(to peerID: String, encryptionPublicKeyHex: String) async {
        do {
            let notice = try P2PVersionNotice(identity: identity, recipientPeerID: peerID)
            try await publishSealed(
                notice, toPeerID: peerID, encryptionPublicKeyHex: encryptionPublicKeyHex, ephemeral: true
            )
        } catch {
            p2pLogger.warning("Failed to send a version notice to \(peerID.prefix(12)): \(error.localizedDescription)")
        }
    }

    // MARK: - Pairwise Signals

    /// Remembers a signal or hello from `peerID`.
    /// - Returns: false if it was handled before.
    func markSignalHandled(_ identifier: Data, from peerID: String) -> Bool {
        let now = ContinuousClock.now
        var handled = (handledSignals[peerID] ?? [:]).filter { $0.value > now }
        let digest = Data(SHA256.hash(data: identifier))
        guard handled[digest] == nil, handled.count < Self.maxHandledSignalsPerPeer else { return false }
        // A signal dated up to the tolerance ahead stays acceptable for twice the tolerance.
        handled[digest] = now + .seconds(2 * PairwiseSignalMessage.maxAgeSeconds)
        handledSignals[peerID] = handled
        return true
    }

    func publishSignal(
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

    func handlePairwiseEvent(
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
            await answerOtherVersion(
                signal.version, from: signal.fromPeerID, encryptionPublicKeyHex: encryptionPublicKeyHex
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
                // The peer gave this offer up when it answered ours; relays do not keep the order
                // (NIP-01). Both times are from the peer's clock.
                if let answered = existing.answerTimestamp, signal.timestamp <= answered {
                    p2pLogger.debug("Ignoring an offer from \(peerID.prefix(12)) that is older than its answer")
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
                            await publishSignal(reOffer, to: peerID, encryptionPublicKeyHex: encryptionPublicKeyHex)
                        }
                        // Ignore polite peer's offer while our impolite offer is ready or still gathering ICE.
                        return
                    }
                }
                // Tear down superseded transport before answering the new offer
                pendingWebRTCTransports.removeValue(forKey: peerID)
                await existing.transport.close()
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
            existing.answerTimestamp = signal.timestamp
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
            await endSession(peerID: peerID)
            notifCont.yield(.snapshotChanged)
        }
    }

    /// Answers a peer's offer on a transport already registered as pending.
    func answerOffer(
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

    /// Listens for offers from a peer that is, or may become, trusted, or that is a guest.
    func subscribePairwise(with peerID: String) async {
        await subscribeOnce(topicTag: TrysteroTopics.pairwiseTopicHash(identity.peerID, peerID), since: nil)
    }

    func sendSealedInboxMessage(
        kind: TrustInboxKind,
        toPeerID: String,
        encryptionPublicKeyHex: String,
        note: String = "",
        inviteToken: String? = nil,
        viaDirectory: Bool = false
    ) async throws {
        let message = try SignedInboxMessage(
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
        // Relays keep requests and replies for peers that are offline; a hello is for now only.
        try await publishSealed(
            message, toPeerID: toPeerID, encryptionPublicKeyHex: encryptionPublicKeyHex,
            ephemeral: kind == .publicHello
        )
    }

    /// Seals a message to a peer's encryption key and publishes it to that peer's inbox.
    private func publishSealed(
        _ message: some Encodable, toPeerID: String, encryptionPublicKeyHex: String, ephemeral: Bool
    ) async throws {
        guard let key = Data(p2pHexString: encryptionPublicKeyHex), key.count == 32 else {
            throw P2PIdentityError.invalidKeyLength
        }
        let sealed = try NodeIdentity.seal(plaintext: JSONEncoder().encode(message), toRecipientEncryptionKey: key)
        try await signaling.publish(
            topicTag: TrysteroTopics.inboxTag(for: toPeerID), content: sealed.base64EncodedString(), ephemeral: ephemeral
        )
    }

    func periodicMaintenance(publishPresence: Bool) async {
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
}
#endif
