// RoomWire.swift
// AfterTalkChat
//
// The packets between AfterTalk Chat, our own chat program for classic Macs (`classic/chat/`), and a room.
// Our own protocol, described in docs/CLASSIC_CHAT_PROTOCOL.md.

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
import AppleTalkCore
import Utilities

/// Constants of the protocol (docs/CLASSIC_CHAT_PROTOCOL.md section 1).
enum RoomProtocol {
    static let nbpType = "AfterTalk Room"
    static let version: UInt8 = 1
    /// The longest time that a room holds a request for news, in seconds.
    static let longestWait: UInt8 = 20

    /// The first byte of an answer's user bytes.
    enum Result: UInt8, Error {
        case done, version, session, nickname, tooFast, full, text, person, request, line, picture

        init(_ problem: ChatRoom.Problem) {
            self = switch problem {
            case .nickname: .nickname
            case .session: .session
            case .text: .text
            case .line: .line
            case .tooFast: .tooFast
            case .full: .full
            case .picture: .picture
            }
        }

        /// Result (1), version (1), zero (2).
        var userBytes: UInt32 { UInt32(rawValue) << 24 | UInt32(RoomProtocol.version) << 16 }
    }
}

/// A request (docs/CLASSIC_CHAT_PROTOCOL.md section 2).
enum RoomRequest: Equatable {
    case info
    case join(nonce: UInt32, nickname: String, machine: String)
    /// `typing` is the ``RoomTyping/mark`` that the Mac got last.
    case poll(session: UInt32, run: UInt32, after: UInt32, people: UInt32, wait: UInt8, isIdle: Bool, typing: UInt32)
    case post(session: UInt32, number: UInt32, to: UInt32, about: UInt32, kind: PostKind, text: String, styles: ChatStyles, picture: UInt32, file: RoomFile?)
    case people(session: UInt32, from: Int)
    case leave(session: UInt32)
    case typing(session: UInt32, to: UInt32, isTyping: Bool)
    /// The dots of a picture from `offset` on.
    case getPicture(session: UInt32, event: UInt32, depth: ChatPicture.Depth, offset: Int)
    /// A piece of a picture that the Mac is about to post, under a number of its own choice.
    case putPicture(session: UInt32, number: UInt32, size: ChatPicture.Size, depth: ChatPicture.Depth, offset: Int, data: Data)

    /// What one of the two Macs does with a file that was offered.
    case file(session: UInt32, event: UInt32, step: RoomFileStep)
    case putFile(session: UInt32, event: UInt32, offset: Int, data: Data)
    case getFile(session: UInt32, event: UInt32, offset: Int)

    /// A reaction is an emoji for the line in `about`, or takes it back. A picture has no text. It was sent before.
    /// The text of a file is its name.
    enum PostKind: UInt8 { case message, action, reaction, picture, file }

    /// Whether the user bytes are those of this protocol: operation (1), version (1), zero (2).
    /// GlobalTalk Chat has a constant there that starts with 0x47.
    static func isOne(_ userBytes: UInt32) -> Bool { (1...0x3F).contains(userBytes >> 24) && userBytes & 0xFFFF == 0 }

