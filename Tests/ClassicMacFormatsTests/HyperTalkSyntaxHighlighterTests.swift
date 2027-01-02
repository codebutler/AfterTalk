// HyperTalkSyntaxHighlighterTests.swift
// ClassicMacFormatsTests

import Foundation
import Testing
import ClassicMacFormats

@Suite("HyperTalkSyntaxHighlighter")
struct HyperTalkSyntaxHighlighterTests {

    private func slice(_ source: String, _ range: Range<Int>) -> String {
        let bytes = Array(source.utf8)
        return String(decoding: bytes[range], as: UTF8.self)
    }

    private func assertContiguousCoverage(_ source: String, _ tokens: [HyperTalkHighlightToken]) {
        var cursor = 0
        for tok in tokens {
            #expect(tok.utf8Range.lowerBound == cursor)
            #expect(tok.utf8Range.upperBound > tok.utf8Range.lowerBound)
            cursor = tok.utf8Range.upperBound
        }
        #expect(cursor == source.utf8.count)
    }

    @Test("Tokenizes empty script cleanly")
    func emptyScript() {
        #expect(HyperTalkSyntaxHighlighter.tokenize("").isEmpty)
    }

    @Test("Tokenizes handlers, keywords, builtins, strings, numbers, and comments")
    func standardHyperTalkScript() {
        let source = """
        -- Stack initialization
        on openStack
          set the userLevel to 5
          put "Welcome to the Macintosh Field Guide" into message
        end openStack

        on arrowKey whichKey
          if whichKey is "right" then
            go next card
          else
            beep
          end if
        end arrowKey
        """

        let tokens = HyperTalkSyntaxHighlighter.tokenize(source)
        assertContiguousCoverage(source, tokens)

        let pairs = tokens
            .map { (slice(source, $0.utf8Range).trimmingCharacters(in: .whitespacesAndNewlines), $0.kind, $0.isBold) }
            .filter { !$0.0.isEmpty }

        #expect(pairs.contains { $0.0 == "-- Stack initialization" && $0.1 == .comment })
        #expect(pairs.contains { $0.0 == "on" && $0.1 == .keyword && $0.2 })
        #expect(pairs.contains { $0.0 == "openStack" && $0.1 == .handlerName && $0.2 })
        #expect(pairs.contains { $0.0 == "set" && $0.1 == .keyword })
        #expect(pairs.contains { $0.0 == "the" && $0.1 == .builtin })
        #expect(pairs.contains { $0.0 == "userLevel" && $0.1 == .builtin })
        #expect(pairs.contains { $0.0 == "5" && $0.1 == .number })
        #expect(pairs.contains { $0.0 == "\"Welcome to the Macintosh Field Guide\"" && $0.1 == .string })
        #expect(pairs.contains { $0.0 == "into" && $0.1 == .keyword })
        #expect(pairs.contains { $0.0 == "message" && $0.1 == .builtin })
        #expect(pairs.contains { $0.0 == "arrowKey" && $0.1 == .handlerName })
        #expect(pairs.contains { $0.0 == "whichKey" && $0.1 == .plain })
        #expect(pairs.contains { $0.0 == "if" && $0.1 == .keyword })
        #expect(pairs.contains { $0.0 == "else" && $0.1 == .keyword })
        #expect(pairs.contains { $0.0 == "beep" && $0.1 == .keyword })
        // `end if` must classify `if` as `.keyword`, NOT `.handlerName`
        #expect(!pairs.contains { $0.0 == "if" && $0.1 == .handlerName })
    }

    @Test("Handles case-insensitive keywords, operators, unclosed strings, and UTF-8 continuation")
    func edgeCasesAndUTF8() {
        let source = """
        ON MouseUp
          GLOBAL gCount
          REPEAT with i = 1 to 10 -- loop
            put "unclosed string
            if i <> 3 and i <= 9 then ¬
              answer "Step " && i
          END REPEAT
        END MouseUp
        """

        let tokens = HyperTalkSyntaxHighlighter.tokenize(source)
        assertContiguousCoverage(source, tokens)

        let pairs = tokens.map { (slice(source, $0.utf8Range), $0.kind) }
        #expect(pairs.contains { $0.0 == "ON" && $0.1 == .keyword })
        #expect(pairs.contains { $0.0 == "MouseUp" && $0.1 == .handlerName })
        #expect(pairs.contains { $0.0 == "GLOBAL" && $0.1 == .keyword })
        #expect(pairs.contains { $0.0 == "REPEAT" && $0.1 == .keyword })
        #expect(pairs.contains { $0.0 == "-- loop" && $0.1 == .comment })
        #expect(pairs.contains { $0.0 == "\"unclosed string" && $0.1 == .string })
        #expect(pairs.contains { $0.0 == "<>" && $0.1 == .operatorSymbol })
        #expect(pairs.contains { $0.0 == "<=" && $0.1 == .operatorSymbol })
        #expect(pairs.contains { $0.0 == "¬" && $0.1 == .operatorSymbol })
        #expect(pairs.contains { $0.0 == "&&" && $0.1 == .operatorSymbol })
        #expect(pairs.contains { $0.0 == "answer" && $0.1 == .keyword })
        // `END REPEAT` must keep `REPEAT` as `.keyword`
        #expect(!pairs.contains { $0.0 == "REPEAT" && $0.1 == .handlerName })
    }
}
