// ChatRoom.swift
// AfterTalkChat
//
// The state of one chat room: who is in it and what was said. It knows nothing about packets, so that
// other ways to reach a room can be added beside GlobalTalk Chat's protocol.

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
import AppleTalkCore
import Utilities

/// One line of a room's history.
public struct ChatLine: Sendable, Equatable, Identifiable {
    public enum Event: Sendable, Equatable {
        case message
        /// What someone does, written as `/me waves`. The text is only `waves`.
        case action
        /// Someone came or went. There is no text.
        case presence(ChatPresence)
    }

    /// Starts at 1 and goes up from line to line. A number is left out for each message to one person
    /// (``ChatRoom/whisper(_:in:now:date:)``).
    public let id: UInt32
    public let date: Date
    public let event: Event
    public let user: UInt32
    public let nickname: String
    public let text: String

    public init(id: UInt32, date: Date, event: Event, user: UInt32, nickname: String, text: String = "") {
        self.id = id
        self.date = date
        self.event = event
        self.user = user
        self.nickname = nickname
        self.text = text
    }

    /// The line as people read it, without its time.
    public var summary: String {
        switch event {
        case .message: "\(nickname): \(text)"
        case .action: "* \(nickname) \(text)"
        case .presence(.online): "\(nickname) joined"
        case .presence(.offline): "\(nickname) left"
        case .presence(.timedOut): "\(nickname) left (connection lost)"
        }
    }
}

/// Someone who is or was in the room.
public struct ChatUser: Sendable, Equatable, Identifiable {
    /// Below 65,536: GlobalTalk Chat keeps only 16 bits.
    public let id: UInt32
    public internal(set) var nickname: String
    public internal(set) var presence: ChatPresence
    /// When the user last came or wrote something.
    public internal(set) var lastActive: Date
}

/// A Mac on which someone uses the room.
public struct ChatNode: Sendable, Hashable {
    public let network: UInt16
    public let node: UInt8
    /// Which of the server's networks it is on. Numbers repeat on networks that are not connected.
    public let link: Int

    public init(network: UInt16, node: UInt8, link: Int = 0) {
        self.network = network
        self.node = node
        self.link = link
    }
}

/// One login. A user who logs in on two Macs has two.
public struct ChatSession: Sendable, Equatable, Identifiable {
    /// A random number, so that nobody can guess the session of someone else.
    public let id: UInt32
    public let user: UInt32
    /// Where the session was opened, or `nil` for someone at this computer. Requests from elsewhere are
    /// refused, because a session number is sent in the clear.
    public let node: ChatNode?
    public let login: ChatLogin
    var lastSeen: ContinuousClock.Instant
    /// Whether the client has used its number. Only then is the user in the room: the number went to the
    /// address that the login came from, so a login with a false sender address never gets this far.
    var isConfirmed: Bool
}

/// The people and the history of one room.
///
/// People with the same nickname are the same user, whatever the case of the letters, as in GlobalTalk
/// Chat: a Mac that crashed can come back under its name at once. The room tells the others about the
/// first login and the last logout of a user.
public struct ChatRoom: Sendable {
    /// What one room holds and allows. Everyone on the network can log in, so all of it is bounded.
    public struct Limits: Sendable, Equatable {
        /// How many lines the history keeps. A client of GlobalTalk Chat takes a jump back by more than
        /// 500 as a sign that the room started again.
        public var lines = 500
        /// How many users fit in one reply, with the ones who left and are still in the history.
        public var users = GlobalTalkChat.maxUsers
        public var sessionsPerNode = 4
        /// How many clients may be between their login and their next request, and how long each has for it.
        /// A new one takes the place of the oldest. GlobalTalk Chat sends its next request at once.
        public var newcomers = 16
        public var newcomerTimeout: Duration = .seconds(15)
        /// How long a silent client stays.
        public var sessionTimeout: Duration = .seconds(90)
        /// How many messages and logins one Mac may send at once, and how long until it may send one more.
        public var burst = 5
        public var interval: Duration = .seconds(1)

        public init() {}
    }

    /// Why the room refused something.
    public enum Problem: Error, Sendable, Equatable {
        /// Empty, or in use at this computer.
        case nickname
        /// Not logged in, or not from this Mac.
        case session
        /// Empty or too long.
        case text(ChatServerError)
        case tooFast
        case full
    }

