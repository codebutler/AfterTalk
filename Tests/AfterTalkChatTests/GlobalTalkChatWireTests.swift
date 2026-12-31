// GlobalTalkChatWireTests.swift
// AfterTalkChatTests

import Foundation
import Testing
@testable import AfterTalkChat
import Utilities

private func hex(_ text: String) -> Data {
    let digits = text.filter { !$0.isWhitespace }
    return Data(stride(from: 0, to: digits.count, by: 2).map { offset in
        let start = digits.index(digits.startIndex, offsetBy: offset)
        return UInt8(digits[start...digits.index(after: start)], radix: 16)!
    })
}

@Suite("GlobalTalk Chat packets")
struct GlobalTalkChatWireTests {
    /// Offsets of the structures with 68K alignment, worked out by hand.
    @Test func aLoginHasTheFieldsAtTheirPlaces() throws {
        let login = ChatLogin(
            nickname: "Ada", protocolVersion: 5, appVersion: 0x0120, machine: 35, system: 0x0755, zone: "Lab", machineName: "Quadra"
        )
        let data = ChatRequest.login(login).encoded()
        #expect(data.count == 118)
        #expect(data.prefix(10) == hex("0002 0005 0120 03 416461"))
        #expect(data.readUInt32(at: 40) == 35)
        #expect(data.readUInt32(at: 44) == 0x0755)
        #expect(data.dropFirst(48).prefix(4) == hex("03 4C6162"))
        #expect(data.dropFirst(81).prefix(7) == hex("06 517561647261"))
        #expect(try ChatRequest(data) == .login(login))
    }

    @Test(arguments: [(UInt16(1), 39), (2, 82), (3, 118), (4, 118)])
    func olderLoginsAreShorter(version: UInt16, size: Int) throws {
        let login = ChatLogin(nickname: "Ada", protocolVersion: version)
        let data = ChatRequest.login(login).encoded()
        #expect(data.count == size)
        #expect(try ChatRequest(data) == .login(login))
    }

    @Test func messagesDependOnTheVersion() throws {
        let new = hex("0005 11223344 0002 0005") + Data("waves".utf8)
        #expect(try ChatRequest(new, version: 5) == .message(session: 0x1122_3344, isAction: true, text: "waves"))
        #expect(ChatRequest.message(session: 0x1122_3344, isAction: true, text: "waves").encoded() == new)
        let old = hex("0005 11223344 0009") + Data("/me waves".utf8)
        #expect(try ChatRequest(old, version: 4) == .message(session: 0x1122_3344, isAction: true, text: "waves"))
        #expect(ChatRequest.message(session: 0x1122_3344, isAction: true, text: "waves").encoded(version: 4) == old)
        // é is one byte in MacRoman.
        #expect(try ChatRequest(hex("0005 00000001 0001 0001 8E")) == .message(session: 1, isAction: false, text: "é"))
    }

    @Test func requestsForLinesDependOnTheVersion() throws {
        #expect(try ChatRequest(hex("0006 00000001 01 00 00000007")) == .lines(session: 1, waits: true, after: 7))
        #expect(try ChatRequest(hex("0006 00000001 00 00"), version: 1) == .lines(session: 1, waits: false, after: nil))
        #expect(throws: ChatErrorCode.parameters) { try ChatRequest(hex("0006 00000001 01 00")) }
    }

    @Test(arguments: [
        "", "00", "0000", "0009", "0002 0005", "0003 0000", "0004 00000001", "0004 00000001 0003",
        // A message that claims more than arrived, one that is too long, and one of an unknown kind.
        "0005 00000001 0001 0005 41", "0005 00000001 0001 FFFF 41", "0005 00000001 0003 0001 41", "0007 00000001 0000",
    ])
    func damagedRequestsAreRefused(text: String) {
        #expect(throws: ChatErrorCode.parameters) { try ChatRequest(hex(text)) }
    }

