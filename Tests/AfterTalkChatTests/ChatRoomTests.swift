// ChatRoomTests.swift
// AfterTalkChatTests

import Foundation
import Testing
@testable import AfterTalkChat

@Suite("Chat room")
struct ChatRoomTests {
    private let start = ContinuousClock.now
    private let date = Date(timeIntervalSince1970: 1_700_000_000)
    private let mac = ChatNode(network: 1, node: 10)
    private let otherMac = ChatNode(network: 1, node: 11)

    private func join(_ room: inout ChatRoom, _ name: String, _ node: ChatNode?, after seconds: Int = 0) throws -> ChatSession {
        let session = try logIn(&room, name, node, after: seconds)
        room.keepAlive(session.id, now: start + .seconds(seconds), date: date)
        return session
    }

    /// Without the next request, which lets the user in.
    private func logIn(_ room: inout ChatRoom, _ name: String, _ node: ChatNode?, after seconds: Int = 0) throws -> ChatSession {
        try room.logIn(ChatLogin(nickname: name), from: node, now: start + .seconds(seconds), date: date).session
    }

    @Test func reactionsAreToggledAndCounted() throws {
        var room = ChatRoom()
        let ada = try join(&room, "Ada", mac), ben = try join(&room, "Ben", otherMac)
        try room.post("Hello", in: ada.id, now: start, date: date)
        let line = try #require(room.lines.last).id
        func react(_ emoji: String, _ session: ChatSession, to line: UInt32) throws {
            try room.react(emoji, to: line, in: session.id, now: start, date: date)
        }
        try react("🎉", ada, to: line)
        try react("❤️", ben, to: line)
        try react("🎉", ben, to: line)
        #expect(ChatReaction.all(in: room.lines)[line]?.map(\.nicknames) == [["Ada", "Ben"], ["Ben"]])
        try react("❤", ben, to: line)
        try react("🎉", ada, to: line)
        #expect(ChatReaction.all(in: room.lines)[line]?.map(\.nicknames) == [["Ben"]])
        #expect(throws: ChatRoom.Problem.text(.notAnEmoji)) { try react("no", ben, to: line) }
        #expect(throws: ChatRoom.Problem.line) { try react("🎉", ben, to: 99) }
        // Someone who came in is no message, and neither is a reaction.
        for other in room.lines where other.id != line {
            #expect(throws: ChatRoom.Problem.line) { try react("🎉", ben, to: other.id) }
        }
    }

    @Test func aLoginAloneIsNotSeen() throws {
        var room = ChatRoom()
        let ada = try logIn(&room, "Ada", mac)
        #expect(room.lines.isEmpty && room.users.isEmpty && room.sessions.isEmpty)
        #expect(room.endSilentSessions(now: start + .seconds(14), date: date).isEmpty)
        #expect(room.endSilentSessions(now: start + .seconds(15), date: date) == [ada.id])
        #expect(room.lines.isEmpty && room.user(ada.user) == nil)
    }

    @Test func loginsWithoutANextRequestDoNotFillTheRoom() throws {
        var limits = ChatRoom.Limits()
        limits.users = 30
        var room = ChatRoom(limits: limits)
        let ada = try join(&room, "Ada", mac)
        let gone = try join(&room, "Gone", otherMac)
        try room.post("Bye", in: gone.id, now: start, date: date)
        room.logOut(gone.id, date: date)
        for number in 0..<500 {
            _ = try logIn(&room, "Nobody \(number)", ChatNode(network: 2, node: UInt8(number % 250 + 1)), after: number)
        }
        // Nor do logins that claim to come from Ada's own Mac end Ada's session.
        for number in 0..<20 { _ = try logIn(&room, "Nobody", mac, after: 600 + number) }
        #expect(room.session(ada.id, from: mac) != nil)
        #expect(room.users.map(\.nickname) == ["Ada", "Gone"])
        #expect(room.lines.count == 4)
        for number in 0..<28 { _ = try join(&room, "Guest \(number)", ChatNode(network: 3, node: UInt8(number + 1)), after: 700) }
        #expect(room.users.count { $0.presence == .online } == 29)
    }

