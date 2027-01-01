import Foundation
import PPCToolbox

/// The commands in the dictionary of a program, as the parser looks for them in a script.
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

    private let byFirstWord: [String: [Command]]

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
    }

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