    init(userBytes: UInt32, _ data: Data) throws(RoomProtocol.Result) {
        guard UInt8(truncatingIfNeeded: userBytes >> 16) == RoomProtocol.version else { throw .version }
        var reader = Reader(data)
        switch userBytes >> 24 {
        case 1: self = .info
        case 2: self = .join(nonce: try reader.long(), nickname: try reader.string(), machine: try reader.string())
        case 3:
            self = .poll(
                session: try reader.long(), run: try reader.long(), after: try reader.long(),
                people: try reader.long(), wait: try reader.byte(), isIdle: try reader.byte() & 1 != 0,
                typing: try reader.long()
            )
        case 4:
            let (session, number, to) = (try reader.long(), try reader.long(), try reader.long())
            let about = try reader.long()
            guard let kind = PostKind(rawValue: try reader.byte()) else { throw .request }
            let text = try reader.text(), styles = try reader.styles(of: text)
            self = .post(
                session: session, number: number, to: to, about: about, kind: kind, text: text, styles: styles,
                picture: kind == .picture ? try reader.long() : 0, file: kind == .file ? try reader.file() : nil
            )
        case 5:
            let session = try reader.long()
            _ = try reader.long()  // The version of a list that is not complete. The Mac notices a change itself
            self = .people(session: session, from: Int(try reader.short()))
        case 6: self = .leave(session: try reader.long())
        case 7: self = .typing(session: try reader.long(), to: try reader.long(), isTyping: try reader.byte() & 1 != 0)
        case 8:
            let (session, event) = (try reader.long(), try reader.long())
            self = .getPicture(session: session, event: event, depth: try reader.depth(), offset: try reader.offset())
        case 9:
            let (session, number) = (try reader.long(), try reader.long())
            let size = ChatPicture.Size(width: Int(try reader.short()), height: Int(try reader.short()))
            let depth = try reader.depth(), offset = try reader.offset()
            self = .putPicture(session: session, number: number, size: size, depth: depth, offset: offset, data: reader.rest)
        case 10:
            let (session, event) = (try reader.long(), try reader.long())
            guard let step = RoomFileStep(rawValue: try reader.byte()) else { throw .request }
            self = .file(session: session, event: event, step: step)
        case 11:
            let (session, event, offset) = (try reader.long(), try reader.long(), try reader.offset())
            self = .putFile(session: session, event: event, offset: offset, data: reader.rest)
        case 12: self = .getFile(session: try reader.long(), event: try reader.long(), offset: try reader.offset())
        default: throw .request
        }
    }

    /// Reads the fields of a message one after the other.
    struct Reader {
        private(set) var rest: Data

        init(_ data: Data) { rest = data }

        private mutating func take(_ count: Int) throws(RoomProtocol.Result) -> Data {
            guard rest.count >= count else { throw .request }
            defer { rest = rest.dropFirst(count) }
            return rest.prefix(count)
        }
        private mutating func number(_ bytes: Int) throws(RoomProtocol.Result) -> UInt32 {
            try take(bytes).reduce(0) { $0 << 8 | UInt32($1) }
        }
        mutating func byte() throws(RoomProtocol.Result) -> UInt8 { UInt8(try number(1)) }
        mutating func short() throws(RoomProtocol.Result) -> UInt16 { UInt16(try number(2)) }
        mutating func long() throws(RoomProtocol.Result) -> UInt32 { try number(4) }
        /// Any number may come, and an `Int` has only 32 bits in the browser.
        mutating func offset() throws(RoomProtocol.Result) -> Int { Int(clamping: try long()) }
        mutating func depth() throws(RoomProtocol.Result) -> ChatPicture.Depth {
            guard let depth = ChatPicture.Depth(rawValue: try byte()) else { throw .request }
            return depth
        }
        mutating func file() throws(RoomProtocol.Result) -> RoomFile {
            let file = RoomFile(size: try long(), type: try long(), creator: try long())
            guard file.size <= RoomFile.maxSize else { throw .request }
            return file
        }
        private mutating func characters(_ bytes: Int) throws(RoomProtocol.Result) -> String {
            guard let text = String(bytes: try take(bytes), encoding: .utf8) else { throw .request }
            return text
        }
        mutating func string() throws(RoomProtocol.Result) -> String { try characters(Int(try byte())) }
        mutating func text() throws(RoomProtocol.Result) -> String { try characters(Int(try short())) }
        /// How many stretches (1), and for each its length in bytes (2) and its style (1).
        mutating func styles(of text: String) throws(RoomProtocol.Result) -> ChatStyles {
            var bytes = Data(text.utf8), runs: [ChatRun] = []
            for _ in 0..<(try byte()) {
                let length = Int(try short()), style = ChatStyle(byte: try byte())
                guard length > 0, length <= bytes.count, let text = String(bytes: bytes.prefix(length), encoding: .utf8) else {
                    throw .request
                }
                runs.append(ChatRun(text, style))
                bytes = bytes.dropFirst(length)
            }
            return ChatStyles(runs)
        }
    }
}