    @Test func loginRepliesDependOnTheVersion() throws {
        let reply = ChatLoginReply(session: 0x0102_0304, user: 9, sessionTimeout: 90, pollTimeout: 7)
        #expect(ChatReply.login(reply, version: 1) == hex("0000 01020304 00000009"))
        #expect(ChatReply.login(reply, version: 3) == hex("0000 01020304 00000009 005A"))
        let newest = ChatReply.login(reply, version: 5)
        #expect(newest == hex("0000 0005 01020304 00000009 005A 0007"))
        #expect(try ChatReply.readLogin(newest) == reply)
        #expect(ChatReply.tooNew(sessionTimeout: 90, pollTimeout: 7) == hex("0001 0005 00000000 00000000 005A 0007"))
        #expect(throws: ChatErrorCode.nickname) { try ChatReply.readLogin(ChatReply.error(.nickname)) }
    }

    @Test func aUserTakesFortyBytes() throws {
        let users = [ChatWireUser(id: 1, nickname: "Ada", presence: .online), .init(id: 2, nickname: "Ben", presence: .timedOut)]
        let data = ChatReply.users(users)
        #expect(data.count == 84)
        #expect(data.prefix(12) == hex("0000 0002 00000001 03 416461"))
        #expect(data.readUInt16(at: 42) == 3)
        #expect(data.readUInt16(at: 82) == 2)
        #expect(try ChatReply.readUsers(data) == users)
        let many = (1...200).map { ChatWireUser(id: UInt32($0), nickname: "x", presence: .online) }
        #expect(try ChatReply.readUsers(ChatReply.users(many)).count == 115)
    }

    @Test func linesFollowEachOtherWithoutFiller() throws {
        let lines = [
            ChatWireLine(id: 1, time: 0x0A0B_0C0D, event: .presence(.online), user: 1, text: "Ada"),
            ChatWireLine(id: 2, time: 0x0A0B_0C0E, event: .message, user: 1, text: "Hi"),
        ]
        let (data, last) = ChatReply.lines(lines, newest: false)
        #expect(data == hex("""
            0000 0002
            00000001 0A0B0C0D 0003 0003 00000001 0003 416461
            00000002 0A0B0C0E 0001 0000 00000001 0002 4869
            """))
        #expect(last == 2)
        #expect(try ChatReply.readLines(data) == lines)
    }

    @Test func aLongHistoryIsCutAtTheRightEnd() throws {
        let lines = (1...30).map {
            ChatWireLine(id: $0, time: 0, event: .message, user: 1, text: String(repeating: "x", count: 500))
        }
        let newest = ChatReply.lines(lines, newest: true)
        #expect(newest.data.count <= 4_624)
        #expect(try ChatReply.readLines(newest.data).map(\.id) == Array(23...30))
        #expect(newest.last == 30)
        let next = ChatReply.lines(lines, newest: false)
        #expect(try ChatReply.readLines(next.data).map(\.id) == Array(1...8))
        #expect(next.last == 8)
    }

    @Test func userInfoRoundTrips() throws {
        let info = ChatWireUserInfo(nickname: "Ada", presence: .online, lastActive: 5, sessions: [
            .init(network: 3, node: 17, login: ChatLogin(nickname: "", appVersion: 1, machine: 35, system: 0x755, zone: "Lab", machineName: "Q")),
        ])
        let data = ChatReply.userInfo(info)
        #expect(data.count == 126)
        #expect(data.readUInt16(at: 42) == 1)
        #expect(try ChatReply.readUserInfo(data) == info)
    }

    /// Whatever arrives, reading it must not crash.
    @Test func randomBytesAreHarmless() {
        var random = SystemRandomNumberGenerator()
        for _ in 0..<20_000 {
            var data = Data((0..<Int.random(in: 0...130)).map { _ in UInt8.random(in: 0...255, using: &random) })
            if data.count > 1 { data[0] = 0; data[1] = .random(in: 0...9) }
            for version in 1...5 as ClosedRange<UInt16> {
                if let request = try? ChatRequest(data, version: version) { _ = request.encoded(version: version) }
            }
            if data.count > 1 { data[1] = 0 }
            _ = try? ChatReply.readUsers(data)
            _ = try? ChatReply.readLines(data)
            _ = try? ChatReply.readUserInfo(data)
            _ = try? ChatReply.readLogin(data)
        }
    }
}
