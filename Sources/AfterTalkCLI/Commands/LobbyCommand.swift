// LobbyCommand.swift
// AfterTalkCLI
//
// What a person types in the Lobby of `aft p2p run`.

import Foundation
import Utilities

/// A command typed in the Lobby: `/name computer text`. A computer with spaces in its name is in quotes.
struct LobbyCommand {
    /// Empty for a line that is no command, such as a path ("/etc/hosts is a file").
    var name = ""
    var computer = ""
    var text = ""

    init(_ line: String) {
        let line = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard line.hasPrefix("/") else { return }
        let parts = line.dropFirst().split(maxSplits: 1, omittingEmptySubsequences: false, whereSeparator: \.isWhitespace)
        let word = parts.first ?? ""
        guard !word.isEmpty, word.allSatisfy(\.isLetter) else { return }
        name = word.lowercased()
        guard parts.count == 2 else { return }
        let rest = parts[1].drop(while: \.isWhitespace)
        if rest.first == "\"", let end = rest.dropFirst().firstIndex(of: "\"") {
            computer = String(rest[rest.index(after: rest.startIndex)..<end])
            text = String(rest[rest.index(after: end)...].drop(while: \.isWhitespace))
        } else if ["msg", "send", "save", "stop"].contains(name) {
            let words = rest.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            computer = words.first.map(String.init) ?? ""
            text = words.count == 2 ? String(words[1].drop(while: \.isWhitespace)) : ""
        } else {
            // The whole line is the name.
            computer = String(rest)
        }
    }
}