    @Test func peopleComeTalkAndLeave() throws {
        var room = ChatRoom()
        let ada = try join(&room, "Ada", mac)
        let ben = try join(&room, "Ben", otherMac)
        try room.post("Hello", in: ada.id, now: start, date: date)
        try room.post("waves", isAction: true, in: ben.id, now: start, date: date)
        room.logOut(ben.id, date: date)
        #expect(room.lines.map(\.summary) == ["Ada joined", "Ben joined", "Ada: Hello", "* Ben waves", "Ben left"])
        #expect(room.lines.map(\.id) == [1, 2, 3, 4, 5])
        #expect(room.lines(after: 3).map(\.id) == [4, 5])
        #expect(room.lines(after: 5).isEmpty)
        #expect(room.users.map(\.presence) == [.online, .offline])
        #expect(throws: ChatRoom.Problem.session) { try room.post("Gone", in: ben.id, now: start, date: date) }
    }

    @Test func aUserOnTwoMacsJoinsAndLeavesOnce() throws {
        var room = ChatRoom()
        let first = try join(&room, "Ada", mac)
        let second = try join(&room, "ADA", otherMac)
        #expect(first.user == second.user)
        room.logOut(first.id, date: date)
        #expect(room.lines.map(\.event) == [.presence(.online)])
        room.logOut(second.id, date: date)
        #expect(room.lines.map(\.event) == [.presence(.online), .presence(.offline)])
    }

    @Test func aSilentClientLeaves() throws {
        var room = ChatRoom()
        let quiet = try join(&room, "Quiet", mac)
        let busy = try join(&room, "Busy", otherMac)
        let host = try join(&room, "Host", nil)
        room.keepAlive(busy.id, now: start + .seconds(60), date: date)
        #expect(room.endSilentSessions(now: start + .seconds(89), date: date).isEmpty)
        #expect(room.endSilentSessions(now: start + .seconds(90), date: date) == [quiet.id])
        #expect(room.lines.last?.summary == "Quiet left (connection lost)")
        #expect(room.session(busy.id, from: otherMac) != nil)
        // The person at this computer sends no packets.
        #expect(room.session(host.id, from: nil) != nil)
    }

    @Test func onlyItsOwnMacMayUseASession() throws {
        var room = ChatRoom()
        let ada = try join(&room, "Ada", mac)
        #expect(room.session(ada.id, from: mac) != nil)
        #expect(room.session(ada.id, from: otherMac) == nil)
        #expect(room.session(ada.id, from: nil) == nil)
    }

    @Test func nobodyElseSpeaksAsTheHost() throws {
        var room = ChatRoom()
        _ = try join(&room, "Eve", nil)
        #expect(throws: ChatRoom.Problem.nickname) { try join(&room, "eve", mac) }
        #expect(throws: ChatRoom.Problem.nickname) { try join(&room, " \u{7} ", mac) }
    }

    @Test func theHostTakesTheNicknameBack() throws {
        var room = ChatRoom()
        let other = try join(&room, "Ada", mac)
        _ = try join(&room, "Grace", mac)
        let (host, ended) = try room.logIn(ChatLogin(nickname: "ada"), from: nil, date: Date())
        #expect(ended == [other.id])
        #expect(room.session(other.id, from: mac) == nil)
        #expect(room.sessions(of: host.user).map(\.id) == [host.id])
        #expect(room.lines.map(\.summary) == ["Ada joined", "Grace joined", "Ada left", "ada joined"])
    }

    @Test func aMacMaySendFiveMessagesAtOnce() throws {
        var room = ChatRoom()
        let ada = try join(&room, "Ada", mac)
        let ben = try join(&room, "Ben", otherMac)
        func post(_ session: ChatSession, at seconds: Int) throws {
            try room.post("x", in: session.id, now: start + .seconds(seconds), date: date)
        }
        for _ in 0..<5 { try post(ada, at: 10) }
        #expect(throws: ChatRoom.Problem.tooFast) { try post(ada, at: 10) }
        try post(ben, at: 10)
        try post(ada, at: 11)
        #expect(throws: ChatRoom.Problem.tooFast) { try post(ada, at: 11) }
    }