/// Something that happened in a room, as sent: number (4), time (4), kind (1), flags (1), from (4), to (4),
/// nickname (length byte first), text (length word first), styles (``RoomAnswer/styled(_:_:)``), what it is about: the
/// other event's number (4, or 0) and, for a reply or a reaction, who wrote that and how it begins (length byte first).
/// A picture then has its width (2) and height (2) on the Mac's screen, a file what ``RoomFile/encoded`` has, and news of
/// a file its ``RoomFileStep`` (1).
struct RoomEvent: Equatable {
    /// What happened, as it is sent.
    enum Kind: UInt8 { case message = 1, action, came, left, lost, note, reaction, reactionBack, picture, file, fileStep }

    var number: UInt32
    /// Seconds since 1904 by local time, like a Mac's own clock.
    var time: UInt32
    var kind: Kind
    var isMine: Bool
    /// Whether the text calls the person at this Mac (``ChatMention``).
    var mentionsMe = false
    var from: UInt32
    /// 0 for the whole room.
    var to: UInt32 = 0
    var nickname: String
    var text: String
    var styles = ChatStyles.plain
    var about: ChatQuote?
    var picture: ChatPicture.Size?
    var file: RoomFile?
    /// What happened to the file in `about`.
    var step: RoomFileStep?

    var encoded: Data {
        var data = Data()
        data.appendUInt32BE(number)
        data.appendUInt32BE(time)
        data.append(kind.rawValue)
        data.append((isMine ? 1 : 0) | (mentionsMe ? 2 : 0))
        data.appendUInt32BE(from)
        data.appendUInt32BE(to)
        data.append(RoomAnswer.string(nickname))
        data.append(RoomAnswer.styled(text, styles))
        data.appendUInt32BE(about?.line ?? 0)
        data.append(RoomAnswer.string(about.map { "\($0.nickname): \($0.text)" } ?? ""))
        if kind == .picture {
            let size = picture.map(ChatPicture.macSize)
            data.appendUInt16BE(UInt16(size?.width ?? 0))
            data.appendUInt16BE(UInt16(size?.height ?? 0))
        }
        if let file { data.append(file.encoded) }
        if let step { data.append(step.rawValue) }
        return data
    }
}

/// An entry of the list of people, as sent: person (4), level (1), flags (1), name and
/// Mac model (each with its length byte first).
public struct RoomPerson: Equatable, Sendable {
    /// 0 for a computer.
    public internal(set) var id: UInt32
    /// How far it is indented below the computers it is behind.
    public internal(set) var level: UInt8 = 0
    public internal(set) var isMe = false
    public internal(set) var takesDirectMessages = false
    public internal(set) var isIdle = false
    public internal(set) var name: String
    /// The model of the Mac. Empty for a computer, and for someone at it.
    public internal(set) var machine = ""

    var encoded: Data {
        var data = Data()
        data.appendUInt32BE(id)
        data.append(level)
        data.append((isMe ? 1 : 0) | (takesDirectMessages ? 2 : 0) | (isIdle ? 4 : 0))
        data.append(RoomAnswer.string(name))
        data.append(RoomAnswer.string(machine))
        return data
    }
}

/// Who is writing something now, as one Mac may know it, as sent: mark (4), count (1), and for each person their
/// number (4) and whether they write to this Mac alone (1).
struct RoomTyping: Equatable {
    /// Someone who is writing.
    struct Writer: Equatable {
        let person: UInt32
        let isToMe: Bool
    }

    /// More of them make no difference to those who read it.
    static let most = 8

    let writers: [Writer]

    init(_ writers: [Writer] = []) {
        self.writers = Array(writers.sorted { $0.person < $1.person }.prefix(Self.most))
    }

    private var body: Data {
        writers.reduce(into: Data()) { data, writer in
            data.appendUInt32BE(writer.person)
            data.append(writer.isToMe ? 1 : 0)
        }
    }

    /// Another number for other people, and 0 for nobody (FNV-1a). A request for news has the last one, so that
    /// the room need not remember what each Mac knows.
    var mark: UInt32 {
        writers.isEmpty ? 0 : max(1, body.reduce(0x811C_9DC5) { ($0 ^ UInt32($1)) &* 0x0100_0193 })
    }

    var encoded: Data {
        var data = Data()
        data.appendUInt32BE(mark)
        data.append(UInt8(writers.count))
        return data + body
    }
}

