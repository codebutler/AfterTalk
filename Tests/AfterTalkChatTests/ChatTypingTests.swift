// ChatTypingTests.swift
// AfterTalkChatTests
//
// Who is writing something, who is idle, and who is called by name.

import AppleTalkCore
import Foundation
import Testing
import TestSupport
@testable import AfterTalkChat
import Utilities

private func long(_ value: UInt32) -> Data {
    var data = Data()
    data.appendUInt32BE(value)
    return data
}

/// A Mac with AfterTalk Chat in a room.
private final class Mac {
    let room: ChatServerFixture
    let node: UInt8
    private(set) var session: UInt32 = 0
    private(set) var me: UInt32 = 0
    private var number: UInt32 = 0

    init(_ name: String, in room: ChatServerFixture, node: UInt8) async throws {
        (self.room, self.node) = (room, node)
        let data = try await ask(2, long(UInt32(node)), RoomAnswer.string(name), RoomAnswer.string("")).data
        (session, me) = (data.readUInt32(at: 0), data.readUInt32(at: 4))
        _ = try await news()
    }

    private func start(_ operation: UInt32, _ parts: [Data]) -> UInt16 {
        room.ask(parts.reduce(Data(), +), node: node, userBytes: operation << 24 | 1 << 16, exactlyOnce: operation != 3)
    }

    private func ask(_ operation: UInt32, _ parts: Data...) async throws -> (result: UInt8, data: Data) {
        try await room.roomAnswer(start(operation, parts))
    }

    func type(_ isTyping: Bool = true, to: UInt32 = 0) async throws {
        #expect(try await ask(7, long(session), long(to), Data([isTyping ? 1 : 0])).result == 0)
    }

    func write(_ text: String, to: UInt32 = 0) async throws {
        number += 1
        #expect(try await ask(4, long(session), long(number), long(to), long(0), Data([0]), RoomAnswer.styled(text, .plain)).result == 0)
    }

    func poll(after: UInt32 = 10_000, people: UInt32 = 0, typing: UInt32 = 0, wait: UInt8 = 0, isIdle: Bool = false) -> UInt16 {
        start(3, [long(session), long(0), long(after), long(people), Data([wait, isIdle ? 1 : 0]), long(typing)])
    }

    /// What the room says after the last event, which is who is writing.
    func news(isIdle: Bool = false) async throws -> Data { try await room.roomAnswer(poll(isIdle: isIdle)).data }
    func typing() async throws -> Data { try await news().dropFirst(10) }

    /// The flags of the people, by name.
    func people() async throws -> [String: UInt8] {
        var data = try await ask(5, long(session), long(0), Data([0, 0])).data.dropFirst(8), flags: [String: UInt8] = [:]
        while data.count > 6 {
            let bytes = [UInt8](data), name = Int(bytes[6]), machine = Int(bytes[7 + name])
            if bytes[4] > 0 { flags[String(decoding: bytes[7..<(7 + name)], as: UTF8.self)] = bytes[5] }
            data = data.dropFirst(8 + name + machine)
        }
        return flags
    }
}

private func writers(_ people: (UInt32, Bool)...) -> Data {
    RoomTyping(people.map { RoomTyping.Writer(person: $0.0, isToMe: $0.1) }).encoded
}

@Suite("Writing now, idle and called by name", .timeLimit(.minutes(1)))
struct ChatTypingTests {
    @Test("The others in the room see who is writing, until the message is there or nothing comes for a while")
    func typingToTheRoom() async throws {
        let room = try await ChatServerFixture()
        let ada = try await Mac("Ada", in: room, node: 10), ben = try await Mac("Ben", in: room, node: 11)
        try await ada.type()
        #expect(try await ben.typing() == writers((ada.me, false)))
        #expect(try await ada.typing() == writers())
        #expect(await room.server.snapshot().typing == ["Ada"])
        try await ada.write("Done")
        #expect(try await ben.typing() == writers())
        room.advance(.seconds(1))
        try await ada.type()
        try await ada.type(false)
        #expect(try await ben.typing() == writers())
        room.advance(.seconds(1))
        try await ada.type()
        // It goes on, so the time starts again.
        try await ada.type()
        #expect(await room.sleeps.finish(ChatServer.typingTime))
        #expect(await eventually { await room.server.snapshot().typing.isEmpty })
    }

    @Test("A Mac that waits for news hears of it at once, and only once")
    func waitingForNews() async throws {
        let room = try await ChatServerFixture()
        let ada = try await Mac("Ada", in: room, node: 10), ben = try await Mac("Ben", in: room, node: 11)
        let people = try await ben.news().readUInt32(at: 4)
        let waiting = ben.poll(people: people, wait: 10)
        try await Task.sleep(for: .milliseconds(50))
        #expect(await room.answer(waiting) == nil)
        try await ada.type()
        let typing = try await room.roomAnswer(waiting).data.dropFirst(10)
        #expect(typing == writers((ada.me, false)))
        let mark = Data(typing).readUInt32(at: 0)
        #expect(mark != 0)
        let next = ben.poll(people: people, typing: mark, wait: 10)
        try await Task.sleep(for: .milliseconds(50))
        #expect(await room.answer(next) == nil)
        try await ada.type(false)
        #expect(try await room.roomAnswer(next).data.dropFirst(10) == writers())
    }

