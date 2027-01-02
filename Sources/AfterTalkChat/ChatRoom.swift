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
    /// What a line in the room tells about.
    public enum Event: Sendable, Equatable {
        case message
        /// What someone does, written as `/me waves`. The text is only `waves`.
        case action
        /// Someone came or went. There is no text.
        case presence(ChatPresence)
        /// Someone chose an emoji for the line in ``ChatLine/about``, or took it back. The text is the emoji.
        case reaction(isOn: Bool)
        /// The text says only that there is one, for programs that can't show it (``ChatPicture/text(for:)``).
        case picture(ChatPicture.Size)
    }

    /// Starts at 1 and goes up from line to line. A number is left out for each message to one person
    /// (``ChatRoom/whisper(_:styles:in:now:date:)``).
    public let id: UInt32
    public let date: Date
    public let event: Event
    public let user: UInt32
    public internal(set) var nickname: String
    public let text: String
    public let styles: ChatStyles
    /// What a reply answers, or a reaction is about.
    public let about: ChatQuote?
    /// Whether the room got the line from elsewhere (``ChatRoom/relay(_:)``), and not from someone in it.
    public let isRelayed: Bool
    /// Whether it came without its picture, which ``ChatServerSnapshot/pictures`` can have later. Macs see only the text.
    public let isClosed: Bool

    public init(
        id: UInt32, date: Date, event: Event, user: UInt32, nickname: String, text: String = "", styles: ChatStyles = .plain,
        about: ChatQuote? = nil, isRelayed: Bool = false, isClosed: Bool = false
    ) {
        self.id = id
        self.date = date
        self.event = event
        self.user = user
        self.nickname = nickname
        self.text = text
        self.styles = styles
        self.about = about
        self.isRelayed = isRelayed
        self.isClosed = isClosed
    }

    /// Whether someone came or went.
    var isPresence: Bool { if case .presence = event { true } else { false } }

    /// The line as people read it, without its time.
    public var summary: String {
        switch event {
        case .message, .picture: "\(nickname): \(fullText)"
        case .action: "* \(nickname) \(fullText)"
        case .reaction(true): "\(nickname) reacted \(text) to \(about?.summary ?? "")"
        case .reaction(false): "\(nickname) took back \(text) from \(about?.summary ?? "")"
        case .presence(.online): "\(nickname) joined"
        case .presence(.offline): "\(nickname) left"
        case .presence(.timedOut): "\(nickname) left (connection lost)"
        }
    }

    /// The text with what it answers in front, for programs that can't show that apart.
    public var fullText: String { about.map { "(to \($0.summary)) \(text)" } ?? text }
}

/// Someone who is or was in the room.
public struct ChatUser: Sendable, Equatable, Identifiable {
    /// Below 65,536: GlobalTalk Chat keeps only 16 bits.
    public let id: UInt32
    public internal(set) var nickname: String
    public internal(set) var presence: ChatPresence
    /// When the user last came or wrote something.
    public internal(set) var lastActive: Date
    /// Where a guest is, `nil` for people who log in.
    public var place: String? { guest?.place }
    /// For people who take part from elsewhere.
    public internal(set) var guest: ChatGuest?
    /// Whether they have not touched their computer for a while, on none of those that they use.
    public internal(set) var isIdle = false
}

/// Someone who takes part in a shared room from elsewhere. They have no session: whoever runs the room says
/// who is there.
public struct ChatGuest: Sendable, Hashable {
    /// An AfterTalk computer that others share the room with.
    public struct Computer: Sendable, Hashable {
        /// Names can be the same, this can't. It is not shown.
        public let id: String
        public let name: String

        public init(id: String, name: String) {
            self.id = id
            self.name = name
        }
    }

    public let computer: Computer
    /// Their name at that computer.
    public let name: String
    /// The model of their Mac. Empty for someone at the computer itself.
    public let machine: String
    /// Both names in one, for programs that only know a list of nicknames.
    public let nickname: String

