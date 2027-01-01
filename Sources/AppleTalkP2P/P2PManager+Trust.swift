// P2PManager+Trust.swift
// AppleTalkP2P
//
// Trust between peers: requests, invites, approvals, permissions, revocation and the protocol
// version check. Native and browser builds share all of it. They differ in how a decision reaches
// the other peer, which is behind the functions listed under "Signaling the build provides".

public import AFPServer
public import Foundation

/// A verified message from the sealed Trust Inbox (`docs/P2P_PROTOCOL.md` §3.4).
struct IncomingTrustMessage: Sendable {
    let kind: TrustInboxKind
    let fromPeerID: String
    let displayName: String
    let zoneName: String
    let note: String
    let inviteToken: String?
    /// The sender says it found this node in the public Directory.
    let viaDirectory: Bool
}

/// Whether approving a peer also starts connecting to it.
enum PeerLinkStart {
    case none
    /// Returns at once: creating an offer can take seconds and must not hold up signaling.
    case inBackground
    /// Returns once the offer has been sent.
    case waitForOffer
}

// Signaling the build provides, in `P2PManager+Signaling.swift` and `P2PManager+Browser.swift`:
//
// - `signalTrustRequest(_:)`                 sends a Trust Request, once the peer's keys are known
// - `signalApproval(of:link:)`              sends `trust_accepted`, and connects if asked to
// - `openTrustedLink(to:)`                  connects to a trusted peer in the background
// - `visitPublicPeer(_:)`                   sends `public_hello` and connects as a guest
// - `admitGuest(_:)`                        lets in a peer that sent `public_hello`
// - `cutOff(peerID:revoked:)`               ends the session at once and sends `trust_revoked`
// - `endSession(peerID:)`                   ends the session at once, without a message
// - `sayGoodbye(to:)`                       tells a peer that the disconnect is deliberate
// - `applyBridging(for:)`                   attaches or detaches the peer's router port
// - `isVisiting(_:)`                        whether the user chose to visit this Public peer

extension P2PManager {
    // MARK: - Invites & Requests

