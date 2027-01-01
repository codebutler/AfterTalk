// GlobalTalkChatWire.swift
// AfterTalkChat
//
// The packets of GlobalTalk Chat, a chat program for System 7 to Mac OS 9. AfterTalk speaks the same
// protocol so that Macs can use that program with a room on this computer.
//
// References:
// - GlobalTalk Chat 1.2 (`GlobalTalk Chat ATP 2`, protocol versions 1 to 5): message layouts and
//   constants as published with the program. This is an implementation of its own from those facts.
// - Inside AppleTalk, Second Edition (1990), Chapter 7: Name Binding Protocol (names, pp. 7-4 to 7-6)
// - Inside AppleTalk, Second Edition (1990), Chapter 9: AppleTalk Transaction Protocol (user bytes and
//   the 578-byte packets of a response, pp. 9-10 to 9-16)

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
import AppleTalkCore
import Utilities

/// Constants of the GlobalTalk Chat protocol.
///
/// A room is an NBP name of type ``nbpType``. Clients ask it with ATP requests whose user bytes are
/// ``userBytes`` and whose data starts with a 16-bit request type. All numbers are big-endian, and
/// structures have the 68K layout: fields of two and four bytes start at even offsets.
public enum GlobalTalkChat {
    /// The NBP type of a room. The object is the room's name.
    public static let nbpType = "GlobalTalk Chat ATP 2"
    /// `'GCRq'`, the ATP user bytes of every request. A room ignores requests without them.
    public static let userBytes: UInt32 = 0x4743_5271
    /// The newest protocol version, spoken by GlobalTalk Chat 1.2.
    public static let currentVersion: UInt16 = 5
    /// The longest message, in MacRoman characters.
    public static let maxTextLength = 500
    /// The longest nickname that the program lets people type.
    public static let maxNicknameLength = 30
    /// The room name also names a file in the program (`<name> Data`), which leaves 26 of the 31
    /// characters of an HFS file name.
    public static let maxRoomNameLength = 26
    /// The room for data in an ATP response: 8 packets of 578 bytes (Ch. 9 p. 9-10).
    public static let maxReplySize = ATPPacketBuilder.maxResponsePackets * ATPPacketBuilder.maxUserData
    /// How many people fit in a reply to a request for the user list.
    public static let maxUsers = (maxReplySize - 4) / ChatWireUser.size
}

/// The first field of a request.
public enum ChatRequestType: UInt16, Sendable, CaseIterable {
    case time = 1, login, logout, users, message, lines, userInfo, keepAlive
}

/// The first field of a reply. Zero means that all went well.
public enum ChatErrorCode: Int16, Error, Sendable, CaseIterable, CustomStringConvertible {
    /// The client is newer than the room.
    case version = 1
    /// The nickname is empty or taken.
    case nickname = 2
    /// The room does not know this session, or it has ended. The client logs in again.
    case session = 3
    /// Something else is wrong with the request.
    case parameters = 4

    public var description: String {
        switch self {
        case .version: "The room speaks another version of the chat protocol."
        case .nickname: "The room refused the nickname. Choose another one."
        case .session: "The room has ended this session."
        case .parameters: "The room refused the request."
        }
    }
}

/// Which users a client wants to know about.
public enum ChatUserFilter: UInt16, Sendable {
    case all = 0
    /// Those who are here or have written something that is still in the history.
    case active = 1
    case online = 2
}

/// Whether someone is in the room.
public enum ChatPresence: UInt16, Sendable {
    /// Left.
    case offline = 1
    /// Gone without a goodbye: nothing was heard from the client for too long.
    case timedOut = 2
    case online = 3
}

/// What a client tells about itself when it logs in.
public struct ChatLogin: Sendable, Equatable {
    public var protocolVersion: UInt16
    public var appVersion: UInt16
    public var nickname: String
    /// `gestaltMachineType` and `gestaltSystemVersion` (*Inside Macintosh: Operating System Utilities*,
    /// Ch. 1). Since version 2.
    public var machine: UInt32
    public var system: UInt32
    public var zone: String
    /// The name of the Mac model. Since version 3.
    public var machineName: String

