// RoomProtocolTests.swift
// AfterTalkChatTests

import AppleTalkCore
import Foundation
import Testing
import TestSupport
@testable import AfterTalkChat
import Utilities

/// A Mac with AfterTalk Chat, as far as the packets go.
struct ChatMac {
    let room: ChatServerFixture
    let node: UInt8

    func ask(_ operation: UInt32, version: UInt32 = 1, packets: UInt8 = 0x0F, _ parts: Data...) -> UInt16 {
        room.ask(
            parts.reduce(Data(), +), node: node, userBytes: operation << 24 | version << 16, exactlyOnce: operation != 3,
            bitmap: packets
        )
    }

    func join(_ name: String, nonce: UInt32 = 7, machine: String = "") async throws -> (session: UInt32, me: UInt32, run: UInt32, start: UInt32) {
        let (result, data) = try await room.roomAnswer(ask(2, long(nonce), RoomAnswer.string(name), RoomAnswer.string(machine)))
        #expect(result == 0)
        return (data.readUInt32(at: 0), data.readUInt32(at: 4), data.readUInt32(at: 8), data.readUInt32(at: 12))
    }

    func poll(
        _ session: UInt32, after: UInt32, people: UInt32 = 0, wait: UInt8 = 0, isIdle: Bool = false, typing: UInt32 = 0
    ) -> UInt16 {
        ask(3, long(session), long(0), long(after), long(people), Data([wait, isIdle ? 1 : 0]), long(typing))
    }

    func type(_ isTyping: Bool = true, _ session: UInt32, to: UInt32 = 0) async throws {
        #expect(try await room.roomAnswer(ask(7, long(session), long(to), Data([isTyping ? 1 : 0]))).result == 0)
    }

    func post(
        _ text: String, _ number: UInt32, _ session: UInt32, to: UInt32 = 0, about: UInt32 = 0, kind: RoomRequest.PostKind = .message,
        styles: ChatStyles = .plain
    ) async throws -> (result: UInt8, event: UInt32?) {
        let (result, data) = try await room.roomAnswer(
            ask(4, long(session), long(number), long(to), long(about), Data([kind.rawValue]), RoomAnswer.styled(text, styles))
        )
        return (result, data.count >= 4 ? data.readUInt32(at: 0) : nil)
    }
}

func long(_ value: UInt32) -> Data {
    var data = Data()
    data.appendUInt32BE(value)
    return data
}

@Suite("AfterTalk Chat's protocol", .timeLimit(.minutes(1)))
struct RoomProtocolTests {
    @Test func aMacJoinsTalksAndReads() async throws {
        let room = try await ChatServerFixture()
        let ada = ChatMac(room: room, node: 10), ben = ChatMac(room: room, node: 11)
        let a = try await ada.join("Ada"), b = try await ben.join("Ben")
        let sent = try await ada.post("Hello \u{201C}Ben\u{201D}", 1, a.session)
        let news = try await room.roomAnswer(ben.poll(b.session, after: b.start))
        // Ada came in with the message, and Ben with this request. The room's clock stands at 1970, an hour ahead of UTC.
        let hello = RoomEvent(
            number: try #require(sent.event), time: 2_082_844_800 + 3_600, kind: .message,
            isMine: false, from: 1, nickname: "Ada", text: "Hello \u{201C}Ben\u{201D}"
        )
        #expect(news.data[9] == 3 && news.data.range(of: hello.encoded) != nil)
    }

    @Test func aMacChangesItsNameByJoiningAgain() async throws {
        let room = try await ChatServerFixture()
        let ada = ChatMac(room: room, node: 10), first = try await ada.join("Ada")
        let sent = try await ada.post("Hello", 1, first.session)
        #expect(try await ada.join("Ada").session == first.session)

        let second = try await ada.join("Ada L.")
        #expect(second.session != first.session && second.me == first.me)
        #expect(try await ada.post("Hello", 1, second.session).event == sent.event, "The same message is not posted again")
        #expect(try await ada.post("It's me", 2, second.session).result == 0)
        let snapshot = await room.server.snapshot()
        #expect(snapshot.lines.last { $0.text == "It's me" }?.nickname == "Ada L.")
        #expect(snapshot.users.filter { $0.presence == .online }.map(\.nickname) == ["Ada L."])
        #expect(try await ada.post("Old", 3, first.session).result == RoomProtocol.Result.session.rawValue)

        // A name that the room does not allow: the session with the old one stays.
        let refused = try await room.roomAnswer(ada.ask(2, long(7), RoomAnswer.string(""), RoomAnswer.string("")))
        #expect(refused.result == RoomProtocol.Result.nickname.rawValue)
        #expect(try await ada.join("Ada L.").session == second.session)
        #expect(try await ada.post("Still me", 4, second.session).result == 0)
    }

