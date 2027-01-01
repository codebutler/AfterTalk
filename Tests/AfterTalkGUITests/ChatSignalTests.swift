// ChatSignalTests.swift
// AfterTalkGUITests
//
// Calls by name, and who is writing or idle, in the windows of chat rooms.

import Foundation
import Testing
@testable import AfterTalkChat
@testable import AfterTalkGUI
import Utilities

@MainActor
@Suite("Calls by name and who is writing, in chat windows")
struct ChatSignalTests {
    private func line(_ id: UInt32, _ name: String, _ text: String, _ date: Date = .now) -> ChatLine {
        ChatLine(id: id, date: date, event: .message, user: id, nickname: name, text: text)
    }

    @Test("Only lines from after the user came call them, each once, and right from the start")
    func calls() {
        let window = ChatWindow(title: "Lounge", place: .own)
        window.nickname = "Ada"
        window.phase = .joined
        var lines = [line(1, "Ben", "@Ada, before you came", .now - 60)]
        window.show(lines, people: [])
        #expect(window.takeMentions().isEmpty)
        lines += [line(2, "Ben", "@ada welcome!"), line(3, "Ada", "I am @Ada"), line(4, "Ben", "Ada")]
        window.show(lines, people: [])
        #expect(window.takeMentions().map(\.id) == [2])
        #expect(window.takeMentions().isEmpty)
    }

    @Test("Old lines that friends send later call nobody in the Lobby")
    func oldLines() {
        let window = ChatWindow(title: "Lobby", place: .lobby)
        window.nickname = "Ada"
        window.phase = .joined
        #expect(window.takeMentions().isEmpty)
        window.show([line(1, "Ben", "@Ada", .now - 3600), line(2, "Ben", "@Ada", .now - 30)], people: [])
        #expect(window.takeMentions().map(\.id) == [2])
    }

    @Test(arguments: [(" Grace ", ChatWindow.Place.own, "Grace"), ("A/B", .lobby, "A-B"), ("A/B", .own, "A/B")])
    func nickname(typed: String, place: ChatWindow.Place, shown: String) {
        #expect(ChatRoomService.shown(nickname: typed, in: ChatWindow(title: "Room", place: place)) == shown)
    }

    @Test("The last line says who is writing")
    func typing() {
        let window = ChatWindow(title: "Lounge", place: .own)
        window.phase = .joined
        func last(_ names: [String]) -> String {
            window.typing = names
            window.updateTranscript(isAtEnd: true)
            return window.transcript.text.plainText
        }
        #expect(last(["Ben"]).hasSuffix("Ben is typing..."))
        #expect(last(["Ben", "Cleo"]).hasSuffix("Ben and Cleo are typing..."))
        #expect(last(["Ben", "Cleo", "Den"]).hasSuffix("Several people are typing..."))
        #expect(last([]).isEmpty)
    }

    @Test("The list marks who is idle, and names the person to call")
    func idle() {
        let rows = ChatPersonRow.list([("Ada", false), ("Ben", true)], user: "Ada")
        #expect(rows.map(\.name) == ["Ada", "Ben (idle)"])
        #expect(rows.last?.nickname == "Ben")
    }
}