    public init(
        nickname: String, protocolVersion: UInt16 = GlobalTalkChat.currentVersion, appVersion: UInt16 = 0,
        machine: UInt32 = 0, system: UInt32 = 0, zone: String = "", machineName: String = ""
    ) {
        self.nickname = nickname
        self.protocolVersion = protocolVersion
        self.appVersion = appVersion
        self.machine = machine
        self.system = system
        self.zone = zone
        self.machineName = machineName
    }

    /// ``system`` as text, such as "7.5.5". Gestalt has the major version in the high byte of the low
    /// word, as two decimal digits, then one digit each for the rest. `nil` if the client did not tell.
    public var systemVersion: String? {
        guard system != 0 else { return nil }
        let major = (system >> 12 & 0xF) * 10 + (system >> 8 & 0xF)
        let fix = system & 0xF
        return "\(major).\(system >> 4 & 0xF)" + (fix == 0 ? "" : ".\(fix)")
    }
}

/// A request of a client.
///
/// ```
/// all      0 type
/// login    2 version, 4 program version, 6 nickname (33),
///          v2: 40 machine (4), 44 system (4), 48 zone (33), v3: 81 machine name (33), 114 speed (4)
/// others   2 session (4)
/// users    6 filter
/// message  v1: 6 length, 8 text   v5: 6 kind (1 text, 2 action), 8 length, 10 text
/// lines    6 wait? (1), v2: 8 last line that the client has (4)
/// userInfo 6 user (4)
/// ```
///
/// Fields without a size have two bytes. Names are Pascal strings in 33 bytes.
public enum ChatRequest: Sendable, Equatable {
    case time
    case login(ChatLogin)
    case logout(session: UInt32)
    case users(session: UInt32, filter: ChatUserFilter)
    case message(session: UInt32, isAction: Bool, text: String)
    /// `after` is `nil` in version 1, where the room remembers which lines it has sent.
    case lines(session: UInt32, waits: Bool, after: UInt32?)
    case userInfo(session: UInt32, user: UInt32)
    case keepAlive(session: UInt32)

    /// The session that a request belongs to, or `nil` for a request without one. The room checks it
    /// before the rest, because the layout of the rest depends on the session's protocol version.
    public static func session(in data: Data) -> UInt32? {
        switch ChatRequestType(rawValue: data.readUInt16(at: 0)) {
        case nil, .time, .login: nil
        default: data.count >= 6 ? data.readUInt32(at: 2) : nil
        }
    }

    /// Reads a request.
    /// - Parameter version: The protocol version that the session logged in with.
    /// - Throws: ``ChatErrorCode/parameters`` if it is too short or holds unknown values.
    public init(_ data: Data, version: UInt16 = GlobalTalkChat.currentVersion) throws(ChatErrorCode) {
        guard data.count >= 2, let type = ChatRequestType(rawValue: data.readUInt16(at: 0)) else { throw .parameters }
        if type == .time {
            self = .time
            return
        }
        if type == .login {
            self = .login(try Self.login(data))
            return
        }
        guard let session = Self.session(in: data) else { throw .parameters }
        switch type {
        case .time, .login: throw .parameters
        case .logout: self = .logout(session: session)
        case .keepAlive: self = .keepAlive(session: session)
        case .users:
            guard data.count >= 8, let filter = ChatUserFilter(rawValue: data.readUInt16(at: 6)) else { throw .parameters }
            self = .users(session: session, filter: filter)
        case .userInfo:
            guard data.count >= 10 else { throw .parameters }
            self = .userInfo(session: session, user: data.readUInt32(at: 6))
        case .lines:
            guard let waits = data.byte(at: 6) else { throw .parameters }
            // Version 2 added the line number. Before, a lost reply also lost its lines.
            guard version < 2 || data.count >= 12 else { throw .parameters }
            self = .lines(session: session, waits: waits != 0, after: version < 2 ? nil : data.readUInt32(at: 8))
        case .message:
            let header = version < 5 ? 8 : 10
            guard data.count >= header else { throw .parameters }
            let length = Int(data.readUInt16(at: header - 2))
            guard length <= GlobalTalkChat.maxTextLength, let bytes = data.safeSubdata(offset: header, length: length),
                  var text = MacRomanCodec.decode(bytes) else { throw .parameters }
            var isAction = false
            if version >= 5 {
                switch data.readUInt16(at: 6) {
                case 1: break
                case 2: isAction = true
                default: throw .parameters
                }
            } else if text.hasPrefix("/me "), length > 5 {
                // Newer clients turn this into an action themselves.
                isAction = true
                text = String(text.dropFirst(4))
            }
            self = .message(session: session, isAction: isAction, text: text)
        }
    }

