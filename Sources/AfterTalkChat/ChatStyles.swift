// ChatStyles.swift
// AfterTalkChat
//
// Bold, italic, underlined and colored text in messages. A message keeps its plain text, and the styles are a
// list beside it, as the Mac stores styled text itself (Inside Macintosh: Text, p. 2-15). So search, speech and
// programs without styles never see any markup.

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif

/// The colors that a message can have. They have names and not numbers, because each program shows its own shade, which
/// can be read on its background.
public enum ChatColor: UInt8, Sendable, CaseIterable {
    case red = 1, orange, green, blue, purple, gray

    /// As in a menu.
    public var title: String { name.prefix(1).uppercased() + name.dropFirst() }
    public var name: String {
        switch self {
        case .red: "red"
        case .orange: "orange"
        case .green: "green"
        case .blue: "blue"
        case .purple: "purple"
        case .gray: "gray"
        }
    }
    public init?(name: String) {
        guard let color = Self.allCases.first(where: { $0.name == name.lowercased() }) else { return nil }
        self = color
    }
}

/// How a letter looks.
public struct ChatStyle: OptionSet, Sendable, Hashable {
    /// Bits 0 to 2 are those of QuickDraw's `Style` (Inside Macintosh, Volume I, p. 171), and bits 4 to 6 the color.
    public let rawValue: UInt8

    public init(rawValue: UInt8) { self.rawValue = rawValue }

    /// Takes a byte from elsewhere. What a later version may add is left out.
    init(byte: UInt8) {
        self = ChatStyle(rawValue: byte & 0x07).with(ChatColor(rawValue: byte >> 4 & 0x07))
    }

    public static let plain: ChatStyle = []
    public static let bold = ChatStyle(rawValue: 1)
    public static let italic = ChatStyle(rawValue: 2)
    public static let underline = ChatStyle(rawValue: 4)

    /// For programs that read and write messages.
    public static let names: [(name: String, style: ChatStyle)] = [("bold", .bold), ("italic", .italic), ("underline", .underline)]

    /// `nil` for the usual color of text.
    public var color: ChatColor? { ChatColor(rawValue: rawValue >> 4) }

    public func with(_ color: ChatColor?) -> ChatStyle {
        ChatStyle(rawValue: rawValue & 0x0F | (color?.rawValue ?? 0) << 4)
    }
}

/// A stretch of a text in one style.
public struct ChatRun: Sendable, Hashable {
    public let text: String
    public let style: ChatStyle

    public init(_ text: String, _ style: ChatStyle = .plain) {
        (self.text, self.style) = (text, style)
    }
}

/// The styles of a text, without the text itself.
public struct ChatStyles: Sendable, Hashable {
    /// More stretches are not sent, counted with the plain ones between them: with the longest message, they still fit
    /// in the one request of a Mac (docs/CLASSIC_CHAT_PROTOCOL.md section 2).
    static let maxRuns = 19
    /// More Unicode scalars than a message can have.
    private static let maxLength = 4 * GlobalTalkChat.maxTextLength

    /// One for each Unicode scalar of the text. Those at the end that are plain are left out, so that equal styles are
    /// equal.
    private var each: [ChatStyle] = []

    public static let plain = ChatStyles()
    public var isPlain: Bool { each.isEmpty }

    init() {}

    public init(_ runs: [ChatRun]) {
        each = runs.flatMap { run in Array(repeating: run.style, count: run.text.unicodeScalars.count) }
        trim()
    }

    /// Stretches that follow each other, by their number of Unicode scalars.
    init(lengths: [(Int, ChatStyle)]) {
        for (length, style) in lengths.prefix(Self.maxRuns) {
            // Not a sum, as the length can be any number that a peer sent.
            guard length > 0, length <= Self.maxLength - each.count else { break }
            each += Array(repeating: style, count: length)
        }
        trim()
    }

    private mutating func trim() {
        while each.last == .plain { each.removeLast() }
    }

    /// The style of the Unicode scalar at a place.
    public subscript(index: Int) -> ChatStyle { each.indices.contains(index) ? each[index] : .plain }

    // MARK: - Editing

    public mutating func replace(_ range: Range<Int>, with style: ChatStyle, count: Int) {
        if each.count < range.upperBound {
            each += Array(repeating: .plain, count: range.upperBound - each.count)
        }
        each.replaceSubrange(range, with: Array(repeating: style, count: count))
        trim()
    }

    public mutating func change(_ range: Range<Int>, _ change: (ChatStyle) -> ChatStyle) {
        for index in range { replace(index..<(index + 1), with: change(self[index]), count: 1) }
    }

    /// The styles of the text without its first Unicode scalars.
    public func dropFirst(_ count: Int) -> ChatStyles {
        var rest = self
        rest.each.removeFirst(min(count, each.count))
        return rest
    }

    /// The styles for a text that was made from `old` by leaving out characters and by putting spaces in place of
    /// control characters, as all checks of a message do. They are cut to as many stretches as can be sent.
    func moved(from old: String, to new: String) -> ChatStyles {
        if isPlain { return .plain }
        let old = Array(old.unicodeScalars)
        var place = 0, moved = ChatStyles()
        for scalar in new.unicodeScalars {
            while place < old.count, old[place] != scalar, scalar != " " || !Self.becomesSpace(old[place]) { place += 1 }
            moved.each.append(self[place])
            place += 1
        }
        moved.trim()
        return ChatStyles(lengths: moved.lengths)
    }

    private static func becomesSpace(_ scalar: Unicode.Scalar) -> Bool {
        [.control, .lineSeparator, .paragraphSeparator].contains(scalar.properties.generalCategory)
    }

    // MARK: - Stretches

    private var lengths: [(Int, ChatStyle)] {
        each.reduce(into: []) { runs, style in
            if runs.last?.1 == style { runs[runs.count - 1].0 += 1 } else { runs.append((1, style)) }
        }
    }

    /// The text in stretches of one style. A character of several Unicode scalars is not taken apart.
    public func runs(of text: String) -> [ChatRun] {
        if isPlain { return text.isEmpty ? [] : [ChatRun(text)] }
        var runs: [ChatRun] = [], place = 0, current = ""
        var style = self[0]
        for character in text {
            if self[place] != style {
                runs.append(ChatRun(current, style))
                (current, style) = ("", self[place])
            }
            current.append(character)
            place += character.unicodeScalars.count
        }
        if !current.isEmpty { runs.append(ChatRun(current, style)) }
        return runs
    }
}

/// As JSON, a list of numbers: the length of a stretch in Unicode scalars, its style, the next length and so on.
extension ChatStyles: Codable {
    public init(from decoder: any Decoder) throws {
        // Nobody loses a message because of its styles.
        let numbers = (try? decoder.singleValueContainer().decode([Int].self)) ?? []
        self.init(lengths: stride(from: 0, to: numbers.count - 1, by: 2).prefix(Self.maxRuns).map {
            (numbers[$0], ChatStyle(byte: UInt8(truncatingIfNeeded: numbers[$0 + 1])))
        })
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(lengths.flatMap { [$0.0, Int($0.1.rawValue)] })
    }

    /// For JSON that leaves it out if all is plain.
    var ifAny: ChatStyles? { isPlain ? nil : self }
}
