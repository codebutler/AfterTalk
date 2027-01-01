// RoomProtocolTests.swift
// AfterTalkChatTests

import AppleTalkCore
import Foundation
import Testing
import TestSupport
@testable import AfterTalkChat
import Utilities

/// A Mac with AfterTalk Chat, as far as the packets go.
private struct Mac {
    let room: ChatServerFixture
    let node: UInt8

    func ask(_ operation: UInt32, version: UInt32 = 1, packets: UInt8 = 0x0F, _ parts: Data...) -> UInt16 {
        room.ask(
            parts.reduce(Data(), +), node: node, userBytes: operation << 24 | version << 16, exactlyOnce: operation != 3,
            bitmap: packets
        )
    }

    func join(_ name: String, nonce: UInt32 = 7) async throws -> (session: UInt32, run: UInt32, last: UInt32) {
        let (result, data) = try await room.roomAnswer(ask(2, long(nonce), RoomAnswer.string(name)))
        #expect(result == 0)
        return (data.readUInt32(at: 0), data.readUInt32(at: 8), data.readUInt32(at: 16))
    }

    func poll(_ session: UInt32, after: UInt32, people: UInt32 = 0, wait: UInt8 = 0) -> UInt16 {
        ask(3, long(session), long(0), long(after), long(people), Data([wait]))
    }

    func post(_ text: String, _ number: UInt32, _ session: UInt32) async throws -> (result: UInt8, event: UInt32?) {
        let (result, data) = try await room.roomAnswer(
            ask(4, long(session), long(number), long(0), Data([0]), RoomAnswer.text(text))
        )
        return (result, data.count >= 4 ? data.readUInt32(at: 0) : nil)
    }
}

private func long(_ value: UInt32) -> Data {
    var data = Data()
    data.appendUInt32BE(value)
    return data
}

@Suite("AfterTalk Chat's protocol", .timeLimit(.minutes(1)))
struct RoomProtocolTests {
    @Test func aMacJoinsTalksAndReads() async throws {
        let room = try await ChatServerFixture()
        let ada = Mac(room: room, node: 10), ben = Mac(room: room, node: 11)
        let a = try await ada.join("Ada"), b = try await ben.join("Ben")
        let sent = try await ada.post("Hello \u{201C}Ben\u{201D}", 1, a.session)
        let news = try await room.roomAnswer(ben.poll(b.session, after: b.last))
        // Ben's own coming is before `last`. The room's clock stands at 1970, an hour ahead of UTC. Curly quotes are one byte each in MacRoman.
        let hello = RoomEvent(
            number: try #require(sent.event), time: 2_082_844_800 + 3_600, kind: .message,
            isMine: false, from: 1, nickname: "Ada", text: "Hello \u{201C}Ben\u{201D}"
        )
        #expect(news.data[9] == 1 && news.data.suffix(hello.encoded.count) == hello.encoded)
    }

    @Test func aWaitingMacGetsNewsAtOnce() async throws {
        let room = try await ChatServerFixture()
        let ada = Mac(room: room, node: 10)
        let a = try await ada.join("Ada")
        let first = try await room.roomAnswer(ada.poll(a.session, after: 0))
        let people = first.data.readUInt32(at: 4)
        let waiting = ada.poll(a.session, after: 1, people: people, wait: 10)
        try await Task.sleep(for: .milliseconds(50))
        #expect(await room.answer(waiting) == nil)
        _ = try await Mac(room: room, node: 11).join("Ben")
        let news = try await room.roomAnswer(waiting)
        #expect(news.result == 0 && news.data[9] == 1 && news.data.readUInt32(at: 4) != people)
    }

    @Test("The Mac's driver repeats a request every few seconds, which must not start the wait again")
    func aRepeatedRequestForNewsKeepsItsWait() async throws {
        let room = try await ChatServerFixture()
        let ada = Mac(room: room, node: 10)
        let a = try await ada.join("Ada")
        let people = try await room.roomAnswer(ada.poll(a.session, after: 0)).data.readUInt32(at: 4)
        let data = long(a.session) + long(0) + long(1) + long(people) + Data([10])
        for _ in 1...3 {
            room.ask(data, node: 10, userBytes: 0x0301_0000, id: 900)
            #expect(await eventually { room.sleeps.pending.contains(.seconds(10)) })
        }
        try await Task.sleep(for: .milliseconds(50))
        #expect(room.sleeps.pending.count { $0 == .seconds(10) } == 1)
        #expect(await room.sleeps.finish(.seconds(10)))
        let news = try await room.roomAnswer(900)
        #expect(news.result == 0 && news.data[9] == 0)
    }