    private static func login(_ data: Data) throws(ChatErrorCode) -> ChatLogin {
        guard data.count >= 39 else { throw .parameters }
        var login = ChatLogin(nickname: name(in: data, at: 6), protocolVersion: data.readUInt16(at: 2))
        login.appVersion = data.readUInt16(at: 4)
        if login.protocolVersion >= 2, data.count >= 81 {
            login.machine = data.readUInt32(at: 40)
            login.system = data.readUInt32(at: 44)
            login.zone = name(in: data, at: 48)
        }
        if login.protocolVersion >= 3, data.count >= 114 { login.machineName = name(in: data, at: 81) }
        return login
    }

    /// The request as sent.
    /// - Parameter version: The protocol version that the session logged in with.
    public func encoded(version: UInt16 = GlobalTalkChat.currentVersion) -> Data {
        var data = Data()
        func start(_ type: ChatRequestType, _ session: UInt32) {
            data.appendUInt16BE(type.rawValue)
            data.appendUInt32BE(session)
        }
        switch self {
        case .time:
            data.appendUInt16BE(ChatRequestType.time.rawValue)
        case .login(let login):
            data.appendUInt16BE(ChatRequestType.login.rawValue)
            data.appendUInt16BE(login.protocolVersion)
            data.appendUInt16BE(login.appVersion)
            data.append(Self.nameField(login.nickname))
            guard login.protocolVersion >= 2 else { break }
            data.append(0)
            data.appendUInt32BE(login.machine)
            data.appendUInt32BE(login.system)
            data.append(Self.nameField(login.zone))
            guard login.protocolVersion >= 3 else {
                data.append(0)
                break
            }
            data.append(Self.nameField(login.machineName))
            // `TimeDBRA`, a measure of the processor's speed. Other computers have none.
            data.appendUInt32BE(0)
        case .logout(let session): start(.logout, session)
        case .keepAlive(let session): start(.keepAlive, session)
        case .users(let session, let filter):
            start(.users, session)
            data.appendUInt16BE(filter.rawValue)
        case .userInfo(let session, let user):
            start(.userInfo, session)
            data.appendUInt32BE(user)
        case .lines(let session, let waits, let after):
            start(.lines, session)
            data.append(waits ? 1 : 0)
            data.append(0)
            if let after { data.appendUInt32BE(after) }
        case .message(let session, let isAction, let text):
            start(.message, session)
            let prefix = isAction && version < 5 ? "/me " : ""
            let bytes = Self.roman(prefix + text)
            if version >= 5 { data.appendUInt16BE(isAction ? 2 : 1) }
            data.appendUInt16BE(UInt16(bytes.count))
            data.append(bytes)
        }
        return data
    }

    /// A text in MacRoman, with names for emoji. These can make it longer than a message can be. An ellipsis tells
    /// then that the end is missing.
    static func roman(_ text: String) -> Data {
        let bytes = MacRomanCodec.encodeWithReplacement(EmojiNames.spellOut(text))
        guard bytes.count > GlobalTalkChat.maxTextLength else { return Data(bytes) }
        return Data(bytes.prefix(GlobalTalkChat.maxTextLength - 1)) + [0xC9]
    }

    /// Reads a Pascal string from its field of 33 bytes (`Str32`). A length above 32 is cut.
    static func name(in data: Data, at offset: Int) -> String {
        let length = min(Int(data.byte(at: offset) ?? 0), 32)
        return data.safeSubdata(offset: offset + 1, length: length).flatMap { MacRomanCodec.decode($0) } ?? ""
    }

    /// A Pascal string in a field of 33 bytes, filled with zeros.
    static func nameField(_ name: String) -> Data {
        let bytes = MacRomanCodec.encodeWithReplacement(EmojiNames.spellOut(name)).prefix(32)
        return Data([UInt8(bytes.count)]) + bytes + Data(repeating: 0, count: 32 - bytes.count)
    }
}