/// The data of the answers (docs/CLASSIC_CHAT_PROTOCOL.md section 2).
enum RoomAnswer {
    static let maxStringLength = 63
    /// 500 characters of four bytes. With its names, an event then still fits in the four packets that a Mac takes.
    static let maxTextLength = 4 * GlobalTalkChat.maxTextLength

    static func string(_ text: String) -> Data {
        let bytes = utf8(text, limit: maxStringLength)
        return Data([UInt8(bytes.count)]) + bytes
    }

    static func text(_ text: String) -> Data {
        let bytes = utf8(text, limit: maxTextLength)
        var data = Data()
        data.appendUInt16BE(UInt16(bytes.count))
        return data + bytes
    }

    /// A text and its styles: how many stretches (1), and for each its length in bytes (2) and its style (1). What
    /// follows the last one is plain.
    static func styled(_ text: String, _ styles: ChatStyles) -> Data {
        var bytes = Data(), list = Data(), count: UInt8 = 0
        // One after the other, as joining accents with their letters changes the lengths.
        for run in styles.runs(of: text) {
            let part = utf8(run.text, limit: maxTextLength - bytes.count)
            bytes += part
            guard !part.isEmpty, count < ChatStyles.maxRuns else { continue }
            list.appendUInt16BE(UInt16(part.count))
            list.append(run.style.rawValue)
            count += 1
        }
        if styles.isPlain { (list, count) = (Data(), 0) }
        var data = Data()
        data.appendUInt16BE(UInt16(bytes.count))
        return data + bytes + [count] + list
    }

    /// Without half a character at the end. Accents are joined with their letters, as the fonts of the Mac have them.
    private static func utf8(_ text: String, limit: Int) -> Data {
        #if os(WASI)
        let text = text
        #else
        let text = text.precomposedStringWithCanonicalMapping
        #endif
        var bytes = Data()
        for scalar in text.unicodeScalars {
            let next = UTF8.encode(scalar)!
            guard bytes.count + next.count <= limit else { break }
            bytes.append(contentsOf: next)
        }
        return bytes
    }

    static func info(people: Int, name: String, note: String, isLobby: Bool) -> Data {
        var data = Data([isLobby ? 1 : 2])
        data.appendUInt16BE(UInt16(clamping: people))
        return data + string(name) + text(note)
    }

    static func join(session: UInt32, me: UInt32, run: UInt32, start: UInt32, note: String, newest: UInt32) -> Data {
        var data = Data()
        for number in [session, me, run, start] { data.appendUInt32BE(number) }
        data += text(note)
        data.appendUInt32BE(newest)
        return data
    }

    /// As many events as fit, the first ones first. The Mac gets the others with its next request.
    static func news(run: UInt32, people: UInt32, events: [RoomEvent], typing: RoomTyping = RoomTyping(), limit: Int) -> Data {
        let typing = typing.encoded
        let (body, count) = fill(events.lazy.map(\.encoded), limit: limit - 10 - typing.count, most: 255)
        var data = Data()
        data.appendUInt32BE(run)
        data.appendUInt32BE(people)
        data.append(count < events.count ? 1 : 0)
        data.append(UInt8(count))
        return data + body + typing
    }

    /// The people from the one with index `from`, as many as fit.
    static func people(_ people: [RoomPerson], version: UInt32, from: Int, limit: Int) -> Data {
        let (body, count) = fill(people.dropFirst(from).lazy.map(\.encoded), limit: limit - 8, most: Int(UInt16.max))
        var data = Data()
        data.appendUInt32BE(version)
        data.appendUInt16BE(UInt16(clamping: people.count))
        data.appendUInt16BE(UInt16(count))
        return data + body
    }

    /// The dots from `offset` on, after how many bytes there are in all (4).
    static func picture(_ dots: ChatPicture.MacDots, from offset: Int, limit: Int) -> Data {
        var data = Data()
        data.appendUInt32BE(UInt32(dots.bytes.count))
        return data + dots.bytes.dropFirst(offset).prefix(limit - 4)
    }

    private static func fill(_ entries: some Sequence<Data>, limit: Int, most: Int) -> (data: Data, count: Int) {
        var data = Data(), count = 0
        for entry in entries {
            guard count < most, data.count + entry.count <= limit else { break }
            data.append(entry)
            count += 1
        }
        return (data, count)
    }
}
