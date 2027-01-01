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

/// Why it is not clear who in the Lobby is meant.
public enum LobbyAddressError: LocalizedError, Equatable {
    case notFound(String)
    /// Several have the name. Their Lobby IDs tell them apart.
    case ambiguous(String, [String])
    /// At this computer nobody can get a message, because only Macs use the Lobby there.
    case nobody(String)

    public var errorDescription: String? {
        switch self {
        case .notFound(let name): "No computer in the Lobby has the name \"\(name)\"."
        case .nobody(let name): "Nobody at \"\(name)\" can get messages. They need AfterTalk, and Macs only see the room."
        case .ambiguous(let name, let ids):
            "\(ids.count) computers in the Lobby have the name \"\(name)\". Use one of their IDs: \(ids.joined(separator: ", "))."
        }
    }
}

extension P2PManager {
    static func makeLobby(identity: NodeIdentity, trustStore: TrustStore, nodeName: String) -> LobbyService {
        LobbyService(keys: identity.lobbyKeys, nodeName: nodeName, storage: lobbyStorage(trustStore, file: "lobby.json"))
    }

    /// A file next to the list of peers. A node that keeps that in memory keeps this in memory too.
    static func lobbyStorage(_ trustStore: TrustStore, file name: String) -> LobbyStorage? {
        let file = trustStore.storageURL?.deletingLastPathComponent().appendingPathComponent(name)
        return file.map { file in
            LobbyStorage(
                load: { try? Data(contentsOf: file) },
                // Only for the owner: the messages are as private as the links.
                replace: { contents in
                    try InterProcessFileLock.withExclusiveLock(for: file) {
                        try PrivateFile.write(contents(try? Data(contentsOf: file)), to: file)
                    }
                }
            )
        }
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
        guard config.lobbyEnabled else { return await lobby.stop() }
        await lobbyMail.load()
        // It can have been turned off while the file was read.
        guard isRunning, config.lobbyEnabled else { return }
        await lobby.start()
        await takeWaitingFromLobby()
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
        guard await lobby.canReach(id) else { throw LobbyService.Problem.hasLeft }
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
        let node = try await lobbyNode(named: name)
        try await requestLink(toLobbyNode: node.id, from: person)
        return node.name
    }

    /// Someone in the Lobby, who wrote there, or with whom the user has a conversation: what is sent waits for who is away.
    private func lobbyNode(named name: String) async throws -> LobbyNode {
        let present = await lobby.nodes, ids = Set(present.map(\.id))
        var others = present.filter { !$0.isSelf } + (await lobbyMail.correspondents.filter { !ids.contains($0.id) })
        let found = Set(others.map(\.id)).union(ids)
        others += await lobby.writers.filter { !found.contains($0.id) }
            .map { LobbyNode(id: $0.id, name: $0.name, isSelf: false, people: [$0.person]) }
        guard let node = try Self.only(name, in: others, id: \.id, name: \.name) else { throw LobbyAddressError.notFound(name) }
        return node
    }

    /// The one computer with this Lobby ID (in hexadecimal) or name.
    private static func only<Computer>(
        _ name: String, in computers: [Computer], id: (Computer) -> Data, name nameOf: (Computer) -> String
    ) throws -> Computer? {
        if let found = computers.first(where: { id($0).p2pHexString == name.lowercased() }) { return found }
        let matches = computers.filter { nameOf($0).caseInsensitiveCompare(name) == .orderedSame }
        guard matches.count <= 1 else { throw LobbyAddressError.ambiguous(name, matches.map { id($0).p2pHexString }) }
        return matches.first
    }

    // MARK: - Messages to one person

    /// Writes to the person who uses AfterTalk at the computer with this name or Lobby ID. Nobody else can
    /// read it (`docs/P2P_PROTOCOL.md` §11.8).
    ///
    /// - Parameter text: `/me waves` tells what the sender does.
    /// - Returns: The message, with the names that it went to.
    @discardableResult
    public func sendLobbyMessage(
        _ text: String, toNodeNamed name: String, as sender: String
    ) async throws -> LobbyMessageToOne {
        let node = try await lobbyNode(named: name)
        // Only Macs may be there now, and the one who uses AfterTalk come back.
        let known = await lobbyMail.correspondents.first { $0.id == node.id }?.people ?? []
        guard let person = (node.people + known).first(where: { $0.computer == nil }) else {
            throw LobbyAddressError.nobody(node.name)
        }
        let parsed = ChatText.parse(text)
        return try await lobbyMail.send(
            parsed.text, to: person, at: node.id, named: node.name, as: LobbyPerson(name: sender), isAction: parsed.isAction
        )
    }