    public init(computer: Computer, name: String, machine: String = "", nickname: String) {
        self.computer = computer
        self.name = name
        self.machine = machine
        self.nickname = nickname
    }

    /// Tells apart guests of the same nickname.
    var place: String { computer.id + machine }
}

/// What someone wrote elsewhere, or earlier, for the history of a shared room.
public struct ChatRelayedLine: Sendable, Equatable {
    /// Who wrote a line.
    public enum Author: Sendable, Equatable {
        case guest(ChatGuest)
        /// Someone who is or was in this room itself.
        case member(String)
    }

    public let author: Author
    public let text: String
    public let styles: ChatStyles
    public let kind: ChatPostKind
    /// Its place in the Lobby, by which others refer to it.
    public let stamp: LobbyStamp?
    public let about: LobbyQuote?
    /// Of a picture, whose text says only that there is one.
    public let size: ChatPicture.Size?
    /// `nil` also if the picture is not here.
    public let picture: ChatPicture?
    public let date: Date

    public init(
        author: Author, text: String, styles: ChatStyles = .plain, kind: ChatPostKind = .say, stamp: LobbyStamp? = nil,
        about: LobbyQuote? = nil, size: ChatPicture.Size? = nil, picture: ChatPicture? = nil, date: Date
    ) {
        self.author = author
        self.text = text
        self.styles = styles
        self.kind = kind
        self.stamp = stamp
        self.about = about
        self.size = size
        self.picture = picture
        self.date = date
    }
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
    /// Whether the person has not touched their computer for a while, and since when it is so or not so.
    public internal(set) var isIdle = false
    var idleChanged: ContinuousClock.Instant?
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
        /// How many lines about guests who come and go may be added at once, and how long until there may be one more.
        /// The rest wait for their turn, so that they don't bury what people write.
        public var guestPresences = 20
        public var guestPresenceInterval: TimeInterval = 3
        /// How long someone who came back can't be idle again. Everybody who shares the room hears of each change.
        public var idleInterval: Duration = .seconds(60)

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
        /// The line that a reply or a reaction is about is gone, or can't have one.
        case line
        case tooFast
        case full
        /// This room takes none.
        case picture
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
    /// What is left of ``Limits/guestPresences``.
    private var guestPresences: (tokens: Double, updated: Date)?
    /// Guests whose last line does not say how they are now, longest waiting first. Clients learn from the lines
    /// who is here, so every one of them gets its line at some time. Holds the nickname, because the room can
    /// forget someone who left.
    private var waitingGuests: [(user: UInt32, nickname: String, presence: ChatPresence)] = []
    private var idleGuests: Set<ChatGuest> = []
    private var nextLine: UInt32 = 1
    private var nextUser: UInt32 = 1
    /// Oldest first.
    public private(set) var lines: [ChatLine] = []
    /// Of lines and of messages to one person.
    var album = ChatAlbum()
    /// The places in the Lobby of the lines that are there too.
    private var stamps: [UInt32: LobbyStamp] = [:]

    /// The name that signs the note of a shared room. See ``note(before:)``.
    private let noteAuthor: UInt32?
    private let note: String

    /// - Parameter shared: For a room that goes beyond this computer: its name and the note that everyone reads
    ///   first. Such a room has guests, whose nicknames contain a slash. Nobody else's may.
    public init(limits: Limits = Limits(), shared: (name: String, note: String)? = nil) {
        self.limits = limits
        note = shared?.note ?? ""
        if let shared {
            usersByID[1] = ChatUser(
                id: 1, nickname: shared.name, presence: .offline, lastActive: .distantPast,
                guest: ChatGuest(computer: .init(id: "", name: ""), name: shared.name, nickname: shared.name)
            )
            // The first number is for the note.
            (noteAuthor, nextUser, nextLine) = (1, 2, 2)
        } else {
            noteAuthor = nil
        }
    }

