// LobbyService.swift
// AfterTalkChat

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
import Logging

private let logger = Logger(label: "com.codebutler.aftertalk.lobby")

/// A node's part in the Lobby: runs a ``LobbyMesh`` on the links to peers, keeps its history, and tells
/// who is there and what they say (docs/P2P_PROTOCOL.md section 11).
///
/// It passes on what others say also when nobody at this node is in the Lobby. It doesn't know how the
/// links work: whoever has one calls ``connect(_:to:send:)``, ``receive(_:from:)`` and ``disconnect(_:)``.
public actor LobbyService {
    /// What changed.
    public enum Update: Sendable, Equatable {
        /// Someone said something. Lines come in an order in which an answer is never before its question.
        case line(LobbyLine)
        /// Someone came or went.
        case people
        /// Something arrived that only this node can read.
        case sealed(LobbySealed)
    }

    /// Why something can't be done in the Lobby.
    public enum Problem: Error, Sendable, Equatable {
        case isOff, noText, tooLong, noName, hasLeft, notTrusted, noPicture
    }

    public typealias Storage = LobbyStorage

    private typealias Mesh = LobbyMesh<UUID>

    private let keys: any LobbyKeys
    private let storage: Storage?
    private let limits: LobbyMesh<UUID>.Limits
    /// `nil` while the Lobby is turned off.
    private var mesh: LobbyMesh<UUID>?
    /// Lobby IDs of computers whose people are not shown here. Their lines are still passed on.
    private var blocked: Set<Data> = []
    /// Keys that ``LobbyMail`` keeps. The mesh only keeps those of authors whose lines it has.
    private var rememberedKeys: [Data: Data] = [:]
    /// What ``start()`` and ``stop()`` last asked for.
    private var isWanted = false
    /// The name under which the others see this node.
    public private(set) var nodeName: String
    private var people: [LobbyPerson] = []
    private var idle: Set<LobbyPerson> = []
    /// What the presences say, as long as they are there, so that each is read only once. `nil` for one that
    /// can't be read.
    private var readPresences: [LobbyRun: (stamp: LobbyStamp, node: LobbyNode?)] = [:]
    /// The answer of ``nodes``, until something changes.
    private var knownNodes: [LobbyNode]?

    private var lastWriters: [Data: LobbyWriter] = [:]

    private var pictures: LobbyPictures<UUID>
    /// The ``LobbyMesh/historyVersion`` whose lines say which pictures can be had.
    private var picturesVersion = 0
    /// Those who wait for a picture.
    private var pictureReaders: [LobbyPictureName: [CheckedContinuation<ChatPicture?, Never>]] = [:]
    /// Whether pictures from a computer are shown without a question: it is a trusted peer.
    private let isFriend: @Sendable (_ id: Data) -> Bool

    private var links: [UUID: AsyncStream<LobbyMessage>.Continuation] = [:]
    /// Whose links they are, if known.
    private var linkPeers: [UUID: String] = [:]
    /// Links on which something could not be sent, so that the exchange has to start again.
    private var failedLinks: Set<UUID> = []
    private var listeners: [UUID: AsyncStream<Update>.Continuation] = [:]
    private var clock: Task<Void, Never>?
    /// The ``LobbyMesh/historyVersion`` that is in the file.
    private var savedVersion = 0
    private var savedAt = ContinuousClock.now

    /// - Parameters:
    ///   - nodeName: The name under which the others see this node.
    ///   - storage: `nil` to keep nothing, for a node that has no file for its identity either.
    ///   - isFriend: Whether the computer with a Lobby ID is a trusted peer, so that its pictures need no question.
    public init(
        keys: any LobbyKeys, nodeName: String, storage: Storage? = nil, limits: LobbyMesh<UUID>.Limits = .init(),
        isFriend: @escaping @Sendable (_ id: Data) -> Bool = { _ in false }
    ) {
        self.keys = keys
        self.nodeName = nodeName
        self.storage = storage
        self.limits = limits
        self.isFriend = isFriend
        pictures = LobbyPictures { [keys] in keys.hash($0) }
    }

    // MARK: - On and off

    public var isOn: Bool { mesh != nil }

    /// Turns the Lobby on. Nobody is in it before ``setPeople(_:)``.
    public func start() async {
        isWanted = true
        guard mesh == nil else { return }
        let storage = storage
        let saved = try? await LobbyFiles.run {
            storage?.load().flatMap { try? JSONDecoder().decode(Mesh.Saved.self, from: $0) }
        }
        // It may have been turned on twice, or off, meanwhile.
        guard isWanted, mesh == nil else { return }
        var mesh = Mesh(keys: keys, run: .random(in: 1...UInt64.max), saved: saved, limits: limits, now: Date())
        for link in links.keys { mesh.open(link, of: linkPeers[link], now: Date()) }
        savedVersion = mesh.historyVersion
        self.mesh = mesh
        for record in mesh.records { LobbyLine(record, own: keys.author).map(note) }
        announcePeople()
        send()
        clock = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                await self?.tick()
            }
        }
    }

    /// Turns the Lobby off and saves the history. The peers go on without this node.
    public func stop() async {
        isWanted = false
        guard mesh != nil else { return }
        clock?.cancel()
        clock = nil
        // The others see at once that everybody here has left.
        try? mesh?.setPresence(nil, now: Date())
        send()
        for link in links.values { link.yield(.leave) }
        let unsaved = mesh.flatMap { $0.historyVersion == savedVersion ? nil : $0 }
        mesh = nil
        lastWriters = [:]
        pictures = LobbyPictures { [keys] in keys.hash($0) }
        answerPictureReaders()
        tell(.people)
        if let unsaved { _ = await write(unsaved) }
    }

    private func tick() async {
        guard mesh != nil else { return }
        for link in failedLinks where links[link] != nil { mesh?.open(link, now: Date()) }
        failedLinks = []
        if let news = mesh?.tick(now: Date()) { take(news) }
        if let mesh, mesh.historyVersion != picturesVersion {
            picturesVersion = mesh.historyVersion
            pictures.keepNames(in: Set(mesh.records.map(\.stamp)))
        }
        pictures.tick(now: .now)
        send()
        // All of it is written each time, so not for every line. Peers have what a crash loses.
        if ContinuousClock.now - savedAt >= .seconds(60) { await save() }
    }

    func save() async {
        savedAt = .now
        guard let mesh, mesh.historyVersion != savedVersion else { return }
        // Turned off and on again meanwhile, there is another history.
        if await write(mesh), self.mesh?.run == mesh.run { savedVersion = mesh.historyVersion }
    }

    private func write(_ mesh: Mesh) async -> Bool {
        guard let storage else { return true }
        let (saved, floor, limits, keys) = (mesh.saved, mesh.floor(Date()), limits, keys)
        do {
            try await LobbyFiles.run {
                try storage.replace { old in
                    // The desktop app and `aft` can run at once and share the file.
                    let other = old.flatMap { try? JSONDecoder().decode(Mesh.Saved.self, from: $0) }
                    return try JSONEncoder().encode(other.map { saved.merging($0, limits: limits, floor: floor, author: keys.author(of:)) } ?? saved)
                }
            }
            return true
        } catch {
            // The next time is in a minute.
            logger.warning("Could not save the history of the Lobby: \(error)")
            return false
        }
    }

    // MARK: - Links

    /// Adds a link to a peer. To be called once it carries data, and when ``receive(_:from:)`` gets what
    /// comes from it, because the answer can come at once.
    ///
    /// - Parameters:
    ///   - id: The caller's name for the link.
    ///   - peer: Whose link it is, so that the limits for a peer go on when it connects again.
    ///   - send: Sends a message. They are sent one after the other.
    public func connect(_ id: UUID, to peer: String? = nil, send: @escaping @Sendable (LobbyMessage) async throws -> Void) {
        // The mesh limits how much is underway, and with it how much can wait here.
        let (stream, continuation) = AsyncStream.makeStream(of: LobbyMessage.self)
        links[id] = continuation
        linkPeers[id] = peer
        Task { [weak self] in
            var hasFailed = false
            for await message in stream {
                switch message {
                // The exchange starts again.
                case .hello(_, _, answering: nil, _): hasFailed = false
                case .leave: break
                // A line must not arrive before one that was lost. The peer would keep that order.
                default: if hasFailed { continue }
                }
                do {
                    try await send(message)
                } catch {
                    hasFailed = true
                    await self?.sendingFailed(on: id)
                }
            }
        }
        mesh?.open(id, of: peer, now: Date())
        self.send()
    }

    public func disconnect(_ link: UUID) {
        links.removeValue(forKey: link)?.finish()
        linkPeers[link] = nil
        failedLinks.remove(link)
        mesh?.close(link)
        pictures.end(link, now: .now)
        send()
    }

    public func receive(_ message: LobbyMessage, from link: UUID) {
        if case .picture(let message) = message {
            guard mesh != nil else { return }
            pictures.receive(message, from: link, blocked: blocked, now: .now)
            return send()
        }
        guard let news = mesh?.receive(message, from: link, now: Date()) else { return }
        take(news)
        send()
    }

    /// How many peers have the Lobby turned on too.
    public var peerCount: Int { mesh?.openLinks.count ?? 0 }

    /// The state of the Lobby, seen from one node.
    public struct Status: Sendable, Equatable {
        public let isOn: Bool
        public let peerCount: Int
        /// The nodes with people in it, by name.
        public let nodes: [LobbyNode]

        public init(isOn: Bool = false, peerCount: Int = 0, nodes: [LobbyNode] = []) {
            self.isOn = isOn
            self.peerCount = peerCount
            self.nodes = nodes
        }
    }

    public var status: Status { Status(isOn: isOn, peerCount: peerCount, nodes: nodes) }

    private func sendingFailed(on link: UUID) {
        if links[link] != nil { failedLinks.insert(link) }
    }

    /// Hands over what is due to the peers.
    private func send() {
        for (id, link) in links {
            for message in mesh?.messages(for: id, now: Date()) ?? [] { link.yield(message) }
        }
        let open = mesh?.openLinks ?? []
        pictures.setLinks(open, now: .now)
        // After the lines, as a peer only helps with pictures whose lines it has.
        for (link, message) in pictures.takeMessages() { links[link]?.yield(.picture(message)) }
        answerPictureReaders()
    }

    // MARK: - People

    /// The nodes with people in the Lobby, by name.
    public var nodes: [LobbyNode] {
        if let knownNodes { return knownNodes }
        let nodes = readNodes()
        knownNodes = nodes
        return nodes
    }

    private func readNodes() -> [LobbyNode] {
        // After a restart the earlier run is still there for a while. Its goodbye doesn't count for the others,
        // also if it looks newer because the clock was set back, or if two programs run with the same keys.
        let present = (mesh?.presences ?? []).filter { !$0.body.isEmpty }
        let newest = Dictionary(grouping: present, by: \.stamp.run.author)
            .compactMapValues { $0.max { $0.stamp < $1.stamp } }
        var read: [LobbyRun: (stamp: LobbyStamp, node: LobbyNode?)] = [:]
        for record in newest.values {
            let old = readPresences[record.stamp.run]
            read[record.stamp.run] = old?.stamp == record.stamp ? old : (record.stamp, node(of: record))
        }
        readPresences = read
        return read.values.compactMap(\.node).map {
            LobbyNode(id: $0.id, name: $0.name, isSelf: $0.isSelf, people: $0.people, idle: $0.idle, isBlocked: blocked.contains($0.id))
        }.sorted {
            let (a, b) = ($0.name.lowercased(), $1.name.lowercased())
            return a == b ? $0.id.lexicographicallyPrecedes($1.id) : a < b
        }
    }

    private func node(of record: LobbyRecord) -> LobbyNode? {
        guard let content = try? JSONDecoder().decode(LobbyPeopleContent.self, from: record.body),
              let name = LobbyText.clean(content.node) else { return nil }
        let all = content.people.prefix(LobbyPeopleContent.maxPeople).map { LobbyText.clean($0) }
        let people = all.compactMap(\.self)
        let idle = Set((content.idle ?? []).compactMap { all.indices.contains($0) ? all[$0] : nil })
        let author = record.stamp.run.author
        return people.isEmpty ? nil : LobbyNode(id: author, name: name, isSelf: author == keys.author, people: people, idle: idle)
    }

    /// Who is in the Lobby at this node, at its own computer and behind it. Empty when nobody is any more.
    ///
    /// - Parameter idle: Those of them who have not touched their computers for a while.
    public func setPeople(_ people: [LobbyPerson], idle: Set<LobbyPerson> = []) {
        guard people != self.people || idle != self.idle else { return }
        (self.people, self.idle) = (people, idle)
        announcePeople()
        send()
    }

    public func setNodeName(_ name: String) {
        guard name != nodeName else { return }
        nodeName = name
        announcePeople()
        send()
    }

    private func announcePeople() {
        guard mesh != nil else { return }
        do {
            let idle = people.indices.filter { self.idle.contains(people[$0]) }
            let content = LobbyPeopleContent(node: nodeName, people: people, idle: idle.isEmpty ? nil : idle)
            let body = people.isEmpty ? nil : try content.encoded()
            try mesh?.setPresence(body, now: Date())
        } catch {
            logger.warning("Could not tell the Lobby who is here: \(error)")
        }
        tell(.people)
    }

    // MARK: - Conversation

    /// What was said, in the order in which it came here.
    public var lines: [LobbyLine] {
        mesh?.records.compactMap { LobbyLine($0, own: keys.author)?.without(blocked) } ?? []
    }

    /// Who wrote at the other nodes in the last week, newest first. A node need not say that anybody is there
    /// to write, so this is how the user finds it to block it.
    public var writers: [LobbyWriter] {
        let now = Date()
        return lastWriters.values.filter { now.timeIntervalSince($0.date) <= LobbyMail.retention }.sorted { $0.date > $1.date }
    }

    private func note(_ line: LobbyLine) {
        let id = line.id.run.author
        if let picture = line.picture { pictures.note(picture, in: line.id) }
        guard !line.isOwn, line.date >= lastWriters[id]?.date ?? .distantPast else { return }
        lastWriters[id] = LobbyWriter(id: id, name: line.node, person: line.person, user: lastWriters[id]?.user, date: line.date)
        // The Lobby has no more lines than that.
        if lastWriters.count > 2 * limits.lines {
            lastWriters = Dictionary(uniqueKeysWithValues: writers.prefix(limits.lines).map { ($0.id, $0) })
        }
    }

    /// What is here that only this node can read, also from blocked nodes: ``LobbyMail`` keeps it from the user.
    public var sealed: [LobbySealed] { mesh?.records.compactMap(opened) ?? [] }

    private func opened(_ record: LobbyRecord) -> LobbySealed? {
        let author = record.stamp.run.author
        return author == keys.author ? nil : LobbySealed(record, keys: keys)
    }

    /// The keys with which something is sealed for a node. `nil` if it is not known any more.
    func publicKeys(of node: Data) -> Data? { mesh?.publicKeys(of: node) ?? rememberedKeys[node] }

    /// Whether something can be sent to a node alone. It arrives when that node is back within a week.
    public func canReach(_ node: Data) -> Bool { node != keys.author && publicKeys(of: node) != nil }

    /// Lets the user write to these nodes again after a restart, also while they are away, and to no others that
    /// the Lobby has forgotten.
    func remember(_ keys: [Data: Data]) {
        rememberedKeys = keys.filter { rememberedKeys[$0.key] == $0.value || self.keys.author(of: $0.value) == $0.key }
    }

    /// Hides what the people at these computers say from now on.
    public func setBlocked(_ blocked: Set<Data>) {
        guard blocked != self.blocked else { return }
        self.blocked = blocked
        tell(.people)
    }

    /// Says something for a person at this node.
    /// - Returns: The line's place in the order.
    @discardableResult
    public func post(
        _ written: String, styles: ChatStyles = .plain, as person: LobbyPerson, kind: ChatPostKind = .say, about: LobbyQuote? = nil
    ) throws -> LobbyStamp {
        guard mesh != nil else { throw Problem.isOff }
        guard let text = LobbyText.visible(written) else { throw Problem.noText }
        // Refused, not cut, so that nobody thinks that all of it was sent.
        guard LobbyText.fits(text, limit: GlobalTalkChat.maxTextLength) else { throw Problem.tooLong }
        guard let person = LobbyText.clean(person) else { throw Problem.noName }
        let content = LobbyTextContent(
            kind: kind.rawValue, node: nodeName, person: person, text: text,
            styles: styles.moved(from: written, to: text).ifAny, about: about?.cleaned
        )
        guard let record = try mesh?.post(JSONEncoder().encode(content), now: Date()) else { throw Problem.isOff }
        if let line = LobbyLine(record, own: keys.author) { tell(.line(line)) }
        send()
        return record.stamp
    }

    /// Shows a picture for a person at this node: small, and in the colors of a classic Mac. Only its name goes to
    /// everybody, and who looks at it gets it from this node or from another one that has it.
    @discardableResult
    public func post(_ picture: ChatPicture, as person: LobbyPerson, about: LobbyQuote? = nil) throws -> LobbyStamp {
        guard mesh != nil else { throw Problem.isOff }
        guard let person = LobbyText.clean(person) else { throw Problem.noName }
        let dots = LobbyPictureName.bytes(of: picture)
        let name = LobbyPictureName(hash: keys.hash(dots.bytes), width: dots.size.width, height: dots.size.height)
        let content = LobbyTextContent(
            kind: ChatPostKind.say.rawValue, node: nodeName, person: person, text: ChatPicture.text(for: dots.size), styles: nil,
            about: about?.cleaned, picture: name
        )
        guard let record = try mesh?.post(JSONEncoder().encode(content), now: Date()) else { throw Problem.isOff }
        pictures.keep(dots.bytes, as: name)
        if let line = LobbyLine(record, own: keys.author) {
            note(line)
            tell(.line(line))
        }
        send()
        return record.stamp
    }

    // MARK: - Pictures

    /// Whether the picture of a line may be shown without a question.
    func showsByItself(_ line: LobbyLine) -> Bool { line.isOwn || isFriend(line.id.run.author) }

    /// Gets the picture of a line, from this node or through the peers.
    /// - Returns: `nil` if nobody who has it is there now, or if it is not one of the newest of its author.
    public func picture(_ name: LobbyPictureName, of line: LobbyStamp) async -> ChatPicture? {
        guard mesh != nil, !blocked.contains(line.run.author), pictures.isKnown(name, in: line) else { return nil }
        if let bytes = pictures.bytes(of: name) { return name.picture(from: bytes) }
        return await withCheckedContinuation { reader in
            pictureReaders[name, default: []].append(reader)
            pictures.want(name, now: .now)
            send()
        }
    }

    private func answerPictureReaders() {
        for (name, bytes) in pictures.takeResults() {
            let picture = bytes.flatMap(name.picture(from:))
            logger.debug("A picture of \(name.width) x \(name.height) dots \(picture == nil ? "was not found" : "has arrived")")
            for reader in pictureReaders.removeValue(forKey: name) ?? [] { reader.resume(returning: picture) }
        }
        guard mesh == nil else { return }
        for reader in pictureReaders.values.joined() { reader.resume(returning: nil) }
        pictureReaders = [:]
    }

    /// Sends something that only the node with this Lobby ID can read.
    /// - Returns: Its place in the order.
    @discardableResult
    public func post(_ kind: LobbySealed.Kind, _ payload: Data, toNode author: Data) throws -> LobbyStamp {
        guard mesh != nil, let recipient = publicKeys(of: author), author != keys.author else {
            throw mesh == nil ? Problem.isOff : Problem.hasLeft
        }
        let body = try LobbySealed.body(kind, payload, from: keys, to: recipient)
        guard let record = try mesh?.post(body, now: Date()) else { throw Problem.isOff }
        send()
        return record.stamp
    }

    /// What happens from now on.
    public func updates() -> AsyncStream<Update> {
        let id = UUID()
        let (stream, continuation) = AsyncStream.makeStream(of: Update.self, bufferingPolicy: .bufferingNewest(2_000))
        listeners[id] = continuation
        continuation.onTermination = { [weak self] _ in Task { await self?.removeListener(id) } }
        return stream
    }

    private func removeListener(_ id: UUID) { listeners[id] = nil }

    private func take(_ news: LobbyMesh<UUID>.News) {
        for record in news.lines {
            if let line = LobbyLine(record, own: keys.author) {
                note(line)
                if let line = line.without(blocked) { tell(.line(line)) }
            } else if let sealed = opened(record) {
                tell(.sealed(sealed))
            }
        }
        if news.presence { tell(.people) }
    }

    private func tell(_ update: Update) {
        if update == .people { knownNodes = nil }
        for listener in listeners.values { listener.yield(update) }
    }
}

extension LobbyService.Problem: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .isOff: "The Lobby is turned off."
        case .noText: "There is nothing to say."
        case .tooLong: "The message is too long. A message has up to \(GlobalTalkChat.maxTextLength) characters."
        case .noName: "A name is needed in the Lobby."
        case .hasLeft: "This computer is not in the Lobby any more."
        case .noPicture: "Nobody who has this picture is there now."
        case .notTrusted: "Files can only be sent to the person at a trusted peer."
        }
    }
}
