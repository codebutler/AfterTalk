// LobbyMail.swift
// AfterTalkChat

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
import Logging

private let logger = Logger(label: "com.codebutler.aftertalk.lobby")

/// Someone to write to: a computer in the Lobby, and who there.
public struct LobbyAddress: Sendable, Hashable, Codable {
    /// The Lobby ID.
    public let node: Data
    /// The person at a computer behind the node. `nil` for the one who uses AfterTalk there, whose name can
    /// change.
    public let guest: LobbyPerson?

    public init(node: Data, guest: LobbyPerson? = nil) {
        (self.node, self.guest) = (node, guest)
    }

    public init(node: Data, person: LobbyPerson) {
        self.init(node: node, guest: person.computer == nil ? nil : person)
    }
}

/// A message between two people in the Lobby.
public struct LobbyMessageToOne: Sendable, Hashable, Codable, Identifiable {
    public let id: LobbyStamp
    /// The other one.
    public let correspondent: LobbyAddress
    /// The names of the other one and their computer, as of this message.
    public let name: String
    public let node: String
    /// Who it is from or to at a computer behind this one. `nil` for the one who uses AfterTalk here.
    public let guest: LobbyPerson?
    /// Whether it was written here.
    public let isOwn: Bool
    public let text: String
    public let isAction: Bool
    private let look: ChatStyles?
    /// Whether an emoji was chosen or taken back, if that is what this is. The text is the emoji.
    private let reaction: Bool?
    /// What a reply answers, or a reaction is about.
    public let about: LobbyQuote?
    /// What was offered, if this is a file. The text is its name.
    public let file: LobbyFile?
    public internal(set) var transfer: LobbyTransfer?

    public var kind: ChatPostKind { reaction.map { $0 ? .react : .unreact } ?? (isAction ? .do : .say) }
    public var styles: ChatStyles { look ?? .plain }
    public var date: Date { Date(timeIntervalSince1970: Double(id.time) / 1_000) }

    public init(
        id: LobbyStamp, correspondent: LobbyAddress, name: String, node: String, guest: LobbyPerson?, isOwn: Bool,
        text: String, styles: ChatStyles = .plain, kind: ChatPostKind = .say, about: LobbyQuote? = nil,
        file: LobbyFile? = nil, transfer: LobbyTransfer? = nil
    ) {
        (self.file, self.transfer) = (file, transfer)
        (self.id, self.correspondent, self.name, self.node) = (id, correspondent, name, node)
        (self.guest, self.isOwn, self.text, look, self.isAction) = (guest, isOwn, text, styles.ifAny, kind == .do)
        (reaction, self.about) = (kind.isReaction ? kind == .react : nil, about)
    }
}

/// What is sealed for the recipient, as JSON.
private struct LobbyMailContent: Codable {
    /// As in a line.
    let kind: String
    let node: String
    let from: LobbyPerson
    let to: LobbyPerson
    let text: String
    /// Left out if all is plain.
    let styles: ChatStyles?
    let about: LobbyQuote?
    let file: LobbyFile?
}