    /// Hides what the people at a computer say, or shows it again.
    /// - Returns: The name of the computer.
    public func setLobbyBlocked(_ isBlocked: Bool, nodeNamed name: String) async throws -> String {
        // Someone who is blocked may have left since.
        if !isBlocked, let block = try Self.only(name, in: await lobbyMail.blocks, id: \.node, name: \.name) {
            await lobbyMail.setBlocked(false, block.node, name: block.name)
            return block.name
        }
        do {
            let node = try await lobbyNode(named: name)
            await lobbyMail.setBlocked(isBlocked, node.id, name: node.name)
            return node.name
        } catch LobbyAddressError.notFound where isBlocked {
            // A whole Lobby ID is enough, whoever it is.
            guard let id = Data(p2pHexString: name), id.count == identity.lobbyKeys.author.count,
                  id != identity.lobbyKeys.author else { throw LobbyAddressError.notFound(name) }
            let title = "Computer \(id.p2pHexString.prefix(8))"
            await lobbyMail.setBlocked(true, id, name: title)
            return title
        }
    }

    /// The Lobby IDs of the computers that have or had this name, or this Lobby ID.
    public func lobbyIDs(named name: String) async -> Set<Data> {
        let known = await lobby.nodes.map { ($0.id, $0.name) } + lobby.writers.map { ($0.id, $0.name) }
            + lobbyMail.messages.map { ($0.correspondent.node, $0.node) }
        return Set(known.filter { id, node in
            id.p2pHexString == name.lowercased() || node.caseInsensitiveCompare(name) == .orderedSame
        }.map(\.0))
    }

    /// Whether a trusted peer has this Lobby ID. Only peers tell each other.
    private func isTrustedInLobby(_ node: Data) -> Bool {
        trustStore.trustedPeers.contains { $0.lobbyID == node }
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

    /// Takes what came while nobody was there to take it. What is known already changes nothing.
    private func takeWaitingFromLobby() async {
        for sealed in await lobby.sealed { await take(sealed) }
    }

    private func take(_ sealed: LobbySealed) async {
        guard await lobbyMail.admits(sealed) else { return }
        switch sealed.kind {
        case .message:
            if !config.lobbyMessagesFromAnyone, !isTrustedInLobby(sealed.author) {
                // Who gets a message from here may answer it.
                guard await lobbyMail.messages.contains(where: { $0.isOwn && $0.correspondent.node == sealed.author })
                else { return }
            }
            await lobbyMail.receive(sealed)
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
        let early = session.linkFanout.setLobbyHandler { [weak self] message in
            switch message {
            case .lobby(let message): await lobby.receive(message, from: link)
            case .lobbyID(let keys, let signature): await self?.takeLobbyID(keys, signature, from: key)
            default: break
            }
        }
        if case .lobbyID(let keys, let signature) = early { takeLobbyID(keys, signature, from: key) }
        await lobby.connect(link) { message in
            try await upstream.sendControl(P2PControlMessage.lobby(message).encoded())
        }
        do {
            let keys = identity.lobbyKeys
            let signature = try keys.sign(Self.lobbyOwnership(by: identity.peerID, for: key))
            try await upstream.sendControl(P2PControlMessage.lobbyID(keys: keys.publicKeys, signature: signature).encoded())
        } catch {
            logger.info("Could not tell a peer the Lobby ID: \(error.localizedDescription)")
        }
        // The session ended in the meantime, maybe before the Lobby had the link.
        if activeSessions[key]?.lobbyLink != link { await lobby.disconnect(link) }
    }

    /// What a node signs with its Lobby keys to tell a trusted peer that they are its own. The label can't
    /// be the start of a record, whose first byte is its kind.
    private static func lobbyOwnership(by peerID: String, for recipient: String) -> Data {
        Data("aftertalk.lobby-owner.v1:\(peerID):\(recipient)".utf8)
    }

    /// Remembers which Lobby ID a trusted peer has, so that the user sees who it is there.
    private func takeLobbyID(_ keys: Data, _ signature: Data, from peerID: String) {
        let own = identity.lobbyKeys
        guard let author = own.author(of: keys), own.isValid(
            signature, for: Self.lobbyOwnership(by: peerID, for: identity.peerID), publicKeys: keys
        ) else { return }
        if trustStore.setLobbyID(author, of: peerID) { notifCont.yield(.snapshotChanged) }
    }
}

#endif
