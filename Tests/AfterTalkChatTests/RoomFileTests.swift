// RoomFileTests.swift
// AfterTalkChatTests

import AppleTalkCore
import Foundation
import Testing
import TestSupport
@testable import AfterTalkChat
import Utilities

@Suite("Files from Mac to Mac", .timeLimit(.minutes(1)))
struct RoomFileTests {
    private struct Mac {
        let mac: ChatMac, session: UInt32, me: UInt32, room: ChatServerFixture

        init(_ name: String, node: UInt8, in room: ChatServerFixture) async throws {
            self.room = room
            mac = ChatMac(room: room, node: node)
            let answer = try await mac.join(name)
            (session, me) = (answer.session, answer.me)
            _ = try await room.roomAnswer(mac.poll(session, after: 0))
        }

        func ask(_ operation: UInt32, _ parts: Data...) async throws -> (result: UInt8, data: Data) {
            try await room.roomAnswer(mac.ask(operation, long(session), parts.reduce(Data(), +)))
        }
        func offer(_ number: UInt32, to: UInt32, size: UInt32) async throws -> (result: UInt8, data: Data) {
            try await ask(4, long(number), long(to), long(0), Data([4]), RoomAnswer.styled("Report", .plain), long(size), Data("TEXTttxt".utf8))
        }
        func step(_ event: UInt32, _ step: RoomFileStep) async throws -> UInt8 {
            try await ask(10, long(event), Data([step.rawValue])).result
        }
        func put(_ event: UInt32, _ offset: Int, _ data: Data) async throws -> (result: UInt8, wanted: UInt32?) {
            let (result, data) = try await ask(11, long(event), long(UInt32(offset)), data)
            return (result, data.count == 4 ? data.readUInt32(at: 0) : nil)
        }
        func get(_ event: UInt32, _ offset: Int) async throws -> (result: UInt8, data: Data) {
            try await ask(12, long(event), long(UInt32(offset)))
        }
        func news(after: UInt32) async throws -> Data {
            try await room.roomAnswer(mac.poll(session, after: after)).data
        }
    }

    private let bad = RoomProtocol.Result.request.rawValue, gone = RoomProtocol.Result.line.rawValue