/// One user in the reply to a request for the user list.
public struct ChatWireUser: Sendable, Equatable {
    /// Number (4), name (33), a filler byte and the presence (2).
    static let size = 40

    /// The program only keeps the lower 16 bits.
    public var id: UInt32
    public var nickname: String
    public var presence: ChatPresence

    public init(id: UInt32, nickname: String, presence: ChatPresence) {
        self.id = id
        self.nickname = nickname
        self.presence = presence
    }
}

/// One line of the room in a reply.
public struct ChatWireLine: Sendable, Equatable {
    /// What happened.
    public enum Event: Sendable, Equatable {
        case message
        case action
        /// Someone came or went. The line's text is the nickname.
        case presence(ChatPresence)
    }

    /// Line number (4), time (4), event (2), presence (2), user (4) and length (2).
    static let headerSize = 18

    /// Goes up from line to line. Never 0, which stands for "no line yet".
    public var id: UInt32
    /// Seconds since 1904 by the room's local time.
    public var time: UInt32
    public var event: Event
    public var user: UInt32
    public var text: String

    public init(id: UInt32, time: UInt32, event: Event, user: UInt32, text: String) {
        self.id = id
        self.time = time
        self.event = event
        self.user = user
        self.text = text
    }

    /// The line as sent. The next line follows without a filler, also at an odd offset.
    var encoded: Data {
        let bytes = ChatRequest.roman(text)
        var data = Data()
        data.appendUInt32BE(id)
        data.appendUInt32BE(time)
        switch event {
        case .message, .action:
            data.appendUInt16BE(event == .message ? 1 : 2)
            data.appendUInt16BE(0)
        case .presence(let presence):
            data.appendUInt16BE(3)
            data.appendUInt16BE(presence.rawValue)
        }
        data.appendUInt32BE(user)
        data.appendUInt16BE(UInt16(bytes.count))
        data.append(bytes)
        return data
    }
}

/// What a room tells about one user.
public struct ChatWireUserInfo: Sendable, Equatable {
    /// One of the Macs that the user is logged in from.
    public struct Session: Sendable, Equatable {
        /// Network (2), node (2), versions (2 + 2), machine (4), system (4), machine name (33), zone (33).
        static let size = 82

        public var network: UInt16
        public var node: UInt16
        public var login: ChatLogin

        public init(network: UInt16, node: UInt16, login: ChatLogin) {
            self.network = network
            self.node = node
            self.login = login
        }
    }

    public var nickname: String
    public var presence: ChatPresence
    /// When the user last wrote something, in seconds since 1904 by the room's local time.
    public var lastActive: UInt32
    public var sessions: [Session]

    public init(nickname: String, presence: ChatPresence, lastActive: UInt32, sessions: [Session]) {
        self.nickname = nickname
        self.presence = presence
        self.lastActive = lastActive
        self.sessions = sessions
    }
}

/// What a room answers to a login.
public struct ChatLoginReply: Sendable, Equatable {
    public var session: UInt32
    public var user: UInt32
    /// The room drops a client that it has not heard from for this many seconds.
    public var sessionTimeout: UInt16
    /// The room answers a waiting request for lines after this many seconds, even without a line.
    public var pollTimeout: UInt16

    public init(session: UInt32, user: UInt32, sessionTimeout: UInt16, pollTimeout: UInt16) {
        self.session = session
        self.user = user
        self.sessionTimeout = sessionTimeout
        self.pollTimeout = pollTimeout
    }
}

/// The replies of a room, as sent. Each starts with a ``ChatErrorCode`` or zero.
public enum ChatReply {
    /// A reply without data, also to a logout, a message and a keep-alive.
    public static let done = Data([0, 0])

    public static func error(_ code: ChatErrorCode) -> Data { start(code.rawValue) }

    /// Tells a client that is too new which version the room speaks. Such a client knows at least the
    /// layout of version 5.
    public static func tooNew(sessionTimeout: UInt16, pollTimeout: UInt16) -> Data {
        login(ChatLoginReply(session: 0, user: 0, sessionTimeout: sessionTimeout, pollTimeout: pollTimeout),
              version: GlobalTalkChat.currentVersion, error: ChatErrorCode.version.rawValue)
    }

