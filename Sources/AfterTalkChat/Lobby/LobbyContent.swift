// LobbyContent.swift
// AfterTalkChat
//
// What the records of the Lobby say (docs/P2P_PROTOCOL.md section 11.5). Nodes pass on what they don't
// understand, so new kinds of content need no new version of the exchange.

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
import AppleTalkCore

/// Someone in the Lobby, as the node says at which they are.
public struct LobbyPerson: Sendable, Hashable, Codable {
    public let name: String
    /// The computer behind the node from which the person takes part, such as "Macintosh SE/30". `nil` for
    /// the one that runs AfterTalk.
    public let computer: String?

    public init(name: String, computer: String? = nil) {
        self.name = name
        self.computer = computer
    }

    /// Whether this is who uses AfterTalk at the computer `node`, and has its name. So there is no need to
    /// show the name twice.
    public func isUser(of node: String) -> Bool {
        computer == nil && name == ChatServerConfiguration.nickname(forComputer: node)
    }
}

/// A node with people in the Lobby.
public struct LobbyNode: Sendable, Hashable, Identifiable {
    /// The Lobby ID. Names can be the same, this can't.
    public let id: Data
    public let name: String
    /// Whether this is our own node.
    public let isSelf: Bool
    public let people: [LobbyPerson]
    /// Whether the user hides what its people say.
    public let isBlocked: Bool
    /// Those of ``people`` who have not touched their computers for a while.
    public let idle: Set<LobbyPerson>

    public init(
        id: Data, name: String, isSelf: Bool, people: [LobbyPerson], idle: Set<LobbyPerson> = [], isBlocked: Bool = false
    ) {
        (self.id, self.name, self.isSelf, self.people) = (id, name, isSelf, people)
        (self.idle, self.isBlocked) = (idle, isBlocked)
    }
}

/// Something that was said in the Lobby.
public struct LobbyLine: Sendable, Hashable, Identifiable {
    /// The place in the order that is the same on all nodes.
    public let id: LobbyStamp
    public let isOwn: Bool
    /// The name of the node at which it was written.
    public let node: String
    public let person: LobbyPerson
    /// Of a picture, what ``ChatPicture/text(for:)`` says.
    public let text: String
    public let styles: ChatStyles
    public let picture: LobbyPictureName?
    /// The text of a reaction is its emoji.
    public let kind: ChatPostKind
    /// What a reply answers, or a reaction is about.
    public private(set) var about: LobbyQuote?
    /// Whether the text says what the person does, written as `/me waves`.
    public var isAction: Bool { kind == .do }

    public var date: Date { Date(timeIntervalSince1970: Double(id.time) / 1_000) }

    init?(_ record: LobbyRecord, own: Data) {
        guard let content = try? JSONDecoder().decode(LobbyTextContent.self, from: record.body),
              let kind = ChatPostKind(rawValue: content.kind),
              let person = LobbyText.clean(content.person), let node = LobbyText.clean(content.node),
              let text = LobbyText.clean(content.text, limit: GlobalTalkChat.maxTextLength) else { return nil }
        id = record.stamp
        isOwn = record.stamp.run.author == own
        about = content.about?.cleaned
        if kind.isReaction, about == nil || ChatReaction.emoji(text) == nil { return nil }
        let picture = content.picture.flatMap { $0.isValid && kind == .say ? $0 : nil }
        self.picture = picture
        (self.node, self.person, self.kind) = (node, person, kind)
        self.text = picture.map { ChatPicture.text(for: $0.size) } ?? text
        styles = picture != nil ? .plain : content.styles?.moved(from: content.text, to: text) ?? .plain
    }

    /// The line without words of blocked nodes, or `nil` if nothing is left: who quotes one would show them otherwise.
    func without(_ blocked: Set<Data>) -> LobbyLine? {
        if blocked.contains(id.run.author) { return nil }
        guard let about, blocked.contains(about.to.run.author) else { return self }
        if kind.isReaction { return nil }
        var line = self
        line.about = nil
        return line
    }
}

/// Who wrote in the Lobby last at another node, whether they are still there or not.
public struct LobbyWriter: Sendable, Equatable, Identifiable {
    /// The Lobby ID of the node.
    public let id: Data
    /// The name of the node.
    public let name: String
    public let person: LobbyPerson
    /// Who uses AfterTalk there, if they wrote too: the one who can get messages. `person` may be at a Mac.
    public let user: LobbyPerson?
    public let date: Date

    public init(id: Data, name: String, person: LobbyPerson, user: LobbyPerson? = nil, date: Date) {
        (self.id, self.name, self.person, self.date) = (id, name, person, date)
        self.user = person.computer == nil ? person : user
    }
}

/// The body of a line, as JSON.
struct LobbyTextContent: Codable {
    /// One of ``ChatPostKind``.
    let kind: String
    let node: String
    let person: LobbyPerson
    let text: String
    /// Left out if all is plain.
    let styles: ChatStyles?
    /// Of a reply or a reaction.
    let about: LobbyQuote?
    /// The picture that the text stands for.
    var picture: LobbyPictureName?
}

/// The body of a presence, as JSON.
struct LobbyPeopleContent: Codable {
    /// How many people of one node count. More don't sit at one computer and the Macs on its cable.
    static let maxPeople = 32

    let node: String
    let people: [LobbyPerson]
    /// The places in ``people`` of those who have not touched their computers for a while.
    var idle: [Int]?

    /// As many people as count and fit into a record.
    func encoded() throws -> Data {
        var people = Array(people.prefix(Self.maxPeople))
        while true {
            let data = try JSONEncoder().encode(Self(node: node, people: people, idle: idle?.filter { $0 < people.count }))
            if data.count <= LobbyRecord.maxBodyLength || people.isEmpty { return data }
            people.removeLast()
        }
    }
}

/// Text from other people, made fit to be shown.
enum LobbyText {
    /// One line without invisible characters, or `nil` if nothing is left. Names that end up in a terminal
    /// or a window must not be able to change what is around them.
    static func clean(_ text: String, limit: Int = GlobalTalkChat.maxNicknameLength) -> String? {
        guard var result = visible(text)?.prefix(limit) else { return nil }
        while result.last == " " { result.removeLast() }
        return fits(result, limit: limit) ? String(result) : nil
    }

    /// A single character can hold any number of accents, so their number has a limit too.
    static func fits(_ text: some StringProtocol, limit: Int) -> Bool {
        text.count <= limit && text.unicodeScalars.count <= 4 * limit
    }

    /// The whole text on one line, without invisible characters and without spaces around it.
    static func visible(_ text: String) -> String? {
        let scalars = text.unicodeScalars.map { scalar -> Unicode.Scalar in
            switch scalar.properties.generalCategory {
            case .control, .lineSeparator, .paragraphSeparator: " "
            default: scalar
            }
        }.filter { scalar in
            // Format characters reverse the direction of the text, among others. The joiner belongs to emoji.
            scalar.properties.generalCategory != .format || scalar == "\u{200D}"
        }
        var result = String(String.UnicodeScalarView(scalars))[...]
        result = result.drop { $0 == " " }
        while result.last == " " { result.removeLast() }
        return result.isEmpty ? nil : String(result)
    }

    static func clean(_ person: LobbyPerson) -> LobbyPerson? {
        clean(person.name).map { LobbyPerson(name: $0, computer: person.computer.flatMap { clean($0) }) }
    }
}
