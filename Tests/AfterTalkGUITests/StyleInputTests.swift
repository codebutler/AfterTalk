// StyleInputTests.swift
// AfterTalkGUITests

@testable import AfterTalkGUI
import AfterTalkChat
import Foundation
import SwiftImGui
import Testing
import ClassicMacFormats
import Utilities

@MainActor
@Suite("Styles in the message field")
struct StyleInputTests {
    private let input = StyleInput()

    /// The field after an edit, with the cursor at the end or at a place.
    private func now(_ text: String, cursor: Int? = nil, selection: Range<Int>? = nil, isUndo: Bool = false) {
        let all = Array(text.unicodeScalars), cursor = cursor ?? all.count
        input.take(all, cursor: cursor, selection: selection ?? cursor..<cursor, isUndo: isUndo)
    }

    private func runs(_ text: String) -> [ChatRun] { input.styles.runs(of: text) }

    @Test func aStyleStaysOnUntilItIsTurnedOff() {
        now("Hi ")
        input.toggle(.bold)
        for text in ["Hi y", "Hi yo", "Hi you"] { now(text) }
        #expect(input.current == .bold)
        input.toggle(.bold)
        now("Hi you!")
        #expect(runs("Hi you!") == [ChatRun("Hi "), ChatRun("you", .bold), ChatRun("!")])
    }

    @Test func theSelectionChanges() {
        now("one two", selection: 4..<7)
        input.toggle(.italic)
        input.setColor(.red)
        #expect(runs("one two") == [ChatRun("one "), ChatRun("two", ChatStyle.italic.with(.red))])
        now("one two", selection: 0..<7)
        #expect(input.current == .plain)
        input.toggle(.italic)
        #expect(input.current == .italic)
        input.makePlain()
        #expect(input.styles.isPlain)
    }

    @Test func movingTheCursorForgetsTheChoice() {
        now("ab")
        input.toggle(.bold)
        now("ab", cursor: 1)
        now("axb", cursor: 2)
        #expect(input.styles.isPlain)
    }

    @Test func otherLettersKeepTheirStyles() {
        input.reset("aabb", ChatStyles([ChatRun("aa", .bold), ChatRun("bb", .underline)]))
        now("aabb", cursor: 1)
        // Typed between equal letters, and deleted.
        now("aaabb", cursor: 2)
        #expect(runs("aaabb") == [ChatRun("aaa", .bold), ChatRun("bb", .underline)])
        now("aabb", cursor: 1)
        #expect(runs("aabb") == [ChatRun("aa", .bold), ChatRun("bb", .underline)])
        now("bb", cursor: 0)
        #expect(runs("bb") == [ChatRun("bb", .underline)])
        now("")
        #expect(input.styles.isPlain)
    }

    @Test func whatReplacesTheSelectionTakesItsCommonStyle() {
        input.reset("ab", ChatStyles([ChatRun("a", .bold), ChatRun("b")]))
        now("ab", selection: 0..<2)
        now("a")
        #expect(input.styles.isPlain)
    }

    @Test func undoLeavesTheSelectionAlone() {
        input.reset("aaa", ChatStyles([ChatRun("a"), ChatRun("a", .bold), ChatRun("a")]))
        now("aaa", selection: 1..<2)
        now("aa", isUndo: true)
        #expect(runs("aa") == [ChatRun("a"), ChatRun("a", .bold)])
    }

    @Test func undoBringsStylesBack() {
        let styles = ChatStyles([ChatRun("one "), ChatRun("two", ChatStyle.plain.with(.red))])
        input.reset("one two", styles)
        now("one two", selection: 4..<7)
        now("one ")
        now("one two", isUndo: true)
        #expect(input.styles == styles)
        now("one ", selection: 0..<3, isUndo: true)
        input.toggle(.bold)
        now("one", isUndo: true)
        #expect(runs("one") == [ChatRun("one", .bold)])
        now("one ")
        // Written again, and not undone
        now("one two")
        #expect(runs("one two") == [ChatRun("one two", .bold)])
    }

    @Test func messagesShowTheirStyles() throws {
        let line = ChatLine(
            id: 1, date: .init(timeIntervalSince1970: 0), event: .message, user: 1, nickname: "Ada",
            text: "Hi @Ben, look", styles: ChatStyles([ChatRun("Hi @B"), ChatRun("en, ", .underline), ChatRun("look", ChatStyle.bold.with(.blue))])
        )
        let shown = ChatTranscript([line], nickname: "Ben").text
        #expect(shown.plainText.hasSuffix("Ada: Hi @Ben, look"))
        let last = try #require(shown.runs.last { $0.text == "look" })
        #expect(last.style.face == .bold && last.style.color == ChatColor.blue.shade)
        #expect(shown.runs.contains { $0.text == "en" && $0.style.face == [.bold, .underline] })
    }
}