    @Test func stylesStayWithTheirWords() async throws {
        let room = try await ChatServerFixture()
        let ada = ChatMac(room: room, node: 10), a = try await ada.join("Ada")
        let runs = [ChatRun("Très ", .italic), ChatRun("and "), ChatRun("red 🎉", ChatStyle.bold.with(.red)), ChatRun(".")]
        let text = runs.map(\.text).joined()
        let sent = try await ada.post("  " + text, 1, a.session, styles: ChatStyles([ChatRun("  ")] + runs))
        #expect(sent.result == 0)
        let line = try #require(await room.server.snapshot().lines.last)
        #expect(line.text == text && line.styles.runs(of: text) == runs)
        let news = try await room.roomAnswer(ada.poll(a.session, after: 0))
        // Four stretches after the text, each with its length in bytes and its style: italic, plain, bold and red, plain.
        #expect(news.data.range(of: Data(text.utf8) + [4, 0, 6, 2, 0, 4, 0, 0, 8, 0x11, 0, 1, 0]) != nil)
    }

    @Test("A reply brings its quote, and a reaction what it is about; the same one again takes it back", arguments: [false, true])
    func repliesAndReactions(isDirect: Bool) async throws {
        let room = try await ChatServerFixture()
        let ada = ChatMac(room: room, node: 10), ben = ChatMac(room: room, node: 11), eve = ChatMac(room: room, node: 12)
        let a = try await ada.join("Ada"), b = try await ben.join("Ben"), e = try await eve.join("Eve")
        for (mac, session) in [(ada, a.session), (ben, b.session), (eve, e.session)] {
            _ = try await room.roomAnswer(mac.poll(session, after: 0))
        }
        let (toBen, toAda) = isDirect ? (b.me, a.me) : (0, 0)
        let question = try #require(try await ada.post("Lunch?", 1, a.session, to: toBen).event)
        let reply = try #require(try await ben.post("Sure", 1, b.session, to: toAda, about: question).event)
        #expect(try await ben.post("👍", 2, b.session, to: toAda, about: question, kind: .reaction).result == 0)
        #expect(try await ben.post("👍", 3, b.session, to: toAda, about: question, kind: .reaction).result == 0)
        #expect(try await ben.post("yes", 4, b.session, to: toAda, about: question, kind: .reaction).result == RoomProtocol.Result.text.rawValue)
        #expect(try await ben.post("👍", 5, b.session, to: toAda, about: 99, kind: .reaction).result == RoomProtocol.Result.line.rawValue)
        let quote = long(question) + RoomAnswer.string("Ada: Lunch?")
        let news = try await room.roomAnswer(ada.poll(a.session, after: question)).data
        #expect(news[9] == 3)
        #expect(news.range(of: RoomAnswer.styled("Sure", .plain) + quote) != nil)
        for kind: RoomEvent.Kind in [.reaction, .reactionBack] {
            let event = Data([kind.rawValue, 0]) + long(isDirect ? b.me : 2) + long(toAda) + RoomAnswer.string("Ben")
                + RoomAnswer.styled("👍", .plain) + quote
            #expect(news.range(of: event) != nil)
        }
        let others = try await room.roomAnswer(eve.poll(e.session, after: question)).data
        #expect(others[9] == (isDirect ? 0 : 3))
        // Nobody else can quote or react to what was only for Ben.
        if isDirect {
            #expect(try await eve.post("👍", 1, e.session, to: a.me, about: reply, kind: .reaction).result == RoomProtocol.Result.line.rawValue)
        }
    }

    @Test("A list of styles that does not fit its text is refused", arguments: [[1], [1, 0, 0, 1], [1, 0, 4, 1], [1, 0, 2, 1]] as [[UInt8]])
    func wrongStyles(_ list: [UInt8]) async throws {
        let room = try await ChatServerFixture()
        let ada = ChatMac(room: room, node: 10), a = try await ada.join("Ada")
        // The second character has two bytes, and the list may not end in it.
        let request = ada.ask(4, long(a.session), long(1), long(0), long(0), Data([0]), RoomAnswer.text("aé"), Data(list))
        #expect(try await room.roomAnswer(request).result == RoomProtocol.Result.request.rawValue)
    }

