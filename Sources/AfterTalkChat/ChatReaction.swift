// ChatReaction.swift
// AfterTalkChat
//
// Replies with a quote, and emoji reactions. Both are lines of the history like all others, so every way to get a
// room's lines brings them too.

import Foundation
import Utilities

/// What a reply or a reaction is about. It holds the words itself, as the line can be gone from the history.
public struct ChatQuote: Sendable, Hashable {
    public static let maxLength = 80

    /// The line's number, or 0 if this room doesn't have it.
    public let line: UInt32
    public let nickname: String
    /// The start of the line, at most ``maxLength`` characters.
    public let text: String

    public init(line: UInt32, nickname: String, text: String) {
        self.line = line
        self.nickname = nickname
        self.text = text.count > Self.maxLength ? "\(text.prefix(Self.maxLength - 1))…" : text
    }

    /// As people read it in a program that can't show it apart from the text.
    public var summary: String { "\(nickname): “\(text)”" }
}

/// A reaction as windows show it, below the line that it is about.
public struct ChatReaction: Sendable, Equatable {
    /// More different ones on one line are not taken.
    public static let most = 8

    public let emoji: String
    /// Whoever chose it, the first one first.
    public internal(set) var users: [UInt32]
    public internal(set) var nicknames: [String]

    /// The emoji, if it is one that all our programs can show, and nothing else.
    public static func emoji(_ text: String) -> String? {
        let scalars = text.unicodeScalars.filter { $0 != "\u{FE0F}" }
        guard scalars.count == 1, let emoji = scalars.first, EmojiNames.name(of: emoji) != nil else { return nil }
        return String(Character(emoji))
    }

    /// The reactions to each line, in the order in which they came.
    public static func all(in lines: some Sequence<ChatLine>) -> [UInt32: [ChatReaction]] {
        var all: [UInt32: [ChatReaction]] = [:]
        for line in lines {
            guard case .reaction(let isOn) = line.event, let about = line.about?.line, about != 0 else { continue }
            var reactions = all[about] ?? []
            defer { all[about] = reactions }
            guard let index = reactions.firstIndex(where: { $0.emoji == line.text }) else {
                if isOn, reactions.count < most {
                    reactions.append(ChatReaction(emoji: line.text, users: [line.user], nicknames: [line.nickname]))
                }
                continue
            }
            let place = reactions[index].users.firstIndex(of: line.user)
            if isOn, place == nil {
                reactions[index].users.append(line.user)
                reactions[index].nicknames.append(line.nickname)
            } else if !isOn, let place {
                reactions[index].users.remove(at: place)
                reactions[index].nicknames.remove(at: place)
                if reactions[index].users.isEmpty { reactions.remove(at: index) }
            }
        }
        return all
    }
}

/// What kind of line someone writes, as the Lobby sends it.
public enum ChatPostKind: String, Sendable, Hashable, Codable {
    case say, `do`, react, unreact

    public var event: ChatLine.Event {
        switch self {
        case .say: .message
        case .do: .action
        case .react: .reaction(isOn: true)
        case .unreact: .reaction(isOn: false)
        }
    }

    /// Such a line of the Lobby as people read it in a terminal.
    public func summary(of text: String, by name: String, about: LobbyQuote?) -> String {
        let quote = about.map { ChatQuote(line: 0, nickname: $0.name, text: $0.text) }
        return ChatLine(id: 0, date: .distantPast, event: event, user: 0, nickname: name, text: text, about: quote).summary
    }

    public var isReaction: Bool { self == .react || self == .unreact }

    /// `nil` for someone who came or went, which the Lobby tells in another way, and for pictures, which it doesn't take.
    init?(_ event: ChatLine.Event) {
        switch event {
        case .message: self = .say
        case .action: self = .do
        case .reaction(let isOn): self = isOn ? .react : .unreact
        case .presence, .picture: return nil
        }
    }
}

/// What a reply or a reaction in the Lobby is about.
public struct LobbyQuote: Sendable, Hashable, Codable {
    public let to: LobbyStamp
    /// Who wrote that, and how it begins, for those who don't have it any more.
    public let name: String
    public let text: String

    public init(to: LobbyStamp, name: String, text: String) { (self.to, self.name, self.text) = (to, name, text) }

    /// Made fit to be shown, or `nil` if nothing is left.
    var cleaned: LobbyQuote? {
        guard let name = LobbyText.clean(name, limit: GlobalTalkChat.maxNicknameLength * 2),
              let text = LobbyText.clean(text, limit: ChatQuote.maxLength) else { return nil }
        return LobbyQuote(to: to, name: name, text: text)
    }
}