    /// Error (2), v5: version (2), session (4), user (4), v3: session timeout (2), v5: poll timeout (2).
    public static func login(_ reply: ChatLoginReply, version: UInt16) -> Data {
        login(reply, version: version, error: 0)
    }

    private static func login(_ reply: ChatLoginReply, version: UInt16, error: Int16) -> Data {
        var data = start(error)
        if version >= 5 { data.appendUInt16BE(GlobalTalkChat.currentVersion) }
        data.appendUInt32BE(reply.session)
        data.appendUInt32BE(reply.user)
        if version >= 3 { data.appendUInt16BE(reply.sessionTimeout) }
        if version >= 5 { data.appendUInt16BE(reply.pollTimeout) }
        return data
    }

    /// Error (2) and the room's clock (4), in seconds since 1904 by local time.
    public static func time(_ seconds: UInt32) -> Data {
        var data = done
        data.appendUInt32BE(seconds)
        return data
    }

    /// Error (2), count (2) and the users. Those that do not fit are left out.
    public static func users(_ users: [ChatWireUser], limit: Int = GlobalTalkChat.maxReplySize) -> Data {
        let kept = users.prefix(max(0, limit - 4) / ChatWireUser.size)
        var data = done
        data.appendUInt16BE(UInt16(kept.count))
        for user in kept {
            data.appendUInt32BE(user.id)
            data.append(ChatRequest.nameField(user.nickname))
            data.append(0)
            data.appendUInt16BE(user.presence.rawValue)
        }
        return data
    }

    /// Error (2), count (2) and the lines, oldest first.
    ///
    /// If they do not all fit, the client asks for the rest with its next request, except that a new
    /// client only gets the `newest`: it takes one reply for the whole history.
    /// - Parameter note: Makes a line to put before the first one that fits, whose number it is given.
    /// - Returns: The reply and the number of the last line in it.
    public static func lines(
        _ lines: some BidirectionalCollection<ChatWireLine>, newest: Bool, limit: Int = GlobalTalkChat.maxReplySize,
        note: ((_ first: UInt32?) -> ChatWireLine?)? = nil
    ) -> (data: Data, last: UInt32?) {
        var kept: [Data] = []
        var last: UInt32?, first: UInt32?
        // The size of the note does not depend on the line that it is put before.
        var size = 4 + (note?(nil)?.encoded.count ?? 0)
        func keep(_ line: ChatWireLine) -> Bool {
            let encoded = line.encoded
            guard size + encoded.count <= limit else { return false }
            first = min(first ?? line.id, line.id)
            size += encoded.count
            kept.append(encoded)
            last = max(last ?? 0, line.id)
            return true
        }
        if newest {
            for line in lines.reversed() { guard keep(line) else { break } }
            kept.reverse()
        } else {
            for line in lines { guard keep(line) else { break } }
        }
        if let note = note?(first), size <= limit {
            kept.insert(note.encoded, at: 0)
            last = last ?? note.id
        }
        var data = done
        data.appendUInt16BE(UInt16(kept.count))
        for line in kept { data.append(line) }
        return (data, last)
    }

    /// Error (2), name (33), a filler byte, presence (2), last activity (4), count (2) and the sessions.
    public static func userInfo(_ info: ChatWireUserInfo, limit: Int = GlobalTalkChat.maxReplySize) -> Data {
        let sessions = info.sessions.prefix(max(0, limit - 44) / ChatWireUserInfo.Session.size)
        var data = done
        data.append(ChatRequest.nameField(info.nickname))
        data.append(0)
        data.appendUInt16BE(info.presence.rawValue)
        data.appendUInt32BE(info.lastActive)
        data.appendUInt16BE(UInt16(sessions.count))
        for session in sessions {
            data.appendUInt16BE(session.network)
            data.appendUInt16BE(session.node)
            data.appendUInt16BE(session.login.protocolVersion)
            data.appendUInt16BE(session.login.appVersion)
            data.appendUInt32BE(session.login.machine)
            data.appendUInt32BE(session.login.system)
            data.append(ChatRequest.nameField(session.login.machineName))
            data.append(ChatRequest.nameField(session.login.zone))
        }
        return data
    }

    private static func start(_ error: Int16) -> Data {
        var data = Data()
        data.appendUInt16BE(UInt16(bitPattern: error))
        return data
    }