    @Test func theLongestStyledMessageFitsOneRequest() {
        // A Mac writes up to 500 bytes.
        let runs = (0..<25).map { ChatRun(String(repeating: "x", count: 20), $0 % 2 == 0 ? .bold : .italic) }
        #expect(17 + RoomAnswer.styled(runs.map(\.text).joined(), ChatStyles(runs)).count == 577)
    }

    @Test func aWaitingMacGetsNewsAtOnce() async throws {
        let room = try await ChatServerFixture()
        let ada = ChatMac(room: room, node: 10)
        let a = try await ada.join("Ada")
        let first = try await room.roomAnswer(ada.poll(a.session, after: 0))
        let people = first.data.readUInt32(at: 4)
        let waiting = ada.poll(a.session, after: 1, people: people, wait: 10)
        try await Task.sleep(for: .milliseconds(50))
        #expect(await room.answer(waiting) == nil)
        let ben = ChatMac(room: room, node: 11), b = try await ben.join("Ben")
        // Ben comes in with the first request.
        _ = ben.poll(b.session, after: 0)
        let news = try await room.roomAnswer(waiting)
        #expect(news.result == 0 && news.data[9] == 1 && news.data.readUInt32(at: 4) != people)
    }

    @Test("The Mac's driver repeats a request every few seconds, which must not start the wait again")
    func aRepeatedRequestForNewsKeepsItsWait() async throws {
        let room = try await ChatServerFixture()
        let ada = ChatMac(room: room, node: 10)
        let a = try await ada.join("Ada")
        let people = try await room.roomAnswer(ada.poll(a.session, after: 0)).data.readUInt32(at: 4)
        let data = long(a.session) + long(0) + long(1) + long(people) + Data([10, 0]) + long(0)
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
        let ada = ChatMac(room: room, node: 10)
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
        let ada = ChatMac(room: room, node: 10)
        let first = try await ada.join("Ada"), again = try await ada.join("Ada"), other = try await ada.join("Ada", nonce: 8)
        #expect(first.session == again.session && other.session != first.session)
    }

    @Test func anotherMacCannotUseASession() async throws {
        let room = try await ChatServerFixture()
        let a = try await ChatMac(room: room, node: 10).join("Ada")
        #expect(try await ChatMac(room: room, node: 11).post("I am Ada", 1, a.session).result == RoomProtocol.Result.session.rawValue)
    }

    @Test func answersFitTheRequest() async throws {
        let room = try await ChatServerFixture()
        let ada = ChatMac(room: room, node: 10)
        let a = try await ada.join("Ada")
        for number in 1...4 { _ = try await ada.post(String(repeating: "x", count: 500), UInt32(number), a.session) }
        let news = try await room.roomAnswer(ada.ask(3, packets: 0b11, long(a.session), long(0), long(0), long(0), Data([0, 0]), long(0)))
        #expect(news.data.count <= 2 * 578 && news.data[8] == 1)
    }

    @Test func badRequestsAreRefused() async throws {
        let room = try await ChatServerFixture()
        let ada = ChatMac(room: room, node: 10)
        #expect(try await room.roomAnswer(ada.ask(2, long(1))).result == RoomProtocol.Result.request.rawValue)
        #expect(try await room.roomAnswer(ada.ask(2, long(1), Data([200, 65]))).result == RoomProtocol.Result.request.rawValue)
        #expect(try await room.roomAnswer(ada.ask(9)).result == RoomProtocol.Result.request.rawValue)
        #expect(try await room.roomAnswer(ada.ask(1, version: 2)).result == RoomProtocol.Result.version.rawValue)
        #expect(try await room.roomAnswer(ada.ask(2, long(1), Data([0, 0]))).result == RoomProtocol.Result.nickname.rawValue)
    }

