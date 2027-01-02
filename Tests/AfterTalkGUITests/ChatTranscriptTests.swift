// ChatTranscriptTests.swift
// AfterTalkGUITests

import AfterTalkChat
import CImGui
import ClassicMacFormats
import Foundation
import SwiftImGui
import Testing
@testable import AfterTalkGUI

@MainActor
@Suite("The conversation in a chat window")
struct ChatTranscriptTests {
    private func line(_ id: UInt32, _ name: String, _ text: String, _ event: ChatLine.Event = .message, about: ChatQuote? = nil) -> ChatLine {
        ChatLine(id: id, date: Date(timeIntervalSince1970: 1_800_000_000), event: event, user: id, nickname: name, text: text, about: about)
    }
    private var lines: [ChatLine] { [line(1, "Ada", "one"), line(2, "Ben", "two"), line(3, "Cy", "three")] }
    private var reaction: ChatLine {
        line(4, "Dee", "\u{1F44D}", .reaction(isOn: true), about: ChatQuote(line: 1, nickname: "Ada", text: "one"))
    }

    private func draw(_ transcript: ChatTranscript, _ state: SelectableTextState) {
        HeadlessFrames.draw {
            Window("Chat", size: ImVec2(500, 400)) {
                SelectableText("##text", .styled(transcript.text), width: 450, state: state).paragraphIDs(transcript.paragraphIDs)
            }
        }
    }

    @Test("What is selected stays so when lines come, go and change")
    func selectionStays() {
        HeadlessFrames.run {
            let state = SelectableTextState()
            draw(ChatTranscript(lines), state)
            draw(ChatTranscript(lines), state)
            state.selectAll()
            let all = state.selectedText
            #expect(all.hasSuffix("Cy: three"))
            draw(ChatTranscript(lines, note: "Dee is typing..."), state)
            #expect(state.selectedText == all)
            draw(ChatTranscript(lines), state)
            #expect(state.selectedText == all)
            draw(ChatTranscript(lines + [reaction]), state)
            #expect(state.selectedText.contains("one\n") && state.selectedText.hasSuffix("Cy: three"))
            // The oldest line goes when there are too many.
            draw(ChatTranscript(Array(lines.dropFirst()) + [line(5, "Eve", "five")]), state)
            #expect(state.selectedText.contains("Ben: two") && state.selectedText.hasSuffix("Cy: three"))
            draw(ChatTranscript([line(9, "Eve", "other")]), state)
            #expect(state.selectedText == "")
        }
    }

    @Test("Each end of the selection stays in its paragraph")
    func movedOffsets() {
        func move(_ offsets: (Int, Int), _ old: (String, [Int64]), _ new: (String, [Int64])) -> [Int] {
            let (a, b) = SelectableTextState.moved(offsets, from: (Array(old.0), old.1), to: (Array(new.0), new.1))
            return [a, b]
        }
        let old = ("aa\nbbbb\ncc", [Int64(1), 2, 3])
        #expect(move((4, 6), old, ("x\naa\nbbbb\ncc", [9, 1, 2, 3])) == [6, 8])
        #expect(move((6, 4), old, ("bbbb\ncc", [2, 3])) == [3, 1], "dragged upward")
        #expect(move((4, 7), old, ("aa\nbb\ncc", [1, 2, 3])) == [4, 5], "the paragraph got shorter")
        #expect(move((1, 5), old, ("aa\ncc", [1, 3])) == [1, 3], "the end is gone")
        #expect(move((3, 7), old, ("aa\ncc", [1, 3])) == [0, 0])
        #expect(move((0, 10), old, ("", [])) == [0, 0])
        let reaction = ("aa\nX\nbbbb\ncc", [Int64(1), 9, 2, 3])
        #expect(move((0, 3), old, reaction) == [0, 3], "a whole line, and a reaction came below it")
        #expect(move((3, 0), old, reaction) == [3, 0], "dragged upward")
        #expect(move((0, 4), old, reaction) == [0, 6], "the selection goes on below the reaction")
    }

    @Test("The right-click menu stays with its line when others come above it")
    func menuStaysWithLine() {
        let window = ChatWindow(title: "Lounge", place: .own)
        window.phase = .joined
        window.show(lines, people: [])
        window.openMenu(atParagraph: 1)
        #expect(window.menuQuote?.text == "two")
        window.show(lines + [reaction], people: [])
        #expect(window.menuQuote?.text == "two")
        window.show([lines[0], lines[2]], people: [])
        #expect(window.menuQuote == nil)
        window.openMenu(atParagraph: 7)
        #expect(window.menuQuote == nil)
    }

    @Test("The selected person stays selected while others come and go")
    func peopleKeepIDs() {
        func people(_ names: [String]) -> [ChatPersonRow] {
            ChatPersonRow.list(names.map { ($0, nil, false) }, user: "Me")
        }
        let window = ChatWindow(title: "Lounge", place: .own)
        window.show([], people: people(["Ada", "Ben", "Ben"]))
        #expect(Set(window.peopleIDs).count == 3)
        let ben = window.peopleIDs[1]
        window.selectedPerson = 1
        window.show([], people: people(["Abe", "Ada", "Ben"]))
        #expect(window.selectedPerson == 2 && window.peopleIDs[2] == ben)
        window.show([], people: people(["Abe"]))
        #expect(window.selectedPerson == -1)
    }
}