/// The messages between two people in the Lobby, and whom the user has blocked
/// (docs/P2P_PROTOCOL.md section 11.8).
///
/// The Lobby carries them as sealed lines. What the user wrote can't be opened again, so this keeps it, in a
/// file of its own together with what came.
public actor LobbyMail {
    /// What changed.
    public enum Update: Sendable {
        case message(LobbyMessageToOne)
        /// A file got further. See ``LobbyMessageToOne/transfer`` and ``LobbyMail/progress``.
        case file(LobbyStamp)
        /// Someone began or stopped writing to the user. See ``LobbyMail/typing``.
        case typing
        /// Someone was blocked or unblocked.
        case blocked
    }

    /// A computer whose people the user doesn't want to hear.
    public struct Block: Sendable, Equatable, Codable {
        public let node: Data
        public let name: String
        var isActive: Bool
        /// The last change counts, whichever program made it.
        var date: Date

        public init(node: Data, name: String, isActive: Bool, date: Date) {
            (self.node, self.name, self.isActive, self.date) = (node, name, isActive, date)
        }
    }

    /// What the file holds.
    struct Saved: Codable, Equatable {
        var messages: [LobbyMessageToOne] = []
        var blocks: [Block] = []
        /// What blocked ones sent to the user alone. The Lobby still has it after the block has ended.
        var hidden: Set<LobbyStamp> = []
        /// The public keys of trusted peers, of the nodes that the user wrote to, and of the last ones that wrote.
        var keys: [Data: Data] = [:]

        /// Adds what another program saved.
        func merging(_ other: Saved, peers: Set<Data> = []) -> Saved {
            var all = self
            let known = Set(messages.map(\.id))
            all.messages += other.messages.filter { !known.contains($0.id) }
            let transfers = Dictionary(other.messages.compactMap { message in message.transfer.map { (message.id, $0) } }) { $1 }
            for index in all.messages.indices {
                guard let transfer = transfers[all.messages[index].id],
                      transfer.date > all.messages[index].transfer?.date ?? .distantPast else { continue }
                all.messages[index].transfer = transfer
            }
            for block in other.blocks { all.set(block) }
            all.hidden.formUnion(other.hidden)
            all.keys.merge(other.keys) { own, _ in own }
            all.trim(now: Date(), peers: peers)
            return all
        }

        mutating func set(_ block: Block) {
            if let index = blocks.firstIndex(where: { $0.node == block.node }) {
                if block.date > blocks[index].date { blocks[index] = block }
            } else {
                blocks.append(block)
            }
        }

        /// Messages stay as long as the lines of the Lobby.
        ///
        /// - Parameter peers: The Lobby IDs of trusted peers.
        mutating func trim(now: Date, peers: Set<Data>) {
            messages.removeAll { now.timeIntervalSince($0.date) > LobbyMail.retention }
            messages.sort { $0.id < $1.id }
            // Strangers to whom the user never wrote have room of their own, so that they can't push out a
            // conversation. In each part the one with most messages makes room first.
            var needed = Set(messages.filter(\.isOwn).map(\.correspondent.node)).union(peers)
            let nodes = Dictionary(messages.map { ($0.id, $0.correspondent.node) }) { first, _ in first }
            let ids = messages.map(\.id), isWanted = { (id: LobbyStamp) in nodes[id].map(needed.contains) ?? false }
            let excess = Set(
                LobbyShares.excess(ids.filter(isWanted), limit: 2_000) { nodes[$0] }
                    + LobbyShares.excess(ids.filter { !isWanted($0) }, limit: LobbyMail.maxFromStrangers) { nodes[$0] }
            )
            // What the user wrote last to each one stays: it tells that they are no strangers.
            let latest = Dictionary(messages.filter(\.isOwn).map { ($0.correspondent.node, $0.id) }) { $1 }
            messages.removeAll { excess.contains($0.id) && latest[$0.correspondent.node] != $0.id }
            // A key has a few kilobytes, and strangers can write from any number of nodes.
            var strangers = 0
            for message in messages.reversed() where strangers < 100 && needed.insert(message.correspondent.node).inserted {
                strangers += 1
            }
            keys = keys.filter { needed.contains($0.key) }
            hidden = hidden.filter { now.timeIntervalSince1970 - Double($0.time) / 1_000 <= LobbyMail.retention }
            // More than the Lobby keeps, so what is left out here is gone there too.
            if hidden.count > 5_000 { hidden = Set(hidden.sorted().suffix(4_000)) }
        }
    }

    private let lobby: LobbyService
    private let storage: LobbyStorage?
    private var saved = Saved()
    private var peers: Set<Data>
    private var hasChanges = false
    private var savingSoon: Task<Void, Never>?
    private var loading: Task<Void, Never>?
    private var listeners: [UUID: AsyncStream<Update>.Continuation] = [:]
    /// By node, until when.
    private var typingTimers: [Data: Task<Void, Never>] = [:]
    /// How many bytes of a file are there, for those that are on their way now.
    public private(set) var progress: [LobbyStamp: Int64] = [:]

    /// - Parameter peers: The Lobby IDs of trusted peers, as in ``setPeers(_:)``.
    public init(_ lobby: LobbyService, storage: LobbyStorage? = nil, peers: Set<Data> = []) {
        (self.lobby, self.storage, self.peers) = (lobby, storage, peers)
    }

    /// Reads the file, once. Before the Lobby is turned on, so that nothing of a blocked one gets through.
    public func load() async {
        let task = loading ?? Task {
            guard let storage else { return }
            let data = try? await LobbyFiles.run { storage.load() }
            if let old = data.flatMap({ $0 }).flatMap({ try? JSONDecoder().decode(Saved.self, from: $0) }) {
                saved = saved.merging(old, peers: peers)
            }
            await lobby.setBlocked(blockedNodes)
            await lobby.remember(saved.keys)
        }
        loading = task
        await task.value
    }

    /// Saves what arrives, a little later together with what else comes. All of the file is written each time.
    /// The Lobby still has it after a crash.
    private func saveSoon() {
        hasChanges = true
        guard storage != nil, savingSoon == nil else { return }
        savingSoon = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            await self?.saveNow()
        }
    }

    private func saveNow() async {
        savingSoon = nil
        if hasChanges { await save() }
    }

    /// Saves what has not been saved yet. To be called before the program ends.
    public func flush() async {
        savingSoon?.cancel()
        savingSoon = nil
        if hasChanges { await save() }
    }

    private func save() async {
        guard let storage else { return }
        hasChanges = false
        let (saved, peers) = (saved, peers)
        do {
            try await LobbyFiles.run {
                try storage.replace { old in
                    let other = old.flatMap { try? JSONDecoder().decode(Saved.self, from: $0) }
                    return try JSONEncoder().encode(other.map { saved.merging($0, peers: peers) } ?? saved)
                }
            }
        } catch {
            hasChanges = true
            logger.warning("Could not save the messages of the Lobby: \(error)")
        }
    }

    // MARK: - Messages

    /// How long messages are kept.
    public static let retention: TimeInterval = 7 * 86_400
    /// How many messages are kept from people who are neither trusted peers nor got a message from the user.
    static let maxFromStrangers = 200

    /// Whose messages are kept like those of people to whom the user wrote: the Lobby IDs of trusted peers.
    public func setPeers(_ peers: Set<Data>) { self.peers = peers }

    /// Keeps the public keys of a trusted peer, so that the user can write to it although nobody there has ever
    /// been in the Lobby.
    public func addPeer(_ node: Data, publicKeys: Data) async {
        peers.insert(node)
        guard saved.keys[node] != publicKeys else { return }
        saved.keys[node] = publicKeys
        await lobby.remember(saved.keys)
        saveSoon()
    }

    /// By time.
    public var messages: [LobbyMessageToOne] {
        let now = Date()
        return saved.messages.filter { now.timeIntervalSince($0.date) <= Self.retention }
    }

    /// Who uses AfterTalk at the nodes with which the user has a conversation, as of its last message.
    public var correspondents: [LobbyNode] {
        let latest = Dictionary(messages.filter { $0.guest == nil && $0.correspondent.guest == nil }.map { ($0.correspondent.node, $0) }) { $1 }
        return latest.values.map {
            LobbyNode(id: $0.correspondent.node, name: $0.node, isSelf: false, people: [LobbyPerson(name: $0.name)])
        }.sorted { $0.id.lexicographicallyPrecedes($1.id) }
    }

    /// Writes to one person, whether they are in the Lobby now or come back within a week.
    ///
    /// - Parameters:
    ///   - node: The Lobby ID of the recipient's node.
    ///   - sender: Who writes, at this computer or behind it.
    @discardableResult
    public func send(
        _ written: String, styles: ChatStyles = .plain, to recipient: LobbyPerson, at node: Data, named nodeName: String,
        as sender: LobbyPerson, kind: ChatPostKind = .say, about: LobbyQuote? = nil,
        file: LobbyFile? = nil, path: String? = nil
    ) async throws -> LobbyMessageToOne {
        guard let text = LobbyText.visible(written) else { throw LobbyService.Problem.noText }
        guard LobbyText.fits(text, limit: GlobalTalkChat.maxTextLength) else { throw LobbyService.Problem.tooLong }
        guard let sender = LobbyText.clean(sender) else { throw LobbyService.Problem.noName }
        // Strangers can't send files, and a Mac behind a computer has no direct link.
        guard file == nil || peers.contains(node) && recipient.computer == nil && sender.computer == nil else {
            throw LobbyService.Problem.notTrusted
        }
        let styles = styles.moved(from: written, to: text)
        let content = LobbyMailContent(
            kind: kind.rawValue, node: await lobby.nodeName, from: sender, to: recipient, text: text,
            styles: styles.ifAny, about: about?.cleaned, file: file
        )
        let stamp = try await lobby.post(.message, JSONEncoder().encode(content), toNode: node)
        let message = LobbyMessageToOne(
            id: stamp, correspondent: LobbyAddress(node: node, person: recipient), name: recipient.name,
            node: nodeName, guest: sender.computer == nil ? nil : sender, isOwn: true, text: text,
            styles: styles, kind: kind, about: about?.cleaned,
            file: file, transfer: file.map { _ in LobbyTransfer(.offered, path: path) }
        )
        await add(message)
        // Nobody else has what the user wrote, and it can't be read from the Lobby again.
        await save()
        return message
    }

    /// Takes a message that arrived.
    public func receive(_ sealed: LobbySealed) async {
        guard sealed.kind == .message, admits(sealed),
              !saved.messages.contains(where: { $0.id == sealed.id }),
              let content = try? JSONDecoder().decode(LobbyMailContent.self, from: sealed.payload),
              let kind = ChatPostKind(rawValue: content.kind),
              let from = LobbyText.clean(content.from), let to = LobbyText.clean(content.to),
              let node = LobbyText.clean(content.node),
              let text = LobbyText.clean(content.text, limit: GlobalTalkChat.maxTextLength) else { return }
        var about = content.about?.cleaned
        // The sender could quote something else than what was written.
        if let quote = about, let original = saved.messages.first(where: {
            $0.id == quote.to && $0.correspondent.node == sealed.author
        }) {
            let text = ChatQuote(line: 0, nickname: "", text: original.text).text
            about = LobbyQuote(to: quote.to, name: original.isOwn ? to.name : original.name, text: text)
        }
        if kind.isReaction, about == nil || ChatReaction.emoji(text) == nil { return }
        let file = content.file?.cleaned
        if content.file != nil {
            guard file != nil, peers.contains(sealed.author), from.computer == nil, to.computer == nil else { return }
        }
        await add(LobbyMessageToOne(
            id: sealed.id, correspondent: LobbyAddress(node: sealed.author, person: from), name: from.name, node: node,
            guest: to.computer == nil ? nil : to, isOwn: false, text: file?.name ?? text,
            styles: content.styles?.moved(from: content.text, to: text) ?? .plain, kind: kind, about: about,
            file: file, transfer: file.map { _ in LobbyTransfer(.offered) }
        ))
    }

    private func add(_ message: LobbyMessageToOne) async {
        // Can be there already, when another call took the same one meanwhile.
        if !message.isOwn { await setTyping(false, from: message.correspondent.node) }
        let node = message.correspondent.node, keys = await lobby.publicKeys(of: node)
        // No `await` from here until it is in the list.
        guard !saved.messages.contains(where: { $0.id == message.id }) else { return }
        if let keys { saved.keys[node] = keys }
        saved.messages.append(message)
        saved.trim(now: Date(), peers: peers)
        // Others wrote less or later.
        guard saved.messages.contains(where: { $0.id == message.id }) else { return }
        tell(.message(message))
        await lobby.remember(saved.keys)
        saveSoon()
    }

    // MARK: - Files

    public func message(_ id: LobbyStamp) -> LobbyMessageToOne? { saved.messages.first { $0.id == id } }

    /// Notes what happened to a file, and saves it.
    public func setTransfer(_ transfer: LobbyTransfer, of id: LobbyStamp) async {
        guard let index = saved.messages.firstIndex(where: { $0.id == id }), saved.messages[index].file != nil else { return }
        saved.messages[index].transfer = transfer
        if transfer.step != .accepted { progress[id] = nil }
        tell(.file(id))
        await save()
    }

    /// - Parameter bytes: `nil` while nothing comes or goes.
    public func setProgress(_ bytes: Int64?, of id: LobbyStamp) {
        guard progress[id] != bytes else { return }
        progress[id] = bytes
        tell(.file(id))
    }

    // MARK: - Writing now

    /// The nodes whose users are writing a message to the one here. Only linked peers tell each other, and it is
    /// never kept.
    public var typing: Set<Data> { Set(typingTimers.keys) }

    /// Notes what a peer said about its user. It counts for a few seconds, unless the peer says it again.
    public func setTyping(_ isTyping: Bool, from node: Data) async {
        guard isTyping else {
            if let timer = typingTimers.removeValue(forKey: node) {
                timer.cancel()
                tell(.typing)
            }
            return
        }
        guard await lobby.isOn, !isBlocked(node) else { return }
        let old = typingTimers.updateValue(Task { [weak self] in
            do { try await Task.sleep(for: ChatServer.typingTime) } catch { return }
            guard !Task.isCancelled else { return }
            await self?.setTyping(false, from: node)
        }, forKey: node)
        old?.cancel()
        if old == nil { tell(.typing) }
    }

    // MARK: - Blocking

    /// The computers that are blocked, by name.
    public var blocks: [Block] { saved.blocks.filter(\.isActive).sorted { $0.name < $1.name } }

    private var blockedNodes: Set<Data> { Set(saved.blocks.filter(\.isActive).map(\.node)) }

    public func isBlocked(_ node: Data) -> Bool { blockedNodes.contains(node) }

    /// Whether the user may see something that was sent to this computer alone. What comes from a blocked
    /// one stays hidden, also after the block has ended.
    public func admits(_ sealed: LobbySealed) -> Bool {
        if saved.hidden.contains(sealed.id) { return false }
        guard isBlocked(sealed.author) else { return true }
        saved.hidden.insert(sealed.id)
        saved.trim(now: Date(), peers: peers)
        saveSoon()
        return false
    }

    /// Hides what the people at a computer say, in the room and to one person, and drops their link
    /// requests. They are not told.
    public func setBlocked(_ isBlocked: Bool, _ node: Data, name: String) async {
        if !isBlocked, self.isBlocked(node) {
            // Some of it may still be on its way here.
            saved.hidden.formUnion(await lobby.sealed.filter { $0.author == node }.map(\.id))
        }
        if isBlocked { await setTyping(false, from: node) }
        // After the last change, also if the clock was ahead then.
        let last = saved.blocks.first { $0.node == node }?.date.addingTimeInterval(0.001) ?? .distantPast
        saved.set(Block(node: node, name: name, isActive: isBlocked, date: max(Date(), last)))
        await lobby.setBlocked(blockedNodes)
        tell(.blocked)
        await save()
    }

    // MARK: - Updates

    /// What happens from now on.
    public func updates() -> AsyncStream<Update> {
        let id = UUID()
        let (stream, continuation) = AsyncStream.makeStream(of: Update.self, bufferingPolicy: .bufferingNewest(2_000))
        listeners[id] = continuation
        continuation.onTermination = { [weak self] _ in Task { await self?.removeListener(id) } }
        return stream
    }

    private func removeListener(_ id: UUID) { listeners[id] = nil }

    private func tell(_ update: Update) {
        for listener in listeners.values { listener.yield(update) }
    }
}
