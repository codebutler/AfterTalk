// SnippetSyntaxHighlighterTests.swift
// SwiftImGuiTests

import Foundation
import Testing
@testable import SwiftImGui

@Suite("SnippetSyntaxHighlighter")
struct SnippetSyntaxHighlighterTests {

    // MARK: - Helpers

    /// Verifies that tokens are in-bounds, non-empty, strictly contiguous, non-overlapping,
    /// cover the entire UTF-8 byte range `0..<source.utf8.count`, and align to valid UTF-8
    /// scalar boundaries.
    private func assertContiguousCoverage(
        _ source: String,
        tokens: [SnippetHighlightToken],
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        let bytes = Array(source.utf8)
        if bytes.isEmpty {
            #expect(tokens.isEmpty, sourceLocation: sourceLocation)
            return
        }
        var cursor = 0
        for tok in tokens {
            #expect(!tok.utf8Range.isEmpty, "Empty span at \(tok.utf8Range)", sourceLocation: sourceLocation)
            #expect(tok.utf8Range.lowerBound == cursor, "Gap or overlap before \(tok.utf8Range), expected \(cursor)", sourceLocation: sourceLocation)
            #expect(tok.utf8Range.upperBound <= bytes.count, "Out-of-bounds span \(tok.utf8Range) > \(bytes.count)", sourceLocation: sourceLocation)
            // Range boundaries must never split a UTF-8 multi-byte code point
            let slice = Array(bytes[tok.utf8Range])
            #expect(String(bytes: slice, encoding: .utf8) != nil, "Invalid UTF-8 boundary at \(tok.utf8Range)", sourceLocation: sourceLocation)
            cursor = tok.utf8Range.upperBound
        }
        #expect(cursor == bytes.count, "Coverage stopped at \(cursor) of \(bytes.count) bytes", sourceLocation: sourceLocation)
    }

    private func slice(_ source: String, _ range: Range<Int>) -> String {
        String(decoding: Array(source.utf8)[range], as: UTF8.self)
    }

    private func nonPlainTokens(_ source: String, language: SnippetLanguage) -> [(String, SnippetTokenKind, Bool)] {
        let tokens = SnippetSyntaxHighlighter.tokenize(source, language: language)
        assertContiguousCoverage(source, tokens: tokens)
        return tokens
            .filter { $0.kind != .plain }
            .map { (slice(source, $0.utf8Range), $0.kind, $0.isBold) }
    }

    // MARK: - JSON

    @Test("JSON distinguishes object keys, string values, numbers, booleans, null, and punctuation")
    func jsonClassification() {
        let json = """
        {
          "servers": {
            "aftertalk": {
              "type": "stdio",
              "command": "/Applications/AfterTalk.app/Contents/MacOS/aft",
              "args": ["mcp"],
              "port": 8748,
              "ratio": -3.14e+2,
              "readOnly": false,
              "enabled": true,
              "note": null
            }
          }
        }
        """

        let tokens = SnippetSyntaxHighlighter.tokenize(json, language: .json)
        assertContiguousCoverage(json, tokens: tokens)

        let byText: [(String, SnippetTokenKind)] = tokens.map { (slice(json, $0.utf8Range), $0.kind) }

        // Object keys
        for key in ["\"servers\"", "\"aftertalk\"", "\"type\"", "\"command\"", "\"args\"", "\"port\"", "\"ratio\"", "\"readOnly\"", "\"enabled\"", "\"note\""] {
            #expect(byText.contains(where: { $0.0 == key && $0.1 == .key }), "Expected \(key) as .key")
        }
        // String values
        for val in ["\"stdio\"", "\"/Applications/AfterTalk.app/Contents/MacOS/aft\"", "\"mcp\""] {
            #expect(byText.contains(where: { $0.0 == val && $0.1 == .string }), "Expected \(val) as .string")
        }
        // Numbers
        #expect(byText.contains(where: { $0.0 == "8748" && $0.1 == .number }))
        #expect(byText.contains(where: { $0.0 == "-3.14e+2" && $0.1 == .number }))
        // Booleans / null
        for kw in ["false", "true", "null"] {
            #expect(tokens.contains(where: { slice(json, $0.utf8Range) == kw && $0.kind == .boolean && $0.isBold }))
        }
        // Punctuation
        #expect(tokens.contains(where: { slice(json, $0.utf8Range).contains("{") && $0.kind == .punctuation }))
        #expect(tokens.contains(where: { slice(json, $0.utf8Range).contains("}") && $0.kind == .punctuation }))
    }