    @Test func aFileIsPassedOnPieceByPiece() async throws {
        let room = try await ChatServerFixture()
        let ada = try await Mac("Ada", node: 10, in: room), ben = try await Mac("Ben", node: 11, in: room)
        let eve = try await Mac("Eve", node: 12, in: room)
        let file = Data((0..<40_000).map { _ in UInt8.random(in: 0...255) })
        // Not to the whole room.
        #expect(try await ada.offer(1, to: 0, size: 5).result == gone)
        let sent = try await ada.offer(2, to: ben.me, size: UInt32(file.count)), event = sent.data.readUInt32(at: 0)
        #expect(sent.result == 0)
        let offer = try await ben.news(after: event - 1)
        #expect(offer[9] == 1 && offer[18] == RoomEvent.Kind.file.rawValue)
        #expect(offer.dropLast(5).suffix(12) == long(UInt32(file.count)) + Data("TEXTttxt".utf8))
        #expect(try await eve.news(after: event - 1)[9] == 0)

        // Nothing moves before the other one agrees, and only they can.
        #expect(try await ada.put(event, 0, file.prefix(500)).result == bad)
        #expect(try await ben.get(event, 0).result == bad)
        #expect(try await ada.step(event, .accepted) == bad)
        #expect(try await eve.step(event, .accepted) == gone)
        #expect(try await ben.step(event, .accepted) == 0)
        #expect(try await ben.step(event, .accepted) == 0)
        let news = try await ada.news(after: event)
        #expect(news[9] == 1 && news[18] == RoomEvent.Kind.fileStep.rawValue && news.dropLast(5).last == RoomFileStep.accepted.rawValue)
        #expect(try await eve.put(event, 0, file.prefix(500)).result == gone)
        #expect(try await eve.get(event, 0).result == gone)
        #expect(try await ben.put(event, 0, file.prefix(500)).result == bad)

        // The room takes only what it has room for, and the sender goes on where it says.
        var at = 0, got = Data()
        while true {
            let wanted = Int(try #require(try await ada.put(event, at, file[at..<min(at + 512, file.count)]).wanted))
            if wanted == at { break }
            at = wanted
        }
        #expect(at <= RoomTransfer.window && at > RoomTransfer.window - 512)
        while got.count < file.count {
            let part = try await ben.get(event, got.count)
            #expect(part.result == 0)
            got += part.data
            at = Int(try #require(try await ada.put(event, at, file[at..<min(at + 512, file.count)]).wanted))
            // The disk was full for a moment, say: the last part is asked for again.
            if got.count == 20_000 / 512 * 512 { got = got.dropLast(100) }
        }
        #expect(got == file)
        // From an earlier place than the room still has.
        #expect(try await ben.get(event, 1_000).data.isEmpty)
        #expect(try await ada.put(event, at, Data()).wanted == 1_000)

        #expect(try await ben.step(event, .arrived) == 0)
        #expect(try await ben.get(event, 0).result == gone)
        #expect(try await ada.news(after: event + 1).dropLast(5).last == RoomFileStep.arrived.rawValue)
    }

    @Test func anOfferEnds() async throws {
        let room = try await ChatServerFixture()
        let ada = try await Mac("Ada", node: 10, in: room), ben = try await Mac("Ben", node: 11, in: room)
        var number: UInt32 = 0
        func offer() async throws -> (result: UInt8, event: UInt32) {
            number += 1
            let answer = try await ada.offer(number, to: ben.me, size: 100)
            room.advance(.seconds(5))
            return (answer.result, answer.result == 0 ? answer.data.readUInt32(at: 0) : 0)
        }
        // Declined, and taken back.
        for mac in [ben, ada] {
            let event = try await offer().event
            #expect(try await mac.step(event, .arrived) == bad)
            #expect(try await mac.step(event, .ended) == 0)
            #expect(try await mac.step(event, .ended) == gone)
            #expect(try await ben.step(event, .accepted) == gone)
        }
        // Only some at a time.
        var open: [UInt32] = []
        for _ in 0..<RoomTransfer.maxOpen { open.append(try await offer().event) }
        #expect(try await offer().result == RoomProtocol.Result.full.rawValue)
        // Who leaves takes all of them along.
        let last = try #require(open.last)
        #expect(try await ben.ask(6).result == 0)
        #expect(try await ada.step(open[0], .ended) == gone)
        #expect(try await ada.news(after: last)[18] == RoomEvent.Kind.fileStep.rawValue)
    }

    @Test func anotherNicknameEndsNoFile() async throws {
        let room = try await ChatServerFixture()
        let ada = try await Mac("Ada", node: 10, in: room), ben = try await Mac("Ben", node: 11, in: room)
        let event = try await ada.offer(1, to: ben.me, size: 1_000).data.readUInt32(at: 0)
        #expect(try await ben.step(event, .accepted) == 0)
        #expect(try await ada.put(event, 0, Data(count: 500)).wanted == 500)
        // The room hears nothing of the new session before the other Mac asks for more.
        let renamed = try await ada.mac.join("Ada L.")
        #expect(renamed.session != ada.session)
        #expect(try await ben.get(event, 0).data.count == 500)
        let rest = try await room.roomAnswer(ada.mac.ask(11, long(renamed.session), long(event), long(500), Data(count: 500)))
        #expect(rest.result == 0 && rest.data == long(1_000))
        #expect(try await ben.get(event, 500).data.count == 500)
        // A new session that is never used ends the file after all.
        _ = try await ada.mac.join("Ada")
        room.advance(.seconds(91))
        #expect(await room.sleeps.finish(.seconds(5)))
        #expect(try await eventually { try await ben.get(event, 500).result != 0 })
        await room.server.stop()
    }

    @Test func aSilentMacEndsItsFiles() async throws {
        let room = try await ChatServerFixture()
        let ada = try await Mac("Ada", node: 10, in: room), ben = try await Mac("Ben", node: 11, in: room)
        let event = try await ada.offer(1, to: ben.me, size: 100).data.readUInt32(at: 0)
        #expect(try await ben.step(event, .accepted) == 0)
        room.advance(.seconds(60))
        #expect(try await ben.get(event, 0).result == 0)
        room.advance(.seconds(31))
        #expect(await room.sleeps.finish(.seconds(5)))
        #expect(try await eventually { try await ben.get(event, 0).result == gone })
        let news = try await ben.news(after: event + 1)
        // After the line that says that the connection is lost.
        #expect(news[9] == 2 && news.dropLast(5).last == RoomFileStep.ended.rawValue)
        await room.server.stop()
    }

    @Test func aFileTooLargeForAMacIsRefused() async throws {
        let room = try await ChatServerFixture()
        let ada = try await Mac("Ada", node: 10, in: room), ben = try await Mac("Ben", node: 11, in: room)
        #expect(try await ada.offer(1, to: ben.me, size: 0x8000_0000).result == bad)
    }
}
