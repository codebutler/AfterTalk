// ChatServer.swift
// AfterTalkChat
//
// Runs a chat room on this computer that Macs join with GlobalTalk Chat.
//
// References:
// - GlobalTalk Chat 1.2 (`GlobalTalk Chat ATP 2`): the order of requests, the waiting request for lines
//   and the timeouts. See GlobalTalkChatWire.swift for the packets.
// - Inside AppleTalk, Second Edition (1990), Chapter 7: Name Binding Protocol (names, pp. 7-4 to 7-6)
// - Inside AppleTalk, Second Edition (1990), Chapter 9: AppleTalk Transaction Protocol
//   (at-least-once pp. 9-5 to 9-6, exactly-once pp. 9-6 to 9-8, bitmap p. 9-10)

public import AppleTalkCore
public import Foundation
import Logging
import TimeServer
import Utilities

let chatLogger = Logger(label: "com.codebutler.aftertalk.chat")

/// Why a room can't be opened or used.
public enum ChatServerError: Error, Sendable, Equatable, LocalizedError {
    case invalidRoomName
    case invalidNickname
    /// Nobody at this computer has a nickname in the room.
    case noNickname
    case notRunning
    case emptyMessage
    case messageTooLong
    case notAnEmoji
    /// The line that a reply or a reaction is about is gone, or can't have one.
    case noLine
    /// Not a picture, or not one that can be opened here.
    case invalidPicture
    case noPictures

    public var errorDescription: String? {
        switch self {
        case .invalidRoomName:
            "A room name has 1 to \(GlobalTalkChat.maxRoomNameLength) characters of the Mac's character set, and none of = : @ * ≈."
        case .invalidNickname:
            "A nickname has 1 to \(GlobalTalkChat.maxNicknameLength) characters of the Mac's character set."
        case .noNickname: "Nobody at this computer is in the room."
        case .notRunning: "The chat room is not open."
        case .emptyMessage: "The message is empty."
        case .messageTooLong:
            "The message is too long. A message has up to \(GlobalTalkChat.maxTextLength) characters."
        case .notAnEmoji: "A reaction is one emoji."
        case .noLine: "You can't react to this line. It may be gone from the room."
        case .invalidPicture: "This is not a picture that AfterTalk can open."
        case .noPictures: "Pictures can't be sent here."
        }
    }
}

/// How to run a ``ChatServer``. Shared by the command line, the daemon and Claude's tools.
public struct ChatServerConfiguration: Sendable, Equatable {
    public let roomName: String
    public let zone: String
    /// The name of the person at this computer, if they are in the room from the start. Without one, this
    /// computer only hosts the room.
    public let nickname: String?
    /// The DDP socket. `nil` for a free one: Macs find the room by its name.
    public let socket: UInt8?
    /// This computer in the list of people, above those who are here.
    public var computerName = ComputerName.system
    public var limits = ChatRoom.Limits()
    /// How long a request for lines waits for a new one. The client gives up two seconds later.
    public var pollTimeout: Duration = .seconds(7)
    /// For a room that is shared with people elsewhere: the note that everyone reads first. Macs beyond a
    /// router can't find such a room or log in. They would reach people who did not let them in.
    public internal(set) var sharedNote: String?

    func makeRoom() -> ChatRoom {
        ChatRoom(limits: limits, shared: sharedNote.map { (roomName, $0) })
    }

    /// - Throws: ``ChatServerError`` for a name that can't be used.
    public init(roomName: String, zone: String = "*", nickname: String? = nil, socket: UInt8? = nil) throws {
        let room = ChatRoom.clean(roomName, limit: .max)
        // The NBP wildcards and separators would make the name impossible to look up (Ch. 7 pp. 7-5 to 7-6).
        guard let bytes = MacRomanCodec.encode(room), (1...GlobalTalkChat.maxRoomNameLength).contains(bytes.count),
              !room.contains(where: { "=:@*≈".contains($0) }) else { throw ChatServerError.invalidRoomName }
        self.roomName = room
        self.zone = zone.isEmpty ? "*" : zone
        self.nickname = try (nickname ?? "").isEmpty ? nil : Self.checked(nickname: nickname ?? "")
        self.socket = socket
    }

    /// A nickname as others see it.
    ///
    /// - Throws: ``ChatServerError/invalidNickname`` if it is empty, too long, or has characters that
    ///   classic Macs don't know.
    static func checked(nickname: String) throws -> String {
        let nickname = ChatRoom.clean(nickname, limit: .max)
        guard let bytes = MacRomanCodec.encode(nickname), (1...GlobalTalkChat.maxNicknameLength).contains(bytes.count) else {
            throw ChatServerError.invalidNickname
        }
        return nickname
    }