    @Test("A message to one person reaches only that person's Mac and the sender's")
    func directMessages() async throws {
        let room = try await ChatServerFixture()
        let ada = ChatMac(room: room, node: 10), ben = ChatMac(room: room, node: 11), eve = ChatMac(room: room, node: 12)
        let a = try await ada.join("Ada"), b = try await ben.join("Ben"), e = try await eve.join("Eve")
        for (mac, session) in [(ada, a.session), (ben, b.session), (eve, e.session)] {
            _ = try await room.roomAnswer(mac.poll(session, after: 0))
        }
        let sent = try await ada.post("Only you", 1, a.session, to: b.me)
        #expect(try await ada.post("Only you", 1, a.session, to: b.me).event == sent.event)
        let number = try #require(sent.event)
        func event(isMine: Bool) -> Data {
            RoomEvent(
                number: number, time: 2_082_844_800 + 3_600, kind: .message, isMine: isMine, from: a.me, to: b.me,
                nickname: "Ada", text: "Only you"
            ).encoded
        }
        #expect(try await room.roomAnswer(ben.poll(b.session, after: number - 1)).data.dropFirst(10) == event(isMine: false) + RoomTyping().encoded)
        #expect(try await room.roomAnswer(ada.poll(a.session, after: number - 1)).data.dropFirst(10) == event(isMine: true) + RoomTyping().encoded)
        #expect(try await room.roomAnswer(eve.poll(e.session, after: number - 1)).data[9] == 0)
        #expect(await room.server.snapshot().lines.allSatisfy { $0.text != "Only you" })

        // Someone else who takes the name gets neither what was written to Ben nor what comes now.
        let other = try await eve.join("Ben", nonce: 9)
        #expect(other.me != b.me)
        _ = try await room.roomAnswer(eve.poll(other.session, after: 0))
        #expect(try await ada.post("Still only you", 2, a.session, to: b.me).result == 0)
        let news = try await room.roomAnswer(eve.poll(other.session, after: 0))
        #expect(news.data.range(of: Data("nly you".utf8)) == nil)
        _ = try await room.roomAnswer(ben.ask(6, long(b.session)))
        // To someone who left, to oneself and by the number of a nickname
        for person: UInt32 in [b.me, a.me, 2] {
            #expect(try await ada.post("Hello?", 3, a.session, to: person).result == RoomProtocol.Result.person.rawValue)
        }
    }

    @Test("A new Mac gets the last 30 events that it may see, whatever was written to others")
    func directMessagesTakeNoHistory() async throws {
        let room = try await ChatServerFixture()
        let ada = ChatMac(room: room, node: 10), ben = ChatMac(room: room, node: 11)
        let a = try await ada.join("Ada"), b = try await ben.join("Ben")
        _ = try await room.roomAnswer(ben.poll(b.session, after: 0))
        /// Waits for the limit for quick messages, without any time passing.
        func post(_ text: String, _ number: UInt32, to: UInt32 = 0) async throws -> UInt32? {
            room.advance(.seconds(1))
            return try await ada.post(text, number, a.session, to: to).event
        }
        var lines: [UInt32] = []
        for number: UInt32 in 1...35 { lines.append(try #require(try await post("To all", number))) }
        for number: UInt32 in 36...70 { _ = try await post("To Ben", number, to: b.me) }
        let eve = ChatMac(room: room, node: 12)
        #expect(try await eve.join("Eve").start == lines[4])
        // The newest of them too, and not that others write to each other.
        let joined = try await room.roomAnswer(eve.ask(2, long(7), RoomAnswer.string("Eve"), RoomAnswer.string("")))
        #expect(joined.data.suffix(6) == RoomAnswer.text("") + long(lines[34]))
    }

    @Test func thePeopleAreBehindTheirComputer() async throws {
        let room = try await ChatServerFixture()
        let ada = ChatMac(room: room, node: 10)
        let a = try await ada.join("Ada", machine: "Macintosh SE/30")
        let list = try await room.roomAnswer(ada.ask(5, long(a.session), long(0), Data([0, 0]))).data
        #expect(list.dropFirst(8) == RoomPerson(id: 0, name: ComputerName.system).encoded + RoomPerson(
            id: a.me, level: 1, isMe: true, takesDirectMessages: true, name: "Ada", machine: "Macintosh SE/30"
        ).encoded)
    }