    @Test("A message that is sent again is posted once, also after the session was lost")
    func repeatedPosts() async throws {
        let room = try await ChatServerFixture()
        let ada = Mac(room: room, node: 10)
        let a = try await ada.join("Ada")
        let first = try await ada.post("Once", 1, a.session), again = try await ada.post("Once", 1, a.session)
        #expect(first.event == again.event)
        #expect(try await room.roomAnswer(ada.ask(6, long(a.session))).result == 0)
        #expect(try await ada.post("Once", 1, a.session).result == RoomProtocol.Result.session.rawValue)
        let back = try await ada.join("Ada")
        #expect(back.session != a.session && back.run == a.run)
        #expect(try await ada.post("Once", 1, back.session).event == first.event)
        #expect(try await ada.post("Twice", 2, back.session).event != first.event)
        #expect(await room.server.snapshot().lines.filter { $0.event == .message }.map(\.text) == ["Once", "Twice"])
    }

    @Test func aRepeatedJoinKeepsTheSession() async throws {
        let room = try await ChatServerFixture()
        let ada = Mac(room: room, node: 10)
        let first = try await ada.join("Ada"), again = try await ada.join("Ada"), other = try await ada.join("Ada", nonce: 8)
        #expect(first.session == again.session && other.session != first.session)
    }

    @Test func anotherMacCannotUseASession() async throws {
        let room = try await ChatServerFixture()
        let a = try await Mac(room: room, node: 10).join("Ada")
        #expect(try await Mac(room: room, node: 11).post("I am Ada", 1, a.session).result == RoomProtocol.Result.session.rawValue)
    }

    @Test func answersFitTheRequest() async throws {
        let room = try await ChatServerFixture()
        let ada = Mac(room: room, node: 10)
        let a = try await ada.join("Ada")
        for number in 1...4 { _ = try await ada.post(String(repeating: "x", count: 500), UInt32(number), a.session) }
        let news = try await room.roomAnswer(ada.ask(3, packets: 0b11, long(a.session), long(0), long(0), long(0), Data([0])))
        #expect(news.data.count <= 2 * 578 && news.data[8] == 1)
    }

    @Test func badRequestsAreRefused() async throws {
        let room = try await ChatServerFixture()
        let ada = Mac(room: room, node: 10)
        #expect(try await room.roomAnswer(ada.ask(2, long(1))).result == RoomProtocol.Result.request.rawValue)
        #expect(try await room.roomAnswer(ada.ask(2, long(1), Data([200, 65]))).result == RoomProtocol.Result.request.rawValue)
        #expect(try await room.roomAnswer(ada.ask(9)).result == RoomProtocol.Result.request.rawValue)
        #expect(try await room.roomAnswer(ada.ask(1, version: 2)).result == RoomProtocol.Result.version.rawValue)
        #expect(try await room.roomAnswer(ada.ask(2, long(1), Data([0]))).result == RoomProtocol.Result.nickname.rawValue)
    }

    @Test func thePeopleComeInParts() {
        let people = (1...100).map { RoomPerson(id: UInt32($0), name: "Person number \($0) has a long name") }
        let first = RoomAnswer.people(people, version: 3, from: 0, limit: 2312)
        let count = Int(first.readUInt16(at: 6))
        #expect(first.readUInt16(at: 4) == 100 && count > 50 && count < 100 && first.count <= 2312)
        #expect(RoomAnswer.people(people, version: 3, from: count, limit: 2312).readUInt16(at: 6) == UInt16(min(100 - count, count)))
        #expect(RoomAnswer.people(people, version: 3, from: 500, limit: 2312).readUInt16(at: 6) == 0)
    }
}
