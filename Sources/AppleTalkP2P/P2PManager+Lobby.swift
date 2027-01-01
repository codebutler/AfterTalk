// P2PManager+Lobby.swift
// AppleTalkP2P
//
// The chat Lobby on the links to trusted peers (`docs/P2P_PROTOCOL.md` section 11).

#if !os(WASI)

public import AfterTalkChat
public import AppleTalkCore
import Crypto
public import Foundation
import HybridCrypto
import Logging
import Utilities

private let logger = Logger(label: "com.codebutler.aftertalk.lobby")

/// Why no computer in the Lobby could be asked.
public enum LobbyLinkError: LocalizedError, Equatable {
    case notFound(String)
    /// Several have the name. Their Lobby IDs tell them apart.
    case ambiguous(String, [String])

    public var errorDescription: String? {
        switch self {
        case .notFound(let name): "No computer in the Lobby has the name \"\(name)\"."
        case .ambiguous(let name, let ids):
            "\(ids.count) computers in the Lobby have the name \"\(name)\". Use one of their IDs: \(ids.joined(separator: ", "))."
        }
    }
}

extension P2PManager {
    static func makeLobby(identity: NodeIdentity, trustStore: TrustStore, nodeName: String) -> LobbyService {
        // Next to the list of peers. A node that keeps that in memory keeps this in memory too.
        let file = trustStore.storageURL?.deletingLastPathComponent().appendingPathComponent("lobby.json")
        let storage = file.map { file in
            LobbyService.Storage(
                load: { try? Data(contentsOf: file) },
                // Only for the owner: the messages are as private as the links.
                replace: { contents in
                    try InterProcessFileLock.withExclusiveLock(for: file) {
                        try PrivateFile.write(contents(try? Data(contentsOf: file)), to: file)
                    }
                }
            )
        }
        return LobbyService(keys: identity.lobbyKeys, nodeName: nodeName, storage: storage)
    }

    /// Lets the people at this computer and the Macs on `networks` into the Lobby, until ``stop()``. Without
    /// it, this node only passes on what others say.
    @discardableResult
    public func openLobbyRoom(on networks: AppleTalkNetworks) async -> LobbyRoom {
        if let lobbyRoom { return lobbyRoom }
        let room = LobbyRoom(lobby, on: networks)
        lobbyRoom = room
        await room.start()
        return room
    }

    /// Turns the Lobby on or off, as the settings say.
    func applyLobbySettings() async {
        await lobby.setNodeName(config.displayName)
        if config.lobbyEnabled { await lobby.start() } else { await lobby.stop() }
    }

    // MARK: - Link requests

    /// Names the purpose of the signature of a link request.
    private static let linkContext = "aftertalk.lobby-link.v1"
    /// One computer can't fill the list of requests with ever new peer IDs.
    private static let lobbyRequestInterval: Duration = .seconds(600)
    /// How long an approval counts. The request can arrive a week late, and wait for its user.
    private static let lobbyAnswerTime: TimeInterval = 90 * 24 * 3600

    /// Asks a computer in the Lobby to become a trusted peer (`docs/P2P_PROTOCOL.md` §11.7). Only that
    /// computer learns who we are. It shows up among the trusted peers once its user approved.
    ///
    /// - Parameter person: Who asks, for the one who gets the request.
    public func requestLink(toLobbyNode id: Data, from person: String? = nil) async throws {
        guard isRunning else { throw LobbyService.Problem.isOff }
        guard await lobby.nodes.contains(where: { $0.id == id && !$0.isSelf }) else { throw LobbyService.Problem.hasLeft }
        // Asked again with the same token, so that it doesn't matter which request is approved.
        let token = lobbyRequests[id].flatMap { trustStore.hasInvite($0) ? $0 : nil } ?? trustStore.createOneTimeInvite(expiresIn: Self.lobbyAnswerTime, isOfLobby: true).token
        lobbyRequests[id] = token
        let message = InboxMessage(
            kind: TrustInboxKind.trustRequest.rawValue, displayName: config.displayName, zoneName: config.zoneName,
            note: person.map { "\($0) asked in the Lobby." } ?? "Asked in the Lobby.", inviteToken: token
        )
        let (frame, _) = try SignedMessage.sign(
            JSONEncoder().encode(message), label: Self.linkContext, sender: identity.keys, recipientID: id, includesKeys: true
        )
        try await lobby.post(.linkRequest, frame, toNode: id)
        notifCont.yield(.snapshotChanged)
    }