    @Test("Only the recipient of a direct message sees that someone writes it")
    func typingToOne() async throws {
        let room = try await ChatServerFixture()
        let ada = try await Mac("Ada", in: room, node: 10), ben = try await Mac("Ben", in: room, node: 11)
        let eve = try await Mac("Eve", in: room, node: 12)
        try await ada.type(to: ben.me)
        #expect(try await ben.typing() == writers((ada.me, true)))
        #expect(try await eve.typing() == writers())
        #expect(await room.server.snapshot().typing.isEmpty)
        try await ada.write("Hello", to: ben.me)
        #expect(try await ben.typing() == writers())
    }

    @Test("In the Lobby nobody sees who writes to everybody")
    func typingInTheLobby() async throws {
        let room = try await ChatServerFixture(sharedNote: LobbyRoom.note)
        try await room.server.enter(as: "Zoe")
        let ada = try await Mac("Ada", in: room, node: 10), ben = try await Mac("Ben", in: room, node: 11)
        try await ada.type()
        await room.server.setTyping(true)
        #expect(try await ben.typing() == writers())
        #expect(await room.server.snapshot().typing.isEmpty)
        room.advance(.seconds(1))
        try await ada.type(to: ben.me)
        #expect(try await ben.typing() == writers((ada.me, true)))
    }

    @Test("The person at the computer is seen writing too")
    func typingAtTheComputer() async throws {
        let room = try await ChatServerFixture()
        let ada = try await Mac("Ada", in: room, node: 10)
        try await room.server.enter(as: "Zoe")
        await room.server.setTyping(true)
        #expect(try await ada.typing().dropFirst(4).first == 1)
        #expect(await room.server.snapshot().typing.isEmpty)
        try await room.server.post("Here I am")
        #expect(try await ada.typing() == writers())
    }

    @Test("Who is idle is marked in the list, until they write")
    func idle() async throws {
        let room = try await ChatServerFixture()
        let ada = try await Mac("Ada", in: room, node: 10), ben = try await Mac("Ben", in: room, node: 11)
        #expect(try await ben.people()["Ada"] == 2)
        _ = try await ada.news(isIdle: true)
        #expect(try await ben.people()["Ada"] == 6)
        #expect(await room.server.snapshot().users.filter(\.isIdle).map(\.nickname) == ["Ada"])
        try await ada.write("Back")
        #expect(try await ben.people()["Ada"] == 2)
        // Everybody hears of each change, so a program can't make one after the other.
        _ = try await ada.news(isIdle: true)
        #expect(try await ben.people()["Ada"] == 2)
        room.advance(.seconds(60))
        _ = try await ben.news()
        _ = try await ada.news(isIdle: true)
        #expect(try await ben.people()["Ada"] == 6)
    }

    @Test("Someone at two Macs is idle when they are at neither")
    func idleAtTwoMacs() async throws {
        let room = try await ChatServerFixture()
        let one = try await Mac("Ada", in: room, node: 10), two = try await Mac("Ada", in: room, node: 11)
        _ = try await one.news(isIdle: true)
        #expect(await room.server.snapshot().users.allSatisfy { !$0.isIdle })
        _ = try await two.news(isIdle: true)
        #expect(await room.server.snapshot().users.allSatisfy(\.isIdle))
    }

    @Test(arguments: [
        ("Ada", "Hello @ada!", 1), ("Ada", "@Ada, @ADA", 2), ("Ada", "mail@ada.org", 0), ("Ada", "@Adam", 0),
        ("Ada", "Ada", 0), ("Ada", "@Den/Ada is here", 1), ("Ada", "@Attic/Ada", 0), ("Ada L.", "(@ada l.)", 1),
        ("Éva 🎉", "@éva 🎉 hi", 1), ("", "@ @", 0), ("Ada", "@", 0), ("Ada", "@@Ada", 1),
        ("Studio", "@Studio/Grace", 0), ("Ada", "@Ada/@Ben", 1), ("Den", "@Den/Den", 1), ("Den", "@Den/Ben", 0),
        ("Den", "@Den/AfterTalk", 1), ("Ada", "@Den/AfterTalk", 0),
    ])
    func calledByName(nickname: String, text: String, count: Int) {
        #expect(ChatMention.ranges(of: nickname, at: "Den", in: text).count == count)
    }

    @Test("A computer with a long name is called as GlobalTalk Chat shows it")
    func calledByShortenedName() {
        let computer = "The computer in the big attic"
        let shown = LobbyRoom.guest(LobbyPerson(name: computer), at: computer, Data()).nickname
        #expect(!shown.hasPrefix(computer), "It is cut")
        #expect(ChatMention.ranges(of: computer, at: computer, in: "Hello @\(shown)!").count == 1)
    }

    @Test("The room tells a Mac when its person is called")
    func mention() async throws {
        let room = try await ChatServerFixture()
        let ada = try await Mac("Ada", in: room, node: 10), ben = try await Mac("Ben", in: room, node: 11)
        try await ada.write("Are you there, @Ben?")
        let line = try #require(await room.server.snapshot().lines.last)
        for (mac, flags) in [(ada, 1 as UInt8), (ben, 2)] {
            #expect(try await room.roomAnswer(mac.poll(after: line.id - 1)).data[19] == flags)
        }
        // Also in a message to one person.
        try await ada.write("Only you, @Ben", to: ben.me)
        for (mac, flags) in [(ada, 1 as UInt8), (ben, 2)] {
            #expect(try await room.roomAnswer(mac.poll(after: line.id)).data[19] == flags)
        }
    }
}