    /// A Mac that crashes and comes back must not be locked out by its own old sessions.
    @Test func aMacWithTooManySessionsLosesTheOldest() throws {
        var room = ChatRoom()
        let sessions = try (0..<4).map { try join(&room, "Ada", mac, after: $0 * 2) }
        let result = try room.logIn(ChatLogin(nickname: "Ada"), from: mac, now: start + .seconds(20), date: date)
        #expect(result.ended == [sessions[0].id])
        room.keepAlive(result.session.id, now: start + .seconds(20), date: date)
        #expect(room.sessions.count == 4)
        #expect(room.lines.count == 1)
    }

    @Test func aFullRoomForgetsWhoeverLeftFirst() throws {
        var limits = ChatRoom.Limits()
        limits.users = 2
        var room = ChatRoom(limits: limits)
        let ada = try join(&room, "Ada", mac)
        _ = try join(&room, "Ben", otherMac)
        #expect(throws: ChatRoom.Problem.full) { try join(&room, "Cem", mac) }
        room.logOut(ada.id, date: date)
        _ = try join(&room, "Cem", mac)
        #expect(room.users.map(\.nickname) == ["Ben", "Cem"])
    }

    @Test func theHistoryIsBounded() throws {
        var limits = ChatRoom.Limits()
        limits.lines = 3
        var room = ChatRoom(limits: limits)
        let host = try join(&room, "Host", nil)
        for number in 1...5 { try room.post("\(number)", in: host.id, now: start, date: date) }
        #expect(room.lines.map(\.text) == ["3", "4", "5"])
        #expect(room.lines(after: 1).map(\.text) == ["3", "4", "5"])
        #expect(room.lines(after: 5).map(\.text) == ["5"])
    }

    @Test func guestsWhoComeAndGoDoNotBuryTheConversation() {
        var limits = ChatRoom.Limits()
        (limits.lines, limits.guestPresences, limits.guestPresenceInterval) = (40, 6, 3)
        var room = ChatRoom(limits: limits, shared: ("Lobby", "Note"))
        func guest(_ name: String) -> ChatGuest { ChatGuest(computer: .init(id: "x", name: "x"), name: name, nickname: "x/\(name)") }
        for number in 1...30 { room.relay(ChatRelayedLine(author: .guest(guest("Ann")), text: "\(number)", kind: .say, date: date)) }
        for round in 0..<50 { room.setGuests(Set((0..<20).map { guest("\(round) \($0)") }), date: date) }
        #expect(room.lines.count(where: \.isPresence) == 6)
        #expect(room.lines.count { !$0.isPresence } == 30)
        // The list still has the last ones.
        #expect(Set(room.users.filter { $0.presence == .online }.map(\.nickname)) == Set((0..<20).map { "x/49 \($0)" }))
        // With time, the lines tell a client the same as the list.
        var shown = Dictionary(uniqueKeysWithValues: room.lines.map { ($0.id, $0) })
        for step in 1...40 {
            _ = room.endSilentSessions(date: date + 3 * Double(step))
            for line in room.lines { shown[line.id] = line }
        }
        var online: Set<String> = []
        for (_, line) in shown.sorted(by: { $0.key < $1.key }) {
            guard case .presence(let presence) = line.event else { continue }
            if presence == .online { online.insert(line.nickname) } else { online.remove(line.nickname) }
        }
        #expect(online == Set((0..<20).map { "x/49 \($0)" }))
        // More of them leave what was said.
        for round in 1...100 { room.setGuests(round % 2 == 0 ? [] : [guest("Bo")], date: date + 200 + 3 * Double(round)) }
        #expect(room.lines.count == 40)
        #expect(room.lines.count { !$0.isPresence } == 30)
        #expect(room.lines.map(\.id) == room.lines.map(\.id).sorted())
    }

    @Test func textBecomesOnePrintableLine() {
        #expect(ChatRoom.clean("  a\rBen: b\u{1B}[2J\u{202E}c  ", limit: 100) == "a Ben: b [2Jc")
        #expect(ChatRoom.clean("abc def", limit: 4) == "abc")
        #expect(ChatRoom.clean(" \n ", limit: 9) == "")
    }
}