    // MARK: - Reading, for a client

    /// Checks the error field. A reply that is too short counts as ``ChatErrorCode/parameters``.
    public static func check(_ data: Data, minimum: Int = 2) throws(ChatErrorCode) {
        guard data.count >= 2 else { throw .parameters }
        let code = Int16(bitPattern: data.readUInt16(at: 0))
        guard code == 0 else { throw ChatErrorCode(rawValue: code) ?? .parameters }
        guard data.count >= minimum else { throw .parameters }
    }

    /// Reads the reply to a login with version 5.
    public static func readLogin(_ data: Data) throws(ChatErrorCode) -> ChatLoginReply {
        try check(data, minimum: 16)
        return ChatLoginReply(
            session: data.readUInt32(at: 4), user: data.readUInt32(at: 8),
            sessionTimeout: data.readUInt16(at: 12), pollTimeout: data.readUInt16(at: 14)
        )
    }

    public static func readTime(_ data: Data) throws(ChatErrorCode) -> UInt32 {
        try check(data, minimum: 6)
        return data.readUInt32(at: 2)
    }

    public static func readUsers(_ data: Data) throws(ChatErrorCode) -> [ChatWireUser] {
        try check(data, minimum: 4)
        let count = Int(data.readUInt16(at: 2))
        guard (data.count - 4) / ChatWireUser.size >= count else { throw .parameters }
        return (0..<count).map { index in
            let offset = 4 + index * ChatWireUser.size
            return ChatWireUser(
                id: data.readUInt32(at: offset), nickname: ChatRequest.name(in: data, at: offset + 4),
                presence: ChatPresence(rawValue: data.readUInt16(at: offset + 38)) ?? .offline
            )
        }
    }

    /// Lines with an event that is not known are left out.
    public static func readLines(_ data: Data) throws(ChatErrorCode) -> [ChatWireLine] {
        try check(data, minimum: 4)
        var lines: [ChatWireLine] = []
        var offset = 4
        for _ in 0..<Int(data.readUInt16(at: 2)) {
            guard data.count - offset >= ChatWireLine.headerSize else { throw .parameters }
            let length = Int(data.readUInt16(at: offset + 16))
            guard let bytes = data.safeSubdata(offset: offset + ChatWireLine.headerSize, length: length),
                  let text = MacRomanCodec.decode(bytes) else { throw .parameters }
            let event: ChatWireLine.Event? = switch data.readUInt16(at: offset + 8) {
            case 1: .message
            case 2: .action
            case 3: ChatPresence(rawValue: data.readUInt16(at: offset + 10)).map { .presence($0) }
            default: nil
            }
            if let event {
                lines.append(ChatWireLine(
                    id: data.readUInt32(at: offset), time: data.readUInt32(at: offset + 4), event: event,
                    user: data.readUInt32(at: offset + 12), text: text
                ))
            }
            offset += ChatWireLine.headerSize + length
        }
        return lines
    }

    public static func readUserInfo(_ data: Data) throws(ChatErrorCode) -> ChatWireUserInfo {
        try check(data, minimum: 44)
        let count = Int(data.readUInt16(at: 42))
        guard (data.count - 44) / ChatWireUserInfo.Session.size >= count else { throw .parameters }
        let sessions = (0..<count).map { index in
            let offset = 44 + index * ChatWireUserInfo.Session.size
            return ChatWireUserInfo.Session(
                network: data.readUInt16(at: offset), node: data.readUInt16(at: offset + 2),
                login: ChatLogin(
                    nickname: "", protocolVersion: data.readUInt16(at: offset + 4),
                    appVersion: data.readUInt16(at: offset + 6), machine: data.readUInt32(at: offset + 8),
                    system: data.readUInt32(at: offset + 12), zone: ChatRequest.name(in: data, at: offset + 49),
                    machineName: ChatRequest.name(in: data, at: offset + 16)
                )
            )
        }
        return ChatWireUserInfo(
            nickname: ChatRequest.name(in: data, at: 2),
            presence: ChatPresence(rawValue: data.readUInt16(at: 36)) ?? .offline,
            lastActive: data.readUInt32(at: 38), sessions: sessions
        )
    }
}