    /// The messages and logins that one Mac may still send. It fills up with time (a token bucket).
    private struct Allowance {
        var tokens: Double
        var updated: ContinuousClock.Instant
    }

    public let limits: Limits
    /// By number.
    private var usersByID: [UInt32: ChatUser] = [:]
    private var sessionsByID: [UInt32: ChatSession] = [:]
    private var allowances: [ChatNode: Allowance] = [:]
    private var nextLine: UInt32 = 1
    private var nextUser: UInt32 = 1
    /// Oldest first.
    public private(set) var lines: [ChatLine] = []

    public init(limits: Limits = Limits()) { self.limits = limits }

    // MARK: - Looking

    /// Everyone who is in the room or in its history, by nickname.
    public var users: [ChatUser] {
        let inHistory = Set(lines.map(\.user))
        return usersByID.values.filter { $0.presence == .online || inHistory.contains($0.id) }.sorted { ($0.nickname.lowercased(), $0.id) < ($1.nickname.lowercased(), $1.id) }
    }

    public var sessions: [ChatSession] { sessionsByID.values.filter(\.isConfirmed) }
    /// The sessions over one of the server's networks, also those of newcomers.
    func sessions(onLink link: Int) -> [ChatSession] { sessionsByID.values.filter { $0.node?.link == link } }
    public func user(_ id: UInt32) -> ChatUser? { usersByID[id] }
    public func sessions(of user: UInt32) -> [ChatSession] {
        sessionsByID.values.filter { $0.user == user && $0.isConfirmed }.sorted { $0.id < $1.id }
    }

    /// The lines after the one with this number.
    public func lines(after id: UInt32) -> ArraySlice<ChatLine> {
        var start = lines.endIndex
        while start > lines.startIndex, lines[start - 1].id > id { start -= 1 }
        return lines[start...]
    }

    /// The number of the newest line or message to one person, or 0.
    var lastNumber: UInt32 { nextLine - 1 }

    /// The session, if `node` may use it.
    public func session(_ id: UInt32, from node: ChatNode?) -> ChatSession? {
        guard let session = sessionsByID[id], session.node == node else { return nil }
        return session
    }

    // MARK: - Coming and going

    /// Lets someone in. Whoever comes over the network is only seen after ``keepAlive(_:now:date:)``, the
    /// first use of the session.
    ///
    /// - Returns: The new session, and the ones that had to end for it. A Mac that has too many loses the
    ///   one that was silent for longest: after a crash its old sessions are still there. The person at this
    ///   computer (`node` is `nil`) takes the nickname from whoever uses it on the network, because two
    ///   people with one name could not be told apart.
    public mutating func logIn(
        _ login: ChatLogin, from node: ChatNode?, now: ContinuousClock.Instant = .now, date: Date
    ) throws(Problem) -> (session: ChatSession, ended: [UInt32]) {
        let nickname = Self.clean(login.nickname, limit: GlobalTalkChat.maxNicknameLength)
        guard !nickname.isEmpty else { throw .nickname }
        let known = usersByID.values.first { Self.isSameName($0.nickname, nickname) }
        // Nobody else may speak as the person at this computer.
        if node != nil, let known, sessionsByID.values.contains(where: { $0.user == known.id && $0.node == nil }) {
            throw .nickname
        }
        try spend(node, now: now)

        var ended: [UInt32] = []
        if let node {
            // Newcomers first, so that logins that only claim to come from a Mac don't end its session.
            let here = sessionsByID.values.filter { $0.node == node }
                .sorted { ($0.isConfirmed ? 1 : 0, $0.lastSeen) < ($1.isConfirmed ? 1 : 0, $1.lastSeen) }
            for old in here.dropLast(max(0, limits.sessionsPerNode - 1)) {
                end(old.id, as: .offline, date: date)
                ended.append(old.id)
            }
        } else if let known {
            for other in sessionsByID.values where other.user == known.id && other.node != nil {
                end(other.id, as: .offline, date: date)
                ended.append(other.id)
            }
        }

        if node != nil {
            let newcomers = sessionsByID.values.filter { !$0.isConfirmed }.sorted { $0.lastSeen < $1.lastSeen }
            for old in newcomers.dropLast(max(0, limits.newcomers - 1)) {
                end(old.id, as: .offline, date: date)
                ended.append(old.id)
            }
        }

        let id: UInt32
        // Not `known`: the user may just have been forgotten with its session.
        if let known, usersByID[known.id] != nil {
            id = known.id
            if node == nil || known.presence != .online { usersByID[id]?.nickname = nickname }
        } else {
            ended += try makeRoomForUser()
            id = freeUserNumber()
            usersByID[id] = ChatUser(id: id, nickname: nickname, presence: .offline, lastActive: date)
        }
        var number = UInt32.random(in: 1...UInt32.max)
        while sessionsByID[number] != nil { number = .random(in: 1...UInt32.max) }
        let session = ChatSession(
            id: number, user: id, node: node, login: login, lastSeen: now, isConfirmed: node == nil
        )
        sessionsByID[number] = session
        usersByID[id]?.lastActive = date
        if session.isConfirmed { setPresence(.online, of: id, date: date) }
        return (session, ended)
    }