    public var isShared: Bool { noteAuthor != nil }

    /// The note of a shared room, as a line that comes before `line` for someone who reads the history
    /// for the first time.
    public func note(before line: ChatLine?, date: Date) -> ChatLine? {
        guard let noteAuthor, let author = usersByID[noteAuthor] else { return nil }
        // Numbers start at 2 here, so there is always one left.
        return ChatLine(
            id: (line?.id ?? 2) - 1, date: line?.date ?? date, event: .message, user: noteAuthor,
            nickname: author.nickname, text: note, isRelayed: true
        )
    }

    // MARK: - Looking

    /// Everyone who is in the room or in its history, by nickname.
    public var users: [ChatUser] {
        let inHistory = Set(lines.map(\.user))
        // The author of the note too, which isn't among the lines.
        return usersByID.values.filter {
            $0.presence == .online || inHistory.contains($0.id) || $0.id == noteAuthor
        }.sorted { ($0.nickname.lowercased(), $0.id) < ($1.nickname.lowercased(), $1.id) }.map { user in
            var user = user
            user.isIdle = isIdle(user)
            return user
        }
    }

    private func isIdle(_ user: ChatUser) -> Bool {
        guard user.presence == .online else { return false }
        if let guest = user.guest { return idleGuests.contains(guest) }
        return sessions(of: user.id).allSatisfy(\.isIdle)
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
        let nickname = memberName(login.nickname)
        guard !nickname.isEmpty else { throw .nickname }
        let known = usersByID.values.first { Self.isSameName($0.nickname, nickname) }
        guard known?.place == nil else { throw .nickname }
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
            let (user, gone) = try addUser(nickname, guest: nil, date: date)
            id = user
            ended += gone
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
        showWaitingGuests(at: date)
        let full = limits.interval * limits.burst
        allowances = allowances.filter { now - $0.value.updated < full }
        return silent.map(\.id)
    }

    /// Notes whether someone has not touched their computer for a while. Who writes something is not idle.
    public mutating func setIdle(_ isIdle: Bool, in id: UInt32, now: ContinuousClock.Instant = .now) {
        guard let session = sessionsByID[id], session.isIdle != isIdle else { return }
        if isIdle, let changed = session.idleChanged, now - changed < limits.idleInterval { return }
        sessionsByID[id]?.isIdle = isIdle
        sessionsByID[id]?.idleChanged = now
    }

    // MARK: - Talking

    /// Adds a message to the history. Control characters are taken out: they would let someone fake
    /// other lines, and a line break is one.
    public mutating func post(
        _ text: String, styles: ChatStyles = .plain, isAction: Bool = false, about: UInt32 = 0, in session: UInt32,
        now: ContinuousClock.Instant = .now, date: Date
    ) throws(Problem) {
        guard let session = sessionsByID[session] else { throw .session }
        let line: String
        do { line = try Self.message(text) } catch { throw .text(error) }
        // One that is gone since is no reason to refuse what someone wrote.
        let quote = about == 0 ? nil : quote(about)
        try spend(session.node, now: now)
        setIdle(false, in: session.id, now: now)
        usersByID[session.user]?.lastActive = date
        add(isAction ? .action : .message, user: session.user, text: line, styles: styles.moved(from: text, to: line), about: quote, date: date)
    }

    /// Adds a picture to the history.
    public mutating func post(
        _ picture: ChatPicture, about: UInt32 = 0, in id: UInt32, now: ContinuousClock.Instant = .now, date: Date
    ) throws(Problem) {
        let session = try check(picture, in: id, now: now, date: date)
        // As it is for the others.
        let picture = isShared ? picture.inLobby : picture
        let quote = about == 0 ? nil : quote(about)
        album.add(picture, as: nextLine)
        add(.picture(picture.size), user: session.user, text: ChatPicture.text(for: picture.size), about: quote, date: date)
    }

