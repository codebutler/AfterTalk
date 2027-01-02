// ChatClient.swift
// AfterTalkChat
//
// Takes part in a chat room of GlobalTalk Chat, whether a Mac or AfterTalk hosts it.
//
// References:
// - GlobalTalk Chat 1.2 (`GlobalTalk Chat ATP 2`): login, clock, user list, then one waiting request for
//   lines after the other. See GlobalTalkChatWire.swift for the packets.
// - Inside AppleTalk, Second Edition (1990), Chapter 9: AppleTalk Transaction Protocol
//   (at-least-once pp. 9-5 to 9-6, exactly-once pp. 9-6 to 9-8)

public import AppleTalkCore
public import Foundation
import TimeServer
import Utilities

/// A visit to a chat room.
///
/// ```swift
/// let client = ChatClient(io: io, socket: socket, room: address)
/// let lines = try await client.join(as: "Ada")
/// try await client.send("Hello")
/// for try await line in lines { print(line.summary) }
/// await client.leave()
/// ```
public actor ChatClient {
    /// What this client tells a room in place of a Mac model.
    public static let machineName = "AfterTalk"

    let channel: ATPRequestChannel
    let room: AppleTalkAddress
    private let timeZone: TimeZone

    var roomVisit: RoomVisit?
    private var login: ChatLogin?
    private var session: ChatLoginReply?
    private var usersByID: [UInt32: ChatWireUser] = [:]
    /// The time of this computer minus the room's.
    private var clockOffset: TimeInterval = 0
    private var lastLine: UInt32 = 0
    /// The line with the number ``lastLine``, to recognize the same history after a new login.
    private var lastWireLine: ChatWireLine?
    private var reader: Task<Void, Never>?

    /// - Parameters:
    ///   - io: An open transport that nothing else reads from. The client does not close it.
    ///   - socket: The socket to send from.
    ///   - room: The address from the room's NBP name.
    public init(io: any AppleTalkDatagramIO, socket: UInt8, room: AppleTalkAddress, timeZone: TimeZone = .current) {
        self.channel = ATPRequestChannel(io: io, socket: socket)
        self.room = room
        self.timeZone = timeZone
    }

    /// Everyone the room has told about, by nickname.
    public var users: [ChatWireUser] {
        usersByID.values.sorted { ($0.nickname.lowercased(), $0.id) < ($1.nickname.lowercased(), $1.id) }
    }

    /// Enters the room.
    ///
    /// - Returns: The history, then each new line. It ends with an error when the room does not answer any
    ///   more, and without one after ``leave()``.
    /// - Throws: ``ChatServerError/invalidNickname``, ``ChatErrorCode`` if the room refuses, ``ATPRequesterError/timeout`` if it does not answer.
    public func join(as nickname: String, zone: String = "") async throws -> AsyncThrowingStream<ChatLine, any Error> {
        let nickname = try ChatServerConfiguration.checked(nickname: nickname)
        let login = ChatLogin(nickname: nickname, zone: zone, machineName: Self.machineName)
        self.login = login
        try await logIn(login)
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: ChatLine.self)
        reader?.cancel()
        reader = Task { [weak self] in
            do {
                while !Task.isCancelled, let lines = try await self?.nextLines() {
                    for line in lines { continuation.yield(line) }
                }
                continuation.finish()
            } catch {
                continuation.finish(throwing: Task.isCancelled ? nil : error)
            }
        }
        return stream
    }

    /// Writes something. A text that starts with `/me ` tells what the user does. The room sends it back as
    /// a line.
    public func send(_ text: String) async throws {
        let (text, _, isAction) = ChatText.parse(text)
        let clean = try ChatRoom.message(text)
        // The names of emoji, which the room gets, are longer than the emoji.
        guard MacRomanCodec.encodeWithReplacement(EmojiNames.spellOut(clean)).count <= GlobalTalkChat.maxTextLength else {
            throw ChatServerError.messageTooLong
        }
        guard let session else { throw ChatErrorCode.session }
        // Exactly once, so that a lost answer does not make the message appear twice (Ch. 9 pp. 9-6 to 9-8).
        try ChatReply.check(try await request(
            .message(session: session.session, isAction: isAction, text: clean), exactlyOnce: true,
            retries: .init(interval: .seconds(4), attempts: 4)
        ))
    }

    /// Asks where someone is logged in and when they last wrote something.
    public func info(about user: UInt32) async throws -> ChatWireUserInfo {
        guard let session else { throw ChatErrorCode.session }
        return try ChatReply.readUserInfo(try await request(.userInfo(session: session.session, user: user), exactlyOnce: true))
    }

    /// Says goodbye and ends the stream of lines.
    public func leave() async {
        reader?.cancel()
        reader = nil
        if let visit = roomVisit {
            roomVisit = nil
            _ = try? await askRoom(6, visit.header, retries: .init(interval: .seconds(1), attempts: 2))
        }
        if let session {
            self.session = nil
            _ = try? await request(.logout(session: session.session), retries: .init(interval: .seconds(1), attempts: 2))
        }
        await channel.close()
    }

    // MARK: - Private

    private func logIn(_ login: ChatLogin) async throws {
        let reply = try ChatReply.readLogin(try await request(.login(login), exactlyOnce: true))
        session = reply
        let clock = try ChatReply.readTime(try await request(.time))
        clockOffset = Date().timeIntervalSince(date(clock))
        try await readUsers(reply.session)
    }

    private func readUsers(_ session: UInt32) async throws {
        // The answer can take several packets. Exactly once, so that a repeat after a loss brings the missing
        // ones of the same answer (Ch. 9 pp. 9-6 to 9-8), not a new answer.
        let users = try ChatReply.readUsers(try await request(.users(session: session, filter: .active), exactlyOnce: true))
        usersByID = Dictionary(users.map { ($0.id, $0) }) { first, _ in first }
    }

    /// Waits for new lines. Empty if there was none for a while.
    private func nextLines() async throws -> [ChatLine] {
        guard let session, let login else { throw ChatErrorCode.session }
        // Without retries inside: each request is a new one, and the room drops the last.
        let patience = Duration.seconds(Int(session.pollTimeout) + 2)
        let wire: [ChatWireLine]
        do {
            do {
                wire = try ChatReply.readLines(try await request(
                    .lines(session: session.session, waits: true, after: lastLine), retries: .init(interval: patience, attempts: 1)
                ))
            } catch ATPRequesterError.timeout {
                // Packets get lost. If the room is gone, this fails as well.
                try ChatReply.check(try await request(.keepAlive(session: session.session)))
                return []
            }
        } catch ChatErrorCode.session {
            // The room started again, or did not hear from this computer for too long.
            try await logIn(login)
            if try await !isSameHistory() { lastLine = 0 }
            return []
        }
        let isHistory = lastLine == 0
        // Someone can have come or gone between the login and the history, so the list is read again after it.
        if isHistory || wire.contains(where: { usersByID[$0.user] == nil && !$0.isPresence }) {
            try await readUsers(session.session)
        }
        var lines: [ChatLine] = []
        for line in wire where line.id > lastLine {
            lastLine = line.id
            lastWireLine = line
            let event: ChatLine.Event
            var nickname = usersByID[line.user]?.nickname ?? "?"
            switch line.event {
            case .message: event = .message
            case .action: event = .action
            case .presence(let presence):
                event = .presence(presence)
                nickname = ChatRoom.clean(line.text, limit: 32)
                // The user list is newer than the history.
                if !isHistory { usersByID[line.user] = ChatWireUser(id: line.user, nickname: nickname, presence: presence) }
            }
            lines.append(ChatLine(
                id: line.id, date: date(line.time).addingTimeInterval(clockOffset), event: event, user: line.user,
                nickname: nickname, text: event == .message || event == .action ? line.text : ""
            ))
        }
        return lines
    }

    /// Whether the room still has the last line that this client got. A room that started again counts its
    /// lines from the beginning.
    private func isSameHistory() async throws -> Bool {
        guard let session, let lastWireLine else { return false }
        let lines = try ChatReply.readLines(try await request(
            .lines(session: session.session, waits: false, after: lastWireLine.id - 1), exactlyOnce: true
        ))
        return lines.first == lastWireLine
    }

    /// A time of the room, before the difference between the clocks is taken into account.
    func date(_ seconds: UInt32) -> Date {
        TimeLordEpoch.date(fromMacSeconds: seconds, mode: .local, timeZone: timeZone)
    }

    private func request(
        _ request: ChatRequest, exactlyOnce: Bool = false,
        retries: ATPRequestChannel.Retries = .init(interval: .seconds(3), attempts: 3)
    ) async throws -> Data {
        try await channel.request(
            request.encoded(), userBytes: GlobalTalkChat.userBytes, to: room, exactlyOnce: exactlyOnce, retries: retries
        )
    }
}

extension ChatWireLine {
    var isPresence: Bool { if case .presence = event { true } else { false } }
}