    /// The name in chat rooms of the person who uses the computer `name`: the same, as far as classic Macs can
    /// show it. A slash stands between the two names of a guest in the Lobby, and the Lobby signs its own note.
    public static func nickname(forComputer name: String) -> String {
        let known = (LobbyText.clean(name) ?? "").precomposedStringWithCanonicalMapping.filter { MacRomanCodec.encode(String($0)) != nil }
        let nickname = ChatRoom.clean(known.replacingOccurrences(of: "/", with: "-"), limit: GlobalTalkChat.maxNicknameLength)
        return nickname.isEmpty || AppleTalkNameCodec.equalsCaseInsensitive(nickname, LobbyRoom.name)
            ? ComputerName.fallback : nickname
    }

    /// The name for a room when none is given: that of its computer, if classic Macs can show it.
    public static func defaultRoomName(forComputer name: String = ComputerName.system) -> String {
        return (try? ChatServerConfiguration(roomName: name))?.roomName ?? "AfterTalk"
    }
}

/// What happens in a ``ChatServer``.
public enum ChatServerEvent: Sendable, Equatable {
    /// Macs on a network can join now.
    case started(interface: String, address: AppleTalkAddress)
    /// Someone wrote something, came or went.
    case line(ChatLine)
    /// Someone is idle now, or not any more.
    case idle
    case stopped
}

/// The state of a ``ChatServer``.
public struct ChatServerSnapshot: Sendable, Equatable {
    public let isRunning: Bool
    public let roomName: String
    public let zone: String
    public let nickname: String?
    /// The networks that the room is on, or should be.
    public let networks: [AppleTalkServedNetwork]
    public let startedAt: Date?
    public let users: [ChatUser]
    /// Where people are logged in, the first ones first.
    public let sessions: [ChatSession]
    /// How many Macs are logged in.
    public let sessionCount: Int
    /// How many messages people wrote since the start.
    public let messageCount: Int
    public let lines: [ChatLine]
    /// The pictures of the lines, by their numbers. The oldest ones are gone first.
    public let pictures: [UInt32: ChatPicture]
    /// The nicknames of the others who are writing something to the room now.
    public let typing: [String]

    /// Where Macs find the room, one place for each network.
    public var places: [(interface: String, address: AppleTalkAddress)] {
        networks.filter { $0.sameNetworkAs == nil }.compactMap { network in
            network.address.map { (network.interface, $0) }
        }
    }

    /// The state of a room that was opened at `startedAt`, or is closed if that is `nil`.
    public init(
        configuration: ChatServerConfiguration, room: ChatRoom, nickname: String?,
        networks: [AppleTalkServedNetwork], startedAt: Date?, messageCount: Int, typing: [String] = []
    ) {
        isRunning = startedAt != nil
        roomName = configuration.roomName
        zone = configuration.zone
        self.nickname = nickname
        self.networks = networks
        self.startedAt = startedAt
        users = isRunning ? room.users : []
        sessions = isRunning ? room.sessions.sorted { ($0.user, $0.id) < ($1.user, $1.id) } : []
        sessionCount = room.sessions.count { $0.node != nil }
        self.messageCount = messageCount
        lines = room.lines
        pictures = room.album.pictures.filter { number, _ in room.lines(after: number - 1).first?.id == number }
        self.typing = typing
    }
}