    /// Gives a picture to one person the next number, like ``whisper(_:styles:in:now:date:)``.
    mutating func whisper(
        _ picture: ChatPicture, in id: UInt32, now: ContinuousClock.Instant, date: Date
    ) throws(Problem) -> UInt32 {
        _ = try check(picture, in: id, now: now, date: date)
        album.add(picture, as: nextLine)
        defer { nextLine += 1 }
        return nextLine
    }

    private mutating func check(
        _ picture: ChatPicture, in id: UInt32, now: ContinuousClock.Instant, date: Date
    ) throws(Problem) -> ChatSession {
        guard let session = sessionsByID[id] else { throw .session }
        try spend(session.node, now: now)
        setIdle(false, in: id, now: now)
        usersByID[session.user]?.lastActive = date
        return session
    }

    /// What is quoted of a line that someone wrote, or `nil` if there is none with this number.
    public func quote(_ id: UInt32) -> ChatQuote? {
        guard let line = lines(after: id &- 1).first, line.id == id else { return nil }
        switch line.event {
        case .message, .action, .picture: return ChatQuote(line: id, nickname: line.nickname, text: line.text)
        case .presence, .reaction: return nil
        }
    }

    /// Chooses an emoji for a line, or takes it back if this person had chosen it.
    public mutating func react(
        _ emoji: String, to id: UInt32, in session: UInt32, now: ContinuousClock.Instant = .now, date: Date
    ) throws(Problem) {
        guard let session = sessionsByID[session] else { throw .session }
        guard let emoji = ChatReaction.emoji(emoji) else { throw .text(.notAnEmoji) }
        guard let quote = quote(id) else { throw .line }
        let reactions = ChatReaction.all(in: lines)[id] ?? []
        let isOn = !reactions.contains { $0.emoji == emoji && $0.users.contains(session.user) }
        guard reactions.count < ChatReaction.most || reactions.contains(where: { $0.emoji == emoji }) else { throw .line }
        try spend(session.node, now: now)
        setIdle(false, in: session.id, now: now)
        usersByID[session.user]?.lastActive = date
        add(.reaction(isOn: isOn), user: session.user, text: emoji, about: quote, date: date)
    }

    /// A message as it is sent. One that is too long is refused, not cut, so that nobody thinks that all of it
    /// was sent.
    static func message(_ text: String) throws(ChatServerError) -> String {
        let clean = clean(text, limit: .max)
        guard !clean.isEmpty else { throw .emptyMessage }
        guard clean.unicodeScalars.count <= GlobalTalkChat.maxTextLength else { throw .messageTooLong }
        return clean
    }

    /// Checks a message to one person like ``post(_:styles:isAction:in:now:date:)``, and gives it the next number.
    /// It is no line of the room, so that nobody else ever gets to see it.
    mutating func whisper(
        _ text: String, styles: ChatStyles = .plain, in session: UInt32, now: ContinuousClock.Instant, date: Date
    ) throws(Problem) -> (number: UInt32, text: String, styles: ChatStyles) {
        guard let session = sessionsByID[session] else { throw .session }
        let line: String
        do { line = try Self.message(text) } catch { throw .text(error) }
        try spend(session.node, now: now)
        setIdle(false, in: session.id, now: now)
        usersByID[session.user]?.lastActive = date
        defer { nextLine += 1 }
        return (nextLine, line, styles.moved(from: text, to: line))
    }

    /// Takes a number for something between two people that is no message.
    mutating func takeNumber() -> UInt32 {
        defer { nextLine += 1 }
        return nextLine
    }

    // MARK: - People elsewhere

