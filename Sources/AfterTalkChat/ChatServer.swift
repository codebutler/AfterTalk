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

private let chatLogger = Logger(label: "com.codebutler.aftertalk.chat")

/// Why a room can't be opened or used.
public enum ChatServerError: Error, Sendable, Equatable, LocalizedError {
    case invalidRoomName
    case invalidNickname
    /// Nobody at this computer has a nickname in the room.
    case noNickname
    case notRunning
    case emptyMessage

    public var errorDescription: String? {
        switch self {
        case .invalidRoomName:
            "A room name has 1 to \(GlobalTalkChat.maxRoomNameLength) characters of the Mac's character set, and none of = : @ * ≈."
        case .invalidNickname:
            "A nickname has 1 to \(GlobalTalkChat.maxNicknameLength) characters of the Mac's character set."
        case .noNickname: "Set a nickname to write in the room from this computer."
        case .notRunning: "The chat room is not open."
        case .emptyMessage: "The message is empty."
        }
    }
}

/// How to run a ``ChatServer``. Shared by the command line, the daemon and Claude's tools.
public struct ChatServerConfiguration: Sendable, Equatable {
    /// Below the dynamic sockets, for a transport that has only one server.
    public static let defaultStandaloneSocket: UInt8 = 205

    public let roomName: String
    public let zone: String
    /// The name of the person at this computer. Without one, this computer only hosts the room.
    public let nickname: String?
    /// The DDP socket. `nil` for ``defaultStandaloneSocket``, or a free one on a shared node.
    public let socket: UInt8?
    public var limits = ChatRoom.Limits()
    /// How long a request for lines waits for a new one. The client gives up two seconds later.
    public var pollTimeout: Duration = .seconds(7)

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

    /// The name for a room when none is given: that of this computer.
    public static func defaultRoomName() -> String {
        let name = TimeLordServerConfiguration.defaultServerName()
        return (try? ChatServerConfiguration(roomName: name))?.roomName ?? "AfterTalk"
    }
}

/// What happens in a ``ChatServer``.
public enum ChatServerEvent: Sendable, Equatable {
    case started(address: AppleTalkAddress)
    /// Someone wrote something, came or went.
    case line(ChatLine)
    case stopped
}

/// Where a room is on one network.
public struct ChatNetwork: Sendable, Equatable {
    public let interface: String
    public let address: AppleTalkAddress

    public init(interface: String, address: AppleTalkAddress) {
        self.interface = interface
        self.address = address
    }
}

/// The state of a ``ChatServer``.
public struct ChatServerSnapshot: Sendable, Equatable {
    public let isRunning: Bool
    public let roomName: String
    public let zone: String
    public let nickname: String?
    /// Where Macs find the room, the network that was added first comes first.
    public let networks: [ChatNetwork]
    public let startedAt: Date?
    public let users: [ChatUser]
    /// Where people are logged in, the first ones first.
    public let sessions: [ChatSession]
    /// How many Macs are logged in.
    public let sessionCount: Int
    /// How many messages people wrote since the start.
    public let messageCount: Int
    public let lines: [ChatLine]

    public var boundAddress: AppleTalkAddress? { networks.first?.address }

    /// The state of a room that was opened at `startedAt`, or is closed if that is `nil`.
    public init(
        configuration: ChatServerConfiguration, room: ChatRoom, nickname: String?,
        networks: [ChatNetwork], startedAt: Date?, messageCount: Int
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
    }
}

