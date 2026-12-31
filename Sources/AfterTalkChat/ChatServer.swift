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

/// The state of a ``ChatServer``.
public struct ChatServerSnapshot: Sendable, Equatable {
    public let isRunning: Bool
    public let roomName: String
    public let zone: String
    public let nickname: String?
    public let boundAddress: AppleTalkAddress?
    public let startedAt: Date?
    public let users: [ChatUser]
    /// How many Macs are logged in.
    public let sessionCount: Int
    /// How many messages people wrote since the start.
    public let messageCount: Int
    public let lines: [ChatLine]
}

/// A chat room for GlobalTalk Chat.
///
/// It registers `<room>:GlobalTalk Chat ATP 2@<zone>` and answers the requests of that program. A
/// client's request for lines is only answered when there is a new one or ``ChatServerConfiguration/pollTimeout``
/// is over, so new messages arrive at once.
public actor ChatServer {
    /// A request for lines that waits for a new one.
    private struct Poll {
        let request: ATPRequest
        let after: UInt32
        let timer: Task<Void, Never>
    }

    public let configuration: ChatServerConfiguration
    private let link: AppleTalkServerLink
    private let socketNumber: UInt8?
    private let clock: @Sendable () -> Date
    private let now: @Sendable () -> ContinuousClock.Instant
    private let sleep: @Sendable (Duration) async throws -> Void
    private let timeZone: TimeZone
    private let onEvent: (@Sendable (ChatServerEvent) async -> Void)?

    private var socket: (any AppleTalkServerSocket)?
    private var startedAt: Date?
    private var tasks: [Task<Void, Never>] = []
    /// Repeats get the first reply again, whose packets fit the ones that the client already has. A lost
    /// reply to a login must not open a second session either.
    private var responder = ATPResponder(atLeastOnceHold: .seconds(30))
    private var isStarting = false
    /// Goes up with each start and stop, so that a start notices a stop that came meanwhile.
    private var generation = 0

    private var room: ChatRoom
    private var ownSession: UInt32?
    private var messageCount = 0
    /// By session. One each: a client has one request for lines at a time.
    private var polls: [UInt32: Poll] = [:]
    /// The last line sent to clients of protocol version 1, which do not tell.
    private var sentLines: [UInt32: UInt32] = [:]
    private var reportedLine: UInt32 = 0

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
            configuration: configuration, onEvent: onEvent
        )
    }

    /// Lets tests control the time.
    init(
        link: AppleTalkServerLink,
        socketNumber: UInt8?,
        configuration: ChatServerConfiguration,
        clock: @escaping @Sendable () -> Date = { Date() },
        now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        timeZone: TimeZone = .current,
        onEvent: (@Sendable (ChatServerEvent) async -> Void)? = nil
    ) {
        self.link = link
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

    /// Opens the room. The history starts empty.
    @discardableResult
    public func start() async throws -> AppleTalkAddress {
        if let socket { return socket.boundAddress }
        guard !isStarting else { throw CancellationError() }
        isStarting = true
        generation += 1
        let start = generation
        defer { if generation == start { isStarting = false } }

        let socket = try await link.open(socket: socketNumber)
        guard generation == start else {
            // `stop()` came meanwhile and has closed what this server owns.
            await socket.close()
            throw CancellationError()
        }
        do {
            try socket.registerNBPName(object: configuration.roomName, type: GlobalTalkChat.nbpType, zone: configuration.zone)
        } catch {
            await link.close(socket)
            throw error
        }
        self.socket = socket
        startedAt = clock()
        room = ChatRoom(limits: configuration.limits)
        reportedLine = 0
        messageCount = 0
        if let nickname = configuration.nickname {
            ownSession = try? room.logIn(ChatLogin(nickname: nickname), from: nil, now: now(), date: clock()).session.id
        }
        tasks = [
            Task { [weak self] in
                // Ends when the socket closes.
                while !Task.isCancelled, let datagram = try? await socket.readDDP() {
                    await self?.receive(datagram)
                }
            },
            Task { [weak self, sleep] in
                while !Task.isCancelled {
                    do { try await sleep(.seconds(5)) } catch { return }
                    await self?.endSilentSessions()
                }
            },
        ]
        let address = socket.boundAddress
        chatLogger.info("Chat room open on \(address.network).\(address.node).\(address.socket)")
        await onEvent?(.started(address: address))
        await reportLines()
        return address
    }

    /// Closes the room. The clients notice when it stops answering.
    public func stop() async {
        generation += 1
        isStarting = false
        let open = socket
        socket = nil
        startedAt = nil
        for task in tasks { task.cancel() }
        tasks = []
        for poll in polls.values { poll.timer.cancel() }
        polls = [:]
        sentLines = [:]
        ownSession = nil
        responder.removeAll()
        await link.close(open)
        if open != nil { await onEvent?(.stopped) }
    }

    /// Where the room is, or `nil` while it is closed.
    public var listeningAddress: AppleTalkAddress? { socket?.boundAddress }

    public func snapshot() -> ChatServerSnapshot {
        ChatServerSnapshot(
            isRunning: socket != nil, roomName: configuration.roomName, zone: configuration.zone,
            nickname: configuration.nickname, boundAddress: socket?.boundAddress, startedAt: startedAt,
            users: socket == nil ? [] : room.users, sessionCount: room.sessions.count { $0.node != nil },
            messageCount: messageCount, lines: room.lines
        )
    }

    /// Writes something as the person at this computer. A text that starts with `/me ` tells what they do.
    public func post(_ text: String) async throws {
        guard socket != nil else { throw ChatServerError.notRunning }
        guard let ownSession else { throw ChatServerError.noNickname }
        let (text, isAction) = ChatText.parse(text)
        do {
            try room.post(text, isAction: isAction, in: ownSession, now: now(), date: clock())
        } catch .empty {
            throw ChatServerError.emptyMessage
        } catch {
            throw ChatServerError.notRunning
        }
        await publish()
    }

    // MARK: - Requests

    private func receive(_ datagram: AppleTalkDatagram) async {
        switch responder.receive(datagram, now: now()) {
        case .request(let request):
            guard request.packet.userBytes == GlobalTalkChat.userBytes else { return responder.abandon(request) }
            await answer(request)
        case .repeated(let request, let packets): await send(packets, to: request)
        case nil: break
        }
    }

    private func answer(_ request: ATPRequest) async {
        let data = request.packet.payload
        let node = ChatNode(network: request.requester.network, node: request.requester.node)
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

    private func logIn(_ login: ChatLogin, from node: ChatNode, _ request: ATPRequest) async {
        let sessionTimeout = UInt16(clamping: configuration.limits.sessionTimeout.components.seconds)
        let pollTimeout = UInt16(clamping: configuration.pollTimeout.components.seconds)
        guard login.protocolVersion <= GlobalTalkChat.currentVersion else {
            await reply(ChatReply.tooNew(sessionTimeout: sessionTimeout, pollTimeout: pollTimeout), to: request)
            return
        }
        guard login.protocolVersion >= 1 else { return await reply(ChatReply.error(.parameters), to: request) }
        do throws(ChatRoom.Problem) {
            let (session, ended) = try room.logIn(login, from: node, now: now(), date: clock())
            for id in ended {
                sentLines[id] = nil
                if let poll = takePoll(id) { await reply(ChatReply.error(.session), to: poll.request) }
            }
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
            case .tooFast: responder.abandon(request)
            case .full, .session, .empty: await reply(ChatReply.error(.parameters), to: request)
            }
        }
    }

    // MARK: - Lines

    private func lines(for session: UInt32, after: UInt32, waits: Bool, _ request: ATPRequest) async {
        // The client has given up on its last request.
        endPoll(session)
        if room.lines(after: after).isEmpty, waits {
            let timer = Task { [weak self, sleep, configuration] in
                do { try await sleep(configuration.pollTimeout) } catch { return }
                await self?.pollTimedOut(session, request.id)
            }
            polls[session] = Poll(request: request, after: after, timer: timer)
        } else {
            await sendLines(to: session, after: after, request)
        }
    }

    private func sendLines(to session: UInt32, after: UInt32, _ request: ATPRequest) async {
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
        guard let poll = polls[session], poll.request.id == request else { return }
        polls[session] = nil
        await sendLines(to: session, after: poll.after, poll.request)
    }

    private func takePoll(_ session: UInt32) -> Poll? {
        guard let poll = polls.removeValue(forKey: session) else { return nil }
        poll.timer.cancel()
        return poll
    }

    /// Forgets a waiting request without an answer.
    private func endPoll(_ session: UInt32) {
        if let poll = takePoll(session) { responder.abandon(poll.request) }
    }

    /// Sends new lines to everyone who waits for them, and tells the owner of this server.
    private func publish() async {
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
        responder.removeExpired(now: now())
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
                let address = session.node ?? socket.map { ChatNode(network: $0.boundAddress.network, node: $0.boundAddress.node) }
                return ChatWireUserInfo.Session(
                    network: address?.network ?? 0, node: UInt16(address?.node ?? 0), login: session.login
                )
            }
        )
    }

    // MARK: - Sending

    private func macTime(_ date: Date) -> UInt32 { TimeLordEpoch.macSeconds(from: date, mode: .local, timeZone: timeZone) }

    private func reply(_ data: Data, to request: ATPRequest) async {
        await send(responder.reply(to: request, userBytes: 0, payload: data, now: now()), to: request)
    }

    private func send(_ packets: [Data], to request: ATPRequest) async {
        guard let socket else { return }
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