    /// Asks the one computer in the Lobby that has this name or Lobby ID (in hexadecimal).
    /// - Returns: Its name.
    public func requestLink(toLobbyNodeNamed name: String, from person: String? = nil) async throws -> String {
        let others = await lobby.nodes.filter { !$0.isSelf }
        let found = others.filter { $0.id.p2pHexString == name.lowercased() }
        let matches = found.isEmpty ? others.filter { $0.name.caseInsensitiveCompare(name) == .orderedSame } : found
        guard let node = matches.first else { throw LobbyLinkError.notFound(name) }
        guard matches.count == 1 else { throw LobbyLinkError.ambiguous(name, matches.map(\.id.p2pHexString)) }
        try await requestLink(toLobbyNode: node.id, from: person)
        return node.name
    }

    /// Takes what others send to this computer alone, until ``stop()``.
    func watchLobby() async {
        lobbyWatchTask?.cancel()
        let updates = await lobby.updates()
        lobbyWatchTask = Task { [weak self] in
            for await case .sealed(let sealed) in updates {
                guard !Task.isCancelled, let self else { return }
                await self.take(sealed)
            }
        }
    }

    private func take(_ sealed: LobbySealed) async {
        switch sealed.kind {
        case .linkRequest:
            let now = ContinuousClock.now
            if let last = lobbyRequestTimes[sealed.author], now - last < Self.lobbyRequestInterval { return }
            lobbyRequestTimes[sealed.author] = now
            if lobbyRequestTimes.count > 1_000 {
                lobbyRequestTimes = lobbyRequestTimes.filter { now - $0.value < Self.lobbyRequestInterval }
            }
            await takeLinkRequest(sealed.payload)
        }
    }

    private func takeLinkRequest(_ frame: Data) async {
        guard let verified = SignedMessage(frame)?.verify(
            label: Self.linkContext, recipientID: identity.lobbyKeys.author
        ), let message = try? JSONDecoder().decode(InboxMessage.self, from: verified.payload) else { return }
        let peerID = verified.senderKeys.peerID
        guard peerID != identity.peerID, !trustStore.isBlocked(peerID),
              message.kind == TrustInboxKind.trustRequest.rawValue, let token = message.inviteToken else { return }
        guard message.version == P2PProtocol.version else {
            logger.info("Ignored a link request from the Lobby in version \(message.version)")
            return
        }
        guard P2PClock.isAcceptable(message.timestamp, maxAge: InboxMessage.retentionSeconds, now: Date()) else { return }
        // The Lobby keeps it for a week and can deliver it again after a crash.
        let digest = Data(SHA256.hash(data: verified.signedBytes))
        guard trustStore.isNewInboxMessage(peerID: peerID, timestamp: message.timestamp, digest: digest) else { return }
        trustStore.rememberKeys(verified.senderKeys)
        let outcome = trustStore.recordIncomingRequest(
            peerID: peerID, displayName: message.displayName, zoneName: message.zoneName, note: message.note,
            inviteToken: nil, privacyPolicy: config.privacyPolicy, answerToken: token
        )
        // Only now, so that a request isn't lost if the program ends in between. One that comes twice changes nothing.
        _ = trustStore.markInboxMessageHandled(peerID: peerID, timestamp: message.timestamp, digest: digest)
        await handle(outcome)
    }

    /// Connects the Lobby to the link of a trusted peer, which carries data now. Public Guests are
    /// strangers and take no part.
    func joinLobby(peerID key: String) async {
        guard let session = activeSessions[key], !session.isPublicGuest, session.lobbyLink == nil else { return }
        let upstream = session.linkFanout.upstream
        let (lobby, link) = (lobby, UUID())
        // Before the first `await`, so that whoever ends the session finds the link.
        activeSessions[key]?.lobbyLink = link
        session.linkFanout.setLobbyHandler { await lobby.receive($0, from: link) }
        await lobby.connect(link) { message in
            try await upstream.sendControl(P2PControlMessage.lobby(message).encoded())
        }
        // The session ended in the meantime, maybe before the Lobby had the link.
        if activeSessions[key]?.lobbyLink != link { await lobby.disconnect(link) }
    }
}

#endif