    public mutating func logOut(_ session: UInt32, date: Date) { end(session, as: .offline, date: date) }

    /// Notes that a client is still there. The first time, its user comes in.
    public mutating func keepAlive(_ id: UInt32, now: ContinuousClock.Instant = .now, date: Date) {
        guard let session = sessionsByID[id] else { return }
        sessionsByID[id]?.lastSeen = now
        guard !session.isConfirmed else { return }
        sessionsByID[id]?.isConfirmed = true
        setPresence(.online, of: session.user, date: date)
    }

    /// Ends the sessions that were silent for too long. Returns them.
    public mutating func endSilentSessions(now: ContinuousClock.Instant = .now, date: Date) -> [UInt32] {
        let silent = sessionsByID.values.filter { 
            $0.node != nil && now - $0.lastSeen >= ($0.isConfirmed ? limits.sessionTimeout : limits.newcomerTimeout)
        }
        for session in silent { end(session.id, as: .timedOut, date: date) }
        let full = limits.interval * limits.burst
        allowances = allowances.filter { now - $0.value.updated < full }
        return silent.map(\.id)
    }

    // MARK: - Talking

    /// Adds a message to the history. Control characters are taken out: they would let someone fake
    /// other lines, and a line break is one.
    public mutating func post(
        _ text: String, isAction: Bool = false, in session: UInt32, now: ContinuousClock.Instant = .now, date: Date
    ) throws(Problem) {
        guard let session = sessionsByID[session] else { throw .session }
        let line: String
        do { line = try Self.message(text) } catch { throw .text(error) }
        try spend(session.node, now: now)
        usersByID[session.user]?.lastActive = date
        add(isAction ? .action : .message, user: session.user, text: line, date: date)
    }

    /// A message as it is sent. One that is too long is refused, not cut, so that nobody thinks that all of it
    /// was sent.
    static func message(_ text: String) throws(ChatServerError) -> String {
        let clean = clean(text, limit: .max)
        guard !clean.isEmpty else { throw .emptyMessage }
        guard clean.unicodeScalars.count <= GlobalTalkChat.maxTextLength else { throw .messageTooLong }
        return clean
    }

    /// Checks a message to one person like ``post(_:isAction:in:now:date:)``, and gives it the next number.
    /// It is no line of the room, so that nobody else ever gets to see it.
    mutating func whisper(
        _ text: String, in session: UInt32, now: ContinuousClock.Instant, date: Date
    ) throws(Problem) -> (number: UInt32, text: String) {
        guard let session = sessionsByID[session] else { throw .session }
        let line: String
        do { line = try Self.message(text) } catch { throw .text(error) }
        try spend(session.node, now: now)
        usersByID[session.user]?.lastActive = date
        defer { nextLine += 1 }
        return (nextLine, line)
    }

    // MARK: - Private

