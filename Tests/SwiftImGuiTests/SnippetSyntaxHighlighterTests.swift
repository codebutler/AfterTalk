// SnippetSyntaxHighlighterTests.swift
// SwiftImGuiTests

import Foundation
import Testing
@testable import SwiftImGui

@Suite("SnippetSyntaxHighlighter")
struct SnippetSyntaxHighlighterTests {

    // MARK: - Helpers

    private struct CapturedToken: Equatable {
        let text: String
        let kind: SnippetTokenKind
        let isBold: Bool
    }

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
            let isNonEmpty = !tok.utf8Range.isEmpty
            #expect(isNonEmpty, "Empty span at \(tok.utf8Range)", sourceLocation: sourceLocation)
            #expect(tok.utf8Range.lowerBound == cursor, "Gap or overlap before \(tok.utf8Range), expected \(cursor)", sourceLocation: sourceLocation)
            #expect(tok.utf8Range.upperBound <= bytes.count, "Out-of-bounds span \(tok.utf8Range) > \(bytes.count)", sourceLocation: sourceLocation)
            // Range boundaries must never split a UTF-8 multi-byte code point
            let slice = Array(bytes[tok.utf8Range])
            let validUTF8 = String(bytes: slice, encoding: .utf8) != nil
            #expect(validUTF8, "Invalid UTF-8 boundary at \(tok.utf8Range)", sourceLocation: sourceLocation)
            cursor = tok.utf8Range.upperBound
        }
        #expect(cursor == bytes.count, "Coverage stopped at \(cursor) of \(bytes.count) bytes", sourceLocation: sourceLocation)
    }

    private func captureTokens(
        _ source: String,
        language: SnippetLanguage,
        sourceLocation: SourceLocation = #_sourceLocation
    ) -> [CapturedToken] {
        let tokens = SnippetSyntaxHighlighter.tokenize(source, language: language)
        assertContiguousCoverage(source, tokens: tokens, sourceLocation: sourceLocation)
        let bytes = Array(source.utf8)
        return tokens.map { tok in
            CapturedToken(
                text: String(decoding: bytes[tok.utf8Range], as: UTF8.self),
                kind: tok.kind,
                isBold: tok.isBold
            )
        }
    }

    private func hasToken(
        _ tokens: [CapturedToken],
        text: String,
        kind: SnippetTokenKind,
        isBold: Bool? = nil
    ) -> Bool {
        for tok in tokens {
            if tok.text == text && tok.kind == kind {
                if let isBold, tok.isBold != isBold {
                    continue
                }
                return true
            }
        }
        return false
    }

    private func hasTokenContaining(
        _ tokens: [CapturedToken],
        substring: String,
        kind: SnippetTokenKind
    ) -> Bool {
        for tok in tokens {
            if tok.kind == kind && tok.text.contains(substring) {
                return true
            }
        }
        return false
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

        let tokens = captureTokens(json, language: .json)

        // Object keys
        for key in ["\"servers\"", "\"aftertalk\"", "\"type\"", "\"command\"", "\"args\"", "\"port\"", "\"ratio\"", "\"readOnly\"", "\"enabled\"", "\"note\""] {
            #expect(hasToken(tokens, text: key, kind: .key), "Expected \(key) as .key")
        }
        // String values
        for val in ["\"stdio\"", "\"/Applications/AfterTalk.app/Contents/MacOS/aft\"", "\"mcp\""] {
            #expect(hasToken(tokens, text: val, kind: .string), "Expected \(val) as .string")
        }
        // Numbers
        #expect(hasToken(tokens, text: "8748", kind: .number))
        #expect(hasToken(tokens, text: "-3.14e+2", kind: .number))
        // Booleans / null
        for kw in ["false", "true", "null"] {
            #expect(hasToken(tokens, text: kw, kind: .boolean, isBold: true))
        }
        // Punctuation
        #expect(hasTokenContaining(tokens, substring: "{", kind: .punctuation))
        #expect(hasTokenContaining(tokens, substring: "}", kind: .punctuation))
    }

    @Test("JSON handles escaped quotes, backslashes, and multi-byte UTF-8 characters cleanly")
    func jsonEscapesAndUTF8() {
        let json = #"{"café": "path \"/Applications/Éric’s Mac\\aft\""}"#
        let tokens = captureTokens(json, language: .json)

        #expect(hasToken(tokens, text: "\"café\"", kind: .key))
        #expect(hasToken(tokens, text: #""path \"/Applications/Éric’s Mac\\aft\"""#, kind: .string))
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

        let tokens = captureTokens(toml, language: .toml)

        #expect(hasToken(tokens, text: "# AfterTalk MCP server", kind: .comment))
        #expect(hasToken(tokens, text: "[mcp_servers.aftertalk]", kind: .section, isBold: true))
        for key in ["command", "args", "port", "read_only", "literal"] {
            #expect(hasToken(tokens, text: key, kind: .key), "Expected \(key) as .key")
        }
        #expect(hasToken(tokens, text: "\"/Applications/AfterTalk.app/Contents/MacOS/aft\"", kind: .string))
        #expect(hasToken(tokens, text: "\"mcp\"", kind: .string))
        #expect(hasToken(tokens, text: "'raw\\path'", kind: .string))
        #expect(hasToken(tokens, text: "8748", kind: .number))
        #expect(hasToken(tokens, text: "false", kind: .boolean, isBold: true))
        #expect(hasToken(tokens, text: "# inline comment", kind: .comment))
    }

    // MARK: - Shell

    @Test("Shell highlights command binary, subcommand, flags/--, quoted paths, and unquoted paths")
    func shellClassification() {
        let cmd1 = "claude mcp add aftertalk -- /Applications/AfterTalk.app/Contents/MacOS/aft mcp"
        let t1 = captureTokens(cmd1, language: .shell)
        #expect(hasToken(t1, text: "claude", kind: .command, isBold: true))
        #expect(hasToken(t1, text: "mcp", kind: .subcommand))
        #expect(hasToken(t1, text: "--", kind: .flag, isBold: true))
        #expect(hasToken(t1, text: "/Applications/AfterTalk.app/Contents/MacOS/aft", kind: .path))

        let cmd2 = "codex mcp add -t stdio aftertalk -- '/Users/alice/My Apps/aft' mcp"
        let t2 = captureTokens(cmd2, language: .shell)
        #expect(hasToken(t2, text: "codex", kind: .command, isBold: true))
        #expect(hasToken(t2, text: "-t", kind: .flag, isBold: true))
        #expect(hasToken(t2, text: "--", kind: .flag, isBold: true))
        #expect(hasToken(t2, text: "'/Users/alice/My Apps/aft'", kind: .string))

        // Direct stdio command with path binary + subcommand
        let cmd3 = "/Applications/AfterTalk.app/Contents/MacOS/aft mcp"
        let t3 = captureTokens(cmd3, language: .shell)
        #expect(hasToken(t3, text: "/Applications/AfterTalk.app/Contents/MacOS/aft", kind: .command, isBold: true))
        #expect(hasToken(t3, text: "mcp", kind: .subcommand))

        // Embedded single-quote escape (`'\''`) stays one quoted argument token
        let cmd4 = #"claude mcp add aftertalk -- '/it'\''s/aft' mcp"#
        let t4 = captureTokens(cmd4, language: .shell)
        #expect(hasToken(t4, text: #"'/it'\''s/aft'"#, kind: .string))
    }

    // MARK: - URL & Palette

    @Test("URL highlights scheme, host, port, and path contiguously")
    func urlClassification() {
        let url = "http://127.0.0.1:8748/mcp"
        let tokens = captureTokens(url, language: .url)

        #expect(hasToken(tokens, text: "http", kind: .subcommand))
        #expect(hasToken(tokens, text: "://", kind: .punctuation))
        #expect(hasToken(tokens, text: "127.0.0.1", kind: .command, isBold: true))
        #expect(hasToken(tokens, text: "8748", kind: .number))
        #expect(hasToken(tokens, text: "/mcp", kind: .path))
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
            let distinctCount = Set([keyCol, strCol, numCol, puncCol]).count
            #expect(distinctCount == 4)
        }
    }
}