/// A chat room for GlobalTalk Chat.
///
/// It registers `<room>:GlobalTalk Chat ATP 2@<zone>` and answers the requests of that program. A
/// client's request for lines is only answered when there is a new one or ``ChatServerConfiguration/pollTimeout``
/// is over, so new messages arrive at once.
///
/// One room can be on all networks of this computer. People on all of them talk to each other. AppleTalk itself is not passed on between the networks.
public actor ChatServer {
    /// One network on which Macs find the room.
    private struct Network {
        let interface: String
        let link: AppleTalkServerLink
        let socket: any AppleTalkServerSocket
        /// The Macs that may use a shared room. `nil` for another one.
        let cable: CableMembers?
        /// Repeats get the first reply again, whose packets fit the ones that the client already has. A
        /// lost reply to a login must not open a second session either.
        var responder = ATPResponder(atLeastOnceHold: .seconds(30))
        var reader: Task<Void, Never>?
    }

    /// A request and the network it came from.
    struct Question {
        let request: ATPRequest
        let network: Int
        var replySize: Int { request.replySize }
    }

    /// A request for lines that waits for a new one.
    private struct Poll {
        let request: Question
        let after: UInt32
        let timer: Task<Void, Never>
    }

    public let configuration: ChatServerConfiguration
    /// The one network of a room that is not on `allNetworks`.
    private let ownLink: (link: AppleTalkServerLink, interface: String)?
    private let allNetworks: AppleTalkNetworks?
    /// Puts the room on each network, which its interface stands for.
    private var service: AppleTalkNetworkService<String>?
    private let socketNumber: UInt8?
    let clock: @Sendable () -> Date
    let now: @Sendable () -> ContinuousClock.Instant
    let sleep: @Sendable (Duration) async throws -> Void
    let timeZone: TimeZone
    private let onEvent: (@Sendable (ChatServerEvent) async -> Void)?

    /// By number. A number is not used again, so a session never moves to another network.
    private var networks: [Int: Network] = [:]
    /// Networks that are still being opened.
    private var opening: [Int: (link: AppleTalkServerLink, interface: String)] = [:]
    private var nextNetwork = 0
    private var startedAt: Date?
    private var sweep: Task<Void, Never>?
    /// Goes up with each start and stop, so that a start notices a stop that came meanwhile.
    private var generation = 0

    var room: ChatRoom
    /// This computer in the list of people.
    private(set) var computerName: String
    /// For the Macs with AfterTalk Chat.
    var desk = RoomDesk()
    private(set) var ownSession: UInt32?
    /// Who is writing something now, by session.
    var typing: [UInt32: Typing] = [:]
    /// When they last began, by session.
    var typingStarts: [UInt32: ContinuousClock.Instant] = [:]
    private var reportedIdle: Set<UInt32> = []
    private var messageCount = 0
    /// By session. One each: a client has one request for lines at a time.
    private var polls: [UInt32: Poll] = [:]
    /// The last line sent to clients of protocol version 1, which do not tell.
    private var sentLines: [UInt32: UInt32] = [:]
    private var reportedLine: UInt32 = 0

    /// A room on all these networks, also on those that come later.
    public init(
        on networks: AppleTalkNetworks,
        configuration: ChatServerConfiguration,
        onEvent: (@Sendable (ChatServerEvent) async -> Void)? = nil
    ) {
        self.init(
            networks: networks, link: nil, socketNumber: configuration.socket, configuration: configuration,
            onEvent: onEvent
        )
    }

    /// A room on a node that is running already.
    public init(
        node: any AppleTalkSocketSource,
        interface: String,
        configuration: ChatServerConfiguration,
        onEvent: (@Sendable (ChatServerEvent) async -> Void)? = nil
    ) {
        self.init(
            link: .shared(node), socketNumber: configuration.socket, interface: interface,
            configuration: configuration, onEvent: onEvent
        )
    }

    /// Lets tests control the time.
    init(
        networks: AppleTalkNetworks? = nil,
        link: AppleTalkServerLink?,
        socketNumber: UInt8?,
        interface: String = "",
        configuration: ChatServerConfiguration,
        clock: @escaping @Sendable () -> Date = { Date() },
        now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
        sleep: (@Sendable (Duration) async throws -> Void)? = nil,
        timeZone: TimeZone = .current,
        onEvent: (@Sendable (ChatServerEvent) async -> Void)? = nil
    ) {
        self.allNetworks = networks
        self.ownLink = link.map { ($0, interface) }
        self.socketNumber = socketNumber
        self.configuration = configuration
        self.clock = clock
        self.now = now
        self.sleep = sleep ?? { try await Task.sleep(for: $0) }
        self.timeZone = timeZone
        self.onEvent = onEvent
        self.room = configuration.makeRoom()
        self.computerName = configuration.computerName
    }

    // MARK: - Starting and stopping

    /// Opens the room. The history starts empty.
    ///
    /// On all networks it is no error if there is none yet. See `AppleTalkNetworkService.start()`.
    public func start() async throws {
        guard startedAt == nil else { return }
        generation += 1
        let start = generation
        openRoom()
        await reportLines()
        guard generation == start else { throw CancellationError() }
        do {
            if let ownLink {
                try await add(ownLink.link, interface: ownLink.interface)
            } else if let allNetworks {
                let service = AppleTalkNetworkService(on: allNetworks) { [weak self] network in
                    guard let self else { throw CancellationError() }
                    try await self.add(.shared(network), interface: network.interface)
                    return network.interface
                } stop: { [weak self] interface in
                    await self?.removeNetwork(interface: interface)
                }
                self.service = service
                try await service.start()
            }
        } catch {
            if generation == start { await stop() }
            throw error
        }
    }

    /// Lets the Macs on one more network into the open room.
    private func add(_ link: AppleTalkServerLink, interface: String) async throws {
        guard startedAt != nil else { throw CancellationError() }
        let (id, socket, cable) = try await connect(link, interface: interface)
        listen(id, on: socket, link: link, interface: interface, cable: cable)
        await onEvent?(.started(interface: interface, address: socket.boundAddress))
    }

    /// Leaves a network. The people on it leave the room.
    private func removeNetwork(interface: String) async {
        for (id, entry) in opening where entry.interface == interface {
            opening[id] = nil
            await entry.link.close(nil)
        }
        for (id, network) in networks where network.interface == interface {
            await drop(id)
            await network.link.close(network.socket)
        }
    }

    /// Binds a socket and registers the room's name (*Inside AppleTalk*, Ch. 7 p. 7-10).
    private func connect(
        _ link: AppleTalkServerLink, interface: String
    ) async throws -> (id: Int, socket: any AppleTalkServerSocket, cable: CableMembers?) {
        let id = nextNetwork
        nextNetwork += 1
        opening[id] = (link, interface)
        defer { opening[id] = nil }
        let socket = try await link.open(socket: socketNumber)
        guard opening[id] != nil else {
            // `stop()` came meanwhile and has closed what this server owns.
            await socket.close()
            throw CancellationError()
        }
        let cable = configuration.sharedNote == nil ? nil : CableMembers(of: socket, link: link)
        do {
            if let cable {
                try socket.registerNBPNames(names, for: cable)
            } else {
                for name in names { try socket.registerNBPName(object: name.object, type: name.type, zone: name.zone) }
            }
        } catch {
            await link.close(socket)
            throw error
        }
        return (id, socket, cable)
    }

    private var name: NBPName {
        NBPName(object: configuration.roomName, type: GlobalTalkChat.nbpType, zone: configuration.zone)
    }

    /// For GlobalTalk Chat and for AfterTalk Chat, which ask for different types.
    private var names: [NBPName] {
        [name, NBPName(object: name.object, type: RoomProtocol.nbpType, zone: name.zone)]
    }

    private func listen(
        _ id: Int, on socket: any AppleTalkServerSocket, link: AppleTalkServerLink, interface: String,
        cable: CableMembers?
    ) {
        networks[id] = Network(interface: interface, link: link, socket: socket, cable: cable)
        networks[id]?.reader = Task { [weak self] in
            // Ends when the socket closes.
            while !Task.isCancelled, let datagram = try? await socket.readDDP() {
                await self?.receive(datagram, from: id)
            }
            // The network is gone, unless this server left it.
            if !Task.isCancelled { await self?.lost(id) }
        }
        let address = socket.boundAddress
        chatLogger.info("Chat room open on \(address.network).\(address.node).\(address.socket)")
    }

    private func lost(_ id: Int) async {
        guard let network = networks[id] else { return }
        await drop(id)
        await network.link.close(network.socket)
    }

    /// Forgets a network and the people on it.
    private func drop(_ id: Int) async {
        networks.removeValue(forKey: id)?.reader?.cancel()
        for session in room.sessions(onLink: id) {
            takePoll(session.id)
            sentLines[session.id] = nil
            room.logOut(session.id, date: clock())
        }
        await publish()
    }

    private func openRoom() {
        startedAt = clock()
        room = configuration.makeRoom()
        desk = RoomDesk()
        reportedLine = 0
        reportedIdle = []
        messageCount = 0
        if let nickname = configuration.nickname {
            ownSession = try? room.logIn(ChatLogin(nickname: nickname), from: nil, now: now(), date: clock()).session.id
        }
        sweep?.cancel()
        sweep = Task { [weak self, sleep] in
            while !Task.isCancelled {
                do { try await sleep(.seconds(5)) } catch { return }
                await self?.endSilentSessions()
            }
        }
    }

    /// Closes the room. The clients notice when it stops answering.
    public func stop() async {
        generation += 1
        let service = service
        self.service = nil
        let wasOpen = startedAt != nil
        let open = networks.values, unfinished = opening.values
        networks = [:]
        opening = [:]
        startedAt = nil
        sweep?.cancel()
        sweep = nil
        for network in open { network.reader?.cancel() }
        for poll in polls.values { poll.timer.cancel() }
        polls = [:]
        for poll in desk.polls.values { poll.timer.cancel() }
        desk.polls = [:]
        for session in Array(typing.keys) { endTyping(session) }
        typingStarts = [:]
        sentLines = [:]
        ownSession = nil
        for network in open { await network.link.close(network.socket) }
        for entry in unfinished { await entry.link.close(nil) }
        if open.isEmpty, unfinished.isEmpty, let ownLink { await ownLink.link.close(nil) }
        await service?.stop()
        if wasOpen { await onEvent?(.stopped) }
    }

    public func snapshot() async -> ChatServerSnapshot {
        let found = await service?.places
        let addresses = Dictionary(
            networks.values.map { ($0.interface, $0.socket.boundAddress) }, uniquingKeysWith: { first, _ in first }
        )
        return ChatServerSnapshot(
            configuration: configuration, room: room,
            nickname: ownSession.flatMap { room.session($0, from: nil)?.login.nickname } ?? configuration.nickname,
            networks: found?.map { AppleTalkServedNetwork($0, address: $0.server.flatMap { addresses[$0] }) }
                ?? addresses.map { AppleTalkServedNetwork(interface: $0, address: $1) },
            startedAt: startedAt, messageCount: messageCount, typing: typingNicknames
        )
    }

    /// Lets the person at this computer into the room, or gives them another nickname.
    ///
    /// - Throws: ``ChatServerError/invalidNickname`` or ``ChatServerError/notRunning``.
    public func enter(as nickname: String, takesDirectMessages: Bool = false) async throws {
        let nickname = try ChatServerConfiguration.checked(nickname: nickname)
        guard startedAt != nil else { throw ChatServerError.notRunning }
        let old = ownSession
        let (session, ended) = try logInHost(as: nickname)
        ownSession = session
        if takesDirectMessages && !room.isShared {
            // A local visit never shares an address with an AppleTalk client (§4).
            let client = RoomDesk.Client(node: ChatNode(network: 0, node: 0, link: -1), nonce: session)
            desk.visits[client] = RoomDesk.Visit(person: desk.newPerson(), session: session, nickname: nickname, lastUsed: now())
        }
        // Afterwards, so that nobody sees someone leave who keeps the nickname.
        if let old { room.logOut(old, date: clock()) }
        await dismiss(ended)
        await publish()
    }

    private func logInHost(as nickname: String) throws(ChatServerError) -> (session: UInt32, ended: [UInt32]) {
        do {
            let (session, ended) = try room.logIn(ChatLogin(nickname: nickname), from: nil, now: now(), date: clock())
            return (session.id, ended)
        } catch {
            throw .invalidNickname
        }
    }

    /// Tells the Macs whose sessions the room ended, if they wait for an answer.
    func dismiss(_ sessions: [UInt32]) async {
        for id in sessions {
            sentLines[id] = nil
            if let poll = takePoll(id) { await reply(ChatReply.error(.session), to: poll.request) }
        }
    }

    /// Says whether the person at this computer has not touched it for a while.
    public func setIdle(_ isIdle: Bool) async {
        guard let ownSession, room.session(ownSession, from: nil)?.isIdle != isIdle else { return }
        room.setIdle(isIdle, in: ownSession, now: now())
        await publish()
    }

    /// Takes the person at this computer out of the room, which stays open.
    public func leave() async {
        guard let session = ownSession else { return }
        ownSession = nil
        room.logOut(session, date: clock())
        await publish()
    }

    /// Writes something as the person at this computer. A text that starts with `/me ` tells what they do.
    ///
    /// - Parameter about: The number of the line that it answers, or 0.
    public func post(_ text: String, styles: ChatStyles = .plain, about: UInt32 = 0) async throws {
        guard startedAt != nil else { throw ChatServerError.notRunning }
        guard let ownSession else { throw ChatServerError.noNickname }
        try write(text, styles, about: about, in: ownSession)
        await publish()
    }

    /// Chooses an emoji for a line as the person at this computer, or takes it back.
    public func react(_ emoji: String, to line: UInt32) async throws {
        guard startedAt != nil else { throw ChatServerError.notRunning }
        guard let ownSession else { throw ChatServerError.noNickname }
        do {
            try room.react(emoji, to: line, in: ownSession, now: now(), date: clock())
        } catch {
            throw Self.error(error)
        }
        await publish()
    }

    /// The name of the person at this computer, in the room or not.
    public var computerNickname: String { ChatServerConfiguration.nickname(forComputer: computerName) }

    /// Like ``react(_:to:)``, as someone who comes in only for this if nobody at this computer is in the room.
    public func visit(reacting emoji: String, to line: UInt32) async throws {
        guard ownSession == nil else { return try await react(emoji, to: line) }
        guard startedAt != nil else { throw ChatServerError.notRunning }
        guard room.quote(line) != nil else { throw ChatServerError.noLine }
        guard ChatReaction.emoji(emoji) != nil else { throw ChatServerError.notAnEmoji }
        try await visit(as: computerNickname) { session in
            do throws(ChatRoom.Problem) {
                try room.react(emoji, to: line, in: session, now: now(), date: clock())
            } catch {
                throw Self.error(error)
            }
        }
    }

    private static func error(_ problem: ChatRoom.Problem) -> ChatServerError {
        switch problem {
        case .text(let error): error
        case .line: .noLine
        case .picture: .noPictures
        case .nickname, .session, .tooFast, .full: .notRunning
        }
    }

    /// Writes something as the person at this computer, who comes in only for this message if they are not
    /// in the room.
    public func visit(saying text: String, styles: ChatStyles = .plain, about: UInt32 = 0) async throws {
        guard ownSession == nil else { return try await post(text, styles: styles, about: about) }
        let nickname = computerNickname
        guard startedAt != nil else { throw ChatServerError.notRunning }
        _ = try ChatRoom.message(ChatText.parse(text).text)
        try await visit(as: nickname) { try write(text, styles, about: about, in: $0) }
    }

    /// Sends a picture as the person at this computer, who comes in only for it if they are not in the room.
    ///
    /// - Parameter about: The number of the line that it answers, or 0.
    public func visit(showing picture: ChatPicture, about: UInt32 = 0) async throws {
        guard startedAt != nil else { throw ChatServerError.notRunning }
        func add(in session: UInt32) throws {
            do throws(ChatRoom.Problem) {
                try room.post(picture, about: about, in: session, now: now(), date: clock())
            } catch {
                throw Self.error(error)
            }
        }
        guard let ownSession else { return try await visit(as: computerNickname, add) }
        try add(in: ownSession)
        await publish()
    }

    /// Comes in, does one thing and leaves, in one step, so that a window that enters the room meanwhile can't get in
    /// between.
    private func visit(as nickname: String, _ body: (_ session: UInt32) throws -> Void) async throws {
        let (session, ended) = try logInHost(as: nickname)
        let result = Result { try body(session) }
        room.logOut(session, date: clock())
        await dismiss(ended)
        await publish()
        try result.get()
    }

    private func write(_ text: String, _ styles: ChatStyles, about: UInt32, in session: UInt32) throws {
        let (text, styles, isAction) = ChatText.parse(text, styles)
        do {
            try room.post(text, styles: styles, isAction: isAction, about: about, in: session, now: now(), date: clock())
        } catch {
            throw Self.error(error)
        }
        endTyping(session)
    }

    // MARK: - People elsewhere

    /// Says which guests are in a shared room, and how others see this computer.
    ///
    /// - Parameter idle: Those of them who have not touched their computers for a while.
    func setGuests(_ guests: Set<ChatGuest>, idle: Set<ChatGuest> = [], here computerName: String) async {
        guard startedAt != nil else { return }
        self.computerName = computerName
        room.setGuests(guests, idle: idle, date: clock())
        await publish()
    }

    /// Adds what people wrote elsewhere or earlier.
    func relay(_ lines: [ChatRelayedLine]) async {
        guard startedAt != nil else { return }
        for line in lines { room.relay(line) }
        await publish()
    }

    /// Adds the picture of a line that came without it.
    func show(_ picture: ChatPicture, of line: UInt32) async {
        room.show(picture, of: line)
        await publish()
    }

    func show(_ picture: ChatPicture, of stamp: LobbyStamp) async {
        if let line = room.line(of: stamp) { await show(picture, of: line) }
    }

    func picture(of line: UInt32) -> ChatPicture? { room.album[line] }

    /// Notes where a line of this room is in the Lobby.
    func setStamp(_ stamp: LobbyStamp, of line: UInt32) { room.setStamp(stamp, of: line) }
    func stamp(of line: UInt32) -> LobbyStamp? { room.stamp(of: line) }

    // MARK: - Requests

    private func receive(_ datagram: AppleTalkDatagram, from network: Int) async {
        if let cable = networks[network]?.cable, !cable.contains(datagram.sourceNet) { return }
        switch networks[network]?.responder.receive(datagram, now: now()) {
        case .request(let request):
            let question = Question(request: request, network: network)
            if request.packet.userBytes == GlobalTalkChat.userBytes {
                await answer(question)
            } else if RoomRequest.isOne(request.packet.userBytes) {
                await answerRoom(question)
            } else {
                abandon(question)
            }
        case .repeated(let request, let packets): await send(packets, to: Question(request: request, network: network))
        case nil: break
        }
    }

    private func answer(_ request: Question) async {
        let data = request.request.packet.payload, requester = request.request.requester
        let node = ChatNode(network: requester.network, node: requester.node, link: request.network)
        var version = GlobalTalkChat.currentVersion
        do throws(ChatErrorCode) {
            if let id = ChatRequest.session(in: data) {
                guard let session = room.session(id, from: node) else { throw .session }
                version = session.login.protocolVersion
                room.keepAlive(id, now: now(), date: clock())
            }
            switch try ChatRequest(data, version: version) {
            case .time:
                await reply(ChatReply.time(macTime(clock())), to: request)
            case .login(let login):
                await logIn(login, from: node, request)
            case .logout(let session):
                endPoll(session)
                sentLines[session] = nil
                room.logOut(session, date: clock())
                await reply(ChatReply.done, to: request)
                await publish()
            case .keepAlive:
                await reply(ChatReply.done, to: request)
            case .users(_, let filter):
                await reply(ChatReply.users(users(filter), limit: request.replySize), to: request)
            case .userInfo(_, let user):
                guard let info = userInfo(user, on: request.network) else { throw .parameters }
                await reply(ChatReply.userInfo(info, limit: request.replySize), to: request)
            case .message(let session, let isAction, let text):
                do {
                    try room.post(text, isAction: isAction, in: session, now: now(), date: clock())
                } catch .session {
                    throw .session
                } catch {
                    throw .parameters
                }
                await reply(ChatReply.done, to: request)
                await publish()
            case .lines(let session, let waits, let after):
                await lines(for: session, after: after ?? sentLines[session] ?? 0, waits: waits, request)
            }
        } catch {
            await reply(ChatReply.error(error), to: request)
        }
        // The first request after a login lets its user in, whatever it asks for.
        if let last = room.lines.last, last.id > reportedLine { await publish() }
    }

    private func logIn(_ login: ChatLogin, from node: ChatNode, _ request: Question) async {
        let sessionTimeout = UInt16(clamping: configuration.limits.sessionTimeout.components.seconds)
        let pollTimeout = UInt16(clamping: configuration.pollTimeout.components.seconds)
        guard login.protocolVersion <= GlobalTalkChat.currentVersion else {
            await reply(ChatReply.tooNew(sessionTimeout: sessionTimeout, pollTimeout: pollTimeout), to: request)
            return
        }
        guard login.protocolVersion >= 1 else { return await reply(ChatReply.error(.parameters), to: request) }
        do throws(ChatRoom.Problem) {
            let (session, ended) = try room.logIn(login, from: node, now: now(), date: clock())
            await dismiss(ended)
            await reply(ChatReply.login(
                ChatLoginReply(
                    session: session.id, user: session.user, sessionTimeout: sessionTimeout, pollTimeout: pollTimeout
                ),
                version: login.protocolVersion
            ), to: request)
            await publish()
        } catch {
            switch error {
            case .nickname: await reply(ChatReply.error(.nickname), to: request)
            // No answer: the client asks again after a few seconds, and by then it may.
            case .tooFast: abandon(request)
            case .full, .session, .text, .line, .picture: await reply(ChatReply.error(.parameters), to: request)
            }
        }
    }

    // MARK: - Lines

    private func lines(for session: UInt32, after: UInt32, waits: Bool, _ request: Question) async {
        // The client has given up on its last request.
        endPoll(session)
        if room.lines(after: after).isEmpty, waits {
            let timer = Task { [weak self, sleep, configuration] in
                do { try await sleep(configuration.pollTimeout) } catch { return }
                await self?.pollTimedOut(session, request.request.id)
            }
            polls[session] = Poll(request: request, after: after, timer: timer)
        } else {
            await sendLines(to: session, after: after, request)
        }
    }

    private func sendLines(to session: UInt32, after: UInt32, _ request: Question) async {
        func wireLine(_ line: ChatLine) -> ChatWireLine {
            let event: ChatWireLine.Event = switch line.event {
            case .message, .picture: .message
            case .action: .action
            case .presence(let presence): .presence(presence)
            case .reaction: .action
            }
            let text = switch line.event {
            case .message, .action, .picture: line.fullText
            case .presence: line.nickname
            case .reaction(let isOn): "\(isOn ? "reacts \(line.text) to" : "takes back \(line.text) from") \(line.about?.summary ?? "")"
            }
            return ChatWireLine(id: line.id, time: macTime(line.date), event: event, user: line.user, text: text)
        }
        let lines = room.lines(after: after)
        let (data, last) = ChatReply.lines(
            lines.map(wireLine), newest: after == 0, limit: request.replySize,
            note: after == 0 && room.isShared ? { [clock, room] firstID in
                let first = lines.first { $0.id == firstID }
                return room.note(before: first, date: clock()).map(wireLine)
            } : nil
        )
        if let last { sentLines[session] = last }
        await reply(data, to: request)
    }

    private func pollTimedOut(_ session: UInt32, _ request: ATPRequest.ID) async {
        guard let poll = polls[session], poll.request.request.id == request else { return }
        polls[session] = nil
        await sendLines(to: session, after: poll.after, poll.request)
    }

    @discardableResult
    private func takePoll(_ session: UInt32) -> Poll? {
        guard let poll = polls.removeValue(forKey: session) else { return nil }
        poll.timer.cancel()
        return poll
    }

    /// Forgets a waiting request without an answer.
    private func endPoll(_ session: UInt32) {
        if let poll = takePoll(session) { abandon(poll.request) }
    }

    /// Sends new lines to everyone who waits for them, and tells the owner of this server.
    func publish() async {
        await publishToRoom()
        for session in Array(polls.keys) {
            guard let poll = polls[session], !room.lines(after: poll.after).isEmpty, let poll = takePoll(session) else { continue }
            await sendLines(to: session, after: poll.after, poll.request)
        }
        await reportLines()
        let idle = Set(room.users.filter { $0.isIdle && $0.guest == nil }.map(\.id))
        guard idle != reportedIdle else { return }
        reportedIdle = idle
        await onEvent?(.idle)
    }

    private func reportLines() async {
        for line in room.lines(after: reportedLine) where line.id > reportedLine {
            reportedLine = line.id
            switch line.event {
            case .message, .action, .picture: messageCount += 1
            case .reaction: break
            case .presence: break
            }
            await onEvent?(.line(line))
        }
    }

    private func endSilentSessions() async {
        for session in room.endSilentSessions(now: now(), date: clock()) {
            endPoll(session)
            sentLines[session] = nil
        }
        let open = Set(room.sessions.map(\.id))
        desk.forgetOldVisits(now: now(), open: open)
        for session in Array(typing.keys) where !open.contains(session) { endTyping(session) }
        typingStarts = typingStarts.filter { open.contains($0.key) }
        for id in networks.keys { networks[id]?.responder.removeExpired(now: now()) }
        await publish()
    }

    // MARK: - Users

    private func users(_ filter: ChatUserFilter) -> [ChatWireUser] {
        var writers = filter == .active ? Set(room.lines.map(\.user)) : []
        // Who signs the note is in no line.
        if filter == .active, let note = room.note(before: nil, date: clock()) { writers.insert(note.user) }
        return room.users.filter { user in
            switch filter {
            case .all: true
            case .active: user.presence == .online || writers.contains(user.id)
            case .online: user.presence == .online
            }
        }
        .map { ChatWireUser(id: $0.id, nickname: $0.nickname, presence: $0.presence) }
    }

    /// - Parameter network: Where the question came from. The person at this computer has another address on each.
    private func userInfo(_ id: UInt32, on network: Int) -> ChatWireUserInfo? {
        guard let user = room.user(id) else { return nil }
        let home = networks[network].map { network in
            let address = network.socket.boundAddress
            return ChatNode(network: address.network, node: address.node)
        }
        return ChatWireUserInfo(
            nickname: user.nickname, presence: user.presence, lastActive: macTime(user.lastActive),
            sessions: room.sessions(of: id).map { session in
                let address = session.node ?? home
                return ChatWireUserInfo.Session(
                    network: address?.network ?? 0, node: UInt16(address?.node ?? 0), login: session.login
                )
            }
        )
    }

    // MARK: - Sending

    func macTime(_ date: Date) -> UInt32 { TimeLordEpoch.macSeconds(from: date, mode: .local, timeZone: timeZone) }

    func abandon(_ request: Question) { networks[request.network]?.responder.abandon(request.request) }

    func reply(_ data: Data, userBytes: UInt32 = 0, to request: Question) async {
        guard let packets = networks[request.network]?.responder.reply(
            to: request.request, userBytes: userBytes, payload: data, now: now()
        ) else { return }
        await send(packets, to: request)
    }

    private func send(_ packets: [Data], to request: Question) async {
        guard let socket = networks[request.network]?.socket else { return }
        let request = request.request
        try? await socket.sendReply(
            packets, to: request.requester, from: socket.boundAddress.socket, protocolType: DDPConstants.protocolATP,
            replyingTo: request.linkSource
        )
    }
}

extension ATPRequest {
    /// How much data fits in the packets that the requester has room for: those up to the first one that
    /// it does not ask for (Ch. 9 p. 9-10).
    var replySize: Int {
        max(1, (~packet.bitmapOrSeq).trailingZeroBitCount) * ATPPacketBuilder.maxUserData
    }
}

/// What people type.
public enum ChatText {
    /// Tells a message from something that someone does, which starts with `/me `.
    public static func parse(
        _ text: String, _ styles: ChatStyles = .plain
    ) -> (text: String, styles: ChatStyles, isAction: Bool) {
        guard text.hasPrefix("/me ") else { return (text, styles, false) }
        return (String(text.dropFirst(4)), styles.dropFirst(4), true)
    }
}
