// EmojiNames.swift
// AfterTalkChat

/// Names such as `:tada:` for emoji, where they can't be shown: on Macs with GlobalTalk Chat, whose text is MacRoman,
/// and in AfterTalk's own windows, which have no font with them. AfterTalk Chat (`classic/chat/Glyphs.c`) has fonts for
/// them, and the same names.
public enum EmojiNames {
    private static let names: [UInt32: Substring] = Dictionary(
        uniqueKeysWithValues: table.split(separator: "\n").compactMap { line in
            let parts = line.split(separator: " ")
            return UInt32(parts[0], radix: 16).map { ($0, parts[1]) }
        }
    )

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
                if let name = names[scalar.value] { result.append(contentsOf: ":\(name):".unicodeScalars) }
                else { result.append(scalar) }
            }
        }
        return String(result)
    }

    /// Two of these make a flag (Unicode Technical Standard #51, Annex B).
    private static func flagLetter(_ scalar: Unicode.Scalar) -> Character? {
        guard (0x1F1E6...0x1F1FF).contains(scalar.value) else { return nil }
        return Unicode.Scalar(scalar.value - 0x1F1E6 + 0x61).map(Character.init)
    }
}