    /// Creates a single-use auto-approve invite URI (`aftertalk://peer/aft1...?invite=<token>`).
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
        return (identity.inviteURI(token: token.token, displayName: config.displayName), token)
    }

    /// Sends a signed, sealed Trust Request to a peer given by peer code (`aft1...`), invite URI,
    /// or the peer ID of a Directory entry.
    @discardableResult
    public func sendTrustRequest(
        peerReference: String,
        note: String = "",
        permissions: PeerPermissions = .defaultTrusted
    ) async throws -> PendingTrustRequest {
        #if os(WASI)
        if let request = try acceptManualSignal(p2pTrimASCII(peerReference), note: note, permissions: permissions) {
            return request
        }
        #endif
        let parsed = try NodeIdentity.parsePeerReference(peerReference)
        guard parsed.peerID != identity.peerID else {
            throw P2PIdentityError.invalidPeerCode("Cannot add your own peer code.")
        }
        let card = directoryCards[parsed.peerID]
        guard parsed.isPeerCode || card != nil else {
            throw P2PIdentityError.invalidPeerCode("This peer is not in the Directory. Use its peer code (aft1...).")
        }
        return try await sendTrustRequest(
            peerID: parsed.peerID,
            displayName: parsed.displayNameHint ?? card?.displayName ?? NodeIdentity.fingerprint(forPeerID: parsed.peerID),
            zoneName: card?.zoneName ?? "",
            note: note,
            permissions: permissions,
            inviteToken: parsed.inviteToken,
            viaDirectory: !parsed.isPeerCode
        )
    }

    /// Sends a Trust Request to a peer known by its ID, or as soon as its keys are found. The
    /// request's `sentAt` tells which. `viaDirectory` tells the recipient that it was picked from the
    /// public Directory, which `.codesAndInvitesOnly` nodes refuse. Those nodes are not in the
    /// Directory, so this only matters for a card seen before the node changed its policy.
    @discardableResult
    public func sendTrustRequest(
        peerID: String,
        displayName: String,
        zoneName: String = "",
        note: String = "",
        permissions: PeerPermissions = .defaultTrusted,
        inviteToken: String? = nil,
        viaDirectory: Bool = true
    ) async throws -> PendingTrustRequest {
        try requireSameVersion(peerID: peerID.lowercased())
        let request = trustStore.recordOutgoingRequest(
            peerID: peerID,
            displayName: displayName,
            zoneName: zoneName,
            note: note,
            permissions: permissions,
            inviteToken: inviteToken,
            viaDirectory: viaDirectory
        )
        try await signalTrustRequest(request)
        notifCont.yield(.snapshotChanged)
        return trustStore.outgoingRequests.first { $0.peerID == request.peerID } ?? request
    }

    /// Connects to a Public Directory peer as a restricted guest; no approval is needed.
    public func connectPublicGuest(peerID: String) async throws {
        let key = peerID.lowercased()
        try requireSameVersion(peerID: key)
        guard let card = directoryCards[key], card.isPublicOpen else {
            throw P2PIdentityError.invalidPeerCode("Peer is not advertising Public access.")
        }
        try await visitPublicPeer(card)
        notifCont.yield(.snapshotChanged)
    }

    /// Approves a pending incoming Trust Request, tells the requester, and connects.
    @discardableResult
    public func approveRequest(
        peerID: String,
        permissions: PeerPermissions? = nil,
        shareOverrides: [String: AFPShareAccessLevel] = [:]
    ) async throws -> TrustedPeerRecord? {
        guard let peer = trustStore.approveIncoming(
            peerID: peerID, permissions: permissions, shareOverrides: shareOverrides
        ) else { return nil }
        disconnectedPeers.remove(peer.peerID)
        await prepareBridge(for: peer)
        await signalApproval(of: peer, link: .waitForOffer)
        notifCont.yield(.snapshotChanged)
        return peer
    }

    public func ignoreRequest(peerID: String) {
        trustStore.ignoreIncoming(peerID: peerID)
        notifCont.yield(.snapshotChanged)
    }

    public func cancelOutgoingRequest(peerID: String) {
        trustStore.cancelOutgoingRequest(peerID: peerID)
        #if os(WASI)
        // The page may still hold it until it has the peer's keys.
        emitAction(["action": "cancel_request", "peerID": peerID.lowercased()])
        #endif
        notifCont.yield(.snapshotChanged)
    }

    // MARK: - Ending Trust

    /// Disconnects a peer without revoking trust: closes its link, router port and AFP sessions. A trusted
    /// peer stays disconnected, whatever it sends, until ``connectPeer(peerID:)`` or the next start.
    public func disconnectPeer(peerID: String) async {
        let key = peerID.lowercased()
        // First, so that nothing connects it again while the link is closed.
        if isRunning, trustStore.isTrusted(key) { disconnectedPeers.insert(key) }
        await sayGoodbye(to: key)
        await endSession(peerID: key)
        notifCont.yield(.snapshotChanged)
    }

    /// Connects to a trusted peer again that was disconnected.
    public func connectPeer(peerID: String) async {
        let key = peerID.lowercased()
        disconnectedPeers.remove(key)
        guard isRunning, let peer = trustStore.trustedPeer(for: key) else { return }
        await openTrustedLink(to: peer)
        notifCont.yield(.snapshotChanged)
    }

    /// Revokes trust: closes the peer's link, router port and AFP sessions at once and sends it a
    /// sealed `trust_revoked` notice.
    public func revokePeer(peerID: String) async {
        let key = peerID.lowercased()
        let existing = trustStore.trustedPeer(for: key)
        trustStore.removeTrustedPeer(peerID: key)
        await endTrust(peerID: key, revoked: existing)
        if let existing {
            notifCont.yield(.peerRevoked(peerID: key, displayName: existing.displayName))
        }
        notifCont.yield(.snapshotChanged)
    }

    /// Blocks a peer: like revoking, and everything it sends from now on is dropped silently.
    public func blockPeer(peerID: String, displayName: String = "") async {
        let key = peerID.lowercased()
        let existing = trustStore.trustedPeer(for: key)
        trustStore.blockPeer(peerID: key, displayName: displayName)
        await endTrust(peerID: key, revoked: existing)
        notifCont.yield(.snapshotChanged)
    }

    public func unblockPeer(peerID: String) {
        trustStore.unblockPeer(peerID: peerID)
        notifCont.yield(.snapshotChanged)
    }

    private func endTrust(peerID key: String, revoked: TrustedPeerRecord?) async {
        disconnectedPeers.remove(key)
        await cutOff(peerID: key, revoked: revoked)
        // The automatic bridge may have run only for this peer.
        if revoked?.permissions.allowRouterBridge == true {
            await reconcileAutoLANBridge()
        }
    }

    // MARK: - Permissions

    /// Changes a peer's permissions (AppleShare, printing, router bridge) without restarting the
    /// router or dropping the link.
    public func updatePeerPermissions(peerID: String, _ mutate: @Sendable (inout PeerPermissions) -> Void) async {
        let key = peerID.lowercased()
        trustStore.updatePermissions(peerID: key, mutate)
        guard let updated = trustStore.trustedPeer(for: key) else { return }
        await applyPermissions(of: updated)
        notifCont.yield(.snapshotChanged)
    }

    private func applyPermissions(of updated: TrustedPeerRecord) async {
        let key = updated.peerID
        if !updated.permissions.allowAppleShare {
            await attachedAFPServer?.disconnectPeer(peerID: key)
        }
        await datagramService.updatePeerPolicy(
            peerID: key, policy: updated.permissions.toRouterPolicy(isPublicGuest: false)
        )
        // The first bridged peer starts the automatic bridge, the last one to go stops it.
        await prepareBridge(for: updated)
        await applyBridging(for: updated)
        if !updated.permissions.allowRouterBridge {
            await reconcileAutoLANBridge()
        }
    }

    /// Sets a per-share override (nil for the default, hidden, read-only, read and write).
    public func setShareOverride(peerID: String, shareName: String, level: AFPShareAccessLevel?) async {
        let key = peerID.lowercased()
        trustStore.setShareOverride(peerID: key, shareName: shareName, level: level)
        // Open files of a share that is now hidden must not linger.
        if level == .hidden {
            await attachedAFPServer?.disconnectPeer(peerID: key)
        }
        notifCont.yield(.snapshotChanged)
    }

    #if !os(WASI)
    /// Carries out what another process, usually an `aft p2p` command, wrote to the trust store.
    /// That process has told the peer already, if it had to.
    func applyOutsideTrustChanges() async {
        let changes = trustStore.takeOutsideChanges()
        guard !changes.peersBefore.isEmpty || !changes.newRequests.isEmpty || changes.hasNewBlocks else { return }
        if changes.hasNewBlocks {
            // Guests too, who have no record in the store.
            let keys = Set(activeSessions.keys).union(pendingWebRTCTransports.keys).union(publicGuests.keys)
            for key in keys where trustStore.isBlocked(key) { await endSession(peerID: key) }
        }
        for (key, before) in changes.peersBefore {
            guard isRunning else { return }
            guard let now = trustStore.trustedPeer(for: key) else {
                await endTrust(peerID: key, revoked: before)
                continue
            }
            guard let before else {
                await prepareBridge(for: now)
                // The other program may use other relays, and the peer drops our offer until it knows
                // of the approval. It ignores a second approval.
                await signalApproval(of: now, link: .inBackground)
                continue
            }
            if before.permissions != now.permissions { await applyPermissions(of: now) }
            if now.shareOverrides.contains(where: { $0.value == .hidden && before.shareOverrides[$0.key] != .hidden }) {
                await attachedAFPServer?.disconnectPeer(peerID: key)
            }
        }
        for request in changes.newRequests {
            guard isRunning else { return }
            switch request.direction {
            case .incoming:
                if trustStore.incomingRequests.contains(where: { $0.id == request.id }) {
                    notifCont.yield(.incomingTrustRequest(request))
                }
            case .outgoing:
                // Unsent, it waits for a relay or for the peer's keys, which the program that added it no
                // longer listens for.
                guard request.sentAt == nil,
                      trustStore.outgoingRequests.contains(where: { $0.id == request.id && $0.sentAt == nil }) else {
                    await subscribePairwise(with: request.peerID)
                    continue
                }
                try? await signalTrustRequest(request)
            }
        }
        notifCont.yield(.snapshotChanged)
    }
    #endif

    private func prepareBridge(for peer: TrustedPeerRecord) async {
        if peer.permissions.allowRouterBridge {
            await reconcileAutoLANBridge()
        }
    }

    // MARK: - Incoming Trust Messages

    /// Acts on a Trust Inbox message. The caller has checked its signature, recipient, age and
    /// proof of work, that it is new, and that its sender is not blocked.
    func handleTrustMessage(_ message: IncomingTrustMessage) async {
        switch message.kind {
        case .trustRequest:
            await handleTrustRequest(message)

        case .trustAccepted:
            // Only an answer to a request of this user's undoes Disconnect, not a repeated or unasked one.
            let wasAskedFor = trustStore.hasOutgoingRequest(to: message.fromPeerID)
                || message.inviteToken.map { trustStore.hasInvite($0) } == true
            guard let peer = trustStore.markOutgoingAccepted(
                peerID: message.fromPeerID,
                displayName: message.displayName,
                zoneName: message.zoneName,
                inviteToken: message.inviteToken
            ) ?? acceptedFromLobby(message) else { return }
            if wasAskedFor { disconnectedPeers.remove(peer.peerID) }
            guard !disconnectedPeers.contains(peer.peerID) else { return }
            await prepareBridge(for: peer)
            await openTrustedLink(to: peer)
            notifCont.yield(.trustAccepted(peer))
            notifCont.yield(.snapshotChanged)

        case .trustRevoked:
            guard let existing = trustStore.trustedPeer(for: message.fromPeerID) else { return }
            await endSession(peerID: existing.peerID)
            notifCont.yield(.peerRevoked(peerID: existing.peerID, displayName: existing.displayName))
            notifCont.yield(.snapshotChanged)

        case .publicHello:
            guard config.effectiveVisibility == .publicOpen else { return }
            if let trusted = trustStore.trustedPeer(for: message.fromPeerID) {
                // Never downgrade a trusted peer to a guest.
                await openTrustedLink(to: trusted)
            } else {
                await admitGuest(message)
            }
        }
    }

    /// The peer that approved a request made in the Lobby. Its peer ID is new to us, but it has the token
    /// that only the computer we asked could read (`docs/P2P_PROTOCOL.md` §11.7).
    private func acceptedFromLobby(_ message: IncomingTrustMessage) -> TrustedPeerRecord? {
        guard let token = message.inviteToken, trustStore.hasInvite(token) else { return nil }
        let outcome = trustStore.recordIncomingRequest(
            peerID: message.fromPeerID, displayName: message.displayName, zoneName: message.zoneName,
            note: message.note, inviteToken: token, privacyPolicy: config.privacyPolicy
        )
        guard case .autoApprovedByInvite(let peer) = outcome else { return nil }
        return peer
    }

    private func handleTrustRequest(_ message: IncomingTrustMessage) async {
        let outcome = trustStore.recordIncomingRequest(
            peerID: message.fromPeerID,
            displayName: message.displayName,
            zoneName: message.zoneName,
            note: message.note,
            inviteToken: message.inviteToken,
            privacyPolicy: config.privacyPolicy,
            viaDirectory: message.viaDirectory
        )
        await handle(outcome)
    }

    /// Tells the peer and the user what became of a Trust Request.
    func handle(_ outcome: IncomingRequestDisposition) async {
        switch outcome {
        case .queued(let request):
            notifCont.yield(.incomingTrustRequest(request))
            notifCont.yield(.snapshotChanged)
        case .autoApprovedByInvite(let peer):
            await prepareBridge(for: peer)
            await signalApproval(of: peer, link: .inBackground)
            notifCont.yield(.trustAutoApproved(peer))
            notifCont.yield(.snapshotChanged)
        case .alreadyTrusted(let peer):
            await signalApproval(of: peer, link: .none)
        case .ignored:
            break
        }
    }

    // MARK: - Protocol Version Check (`docs/P2P_PROTOCOL.md` §3.0)

    /// Records the version a peer proved to have, and reports a mismatch once if this side wants
    /// to reach the peer.
    func recordPeerVersion(_ version: Int, peerID: String) {
        guard version != P2PProtocol.version else {
            versionTracker.forget(peerID: peerID)
            return
        }
        let trusted = trustStore.trustedPeer(for: peerID)
        let request = trustStore.outgoingRequests.first { $0.peerID == peerID }
        guard trusted != nil || request != nil || isVisiting(peerID),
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

    /// A peer says that it could not read a message of ours. The notice has been verified.
    func handleVersionNotice(version: Int, from peerID: String) async {
        recordPeerVersion(version, peerID: peerID)
        // A visit to a Public peer ends here. Requests and trust stay: the peer may update.
        if isVisiting(peerID), !trustStore.isTrusted(peerID) {
            await endSession(peerID: peerID)
        }
    }
}
