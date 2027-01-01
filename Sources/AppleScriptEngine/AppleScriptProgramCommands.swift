import Foundation
import PPCToolbox

/// The commands and classes in the dictionary of a program, as the parser looks for them in a script.
///
/// AppleScript reads a script with the dictionary of the program that a `tell` block names (*AppleScript Language
/// Guide*, Ch. 1, "Dictionaries"), because the names of commands and parameters can have several words, which nothing
/// else marks: `send message "Hi" in room "Lobby"`. The names are in the `'aete'` resource (*Inside Macintosh: IAC*,
/// Ch. 8, "Structure of Apple Event Terminology Resources").
struct AppleScriptProgramCommands: Sendable {
    /// The name of a parameter. `label` is the name as ``AppleScriptTermResolver`` knows it.
    struct Parameter: Sendable {
        let label: String
        let words: [String]
    }

    struct Command: Sendable {
        let name: String
        let words: [String]
        /// Names with more words come first.
        let parameters: [Parameter]

        /// Whether the command has a parameter of this name. A raw code such as `«class insh»` always counts, as in
        /// ``AppleScriptTermResolver/resolveParameterKeyword(label:on:)``.
        func hasParameter(_ label: String) -> Bool {
            if case .type? = AppleScriptTermResolver.rawCode(label) { return true }
            return parameters.contains { $0.label == label }
        }
    }

    /// The name of a class, such as `room`, `rooms` or `chat window`.
    struct ElementClass: Sendable {
        let name: String
        let words: [String]
        /// `rooms` alone means every room.
        let isPlural: Bool
    }

    private let byFirstWord: [String: [Command]]
    private let classesByFirstWord: [String: [ElementClass]]
    /// The names of properties, classes and constants.
    private let terms: Set<String>

    /// Classes of values. In a script their names are types, as in `x as list`.
    private static let valueClasses: Set<String> = [
        "application", "text", "string", "styled text", "international text", "list", "record", "integer", "small integer",
        "real", "number", "boolean", "date", "reference", "class", "type class", "constant", "data", "script", "null",
    ]

    init(_ dictionaries: [AETEDictionary]) {
        var found: [[String]: Command] = [:]
        for event in dictionaries.flatMap(\.suites).flatMap(\.events) {
            let (name, words) = Self.split(event.name)
            guard !words.isEmpty else { continue }
            let parameters = event.parameters.map { Self.split($0.name) }.filter { !$0.words.isEmpty }
                .map { Parameter(label: $0.name, words: $0.words) }
            // As in the resolver, a later definition replaces an earlier one.
            found[words] = Command(name: name, words: words, parameters: parameters.sorted { $0.words.count > $1.words.count })
        }
        byFirstWord = Dictionary(grouping: found.values, by: { $0.words[0] })
            .mapValues { $0.sorted { $0.words.count > $1.words.count } }

        var classes: [String: ElementClass] = [:]
        var terms: Set<String> = []
        for suite in dictionaries.flatMap(\.suites) {
            for item in suite.classes {
                // A plural is a class of its own with the plural flag on its first property, or a property with the
                // flag and the name.
                let isPlural = item.properties.contains { $0.isPlural && Self.split($0.name).words.isEmpty }
                var names = [(Self.split(item.name), isPlural)]
                names += item.properties.filter(\.isPlural).map { (Self.split($0.name), true) }
                // As in the resolver, the plural with an `s` works if the dictionary has none.
                if let (name, words) = names.first?.0, !isPlural, !name.hasSuffix("s"), let last = words.last,
                   classes[name + "s"] == nil {
                    names.append(((name + "s", words.dropLast() + [last + "s"]), true))
                }
                for ((name, words), isPlural) in names where !words.isEmpty && !Self.valueClasses.contains(name) {
                    classes[name] = ElementClass(name: name, words: words, isPlural: isPlural)
                }
                terms.formUnion(names.map(\.0.name) + item.properties.map { Self.split($0.name).name })
            }
            terms.formUnion(suite.enumerations.flatMap(\.enumerators).map { Self.split($0.name).name })
        }
        self.terms = terms
        classesByFirstWord = Dictionary(grouping: classes.values, by: { $0.words[0] })
            .mapValues { $0.sorted { $0.words.count > $1.words.count } }
    }

    /// The classes whose name starts with `word`, the longest names first.
    func classes(startingWith word: String) -> [ElementClass] {
        classesByFirstWord[word] ?? []
    }

    /// Whether the dictionary has a property, class or constant of this name.
    func hasTerm(_ name: String) -> Bool { terms.contains(name) }

    /// The commands whose name starts with `word`, the longest names first.
    func commands(startingWith word: String) -> [Command] {
        byFirstWord[word] ?? []
    }

    private static func split(_ text: String) -> (name: String, words: [String]) {
        let name = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return (name, name.split(whereSeparator: \.isWhitespace).map(String.init))
    }
}

/// A `tell application` block, which can be parsed again when the dictionary of the program is there.
struct AppleScriptTellBlock: Sendable {
    let target: TellTargetExpr
    let location: AppleScriptSourceLocation
    /// Why the block could not be parsed without the dictionary, if so.
    let failure: AppleScriptError?
    let isSingleLine: Bool
    /// The parser as it was before the block's body.
    private let start: AppleScriptParserState

    init(
        target: TellTargetExpr, location: AppleScriptSourceLocation, failure: AppleScriptError?, isSingleLine: Bool,
        start: AppleScriptParserState
    ) {
        self.target = target
        self.location = location
        self.failure = failure
        self.isSingleLine = isSingleLine
        self.start = start
    }

    /// Parses the body with the commands in `dictionaries`, and returns it with the blocks inside it.
    func parse(with dictionaries: [AETEDictionary]) throws -> (body: [AppleScriptStatement], tells: [AppleScriptTellBlock]) {
        var parser = start.parser
        return try parser.parseTellBody(isSingleLine: isSingleLine, commands: AppleScriptProgramCommands(dictionaries))
    }
}
