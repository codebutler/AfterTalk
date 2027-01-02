// P2PManager+Lobby.swift
// AppleTalkP2P
//
// The chat Lobby on the links to trusted peers (`docs/P2P_PROTOCOL.md` section 11).

public import AfterTalkChat
public import AppleTalkCore
#if !os(WASI)
import Crypto
#endif
public import Foundation
#if !os(WASI)
import HybridCrypto
#endif
import Logging
import Utilities

private let logger = Logger(label: "com.codebutler.aftertalk.lobby")

#if !os(WASI)
/// Why it is not clear who in the Lobby is meant.
public enum LobbyAddressError: LocalizedError, Equatable {
    case notFound(String)
    /// Several have the name. Their Lobby IDs tell them apart, with a note on trusted peers.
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
#endif

extension P2PManager {
    static func makeLobby(identity: NodeIdentity, trustStore: TrustStore, nodeName: String) -> LobbyService {
        LobbyService(
            keys: identity.lobbyKeys, nodeName: nodeName, storage: lobbyStorage(trustStore, file: "lobby.json"),
            isFriend: { id in trustStore.trustedPeers.contains { $0.lobbyID == id } }
        )
    }

    /// A file next to the list of peers. A node that keeps that in memory keeps this in memory too.
    static func lobbyStorage(_ trustStore: TrustStore, file name: String) -> LobbyStorage? {
        let file = trustStore.storageURL?.deletingLastPathComponent().appendingPathComponent(name)
        return file.map { file in
            LobbyStorage(
                load: { try? Data(contentsOf: file) },
                // Only for the owner: the messages are as private as the links.
                replace: { contents in
                    #if os(WASI)
                    // The browser's virtual filesystem is single-threaded.
                    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try PrivateFile.write(contents(try? Data(contentsOf: file)), to: file)
                    #else
                    try InterProcessFileLock.withExclusiveLock(for: file) {
                        try PrivateFile.write(contents(try? Data(contentsOf: file)), to: file)
                    }
                    #endif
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
        #if os(WASI)
        guard !identity.lobbyKeys.author.isEmpty else { return }
        #endif
        guard config.lobbyEnabled else { return await lobby.stop() }
        await lobbyMail.setPeers(lobbyPeers)
        await lobbyMail.load()
        // It can have been turned off while the file was read.
        guard isRunning, config.lobbyEnabled else { return }
        await lobby.start()
        await takeWaitingFromLobby()
    }

    // MARK: - Link requests
    #if !os(WASI)

    /// Names the purpose of the signature of a link request.
    private static let linkContext = "aftertalk.lobby-link.v1"
    /// One computer can't fill the list of requests with ever new peer IDs.
    private static let lobbyRequestInterval: Duration = .seconds(600)
    /// How long an approval counts. The request can arrive a week late, and wait for its user.
    private static let lobbyAnswerTime: TimeInterval = 90 * 24 * 3600

    /// Asks a computer in the Lobby to become a trusted peer (`docs/P2P_PROTOCOL.md` §11.7). Only that
    /// computer learns who we are. It shows up among the trusted peers once its user approved.
    public func requestLink(toLobbyNode id: Data) async throws {
        guard isRunning else { throw LobbyService.Problem.isOff }
        guard await lobby.canReach(id) else { throw LobbyService.Problem.hasLeft }
        // Asked again with the same token, so that it doesn't matter which request is approved.
        let token = lobbyRequests[id].flatMap { trustStore.hasInvite($0) ? $0 : nil } ?? trustStore.createOneTimeInvite(expiresIn: Self.lobbyAnswerTime, isOfLobby: true).token
        lobbyRequests[id] = token
        let message = InboxMessage(
            kind: TrustInboxKind.trustRequest.rawValue, displayName: config.displayName, zoneName: config.zoneName,
            note: "Asked in the Lobby.", inviteToken: token
        )
        let (frame, _) = try SignedMessage.sign(
            JSONEncoder().encode(message), label: Self.linkContext, sender: identity.keys, recipientID: id, includesKeys: true
        )
        try await lobby.post(.linkRequest, frame, toNode: id)
        notifCont.yield(.snapshotChanged)
    }

    /// Asks the one computer in the Lobby that has this name or Lobby ID (in hexadecimal).
    /// - Returns: Its name.
    public func requestLink(toLobbyNodeNamed name: String) async throws -> String {
        let node = try await lobbyNode(named: name)
        try await requestLink(toLobbyNode: node.id)
        return node.name
    }

    /// Someone in the Lobby, who wrote there, with whom the user has a conversation, or a trusted peer: what is
    /// sent waits for who is away.
    ///
    /// Names are not unique, and anyone can take one. So someone who is away still counts, above all a trusted
    /// peer: what is meant for them must not go to a stranger who took their name.
    private func lobbyNode(named name: String) async throws -> LobbyNode {
        let peers = trustStore.trustedPeers.compactMap { peer in
            peer.lobbyID.map { LobbyNode(id: $0, name: peer.displayName, isSelf: false, people: []) }
        }
        let own = identity.lobbyKeys.author
        let present = await lobby.nodes
        // For each one the best source comes first. Who is here has no older names, except the one that the list
        // of peers shows.
        let here = Set(present.map(\.id))
        let away = (await lobby.writers.map {
            LobbyNode(id: $0.id, name: $0.name, isSelf: false, people: [$0.user ?? $0.person])
        } + lobbyMail.correspondents).filter { !here.contains($0.id) }
        let all = (present + away + peers).filter { $0.id != own }
        guard let node = try Self.only(name, in: all, id: \.id, name: \.name, peers: lobbyPeers) else {
            throw LobbyAddressError.notFound(name)
        }
        return all.first { $0.id == node.id } ?? node
    }

    #endif
    /// The Lobby IDs of the trusted peers. Only peers tell each other.
    private var lobbyPeers: Set<Data> { Self.lobbyPeers(trustStore) }

    static func lobbyPeers(_ trustStore: TrustStore) -> Set<Data> { Set(trustStore.trustedPeers.compactMap(\.lobbyID)) }

    /// Whether a trusted peer has this Lobby ID.
    public func isLobbyPeer(_ node: Data) -> Bool { trustStore.trustedPeers.contains { $0.lobbyID == node } }

    #if !os(WASI)
    /// The one computer with this Lobby ID (in hexadecimal, also in groups as the app shows it) or name.
    private static func only<Computer>(
        _ name: String, in computers: [Computer], id: (Computer) -> Data, name nameOf: (Computer) -> String,
        peers: Set<Data> = []
    ) throws -> Computer? {
        let digits = name.lowercased().filter { !$0.isWhitespace }
        if let found = computers.first(where: { id($0).p2pHexString == digits }) { return found }
        let matches = computers.filter { nameOf($0).caseInsensitiveCompare(name) == .orderedSame }
        var ids: [Data] = []
        for match in matches where !ids.contains(id(match)) { ids.append(id(match)) }
        guard ids.count <= 1 else {
            throw LobbyAddressError.ambiguous(name, ids.map { $0.p2pHexString + (peers.contains($0) ? " (your peer)" : "") })
        }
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
        _ text: String, styles: ChatStyles = .plain, toNodeNamed name: String
    ) async throws -> LobbyMessageToOne {
        let (node, person, sender) = try await correspondent(named: name)
        let parsed = ChatText.parse(text, styles)
        return try await lobbyMail.send(
            parsed.text, styles: parsed.styles, to: person, at: node.id, named: node.name, as: sender,
            kind: parsed.isAction ? .do : .say
        )
    }

    /// Offers a file to the person who uses AfterTalk at a trusted peer. See ``PeerFiles``.
    @discardableResult
    public func sendLobbyFile(_ file: URL, toNodeNamed name: String) async throws -> LobbyMessageToOne {
        let (node, person, sender) = try await correspondent(named: name)
        return try await sendLobbyFile(file, to: person, at: node.id, named: node.name, as: sender)
    }

    /// Offers a file to someone whom the user has a conversation with.
    @discardableResult
    public func sendLobbyFile(
        _ file: URL, to person: LobbyPerson, at node: Data, named nodeName: String, as sender: LobbyPerson
    ) async throws -> LobbyMessageToOne {
        // Before a large file is read.
        guard isLobbyPeer(node) else { throw LobbyService.Problem.notTrusted }
        await lobbyMail.setPeers(lobbyPeers)
        return try await files.offer(file, to: person, at: node, named: nodeName, as: sender)
    }

    /// Saves the file that has waited longest of those that a computer offered, or the one with this name.
    /// - Returns: Its message.
    public func saveLobbyFile(
        named file: String? = nil, fromNodeNamed name: String, in folder: URL = PeerFiles.downloads
    ) async throws -> LobbyMessageToOne {
        let offers = try await lobbyFiles(named: file, ofNodeNamed: name).filter { !$0.isOwn }
        guard let offer = offers.first(where: { $0.transfer?.step == .offered })
            // One that went wrong can be tried again.
            ?? offers.last(where: { $0.transfer?.step == .ended && $0.transfer?.reason != .withdrawn }) else { throw PeerFileError.noSuchFile }
        try await files.accept(offer.id, into: folder)
        return offer
    }

    /// Declines a file, stops it on its way, or takes back what was offered here: of those between the user and a
    /// computer, or those with this name, the one that waits for the user's answer, else the oldest.
    /// - Returns: Its message.
    public func stopLobbyFile(named file: String? = nil, ofNodeNamed name: String) async throws -> LobbyMessageToOne {
        let files = try await lobbyFiles(named: file, ofNodeNamed: name)
        guard let offer = files.first(where: { !$0.isOwn && $0.transfer?.step == .offered })
            ?? files.first(where: { $0.transfer?.step == .offered || $0.transfer?.step == .accepted }) else { throw PeerFileError.noSuchFile }
        await self.files.stop(offer.id)
        return offer
    }

    private func lobbyFiles(named file: String?, ofNodeNamed name: String) async throws -> [LobbyMessageToOne] {
        let node = try await lobbyNode(named: name).id
        return await lobbyMail.messages.filter {
            $0.file != nil && $0.correspondent.node == node && (file == nil || $0.text == file)
        }
    }

    /// The person who uses AfterTalk at a computer, and the one here.
    private func correspondent(named name: String) async throws -> (node: LobbyNode, person: LobbyPerson, sender: LobbyPerson) {
        let node = try await lobbyNode(named: name)
        // Only Macs may be there now, and the one who uses AfterTalk come back.
        var known = await lobbyMail.correspondents.first { $0.id == node.id }?.people ?? []
        if let writer = await lobby.writers.first(where: { $0.id == node.id })?.user { known.append(writer) }
        // A peer that is away may never have been in the Lobby. Its user has the name of the computer.
        if node.people.isEmpty { known.append(LobbyPerson(name: ChatServerConfiguration.nickname(forComputer: node.name))) }
        guard let person = (node.people + known).first(where: { $0.computer == nil }) else {
            throw LobbyAddressError.nobody(node.name)
        }
        return (node, person, LobbyPerson(name: ChatServerConfiguration.nickname(forComputer: await lobby.nodeName)))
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

    /// The Lobby ID of the computer that has this name or Lobby ID, or whose messages came under this name.
    ///
    /// One ID only: two computers that used the same name are not one conversation.
    public func lobbyID(ofMessagesFrom name: String) async throws -> Data? {
        do {
            return try await lobbyNode(named: name).id
        } catch LobbyAddressError.notFound {
            let messages = await lobbyMail.messages
            return try Self.only(
                name, in: messages, id: \.correspondent.node, name: \.node, peers: lobbyPeers
            )?.correspondent.node
        }
    }

    #endif

    /// Tells a linked peer that the user is writing a message to its user, or not any more. Nobody else hears of
    /// it: the message itself can go through other computers, this does not.
    public func sendLobbyTyping(_ isTyping: Bool, toNode node: Data) async {
        guard await lobby.isOn, let peer = trustStore.trustedPeers.first(where: { $0.lobbyID == node }),
              let session = activeSessions[peer.peerID], session.lobbyLink != nil else { return }
        try? await session.linkFanout.upstream.sendControl(P2PControlMessage.lobbyTyping(isTyping).encoded())
    }

    private func takeTyping(_ isTyping: Bool, from peerID: String) async {
        guard let node = trustStore.trustedPeers.first(where: { $0.peerID == peerID })?.lobbyID else { return }
        await lobbyMail.setTyping(isTyping, from: node)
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
            if !config.lobbyMessagesFromAnyone, !isLobbyPeer(sealed.author) {
                // Who gets a message from here may answer it.
                guard await lobbyMail.messages.contains(where: { $0.isOwn && $0.correspondent.node == sealed.author })
                else { return }
            }
            await lobbyMail.setPeers(lobbyPeers)
            await lobbyMail.receive(sealed)
        case .linkRequest:
            #if os(WASI)
            return
            #else
            let now = ContinuousClock.now
            if let last = lobbyRequestTimes[sealed.author], now - last < Self.lobbyRequestInterval { return }
            lobbyRequestTimes[sealed.author] = now
            if lobbyRequestTimes.count > 1_000 {
                lobbyRequestTimes = lobbyRequestTimes.filter { now - $0.value < Self.lobbyRequestInterval }
            }
            await takeLinkRequest(sealed.payload)
            #endif
        }
    }

    #if !os(WASI)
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

    #endif
    /// Connects the Lobby to the link of a trusted peer, which carries data now. Public Guests are
    /// strangers and take no part.
    func joinLobby(peerID key: String) async {
        guard let session = activeSessions[key], !session.isPublicGuest, session.lobbyLink == nil else { return }
        let upstream = session.linkFanout.upstream
        let (lobby, link) = (lobby, UUID())
        #if !os(WASI)
        let files = self.files
        #endif
        // Before the first `await`, so that whoever ends the session finds the link.
        activeSessions[key]?.lobbyLink = link
        let early = session.linkFanout.setLobbyHandler { [weak self] message in
            switch message {
            case .lobby(let message): await lobby.receive(message, from: link)
            case .lobbyID(let keys, let signature): await self?.takeLobbyID(keys, signature, from: key)
            case .lobbyTyping(let isTyping): await self?.takeTyping(isTyping, from: key)
            #if !os(WASI)
            case .file(let message): await files.receive(message, from: link)
            #endif
            default: break
            }
        }
        if case .lobbyID(let keys, let signature) = early { await takeLobbyID(keys, signature, from: key) }
        await lobby.connect(link, to: key) { message in
            try await upstream.sendControl(P2PControlMessage.lobby(message).encoded())
        }
        do {
            let keys = identity.lobbyKeys
            let signature = try keys.sign(Self.lobbyOwnership(by: identity.peerID, for: key))
            try await upstream.sendControl(P2PControlMessage.lobbyID(keys: keys.publicKeys, signature: signature).encoded())
            #if !os(WASI)
            if activeSessions[key]?.lobbyLink == link {
                activeSessions[key]?.hasSentLobbyID = true
                await files.resume(link)
            }
            #endif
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
    private func takeLobbyID(_ keys: Data, _ signature: Data, from peerID: String) async {
        let own = identity.lobbyKeys
        guard let author = own.author(of: keys), own.isValid(
            signature, for: Self.lobbyOwnership(by: peerID, for: identity.peerID), publicKeys: keys
        ) else { return }
        if trustStore.setLobbyID(author, of: peerID) { notifCont.yield(.snapshotChanged) }
        guard isLobbyPeer(author) else { return }
        await lobbyMail.addPeer(author, publicKeys: keys)
    #if !os(WASI)
        guard let session = activeSessions[peerID], let link = session.lobbyLink else { return }
        let upstream = session.linkFanout.upstream
        await files.connect(link, to: author) { message in
            try await upstream.sendControl(P2PControlMessage.file(message).encoded())
        }
        // Before that, the peer would drop what it is asked for.
        if activeSessions[peerID]?.hasSentLobbyID == true { await files.resume(link) }
        if activeSessions[peerID]?.lobbyLink != link { await files.disconnect(link) }
    #endif
    }
}