    /// Sets which guests are there now. The others in the room see who comes and goes.
    public mutating func setGuests(_ guests: Set<ChatGuest>, idle: Set<ChatGuest> = [], date: Date) {
        idleGuests = idle
        let present = Set(usersByID.values.filter { $0.presence == .online }.compactMap(\.guest))
        // The people on this network need some of the room too.
        let limit = limits.users * 3 / 4
        let shown = Self.share(limit, among: guests, present: present)
        for user in usersByID.values where user.id != noteAuthor {
            guard let guest = user.guest, !shown.contains(guest) else { continue }
            setPresence(.offline, of: user.id, date: date)
        }
        for guest in shown {
            guard usersByID.values.count(where: { $0.place != nil && $0.presence == .online }) < limit,
                  let id = try? number(of: guest, date: date) else { return }
            setPresence(.online, of: id, date: date)
        }
    }

    /// Shares the places among the computers, so that one with many people doesn't take those of the others.
    /// Who is there already comes before who is new.
    private static func share(_ places: Int, among guests: Set<ChatGuest>, present: Set<ChatGuest>) -> [ChatGuest] {
        guard guests.count > places else {
            return guests.sorted { ($0.nickname, $0.place) < ($1.nickname, $1.place) }
        }
        func isBefore(_ a: ChatGuest, _ b: ChatGuest) -> Bool {
            (present.contains(a) ? 0 : 1, a.nickname, a.place) < (present.contains(b) ? 0 : 1, b.nickname, b.place)
        }
        let computers = Dictionary(grouping: guests, by: \.computer.id).values.map { $0.sorted(by: isBefore) }
        // Everyone's first person, then everyone's second, and so on.
        let inTurn = computers.flatMap { $0.enumerated() }.sorted {
            $0.offset == $1.offset ? isBefore($0.element, $1.element) : $0.offset < $1.offset
        }
        return inTurn.prefix(places).map(\.element)
    }

    /// Adds what someone wrote elsewhere.
    public mutating func relay(_ line: ChatRelayedLine) {
        let text = Self.clean(line.text, limit: GlobalTalkChat.maxTextLength)
        guard !text.isEmpty else { return }
        let author: UInt32? = switch line.author {
        case .guest(let guest): try? number(of: guest, date: line.date)
        case .member(let nickname): try? number(ofMember: memberName(nickname), date: line.date)
        }
        guard let author, let known = usersByID[author] else { return }
        // The names here can differ from those that the writer saw.
        let about = line.about.map { about in
            self.line(of: about.to).flatMap { quote($0) } ?? ChatQuote(line: 0, nickname: about.name, text: about.text)
        }
        if line.kind.isReaction, (about?.line ?? 0) == 0 || ChatReaction.emoji(text) == nil { return }
        usersByID[author]?.lastActive = max(known.lastActive, line.date)
        if let stamp = line.stamp { stamps[nextLine] = stamp }
        if let picture = line.picture, line.size != nil { album.add(picture, as: nextLine) }
        add(
            line.size.map { .picture($0) } ?? line.kind.event, user: author, text: text, styles: line.styles.moved(from: line.text, to: text), about: about,
            date: line.date, isRelayed: true, isClosed: line.size != nil && line.picture == nil
        )
    }

    /// Adds the picture of a line that came without it.
    mutating func show(_ picture: ChatPicture, of line: UInt32) {
        guard let known = lines(after: line &- 1).first, known.id == line, case .picture = known.event else { return }
        album.add(picture, as: line)
    }

    /// Notes where a line of this room is in the Lobby.
    mutating func setStamp(_ stamp: LobbyStamp, of line: UInt32) {
        if lines(after: line &- 1).first?.id == line { stamps[line] = stamp }
    }

    func stamp(of line: UInt32) -> LobbyStamp? { stamps[line] }
    func line(of stamp: LobbyStamp) -> UInt32? { stamps.first { $0.value == stamp }?.key }

    private mutating func number(of guest: ChatGuest, date: Date) throws(Problem) -> UInt32 {
        let nickname = Self.clean(guest.nickname, limit: GlobalTalkChat.maxNicknameLength)
        guard !nickname.isEmpty else { throw .nickname }
        if let known = usersByID.values.first(where: { $0.guest == guest }) {
            return known.id
        }
        return try addUser(nickname, guest: guest, date: date).id
    }

