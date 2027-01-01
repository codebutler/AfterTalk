// ChatStylesTests.swift
// AfterTalkChatTests

import Foundation
import Testing
@testable import AfterTalkChat

@Suite("Styles of messages")
struct ChatStylesTests {
    private let runs = [ChatRun("Hé "), ChatRun("bold 🎉", [.bold]), ChatRun(" red", ChatStyle.italic.with(.red))]
    private var text: String { runs.map(\.text).joined() }

    @Test func runsAreTheSameAfterwards() throws {
        let styles = ChatStyles(runs)
        #expect(styles.runs(of: text) == runs)
        #expect(try JSONDecoder().decode(ChatStyles.self, from: JSONEncoder().encode(styles)) == styles)
        #expect(ChatStyles.plain.runs(of: "a") == [ChatRun("a")] && ChatStyles([ChatRun("a")]).isPlain)
    }

    @Test(arguments: ["[1]", "[0,1]", "[-5,1]", "[3,900]", "[9223372036854775807,1,9223372036854775807,1]", "\"x\"", "[1.5,2]"])
    func damagedListsAreHarmless(_ json: String) throws {
        // Styles are decoration, so a message whose list is damaged is still shown.
        let styles = try JSONDecoder().decode(ChatStyles.self, from: Data(json.utf8))
        #expect(styles.runs(of: "Hello").map(\.text).joined() == "Hello")
    }

    @Test func stylesFollowTheirLettersWhenTextIsCleaned() {
        let old = "\n\u{200B}  a\tb\u{7}c ", new = "a b c"
        let styles = ChatStyles([ChatRun("\n\u{200B}  "), ChatRun("a", .bold), ChatRun("\tb"), ChatRun("\u{7}c", .underline), ChatRun(" ")])
        let moved = styles.moved(from: old, to: new)
        #expect(moved[0] == .bold && moved[2] == .plain && moved[4] == .underline)
    }

    @Test func anyLengthFromAPeerIsSafe() throws {
        let list = "[1, 1, \(Int.max), 2, 3, 4]"
        let styles = try JSONDecoder().decode(ChatStyles.self, from: Data(list.utf8))
        #expect(styles.runs(of: "abc") == [ChatRun("a", .bold), ChatRun("bc")])
    }

    @Test func onlyAFewStretchesAreKept() {
        let many = (0..<50).map { ChatRun("x", $0 % 2 == 0 ? .bold : .italic) }
        let text = many.map(\.text).joined()
        let kept = ChatStyles(many).moved(from: text, to: text).runs(of: text)
        #expect(kept.count == ChatStyles.maxRuns + 1 && kept.last == ChatRun(String(repeating: "x", count: 50 - ChatStyles.maxRuns)))
    }

    @Test func actionsKeepTheirStyles() {
        let parsed = ChatText.parse("/me waves", ChatStyles([ChatRun("/me "), ChatRun("waves", .bold)]))
        #expect(parsed.isAction && parsed.text == "waves" && parsed.styles.runs(of: parsed.text) == [ChatRun("waves", .bold)])
    }

    @Test func unknownBitsAreLeftOut() {
        #expect(ChatStyle(byte: 0xFF) == [.bold, .italic, .underline])
        #expect(ChatStyle(byte: 0x29).color == .orange && ChatStyle(byte: 0x29).contains(.bold))
    }
}
