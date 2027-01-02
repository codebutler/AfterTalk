// ReferenceTests.swift
// AfterTalkCLITests
//
// The commands in the documentation, checked against the commands that `aft` accepts.

#if !os(WASI)

import Foundation
import Testing

// Finishes in seconds alone, but each `aft` can wait a while for its turn on a busy machine.
@Suite("aft: help and documentation", .timeLimit(.minutes(5)))
struct ReferenceTests {
    let computer: AftComputer

    init() throws {
        computer = try AftComputer("reference")
    }

    @Test("`--version` and `--help` work, and a mistyped command is an error")
    func basics() async throws {
        defer { computer.remove() }
        let version = try await computer.aft(["--version"])
        #expect(version.exitCode == 0)
        #expect(!version.output.isEmpty, "\(version)")

        let help = try await computer.aft(["afp", "connect", "--help"])
        #expect(help.exitCode == 0)
        #expect(help.output.contains("--host"))

        let mistake = try await computer.aft(["afp", "conect"])
        #expect(mistake.exitCode == 64, "\(mistake)")
    }

    @Test("Every example in the documentation uses commands and options that exist")
    func examples() async throws {
        defer { computer.remove() }
        // Takes many seconds of processor time in a debug build, so it runs once for both pages.
        let help = try await computer.aft(["--experimental-dump-help"], timeout: .seconds(240))
        let root = try JSONDecoder().decode(Help.self, from: Data(help.output.utf8)).command
        for path in ["docs/REFERENCE.md", "website/src/content/docs/docs/cli.md"] {
            try check(path, against: root)
        }
    }

    private func check(_ path: String, against root: Command) throws {
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let page = try String(contentsOf: repository.appendingPathComponent(path), encoding: .utf8)
        let examples = shellExamples(in: page).compactMap(aftArguments)
        #expect(!examples.isEmpty)

        for arguments in examples {
            var command = root
            var options = root.optionNames
            var words = arguments[...]
            while let subcommands = command.subcommands {
                if let named = subcommands.first(where: { $0.answers(to: words.first) }) {
                    command = named
                    words = words.dropFirst()
                } else if let standard = subcommands.first(where: { $0.commandName == command.defaultSubcommand }) {
                    command = standard
                } else {
                    break
                }
                options.formUnion(command.optionNames)
            }
            let example = "aft " + arguments.joined(separator: " ")
            if command.subcommands != nil, let word = words.first, !word.hasPrefix("-") {
                Issue.record("\(path): no command “\(word)” in: \(example)")
            }
            for word in words where word.hasPrefix("--") && word.count > 2 {
                let name = String(word.dropFirst(2).prefix { $0 != "=" })
                #expect(options.contains(name) || ["help", "version"].contains(name), "\(path): no option --\(name) in: \(example)")
            }
        }
    }

    // MARK: - Reading the pages

    /// The lines of all shell code blocks. A line that ends in a backslash continues on the next one.
    private func shellExamples(in page: String) -> [String] {
        var examples: [String] = []
        var isShell = false
        var continues = false
        for line in page.split(separator: "\n", omittingEmptySubsequences: false).map({ $0.trimmingCharacters(in: .whitespaces) }) {
            if line.hasPrefix("```") {
                isShell = ["```bash", "```sh", "```shell", "```console"].contains(line)
                continues = false
            } else if isShell {
                let ends = !line.hasSuffix("\\")
                let text = ends ? line : String(line.dropLast())
                if continues { examples[examples.count - 1] += " " + text } else { examples.append(text) }
                continues = !ends
            }
        }
        return examples
    }

    /// The arguments of `aft` in one shell command, or nil if the line runs something else.
    private func aftArguments(_ line: String) -> [String]? {
        var words: [String] = []
        var word: String?
        var quote: Character?
        scan: for character in line {
            switch character {
            case _ where character == quote:
                quote = nil
            case _ where quote != nil:
                word?.append(character)
            case "\"", "'":
                quote = character
                word = word ?? ""
            case "#" where word == nil, "|", ">", ";", "&":
                break scan
            case " ":
                if let done = word { words.append(done) }
                word = nil
            default:
                word = (word ?? "") + String(character)
            }
        }
        if let word { words.append(word) }
        // Variables such as AFTERTALK_PASSWORD="secret" and `sudo` may come before the command.
        let start = words.firstIndex { $0 != "sudo" && $0 != "$" && !$0.prefix { $0 != "/" }.contains("=") }
        guard let start, words[start] == "aft" || words[start].hasSuffix("/aft") else { return nil }
        return Array(words[(start + 1)...])
    }

    // MARK: - ArgumentParser's description of the commands

    private struct Help: Decodable {
        let command: Command
    }

    private struct Command: Decodable {
        struct Argument: Decodable {
            struct Name: Decodable {
                let name: String
            }

            let names: [Name]?
        }

        let commandName: String
        let aliases: [String]?
        let defaultSubcommand: String?
        let subcommands: [Command]?
        let arguments: [Argument]?

        func answers(to word: String?) -> Bool {
            word.map { $0 == commandName || (aliases ?? []).contains($0) } ?? false
        }

        var optionNames: Set<String> {
            Set((arguments ?? []).flatMap { $0.names ?? [] }.map(\.name))
        }
    }
}

#endif