    private mutating func number(ofMember nickname: String, date: Date) throws(Problem) -> UInt32 {
        guard !nickname.isEmpty else { throw .nickname }
        let known = usersByID.values.first {
            $0.place == nil && Self.isSameName($0.nickname, nickname)
        }
        if let known { return known.id }
        return try addUser(nickname, guest: nil, date: date).id
    }

    // MARK: - Private

    private func memberName(_ nickname: String) -> String {
        let nickname = Self.clean(nickname, limit: GlobalTalkChat.maxNicknameLength)
        // A slash stands between the two names of a guest. Nobody here may look like one.
        return isShared ? nickname.map { $0 == "/" ? "-" : String($0) }.joined() : nickname
    }

    /// Returns the user's number and the sessions that ended to make room.
    private mutating func addUser(
        _ nickname: String, guest: ChatGuest?, date: Date
    ) throws(Problem) -> (id: UInt32, ended: [UInt32]) {
        let ended = try makeRoomForUser()
        let id = freeUserNumber()
        usersByID[id] = ChatUser(id: id, nickname: nickname, presence: .offline, lastActive: date, guest: guest)
        return (id, ended)
    }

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
        guard let guest = usersByID[user], guest.place != nil else { return add(.presence(presence), user: user, date: date) }
        // Whoever comes back, or leaves, before their line was added is again as the lines say.
        if let waiting = waitingGuests.firstIndex(where: { $0.user == user }) {
            waitingGuests.remove(at: waiting)
        } else {
            waitingGuests.append((user, guest.nickname, presence))
        }
        showWaitingGuests(at: date)
    }

    /// Adds as many lines about guests who came or went as the allowance permits.
    private mutating func showWaitingGuests(at date: Date) {
        while !waitingGuests.isEmpty, mayShowGuestPresence(at: date) {
            let next = waitingGuests.removeFirst()
            add(.presence(next.presence), user: next.user, nickname: next.nickname, date: date, isRelayed: true)
        }
    }

    /// Takes one from the allowance for lines about guests, if there is one.
    private mutating func mayShowGuestPresence(at date: Date) -> Bool {
        let most = Double(limits.guestPresences)
        var (tokens, updated) = guestPresences ?? (most, date)
        // The clock can go back.
        tokens = min(most, tokens + max(0, date.timeIntervalSince(updated)) / limits.guestPresenceInterval)
        updated = date
        defer { guestPresences = (tokens, updated) }
        guard tokens >= 1 else { return false }
        tokens -= 1
        return true
    }

    private mutating func add(
        _ event: ChatLine.Event, user: UInt32, nickname: String? = nil, text: String = "", styles: ChatStyles = .plain,
        about: ChatQuote? = nil, date: Date, isRelayed: Bool = false, isClosed: Bool = false
    ) {
        lines.append(ChatLine(
            id: nextLine, date: date, event: event, user: user, nickname: nickname ?? usersByID[user]?.nickname ?? "", text: text,
            styles: styles, about: about, isRelayed: isRelayed, isClosed: isClosed
        ))
        nextLine += 1
        guard lines.count > limits.lines else { return }
        // Who came and went makes room before what people wrote, unless there is little of it.
        var oldest = 0
        if lines.count(where: \.isPresence) > limits.lines / 4 { oldest = lines.firstIndex(where: \.isPresence) ?? 0 }
        let gone = lines.remove(at: oldest).id
        stamps[gone] = nil
        album.remove(gone)
    }

    /// Forgets the user who has been gone for longest if there are too many. Returns the sessions that ended,
    /// which only a user who has not come in yet can have.
    private mutating func makeRoomForUser() throws(Problem) -> [UInt32] {
        guard usersByID.count >= limits.users else { return [] }
        guard let gone = usersByID.values.filter({ $0.presence != .online && $0.id != noteAuthor }).min(by: { $0.lastActive < $1.lastActive })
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
