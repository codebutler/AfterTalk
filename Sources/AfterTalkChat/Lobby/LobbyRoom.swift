// LobbyRoom.swift
// AfterTalkChat

public import AppleTalkCore
import Foundation
import Logging

private let logger = Logger(label: "com.codebutler.aftertalk.lobby")

/// The Lobby as a chat room on this computer's networks, where Macs use it with GlobalTalk Chat.
///
/// It joins a ``ChatServer`` for the people here to a ``LobbyService`` for everyone else
/// (docs/P2P_PROTOCOL.md section 11.6). The room is open while the Lobby is turned on.
public actor LobbyRoom {
    /// The name of the room, the same everywhere.
    public static let name = "Lobby"
    /// What everyone has to know before they write something, in two sentences.
    public static let noteHeadline = "This room reaches people beyond your friends."
    public static let noteDetail = "They can see you, and read what you write."
    public static let note = "\(noteHeadline) \(noteDetail)"
    /// How much of the history Macs get. The rest of a room's lines is for who comes and goes.
    private static let history = 400

    private enum Event: Sendable {
        case lobby(LobbyService.Update)
        case line(ChatLine)
        /// Someone here is idle now, or not any more.
        case idle
    }

    public nonisolated let lobby: LobbyService
    private let makeServer: @Sendable (ChatServerConfiguration, @escaping @Sendable (ChatServerEvent) async -> Void) -> ChatServer
    /// The room that Macs use. `nil` while the Lobby is turned off.
    public private(set) var server: ChatServer?
    private var work: Task<Void, Never>?
    private var events: AsyncStream<Event>.Continuation?
    /// Whether the person at this computer is in the Lobby.
    private var isVisited = false
    /// What stands for someone who uses AfterTalk, whose own name is that of the computer.
    static let user = "AfterTalk"
    /// Who the people in the room are for the others. Also those who left, because their last words can
    /// still be underway.
    private var people: [UInt32: LobbyPerson] = [:]
    /// Whether ``Event/lobby(_:)`` with `.people` waits already. Several changes need only one look.
    private var willLookAtPeople = false
    /// Lines that are in the room already.
    private var shown: Set<LobbyStamp> = []

    public init(_ lobby: LobbyService, on networks: AppleTalkNetworks) {
        self.init(lobby) { ChatServer(on: networks, configuration: $0, onEvent: $1) }
    }

    init(
        _ lobby: LobbyService,
        makeServer: @escaping @Sendable (
            ChatServerConfiguration, @escaping @Sendable (ChatServerEvent) async -> Void
        ) -> ChatServer
    ) {
        self.lobby = lobby
        self.makeServer = makeServer
    }

    // MARK: - Open and close

    /// Opens the room, now or as soon as the Lobby is turned on.
    public func start() async {
        guard events == nil else { return }
        let (stream, continuation) = AsyncStream.makeStream(of: Event.self)
        events = continuation
        let updates = await lobby.updates()
        // Before anything is taken from `updates`, so that no line gets into the room before the history.
        await follow()
        guard events != nil, !Task.isCancelled else { return await close() }
        work = Task { [weak self] in
            await withTaskGroup(of: Void.self) { group in
                group.addTask { [weak self] in
                    for await update in updates where await self?.isNeeded(update) == true {
                        continuation.yield(.lobby(update))
                    }
                }
                // One after the other, so that the lines stay in order.
                for await event in stream { await self?.handle(event) }
                group.cancelAll()
            }
        }
    }

    public func stop() async {
        events?.finish()
        events = nil
        work?.cancel()
        work = nil
        willLookAtPeople = false
        isVisited = false
        await close()
    }

    /// Opens or closes the room, as the Lobby is turned on or off.
    private func follow() async {
        let isOn = await lobby.isOn
        guard isOn, events != nil else { return await close() }
        guard server == nil, let events, var configuration = try? ChatServerConfiguration(roomName: Self.name) else { return }
        configuration.sharedNote = Self.note
        configuration.computerName = await lobby.nodeName
        guard self.server == nil, self.events != nil else { return }
        let server = makeServer(configuration) { event in
            switch event {
            case .line(let line) where !line.isRelayed: events.yield(.line(line))
            case .idle: events.yield(.idle)
            default: break
            }
        }
        self.server = server
        do {
            try await server.start()
        } catch {
            logger.warning("Could not open the Lobby for Macs: \(error.localizedDescription)")
            if self.server === server { self.server = nil }
            return
        }
        let lines = await lobby.lines.suffix(Self.history)
        guard self.server === server else { return }
        shown = Set(lines.map(\.id))
        await server.relay(lines.map(Self.relayed))
        if isVisited { try? await server.enter(as: server.computerNickname) }
        await showGuests()
    }

    private func close() async {
        guard let server else { return }
        self.server = nil
        people = [:]
        shown = []
        await server.stop()
        await lobby.setPeople([])
    }

    // MARK: - The person at this computer

    /// Enters the Lobby under the name of this computer. Everyone in it sees that.
    public func enter() async throws {
        guard let server else { throw LobbyService.Problem.isOff }
        try await server.enter(as: server.computerNickname)
        isVisited = true
    }

    /// Takes over a new name of this computer.
    private func followName() async {
        guard isVisited, let server, let old = await server.snapshot().nickname else { return }
        let new = await server.computerNickname
        if new != old { try? await server.enter(as: new) }
    }

    public func leave() async {
        isVisited = false
        await server?.leave()
    }

    /// Writes something as the person at this computer.
    ///
    /// - Parameter about: The number of the line that it answers, or 0.
    public func post(_ text: String, styles: ChatStyles = .plain, about: UInt32 = 0) async throws {
        guard let server else { throw LobbyService.Problem.isOff }
        try await server.post(text, styles: styles, about: about)
    }

    /// Chooses an emoji for a line as the person at this computer, or takes it back.
    public func react(_ emoji: String, to line: UInt32) async throws {
        guard let server else { throw LobbyService.Problem.isOff }
        try await server.react(emoji, to: line)
    }

    /// Says whether the person at this computer has not touched it for a while.
    public func setIdle(_ isIdle: Bool) async { await server?.setIdle(isIdle) }

    /// The room with the people on this computer's networks. `nil` while the Lobby is turned off.
    public var snapshot: ChatServerSnapshot? {
        get async { await server?.snapshot() }
    }

    // MARK: - Between the two

    private func isNeeded(_ update: LobbyService.Update) -> Bool {
        guard update == .people else { return true }
        defer { willLookAtPeople = true }
        return !willLookAtPeople
    }

    private func handle(_ event: Event) async {
        switch event {
        case .lobby(.people):
            // Before the look, so that what changes during it gets another one.
            willLookAtPeople = false
            await follow()
            await showGuests()
            await followName()
        case .lobby(.line(let line)):
            guard let server, shown.insert(line.id).inserted else { return }
            await server.relay([Self.relayed(line)])
            if shown.count > 5_000 { shown = Set(await lobby.lines.map(\.id)) }
        case .lobby(.sealed):
            // For the computer, not for the room.
            break
        case .idle: await showPeople()
        case .line(let line):
            guard let kind = ChatPostKind(line.event) else { return await showPeople() }
            var about: LobbyQuote?
            if let quote = line.about, let stamp = await server?.stamp(of: quote.line) {
                about = LobbyQuote(to: stamp, name: quote.nickname, text: quote.text)
            }
            // To the note of the room, or to something that didn't get out.
            if kind.isReaction, about == nil { return }
            // Who came only to write this is gone again.
            let person = people[line.user] ?? LobbyPerson(name: line.nickname)
            do {
                let stamp = try await lobby.post(line.text, styles: line.styles, as: person, kind: kind, about: about)
                shown.insert(stamp)
                await server?.setStamp(stamp, of: line.id)
            } catch {
                logger.warning("A message did not get into the Lobby: \(error.localizedDescription)")
            }
        }
    }

    /// Shows the people of other nodes to the Macs here.
    private func showGuests() async {
        guard let server else { return }
        let nodes = await lobby.nodes.filter { !$0.isSelf && !$0.isBlocked }
        // The room shares its places among the nodes, so with many nodes only the first people of each matter,
        // and those who are shown already.
        let perNode = (1...LobbyPeopleContent.maxPeople).first { count in
            nodes.reduce(0) { $0 + min($1.people.count, count) } >= GlobalTalkChat.maxUsers
        } ?? LobbyPeopleContent.maxPeople
        let shown = Dictionary(
            grouping: await server.snapshot().users.filter { $0.presence == .online }.compactMap(\.guest), by: \.computer.id
        ).mapValues { Set($0.map(\.name)) }
        let guests = Set(nodes.flatMap { node in
            let names = shown[node.id.base64EncodedString()] ?? []
            return node.people.enumerated().filter { $0.offset < perNode || names.contains($0.element.name) }
                .map { Self.guest($0.element, at: node.name, node.id) }
        })
        let idle = Set(nodes.flatMap { node in node.idle.map { Self.guest($0, at: node.name, node.id) } })
        await server.setGuests(guests, idle: idle, here: await lobby.nodeName)
    }

    /// Tells the other nodes who is here.
    private func showPeople() async {
        guard let snapshot = await server?.snapshot() else { return }
        var present: [LobbyPerson] = [], idle: Set<LobbyPerson> = []
        for user in snapshot.users where user.place == nil && user.presence == .online {
            let session = snapshot.sessions.first { $0.user == user.id }
            let machine = session?.login.machineName ?? ""
            let computer = session?.node == nil ? nil : machine.isEmpty ? "Macintosh" : machine
            let person = LobbyPerson(name: user.nickname, computer: computer)
            people[user.id] = person
            present.append(person)
            if user.isIdle { idle.insert(person) }
        }
        await lobby.setPeople(present, idle: idle)
    }

    // MARK: - Names

    /// The nickname of someone in the Lobby for programs that show who is at which computer: `eric` instead of
    /// `eric/AfterTalk`, unless the person at this computer has that name too.
    public static func shortName(_ nickname: String, here own: String?) -> String {
        guard nickname.hasSuffix("/\(user)") else { return nickname }
        let short = String(nickname.dropLast(user.count + 1))
        return own.map { AppleTalkNameCodec.equalsCaseInsensitive($0, short) } == true ? nickname : short
    }

    /// The lines of a room with names as in ``shortName(_:here:)``.
    public static func shownLines(of snapshot: ChatServerSnapshot) -> [ChatLine] {
        snapshot.lines.map { line in
            var line = line
            line.nickname = shortName(line.nickname, here: snapshot.nickname)
            return line
        }
    }

    private static func relayed(_ line: LobbyLine) -> ChatRelayedLine {
        ChatRelayedLine(
            author: line.isOwn ? .member(line.person.name) : .guest(guest(line.person, at: line.node, line.id.run.author)),
            text: line.text, styles: line.styles, kind: line.kind, stamp: line.id, about: line.about, date: line.date
        )
    }

    /// Someone at another node, as Macs see them: `eric/bob`, or `eric/AfterTalk` for who uses AfterTalk there
    /// and has the name of the computer. Without a slash, they could not be told from a Mac here.
    static func guest(_ whole: LobbyPerson, at node: String, _ author: Data) -> ChatGuest {
        func length(_ text: some StringProtocol) -> Int { text.unicodeScalars.count }
        // Each name can use what the other one leaves.
        let free = GlobalTalkChat.maxNicknameLength - 1
        var person = whole.isUser(of: node) ? LobbyPerson(name: user) : whole
        // Someone at a Mac can have that name too, and must not look like the one who uses AfterTalk. No other
        // nickname has a slash.
        if person.computer != nil, AppleTalkNameCodec.equalsCaseInsensitive(person.name, user) {
            person = LobbyPerson(name: "\(user)/Mac", computer: person.computer)
        }
        let forNode = max(12, free - length(person.name))
        let computer = ChatGuest.Computer(id: author.base64EncodedString(), name: node)
        let node = ChatRoom.clean(node.replacingOccurrences(of: "/", with: "-"), limit: forNode)
        let name = ChatRoom.clean(person.name, limit: free - length(node))
        return ChatGuest(
            computer: computer, name: whole.name, machine: person.computer ?? "", nickname: "\(node)/\(name)"
        )
    }
}