/// A chat room for GlobalTalk Chat.
///
/// It registers `<room>:GlobalTalk Chat ATP 2@<zone>` and answers the requests of that program. A
/// client's request for lines is only answered when there is a new one or ``ChatServerConfiguration/pollTimeout``
/// is over, so new messages arrive at once.
///
/// One room can be on several networks, see ``open()`` and ``addNetwork(io:interface:)``. People on all of
/// them talk to each other. AppleTalk itself is not passed on between the networks.
public actor ChatServer {
    /// One network on which Macs find the room.
    private struct Network {
        let interface: String
        let link: AppleTalkServerLink
        let socket: any AppleTalkServerSocket
        /// Repeats get the first reply again, whose packets fit the ones that the client already has. A
        /// lost reply to a login must not open a second session either.
        var responder = ATPResponder(atLeastOnceHold: .seconds(30))
        var reader: Task<Void, Never>?
        /// The Macs here also find the room through an earlier network, so this one does not show it.
        var isHidden = false
        /// Lookups since the earlier network was last seen from here.
        var lookupsWithoutCopy = 0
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
    /// The network that ``start()`` opens.
    private let ownLink: (link: AppleTalkServerLink, interface: String)?
    private let socketNumber: UInt8?
    let clock: @Sendable () -> Date
    let now: @Sendable () -> ContinuousClock.Instant
    let sleep: @Sendable (Duration) async throws -> Void
    private let timeZone: TimeZone
    private let onEvent: (@Sendable (ChatServerEvent) async -> Void)?

    /// By number. A number is not used again, so a session never moves to another network.
    private var networks: [Int: Network] = [:]
    /// Networks that are still being opened.
    private var opening: [Int: (link: AppleTalkServerLink, interface: String)] = [:]
    private var nextNetwork = 0
    private var startedAt: Date?
    private var sweep: Task<Void, Never>?
    private var sweeps = 0
    private var isStarting = false
    /// Goes up with each start and stop, so that a start notices a stop that came meanwhile.
    private var generation = 0

    var room: ChatRoom
    /// For the Macs with AfterTalk Chat.
    var desk = RoomDesk()
    private var ownSession: UInt32?
    private var messageCount = 0
    /// By session. One each: a client has one request for lines at a time.
    private var polls: [UInt32: Poll] = [:]
    /// The last line sent to clients of protocol version 1, which do not tell.
    private var sentLines: [UInt32: UInt32] = [:]
    private var reportedLine: UInt32 = 0

    /// A room without a network. Call ``open()`` and then ``addNetwork(io:interface:)``.
    public init(configuration: ChatServerConfiguration, onEvent: (@Sendable (ChatServerEvent) async -> Void)? = nil) {
        self.init(
            link: nil, socketNumber: configuration.socket ?? ChatServerConfiguration.defaultStandaloneSocket,
            configuration: configuration, onEvent: onEvent
        )
    }

    /// A room on a node that is running already.
    public init(
        node: any AppleTalkSocketSource,
        configuration: ChatServerConfiguration,
        onEvent: (@Sendable (ChatServerEvent) async -> Void)? = nil
    ) {
        self.init(link: .shared(node), socketNumber: configuration.socket, configuration: configuration, onEvent: onEvent)
    }

    /// A room on a transport that nothing else reads from.
    public init(
        io: any AppleTalkDatagramIO,
        interface: String,
        localAddress: AppleTalkAddress? = nil,
        ownsIO: Bool = true,
        configuration: ChatServerConfiguration,
        onEvent: (@Sendable (ChatServerEvent) async -> Void)? = nil
    ) {
        self.init(
            link: AppleTalkServerLink(io: io, interface: interface, address: localAddress, ownsIO: ownsIO),
            socketNumber: configuration.socket ?? ChatServerConfiguration.defaultStandaloneSocket,
            interface: interface, configuration: configuration, onEvent: onEvent
        )
    }

    /// Lets tests control the time.
    init(
        link: AppleTalkServerLink?,
        socketNumber: UInt8?,
        interface: String = "",
        configuration: ChatServerConfiguration,
        clock: @escaping @Sendable () -> Date = { Date() },
        now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        timeZone: TimeZone = .current,
        onEvent: (@Sendable (ChatServerEvent) async -> Void)? = nil
    ) {
        self.ownLink = link.map { ($0, interface) }
        self.socketNumber = socketNumber
        self.configuration = configuration
        self.clock = clock
        self.now = now
        self.sleep = sleep
        self.timeZone = timeZone
        self.onEvent = onEvent
        self.room = ChatRoom(limits: configuration.limits)
    }

    // MARK: - Starting and stopping

    /// Opens the room on the network it was made with. The history starts empty.
    @discardableResult
    public func start() async throws -> AppleTalkAddress {
        if let address = listeningAddress { return address }
        guard !isStarting, let ownLink else { throw CancellationError() }
        isStarting = true
        generation += 1
        let start = generation
        defer { if generation == start { isStarting = false } }
        let (id, socket) = try await connect(ownLink.link, interface: ownLink.interface)
        openRoom()
        listen(id, on: socket, link: ownLink.link, interface: ownLink.interface)
        let address = socket.boundAddress
        await onEvent?(.started(address: address))
        await reportLines()
        return address
    }

    /// Opens the room without a network. The history starts empty.
    public func open() async {
        guard startedAt == nil else { return }
        generation += 1
        openRoom()
        await reportLines()
    }

    /// Lets the Macs on one more network into the open room.
    ///
    /// The transport is closed with the room, or when this fails.
    public func addNetwork(io: any AppleTalkDatagramIO, interface: String) async throws {
        try await add(AppleTalkServerLink(io: io, interface: interface), interface: interface)
    }

    /// Lets the Macs that reach `node` into the open room. The node stays open.
    public func addNetwork(node: any AppleTalkSocketSource, interface: String) async throws {
        try await add(.shared(node), interface: interface)
    }

    private func add(_ link: AppleTalkServerLink, interface: String) async throws {
        guard startedAt != nil else { throw ChatServerError.notRunning }
        let (id, socket) = try await connect(link, interface: interface)
        listen(id, on: socket, link: link, interface: interface)
        if networks.count > 1 { await lookForRoom(from: id) }
    }

    /// Leaves a network. The people on it leave the room.
    public func removeNetwork(interface: String) async {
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
    ) async throws -> (id: Int, socket: any AppleTalkServerSocket) {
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
        do {
            for name in names { try socket.registerNBPName(object: name.object, type: name.type, zone: name.zone) }
        } catch {
            await link.close(socket)
            throw error
        }
        return (id, socket)
    }

    private var name: NBPName {
        NBPName(object: configuration.roomName, type: GlobalTalkChat.nbpType, zone: configuration.zone)
    }

    /// For GlobalTalk Chat and for AfterTalk Chat, which ask for different types.
    private var names: [NBPName] {
        [name, NBPName(object: name.object, type: RoomProtocol.nbpType, zone: name.zone)]
    }

    private func listen(_ id: Int, on socket: any AppleTalkServerSocket, link: AppleTalkServerLink, interface: String) {
        networks[id] = Network(interface: interface, link: link, socket: socket)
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
        for session in room.sessions where session.node?.link == id {
            takePoll(session.id)
            sentLines[session.id] = nil
            room.logOut(session.id, date: clock())
        }
        // It may have been the one that the others hide behind.
        for other in networks.keys.sorted() where networks[other]?.isHidden == true {
            show(other)
            await lookForRoom(from: other)
        }
        await publish()
    }

    private func openRoom() {
        startedAt = clock()
        room = ChatRoom(limits: configuration.limits)
        desk = RoomDesk()
        reportedLine = 0
        messageCount = 0
        sweeps = 0
        if let nickname = configuration.nickname {
            ownSession = try? room.logIn(ChatLogin(nickname: nickname), from: nil, now: now(), date: clock()).session.id
        }
        sweep?.cancel()
        sweep = Task { [weak self, sleep] in
            while !Task.isCancelled {
                do { try await sleep(.seconds(5)) } catch { return }
                await self?.endSilentSessions()
                await self?.lookForCopies()
            }
        }
    }

    /// Closes the room. The clients notice when it stops answering.
    public func stop() async {
        generation += 1
        isStarting = false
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
        sentLines = [:]
        ownSession = nil
        for network in open { await network.link.close(network.socket) }
        for entry in unfinished { await entry.link.close(nil) }
        if open.isEmpty, unfinished.isEmpty, let ownLink { await ownLink.link.close(nil) }
        if wasOpen { await onEvent?(.stopped) }
    }

    /// Where the room is, or `nil` while it is on no network.
    public var listeningAddress: AppleTalkAddress? { places.first?.address }

    /// The networks that show the room, the first one first.
    private var places: [ChatNetwork] {
        networks.sorted { $0.key < $1.key }.filter { !$0.value.isHidden }
            .map { ChatNetwork(interface: $0.value.interface, address: $0.value.socket.boundAddress) }
    }

    /// The interfaces of all networks, also of those that do not show the room.
    public var interfaces: Set<String> { Set(networks.values.map(\.interface)) }

    public func snapshot() -> ChatServerSnapshot {
        ChatServerSnapshot(
            configuration: configuration, room: room,
            nickname: ownSession.flatMap { room.session($0, from: nil)?.login.nickname } ?? configuration.nickname,
            networks: places, startedAt: startedAt, messageCount: messageCount
        )
    }

    // MARK: - Networks that are connected

    // Two interfaces can lead to the same network, such as Wi-Fi and Ethernet. The room would then be in a
    // Mac's list twice. So each network looks for the room, and one that finds an earlier network's
    // address takes its own name back.

    private func lookForCopies() async {
        sweeps += 1
        guard networks.count > 1, sweeps % 3 == 0 else { return }
        for id in networks.keys.sorted() {
            if networks[id]?.isHidden == true {
                networks[id]?.lookupsWithoutCopy += 1
                if let network = networks[id], network.lookupsWithoutCopy > 3 { show(id) }
            }
            await lookForRoom(from: id)
        }
    }

    private func show(_ id: Int) {
        networks[id]?.isHidden = false
        try? networks[id]?.socket.replaceNBPNames(names)
    }

    /// Asks one network for the room (*Inside AppleTalk*, Ch. 7 pp. 7-9 to 7-10).
    private func lookForRoom(from id: Int) async {
        guard let socket = networks[id]?.socket else { return }
        let address = socket.boundAddress
        // Zone `*`: with a router in between each network lists the room in a zone of its own.
        let lookup = NBPBuilder.lookupPacket(
            object: name.object, type: name.type, zone: "*", id: UInt8.random(in: 1...255), address: address
        )
        try? await socket.sendDDP(
            destination: AppleTalkAddress(network: 0, node: 0xFF, socket: NBPConstants.nisSocket),
            sourceSocket: address.socket, protocolType: DDPConstants.protocolNBP, payload: lookup
        )
    }

    private func foundRooms(_ tuples: [NBPTuple], from id: Int) {
        guard let network = networks[id] else { return }
        let own = network.socket.boundAddress
        let earlier = networks.filter { $0.key < id && !$0.value.isHidden }.map(\.value.socket.boundAddress)
        let isCopy = tuples.contains { tuple in
            let address = AppleTalkAddress(network: tuple.network, node: tuple.node, socket: tuple.socket)
            return address != own && earlier.contains(address)
                && AppleTalkNameCodec.equalsCaseInsensitive(tuple.object, name.object)
        }
        guard isCopy else { return }
        networks[id]?.lookupsWithoutCopy = 0
        guard !network.isHidden else { return }
        networks[id]?.isHidden = true
        try? network.socket.replaceNBPNames([])
    }

    /// Lets the person at this computer into the room, or gives them another nickname.
    ///
    /// - Throws: ``ChatServerError/invalidNickname`` or ``ChatServerError/notRunning``.
    public func enter(as nickname: String) async throws {
        let nickname = try ChatServerConfiguration.checked(nickname: nickname)
        guard startedAt != nil else { throw ChatServerError.notRunning }
        let old = ownSession
        let (session, ended) = try logInHost(as: nickname)
        ownSession = session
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

    /// Takes the person at this computer out of the room, which stays open.
    public func leave() async {
        guard let session = ownSession else { return }
        ownSession = nil
        room.logOut(session, date: clock())
        await publish()
    }

    /// Writes something as the person at this computer. A text that starts with `/me ` tells what they do.
    public func post(_ text: String) async throws {
        guard startedAt != nil else { throw ChatServerError.notRunning }
        guard let ownSession else { throw ChatServerError.noNickname }
        try write(text, in: ownSession)
        await publish()
    }

    /// Writes something as the person at this computer, who comes in only for this message if they are not
    /// in the room.
    public func post(_ text: String, visitingAs nickname: String) async throws {
        guard ownSession == nil else { return try await post(text) }
        let nickname = try ChatServerConfiguration.checked(nickname: nickname)
        guard startedAt != nil else { throw ChatServerError.notRunning }
        guard !ChatRoom.clean(ChatText.parse(text).text, limit: GlobalTalkChat.maxTextLength).isEmpty else {
            throw ChatServerError.emptyMessage
        }
        // In one step, so that a window that enters the room meanwhile can't get in between.
        let (session, ended) = try logInHost(as: nickname)
        let result = Result { try write(text, in: session) }
        room.logOut(session, date: clock())
        await dismiss(ended)
        await publish()
        try result.get()
    }

    private func write(_ text: String, in session: UInt32) throws {
        let (text, isAction) = ChatText.parse(text)
        do {
            try room.post(text, isAction: isAction, in: session, now: now(), date: clock())
        } catch .empty {
            throw ChatServerError.emptyMessage
        } catch {
            throw ChatServerError.notRunning
        }
    }

    // MARK: - Requests

    private func receive(_ datagram: AppleTalkDatagram, from network: Int) async {
        if datagram.protocolType == DDPConstants.protocolNBP {
            return foundRooms(NBPParser.parseLookupReply(datagram.payload), from: network)
        }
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
                room.keepAlive(id, now: now())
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
                guard let info = userInfo(user) else { throw .parameters }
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
            case .full, .session, .empty: await reply(ChatReply.error(.parameters), to: request)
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
        let lines = room.lines(after: after).map { line in
            let event: ChatWireLine.Event = switch line.event {
            case .message: .message
            case .action: .action
            case .presence(let presence): .presence(presence)
            }
            var text = line.text
            if case .presence = line.event { text = line.nickname }
            return ChatWireLine(id: line.id, time: macTime(line.date), event: event, user: line.user, text: text)
        }
        let (data, last) = ChatReply.lines(lines, newest: after == 0, limit: request.replySize)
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
    }

    private func reportLines() async {
        for line in room.lines(after: reportedLine) where line.id > reportedLine {
            reportedLine = line.id
            switch line.event {
            case .message, .action: messageCount += 1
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
        desk.forgetOldVisits(now: now())
        for id in networks.keys { networks[id]?.responder.removeExpired(now: now()) }
        await publish()
    }

    // MARK: - Users

    private func users(_ filter: ChatUserFilter) -> [ChatWireUser] {
        let writers = filter == .active ? Set(room.lines.map(\.user)) : []
        return room.users.filter { user in
            switch filter {
            case .all: true
            case .active: user.presence == .online || writers.contains(user.id)
            case .online: user.presence == .online
            }
        }
        .map { ChatWireUser(id: $0.id, nickname: $0.nickname, presence: $0.presence) }
    }

    private func userInfo(_ id: UInt32) -> ChatWireUserInfo? {
        guard let user = room.user(id) else { return nil }
        return ChatWireUserInfo(
            nickname: user.nickname, presence: user.presence, lastActive: macTime(user.lastActive),
            sessions: room.sessions(of: id).map { session in
                let address = session.node ?? listeningAddress.map { ChatNode(network: $0.network, node: $0.node) }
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
    public static func parse(_ text: String) -> (text: String, isAction: Bool) {
        guard text.hasPrefix("/me ") else { return (text, false) }
        return (String(text.dropFirst(4)), true)
    }
}
