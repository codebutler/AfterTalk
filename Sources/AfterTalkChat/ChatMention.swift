// ChatMention.swift
// AfterTalkChat

import Foundation

/// Finds `@nickname` in a message, with which its writer calls someone.
public enum ChatMention {
    /// Where someone is called in a text, whatever the case of the letters.
    ///
    /// - Parameter computer: The computer of a shared room at which they are. Others there can also write
    ///   `@computer/nickname`, which is how the room shows them, and `@computer/AfterTalk` for who has its name.
    public static func ranges(of nickname: String, at computer: String? = nil, in text: String) -> [Range<String.Index>] {
        guard !nickname.isEmpty else { return [] }
        // The long form first: someone can have the name of their computer.
        let long = computer.map { computer in
            // In full, and cut as GlobalTalk Chat gets it.
            ["\(computer)/\(nickname)", LobbyRoom.guest(LobbyPerson(name: nickname), at: computer, Data()).nickname]
        } ?? []
        let names = long + [nickname]
        var found: [Range<String.Index>] = []
        var index = text.startIndex
        while let at = text[index...].firstIndex(of: "@") {
            index = text.index(after: at)
            // Not in the middle of a mail address.
            if at > text.startIndex, isPartOfWord(text[text.index(before: at)]) { continue }
            guard let end = names.lazy.compactMap({ end(of: $0, in: text, from: index) }).first else { continue }
            // It calls someone else, at a computer with this name.
            if computer != nil, text[end...].first == "/", text[end...].dropFirst().first.map(isPartOfWord) == true { continue }
            found.append(at..<end)
            index = end
        }
        return found
    }

    /// The end of a name that stands at `start` as a whole.
    private static func end(of name: String, in text: String, from start: String.Index) -> String.Index? {
        var index = start
        for character in name {
            guard index < text.endIndex, text[index].lowercased() == character.lowercased() else { return nil }
            index = text.index(after: index)
        }
        return index < text.endIndex && isPartOfWord(text[index]) ? nil : index
    }

    /// A name after such a character is not seen as a call.
    public static func isPartOfWord(_ character: Character) -> Bool { character.isLetter || character.isNumber }
}