    @Test("In the Lobby the people at other computers are behind those, and a note comes first")
    func otherComputers() async throws {
        let room = try await ChatServerFixture(sharedNote: "Everyone can read this.")
        let ada = ChatMac(room: room, node: 10)
        let info = try await room.roomAnswer(ada.ask(1)).data
        #expect(info.first == 1 && info.suffix(25) == RoomAnswer.text("Everyone can read this."))
        let request = try #require(ATPHeader(data: RoomHeadcount.request(transactionID: 9)))
        #expect(request.isRequest && !request.isExactlyOnce && request.userBytes == 0x0101_0000 && request.payload.isEmpty)
        func answer(_ data: Data, result: UInt32 = 0x0001_0000) -> ATPHeader {
            ATPHeader(control: 0x90, bitmapOrSeq: 0, transactionID: 9, userBytes: result, payload: data)
        }
        #expect(RoomHeadcount.people(in: answer(info)) == 0)
        #expect(RoomHeadcount.people(in: answer(RoomAnswer.info(people: 300, name: "Lounge", note: "", isLobby: false))) == 300)
        #expect(RoomHeadcount.people(in: answer(info, result: 0x0101_0000)) == nil, "The room refused")
        #expect(RoomHeadcount.people(in: answer(Data([2, 0]))) == nil, "Too short")
        let joined = try await room.roomAnswer(ada.ask(2, long(7), RoomAnswer.string("Ada"), RoomAnswer.string("")))
        #expect(joined.data.dropFirst(16).dropLast(4) == RoomAnswer.text("Everyone can read this."))
        let session = joined.data.readUInt32(at: 0), me = joined.data.readUInt32(at: 4)
        func guest(_ id: String, _ computer: String, _ name: String, _ machine: String = "") -> ChatGuest {
            ChatGuest(computer: .init(id: id, name: computer), name: name, machine: machine, nickname: "\(computer)/\(name)")
        }
        let guests: Set = [guest("1", "Zoe", "Zoe"), guest("2", "Eric", "Bob", "Macintosh Plus"), guest("2", "Eric", "Eric")]
        await room.server.setGuests(guests, here: "Studio")
        let users = Dictionary(uniqueKeysWithValues: await room.server.snapshot().users.map { ($0.nickname, $0.id) })
        let list = try await room.roomAnswer(ada.ask(5, long(session), long(0), Data([0, 0]))).data
        let expected = [
            RoomPerson(id: 0, name: "Studio"),
            RoomPerson(id: me, level: 1, isMe: true, takesDirectMessages: true, name: "Ada", machine: "Macintosh"),
            // Who uses AfterTalk at a computer has its name, so one entry is enough.
            RoomPerson(id: try #require(users["Eric/Eric"]), name: "Eric"),
            RoomPerson(id: try #require(users["Eric/Bob"]), level: 1, name: "Bob", machine: "Macintosh Plus"),
            RoomPerson(id: try #require(users["Zoe/Zoe"]), name: "Zoe"),
        ]
        #expect(list.dropFirst(8) == expected.map(\.encoded).reduce(Data(), +))
        let refused = try await ada.post("Hello?", 1, session, to: try #require(users["Eric/Bob"]))
        #expect(refused.result == RoomProtocol.Result.person.rawValue)
    }

    @Test("Whoever is in the room stays known, however many others come")
    func visitsOfThoseInTheRoom() {
        var desk = RoomDesk()
        let start = ContinuousClock.now
        func client(_ number: UInt32) -> RoomDesk.Client { .init(node: ChatNode(network: 1, node: 2), nonce: number) }
        for number in 0..<600 as Range<UInt32> {
            desk.visits[client(number)] = .init(person: number, session: number, lastUsed: start + .milliseconds(Int(number)))
        }
        desk.forgetOldVisits(now: start + .seconds(1), open: [0])
        #expect(desk.visits.count == 501)
        #expect(desk.visits[client(0)] != nil && desk.visits[client(1)] == nil && desk.visits[client(599)] != nil)
        desk.forgetOldVisits(now: start + .seconds(700), open: [0])
        #expect(Array(desk.visits.keys) == [client(0)])
    }

    @Test func thePeopleComeInParts() {
        let people = (1...100).map { RoomPerson(id: UInt32($0), name: "Person number \($0) has a long name") }
        let first = RoomAnswer.people(people, version: 3, from: 0, limit: 2312)
        let count = Int(first.readUInt16(at: 6))
        #expect(first.readUInt16(at: 4) == 100 && count > 50 && count < 100 && first.count <= 2312)
        #expect(RoomAnswer.people(people, version: 3, from: count, limit: 2312).readUInt16(at: 6) == UInt16(min(100 - count, count)))
        #expect(RoomAnswer.people(people, version: 3, from: 500, limit: 2312).readUInt16(at: 6) == 0)
    }

    @Test func textIsInUTF8() async throws {
        let room = try await ChatServerFixture()
        let ada = ChatMac(room: room, node: 10), ben = ChatMac(room: room, node: 11)
        let a = try await ada.join("Żaneta 🎉"), b = try await ben.join("Ελένη")
        // An accent of its own joins its letter.
        let sent = try await ada.post("Zaz\u{307}o\u{301}łć 👩‍💻", 1, a.session)
        let news = try await room.roomAnswer(ben.poll(b.session, after: 0))
        let expected = Array("Zażółć 👩‍💻".utf8)
        #expect(sent.result == 0 && news.data.range(of: Data([0, UInt8(expected.count)] + expected)) != nil)
        #expect(news.data.range(of: Data("Żaneta 🎉".utf8)) != nil && news.data.range(of: Data("Ελένη".utf8)) != nil)
        // Not UTF-8
        let (result, _) = try await room.roomAnswer(
            ada.ask(4, long(a.session), long(2), long(0), long(0), Data([0, 0, 2, 0xC3, 0x28]))
        )
        #expect(result == RoomProtocol.Result.request.rawValue)
    }

    @Test func namesThatMacRomanLacksAreDifferent() async throws {
        let room = try await ChatServerFixture()
        let names = ["Ελένη", "Νίκος", "🎉", "🎃"]
        for (index, name) in names.enumerated() {
            let mac = ChatMac(room: room, node: UInt8(10 + index))
            let session = try await mac.join(name)
            _ = try await room.roomAnswer(mac.poll(session.session, after: 0))
        }
        let snapshot = await room.server.snapshot()
        #expect(Set(snapshot.users.map(\.nickname)) == Set(names))
    }

    @Test func textIsCutBetweenCharacters() {
        #expect(RoomAnswer.string(String(repeating: "🎉", count: 20)).count == 1 + 60)
        #expect(RoomAnswer.text(String(repeating: "🎉", count: 500)).count == 2 + 2_000)
        let longest = RoomEvent(
            number: 1, time: 1, kind: .message, isMine: false, from: 1,
            nickname: String(repeating: "🎉", count: 20), text: String(repeating: "🎉", count: 500),
            styles: ChatStyles((0..<250).map { ChatRun("🎉🎉", $0 % 2 == 0 ? .bold : .italic) }),
            about: ChatQuote(line: 1, nickname: String(repeating: "🎉", count: 30), text: String(repeating: "🎉", count: 99))
        )
        #expect(longest.encoded.count + 10 <= 4 * 578)
    }

    @Test func emojiHaveNamesWhereTheyCannotBeShown() {
        #expect(EmojiNames.spellOut("Done 🎉, 👩🏽‍💻 🇨🇦 ❤️ é") == "Done :tada:, :woman::computer: :flag_ca: :heart: é")
        let line = ChatWireLine(id: 1, time: 0, event: .message, user: 1, text: "🎉")
        #expect(line.encoded.range(of: Data(":tada:".utf8)) != nil)
        // An ellipsis tells that the names made the line too long.
        let long = ChatWireLine(id: 1, time: 0, event: .message, user: 1, text: String(repeating: "🎉", count: 100))
        #expect(long.encoded.last(where: { $0 != 0 }) == 0xC9)
    }

    @Test func emojiAreFoundByName() {
        #expect(EmojiNames.emoji(named: "tada") == "🎉")
        #expect(EmojiNames.emoji(named: "+1") == "👍")
        #expect(EmojiNames.emoji(named: "30") == nil)
        #expect(EmojiNames.search("pizza").map(\.scalar) == ["🍕"])
        #expect(EmojiNames.search("heart eyes").first?.scalar == "😍")
        #expect(EmojiNames.search(" ").isEmpty)
        #expect(EmojiNames.groups.map(\.emoji.count).reduce(0, +) == 1_368)
    }

    @Test(arguments: [("Éva 🎉", "éva 🎉"), ("Eva", "Eva\u{200D}"), ("Eva", "E\u{FE0F}va"), ("Eva 🎉", "Eva :tada:"), ("Eva 1", "Eva 1\u{FE0F}")])
    func namesThatLookTheSameAreOnePerson(first: String, second: String) throws {
        var room = ChatRoom()
        for name in [first, second] { _ = try room.logIn(ChatLogin(nickname: name), from: nil, date: Date()) }
        #expect(room.users.count == 1)
    }

    @Test func longNamesThatEndDifferentlyAreTwoPeople() throws {
        var room = ChatRoom()
        for name in ["👍👍👍👍 Ada", "👍👍👍👍 Bea"] { _ = try room.logIn(ChatLogin(nickname: name), from: nil, date: Date()) }
        #expect(room.users.count == 2)
    }

    @Test func joinersStayInEmoji() {
        #expect(ChatRoom.clean("👩🏽‍💻 ❤️\u{200D}🔥 a\u{200D}b", limit: .max) == "👩🏽‍💻 ❤️\u{200D}🔥 ab")
    }
}