    @Test("JSON handles escaped quotes, backslashes, and multi-byte UTF-8 characters cleanly")
    func jsonEscapesAndUTF8() {
        let json = #"{"café": "path \"/Applications/Éric’s Mac\\aft\""}"#
        let tokens = SnippetSyntaxHighlighter.tokenize(json, language: .json)
        assertContiguousCoverage(json, tokens: tokens)

        #expect(tokens.contains(where: { slice(json, $0.utf8Range) == "\"café\"" && $0.kind == .key }))
        #expect(tokens.contains(where: {
            slice(json, $0.utf8Range) == #""path \"/Applications/Éric’s Mac\\aft\"""# && $0.kind == .string
        }))
    }

    // MARK: - TOML

    @Test("TOML highlights section headers, keys, strings, numbers, booleans, punctuation, and comments")
    func tomlClassification() {
        let toml = """
        # AfterTalk MCP server
        [mcp_servers.aftertalk]
        command = "/Applications/AfterTalk.app/Contents/MacOS/aft"
        args = ["mcp"]
        port = 8748
        read_only = false # inline comment
        literal = 'raw\\path'
        """

        let tokens = SnippetSyntaxHighlighter.tokenize(toml, language: .toml)
        assertContiguousCoverage(toml, tokens: tokens)

        #expect(tokens.contains(where: { slice(toml, $0.utf8Range) == "# AfterTalk MCP server" && $0.kind == .comment }))
        #expect(tokens.contains(where: { slice(toml, $0.utf8Range) == "[mcp_servers.aftertalk]" && $0.kind == .section && $0.isBold }))
        for key in ["command", "args", "port", "read_only", "literal"] {
            #expect(tokens.contains(where: { slice(toml, $0.utf8Range) == key && $0.kind == .key }), "Expected \(key) as .key")
        }
        #expect(tokens.contains(where: { slice(toml, $0.utf8Range) == "\"/Applications/AfterTalk.app/Contents/MacOS/aft\"" && $0.kind == .string }))
        #expect(tokens.contains(where: { slice(toml, $0.utf8Range) == "\"mcp\"" && $0.kind == .string }))
        #expect(tokens.contains(where: { slice(toml, $0.utf8Range) == "'raw\\path'" && $0.kind == .string }))
        #expect(tokens.contains(where: { slice(toml, $0.utf8Range) == "8748" && $0.kind == .number }))
        #expect(tokens.contains(where: { slice(toml, $0.utf8Range) == "false" && $0.kind == .boolean && $0.isBold }))
        #expect(tokens.contains(where: { slice(toml, $0.utf8Range) == "# inline comment" && $0.kind == .comment }))
    }

    // MARK: - Shell

    @Test("Shell highlights command binary, subcommand, flags/--, quoted paths, and unquoted paths")
    func shellClassification() {
        let cmd1 = "claude mcp add aftertalk -- /Applications/AfterTalk.app/Contents/MacOS/aft mcp"
        let t1 = nonPlainTokens(cmd1, language: .shell)
        #expect(t1.contains(where: { $0.0 == "claude" && $0.1 == .command && $0.2 == true }))
        #expect(t1.contains(where: { $0.0 == "mcp" && $0.1 == .subcommand }))
        #expect(t1.contains(where: { $0.0 == "--" && $0.1 == .flag && $0.2 == true }))
        #expect(t1.contains(where: { $0.0 == "/Applications/AfterTalk.app/Contents/MacOS/aft" && $0.1 == .path }))

        let cmd2 = "codex mcp add -t stdio aftertalk -- '/Users/alice/My Apps/aft' mcp"
        let t2 = nonPlainTokens(cmd2, language: .shell)
        #expect(t2.contains(where: { $0.0 == "codex" && $0.1 == .command && $0.2 == true }))
        #expect(t2.contains(where: { $0.0 == "-t" && $0.1 == .flag && $0.2 == true }))
        #expect(t2.contains(where: { $0.0 == "--" && $0.1 == .flag && $0.2 == true }))
        #expect(t2.contains(where: { $0.0 == "'/Users/alice/My Apps/aft'" && $0.1 == .string }))

        // Direct stdio command with path binary + subcommand
        let cmd3 = "/Applications/AfterTalk.app/Contents/MacOS/aft mcp"
        let t3 = nonPlainTokens(cmd3, language: .shell)
        #expect(t3.contains(where: { $0.0 == "/Applications/AfterTalk.app/Contents/MacOS/aft" && $0.1 == .command && $0.2 == true }))
        #expect(t3.contains(where: { $0.0 == "mcp" && $0.1 == .subcommand }))

        // Embedded single-quote escape (`'\''`) stays one quoted argument token
        let cmd4 = #"claude mcp add aftertalk -- '/it'\''s/aft' mcp"#
        let t4 = nonPlainTokens(cmd4, language: .shell)
        #expect(t4.contains(where: { $0.0 == #"'/it'\''s/aft'"# && $0.1 == .string }))
    }

    // MARK: - URL & Palette

    @Test("URL highlights scheme, host, port, and path contiguously")
    func urlClassification() {
        let url = "http://127.0.0.1:8748/mcp"
        let tokens = SnippetSyntaxHighlighter.tokenize(url, language: .url)
        assertContiguousCoverage(url, tokens: tokens)

        #expect(tokens.contains(where: { slice(url, $0.utf8Range) == "http" && $0.kind == .subcommand }))
        #expect(tokens.contains(where: { slice(url, $0.utf8Range) == "://" && $0.kind == .punctuation }))
        #expect(tokens.contains(where: { slice(url, $0.utf8Range) == "127.0.0.1" && $0.kind == .command && $0.isBold }))
        #expect(tokens.contains(where: { slice(url, $0.utf8Range) == "8748" && $0.kind == .number }))
        #expect(tokens.contains(where: { slice(url, $0.utf8Range) == "/mcp" && $0.kind == .path }))
    }

    @Test("Empty input produces empty spans and Light/Dark palettes have distinct non-transparent colors")
    func emptyAndPaletteContracts() {
        for lang in SnippetLanguage.allCases {
            #expect(SnippetSyntaxHighlighter.tokenize("", language: lang).isEmpty)
            #expect(SnippetSyntaxHighlighter.highlight("", language: lang, darkMode: false).isEmpty)
            #expect(SnippetSyntaxHighlighter.highlight("", language: lang, darkMode: true).isEmpty)
        }

        let kinds: [SnippetTokenKind] = [
            .key, .section, .command, .subcommand, .flag,
            .string, .path, .number, .boolean, .comment, .punctuation, .plain,
        ]
        for kind in kinds {
            let light = SnippetSyntaxHighlighter.color(for: kind, darkMode: false)
            let dark = SnippetSyntaxHighlighter.color(for: kind, darkMode: true)
            #expect((light >> 24) == 0xFF, "Light color for \(kind) must be opaque")
            #expect((dark >> 24) == 0xFF, "Dark color for \(kind) must be opaque")
            #expect(light != dark, "Light and Dark colors for \(kind) should be tuned distinctly")
        }

        // Key vs string vs punctuation colors are distinct in both themes
        for dark in [false, true] {
            let keyCol = SnippetSyntaxHighlighter.color(for: .key, darkMode: dark)
            let strCol = SnippetSyntaxHighlighter.color(for: .string, darkMode: dark)
            let numCol = SnippetSyntaxHighlighter.color(for: .number, darkMode: dark)
            let puncCol = SnippetSyntaxHighlighter.color(for: .punctuation, darkMode: dark)
            #expect(Set([keyCol, strCol, numCol, puncCol]).count == 4)
        }
    }
}