    /// One line of printable text, without spaces around it, that fits when sent as MacRoman. That has
    /// one byte for each Unicode scalar, also for the ones that it replaces.
    static func clean(_ text: String, limit: Int) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .control, .lineSeparator, .paragraphSeparator: scalars.append(" ")
            // Among them those that reverse the direction of text (Unicode Standard Annex #9).
            // What nobody can see (UAX #44, Default_Ignorable_Code_Point) stays only where it changes an emoji: it joins
            // several or chooses their look (UTS #51, section 1.4).
            case _ where scalar.properties.isDefaultIgnorableCodePoint:
                let isOfEmoji = scalar == "\u{200D}" || scalar == "\u{FE0F}"
                if isOfEmoji, let last = scalars.last, last.properties.isEmoji || last == "\u{FE0F}" { scalars.append(scalar) }
            case .format: break
            default: scalars.append(scalar)
            }
        }
        func trimmed(_ view: Substring.UnicodeScalarView) -> Substring.UnicodeScalarView {
            var view = view
            while view.first == " " { view.removeFirst() }
            while view.last == " " { view.removeLast() }
            return view
        }
        return String(trimmed(trimmed(scalars[...]).prefix(limit)))
    }

    /// Whether two nicknames look the same, whatever the case of the letters. Emoji count as their names, because
    /// that is how some programs show them. AppleTalk's own rule sees a question mark for everything that MacRoman
    /// lacks, so it can't tell two names in Greek apart.
    private static func isSameName(_ first: String, _ second: String) -> Bool {
        let names = [first, second].map { name in
            let seen = name.unicodeScalars.filter { !$0.properties.isDefaultIgnorableCodePoint }
            return EmojiNames.spellOut(String(String.UnicodeScalarView(seen)))
        }
        if names.allSatisfy({ MacRomanCodec.encode($0) != nil }) {
            return AppleTalkNameCodec.normalizedBytes(names[0], maxBytes: .max)
                == AppleTalkNameCodec.normalizedBytes(names[1], maxBytes: .max)
        }
        return names[0].lowercased() == names[1].lowercased()
    }

    /// Takes one token from the allowance of a Mac.
    private mutating func spend(_ node: ChatNode?, now: ContinuousClock.Instant) throws(Problem) {
        guard let node else { return }
        var allowance = allowances[node] ?? Allowance(tokens: Double(limits.burst), updated: now)
        allowance.tokens = min(Double(limits.burst), allowance.tokens + (now - allowance.updated) / limits.interval)
        allowance.updated = now
        defer { allowances[node] = allowance }
        guard allowance.tokens >= 1 else { throw .tooFast }
        allowance.tokens -= 1
    }

    private mutating func end(_ id: UInt32, as presence: ChatPresence, date: Date) {
        guard let session = sessionsByID.removeValue(forKey: id) else { return }
        let others = sessionsByID.values.filter { $0.user == session.user }
        if !others.contains(where: \.isConfirmed) {
            setPresence(presence, of: session.user, date: date)
        }
        // Someone who never came in leaves nothing behind.
        if !session.isConfirmed, others.isEmpty, !lines.contains(where: { $0.user == session.user }) {
            usersByID[session.user] = nil
        }
    }

    private mutating func setPresence(_ presence: ChatPresence, of user: UInt32, date: Date) {
        guard let old = usersByID[user]?.presence, old != presence, old == .online || presence == .online else { return }
        usersByID[user]?.presence = presence
        add(.presence(presence), user: user, date: date)
    }

    private mutating func add(_ event: ChatLine.Event, user: UInt32, text: String = "", date: Date) {
        lines.append(ChatLine(
            id: nextLine, date: date, event: event, user: user, nickname: usersByID[user]?.nickname ?? "", text: text
        ))
        nextLine += 1
        if lines.count > limits.lines { lines.removeFirst(lines.count - limits.lines) }
    }

    /// Forgets the user who has been gone for longest if there are too many. Returns the sessions that ended,
    /// which only a user who has not come in yet can have.
    private mutating func makeRoomForUser() throws(Problem) -> [UInt32] {
        guard usersByID.count >= limits.users else { return [] }
        guard let gone = usersByID.values.filter({ $0.presence != .online }).min(by: { $0.lastActive < $1.lastActive })
        else { throw .full }
        usersByID[gone.id] = nil
        let ended = sessionsByID.values.filter { $0.user == gone.id }.map(\.id)
        for id in ended { sessionsByID[id] = nil }
        return ended
    }

    private mutating func freeUserNumber() -> UInt32 {
        // A number is only used again after 32,767 others, when its lines are long gone.
        while usersByID[nextUser] != nil { nextUser = nextUser % 0x7FFF + 1 }
        defer { nextUser = nextUser % 0x7FFF + 1 }
        return nextUser
    }
}
