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
}

/// A node with people in the Lobby.
public struct LobbyNode: Sendable, Hashable, Identifiable {
    /// The Lobby ID. Names can be the same, this can't.
    public let id: Data
    public let name: String
    /// Whether this is our own node.
    public let isSelf: Bool
    public let people: [LobbyPerson]
}

/// Something that was said in the Lobby.
public struct LobbyLine: Sendable, Hashable, Identifiable {
    /// The place in the order that is the same on all nodes.
    public let id: LobbyStamp
    public let isOwn: Bool
    /// The name of the node at which it was written.
    public let node: String
    public let person: LobbyPerson
    public let text: String
    /// Whether the text says what the person does, written as `/me waves`.
    public let isAction: Bool

    public var date: Date { Date(timeIntervalSince1970: Double(id.time) / 1_000) }

    init?(_ record: LobbyRecord, own: Data) {
        guard let content = try? JSONDecoder().decode(LobbyTextContent.self, from: record.body),
              let action = ["say": false, "do": true][content.kind],
              let person = LobbyText.clean(content.person), let node = LobbyText.clean(content.node),
              let text = LobbyText.clean(content.text, limit: GlobalTalkChat.maxTextLength) else { return nil }
        id = record.stamp
        isOwn = record.stamp.run.author == own
        (self.node, self.person, self.text, isAction) = (node, person, text, action)
    }
}

/// The body of a line, as JSON.
struct LobbyTextContent: Codable {
    /// `say` or `do`.
    let kind: String
    let node: String
    let person: LobbyPerson
    let text: String
}

/// The body of a presence, as JSON.
struct LobbyPeopleContent: Codable {
    let node: String
    let people: [LobbyPerson]

    /// As many people as fit into a record.
    func encoded() throws -> Data {
        var people = people
        while true {
            let data = try JSONEncoder().encode(Self(node: node, people: people))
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
        result = result.drop { $0 == " " }.prefix(limit)
        while result.last == " " { result.removeLast() }
        // A single character can hold any number of accents.
        guard !result.isEmpty, result.unicodeScalars.count <= 4 * limit else { return nil }
        return String(result)
    }

    static func clean(_ person: LobbyPerson) -> LobbyPerson? {
        clean(person.name).map { LobbyPerson(name: $0, computer: person.computer.flatMap { clean($0) }) }
    }
}
