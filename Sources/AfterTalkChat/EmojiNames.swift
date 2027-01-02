// EmojiNames.swift
// AfterTalkChat

/// Names such as `:tada:` for emoji. They stand for emoji that can't be shown, such as on Macs with GlobalTalk Chat,
/// whose text is MacRoman, and are a way to write and to find them. AfterTalk Chat (`classic/chat/Glyphs.c`) has the
/// same names.
public enum EmojiNames {
    /// One emoji and its names.
    public struct Emoji: Sendable {
        public let scalar: Unicode.Scalar
        /// At least one. The first is the usual one.
        public let names: [String]
    }

    /// Emoji that belong together, such as the animals.
    public struct Group: Sendable {
        public let name: String
        public let emoji: [Emoji]
    }

    private static let all: [Emoji] = table.split(separator: "\n").compactMap { line in
        let parts = line.split(separator: " ")
        return UInt32(parts[0], radix: 16).flatMap(Unicode.Scalar.init).map {
            Emoji(scalar: $0, names: parts.dropFirst().map(String.init))
        }
    }

    private static let names = Dictionary(uniqueKeysWithValues: all.map { ($0.scalar, $0.names[0]) })

    private static let scalars = Dictionary(
        all.flatMap { emoji in emoji.names.map { ($0, emoji.scalar) } }, uniquingKeysWith: { first, _ in first }
    )

    /// All emoji with a picture in AfterTalk, in the groups and the order of Unicode's list.
    public static let groups: [Group] = groupRanges.map { Group(name: $0.name, emoji: Array(all[$0.lines])) }

    /// The usual name of an emoji, such as `tada`.
    public static func name(of emoji: Unicode.Scalar) -> String? { names[emoji] }

    /// The emoji with this name, such as `tada`.
    public static func emoji(named name: String) -> Unicode.Scalar? { scalars[name.lowercased()] }

    /// Emoji with all words of `text` in one of their names, those that begin with it first.
    public static func search(_ text: String) -> [Emoji] {
        let words = text.lowercased().split(whereSeparator: { " _-:".contains($0) })
        guard !words.isEmpty else { return [] }
        let found = groups.flatMap(\.emoji).filter { emoji in
            emoji.names.contains { name in words.allSatisfy { name.contains($0) } }
        }
        let start = words.joined(separator: "_")
        let isFirst = { (emoji: Emoji) in emoji.names.contains { $0.hasPrefix(start) } }
        return found.filter(isFirst) + found.filter { !isFirst($0) }
    }

    /// The text with a name for each emoji. What only changes an emoji, such as the color of a hand, is left out, and
    /// a family of several emoji becomes their names. The flag of Canada is `:flag_ca:`.
    public static func spellOut(_ text: String) -> String {
        // Below are no emoji that MacRoman lacks.
        guard text.unicodeScalars.contains(where: { $0.value >= 0x200D }) else { return text }
        var result = String.UnicodeScalarView()
        var flag: Character?
        for scalar in text.unicodeScalars {
            if let letter = flagLetter(scalar) {
                if let first = flag {
                    result.append(contentsOf: ":flag_\(first)\(letter):".unicodeScalars)
                    flag = nil
                } else {
                    flag = letter
                }
                continue
            }
            flag = nil
            switch scalar.value {
            case 0x200D, 0xFE0E, 0xFE0F, 0x20E3, 0x1F3FB...0x1F3FF, 0xE0020...0xE007F: break
            default:
                if let name = names[scalar] { result.append(contentsOf: ":\(name):".unicodeScalars) }
                else { result.append(scalar) }
            }
        }
        return String(result)
    }

    /// The opposite of `spellOut`: the text with the emoji for each name between colons, such as `:tada:`, if
    /// `isWanted` is true for it. A name that touches a letter or digit stays, as in `10:100:20`.
    public static func replaceNames(in text: String, where isWanted: (Unicode.Scalar) -> Bool) -> String {
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count > 2 else { return text }
        let touches = { (character: Character?) in character.map { $0.isLetter || $0.isNumber } ?? false }
        var result = String(parts[0])
        var i = 1
        while i < parts.count {
            // parts[i] has a colon before it, and one after it if it isn't the last.
            if i + 1 < parts.count, !touches(result.last), !touches(parts[i + 1].first),
               let emoji = emojiOrFlag(named: String(parts[i])), emoji.unicodeScalars.allSatisfy(isWanted) {
                result += emoji + parts[i + 1]
                i += 2
            } else {
                result += ":" + parts[i]
                i += 1
            }
        }
        return result
    }

    private static func emojiOrFlag(named name: String) -> String? {
        if let emoji = emoji(named: name) { return String(emoji) }
        let letters = name.lowercased().unicodeScalars.suffix(2).compactMap {
            ("a"..."z").contains($0) ? Unicode.Scalar($0.value - 0x61 + 0x1F1E6) : nil
        }
        guard name.utf8.count == 7, name.lowercased().hasPrefix("flag_"), letters.count == 2 else { return nil }
        return String(String.UnicodeScalarView(letters))
    }

    /// Two of these make a flag (Unicode Technical Standard #51, Annex B).
    private static func flagLetter(_ scalar: Unicode.Scalar) -> Character? {
        guard (0x1F1E6...0x1F1FF).contains(scalar.value) else { return nil }
        return Unicode.Scalar(scalar.value - 0x1F1E6 + 0x61).map(Character.init)
    }
}
