// ChatServerTests.swift
// AfterTalkChatTests

import AppleTalkCore
import Foundation
import Synchronization
import Testing
import TestSupport
@testable import AfterTalkChat
import Utilities

/// A room on a fake link, with a clock that the test turns.
final class ChatServerFixture: Sendable {
    let link = FakeLink(address: AppleTalkAddress(network: 1, node: 5, socket: 0))
    let sleeps = ManualSleep()
    let server: ChatServer
    private let elapsed = Mutex(Duration.zero)
    private let nextTransaction = Mutex(UInt16(0))

    init(nickname: String? = nil, sharedNote: String? = nil) async throws {
        var configuration = try ChatServerConfiguration(roomName: "Test", nickname: nickname)
        configuration.sharedNote = sharedNote
        let start = ContinuousClock.now
        let box = Box()
        server = ChatServer(
            link: AppleTalkServerLink(io: link, interface: "test"), socketNumber: 205,
            configuration: configuration,
            clock: { Date(timeIntervalSince1970: 0) },
            now: { start + (box.fixture?.elapsed.withLock { $0 } ?? .zero) },
            sleep: sleeps.sleep, timeZone: TimeZone(secondsFromGMT: 3600)!
        )
        box.fixture = self
        try await server.start()
    }

    private final class Box: @unchecked Sendable { weak var fixture: ChatServerFixture? }

    func advance(_ duration: Duration) { elapsed.withLock { $0 += duration } }

    /// Sends a request from a Mac and returns its transaction ID.
    @discardableResult
    func ask(_ data: Data, node: UInt8 = 10, userBytes: UInt32 = GlobalTalkChat.userBytes, exactlyOnce: Bool = false, id: UInt16? = nil, bitmap: UInt8 = 0xFF) -> UInt16 {
        let id = id ?? nextTransaction.withLock { $0 += 1; return $0 }
        link.deliver(AppleTalkDatagram(
            sourceNet: 1, sourceNode: node, sourceSocket: 250, destinationNet: 1, destinationNode: 5, destinationSocket: 205,
            protocolType: DDPConstants.protocolATP,
            payload: ATPPacketBuilder.requestPacket(transactionID: id, userBytes: userBytes, payload: data, exactlyOnce: exactlyOnce, bitmap: bitmap)
        ))
        return id
    }

    /// The data of the whole answer to a transaction, if it has arrived.
    func answer(_ id: UInt16) async -> Data? {
        var assembler = ATPResponseAssembler()
        for sent in await link.sent(type: DDPConstants.protocolATP) {
            guard let packet = ATPHeader(data: sent.payload), packet.isResponse, packet.transactionID == id else { continue }
            _ = assembler.receive(sequence: packet.bitmapOrSeq, userBytes: 0, data: packet.payload, isEOM: packet.isEndOfMessage)
        }
        return assembler.isComplete ? assembler.payload : nil
    }

    /// The result and the data of an answer in AfterTalk Chat's protocol, whose result is in the user bytes.
    func roomAnswer(_ id: UInt16) async throws -> (result: UInt8, data: Data) {
        let data = Data(try await wait(for: id))
        let first = await link.sent(type: DDPConstants.protocolATP).lazy.compactMap { ATPHeader(data: $0.payload) }
            .first { $0.isResponse && $0.transactionID == id && $0.bitmapOrSeq == 0 }
        return (UInt8(try #require(first).userBytes >> 24), data)
    }

    func wait(for id: UInt16) async throws -> Data {
        _ = await eventually { await self.answer(id) != nil }
        return try #require(await answer(id))
    }

    func ask(_ request: ChatRequest, node: UInt8 = 10) async throws -> Data {
        try await wait(for: ask(request.encoded(), node: node))
    }

    func logIn(_ name: String, node: UInt8 = 10) async throws -> ChatLoginReply {
        let login = try ChatReply.readLogin(await ask(.login(ChatLogin(nickname: name)), node: node))
        _ = try await ask(.keepAlive(session: login.session), node: node)
        return login
    }
}

@Suite("Chat server", .timeLimit(.minutes(1)))
struct ChatServerTests {
    @Test func aWaitingClientGetsAMessageAtOnce() async throws {
        let room = try await ChatServerFixture()
        let ada = try await room.logIn("Ada")
        let ben = try await room.logIn("Ben", node: 11)
        #expect(ada.sessionTimeout == 90 && ada.pollTimeout == 7 && ada.user != ben.user)
        let history = try ChatReply.readLines(await room.ask(.lines(session: ada.session, waits: true, after: 0)))
        #expect(history.map(\.text) == ["Ada", "Ben"])
        // 1970 in seconds since 1904, by the clock of a room one hour east of Greenwich.
        #expect(history.first?.time == 2_082_848_400)

        let poll = room.ask(ChatRequest.lines(session: ada.session, waits: true, after: 2).encoded())
        #expect(await eventually { room.sleeps.pending.contains(.seconds(7)) })
        #expect(await room.answer(poll) == nil)
        #expect(try await room.ask(.message(session: ben.session, isAction: false, text: "Hi"), node: 11) == ChatReply.done)
        let news = try ChatReply.readLines(await room.wait(for: poll))
        #expect(news.map(\.text) == ["Hi"])
        #expect(news.first?.user == ben.user)
        await room.server.stop()
    }

    @Test func aRequestForLinesEndsAfterAWhile() async throws {
        let room = try await ChatServerFixture()
        let ada = try await room.logIn("Ada")
        let poll = room.ask(ChatRequest.lines(session: ada.session, waits: true, after: 1).encoded())
        #expect(await room.sleeps.finish(.seconds(7)))
        #expect(try ChatReply.readLines(await room.wait(for: poll)) == [])
        // A client that does not want to wait gets its answer at once.
        #expect(try ChatReply.readLines(await room.ask(.lines(session: ada.session, waits: false, after: 1))) == [])
        await room.server.stop()
    }

    @Test func aMessageSentTwiceAppearsOnce() async throws {
        let room = try await ChatServerFixture()
        let ada = try await room.logIn("Ada")
        let message = ChatRequest.message(session: ada.session, isAction: false, text: "Once").encoded()
        room.ask(message, exactlyOnce: true, id: 900)
        room.ask(message, exactlyOnce: true, id: 900)
        #expect(await eventually { await room.link.sent(type: 3).count { ATPHeader(data: $0.payload)?.transactionID == 900 } == 2 })
        #expect(await room.server.snapshot().lines.map(\.text) == ["", "Once"])
        #expect(await room.server.snapshot().messageCount == 1)
        await room.server.stop()
    }

    /// A Mac that lost one packet of an answer asks for that one only.
    @Test func aRepeatGetsTheMissingPacketOfTheSameAnswer() async throws {
        let room = try await ChatServerFixture()
        let ada = try await room.logIn("Ada")
        for number in 1...20 { _ = try await room.logIn("A rather long nickname \(number)", node: UInt8(20 + number)) }
        let request = ChatRequest.users(session: ada.session, filter: .online).encoded()
        let users = try ChatReply.readUsers(await room.wait(for: room.ask(request, id: 900)))
        #expect(users.count == 21)
        _ = try await room.ask(.logout(session: ada.session))
        @Sendable func packets() async -> [ATPHeader] {
            await room.link.sent(type: DDPConstants.protocolATP).compactMap { ATPHeader(data: $0.payload) }.filter { $0.transactionID == 900 }
        }
        let first = await packets()
        room.ask(request, id: 900, bitmap: 0b1111_1110)
        #expect(await eventually { await packets().count == first.count * 2 - 1 })
        #expect(await packets().suffix(first.count - 1).map(\.payload) == first.dropFirst().map(\.payload))
        await room.server.stop()
    }

    @Test func aRepeatedLoginOpensOneSession() async throws {
        let room = try await ChatServerFixture()
        let login = ChatRequest.login(ChatLogin(nickname: "Ada")).encoded()
        room.ask(login, id: 900)
        room.ask(login, id: 900)
        #expect(await eventually { await room.link.sent(type: 3).count == 2 })
        // Nobody is seen before the client uses the session.
        #expect(await room.server.snapshot().sessionCount == 0)
        #expect(await room.server.snapshot().lines.isEmpty)
        let session = try ChatReply.readLogin(await room.wait(for: 900)).session
        _ = try await room.ask(.keepAlive(session: session))
        #expect(await room.server.snapshot().sessionCount == 1)
        #expect(await room.server.snapshot().lines.map(\.summary) == ["Ada joined"])
        await room.server.stop()
    }

    @Test func strangersAreRefused() async throws {
        let room = try await ChatServerFixture()
        let ada = try await room.logIn("Ada")
        let stolen = ChatRequest.message(session: ada.session, isAction: false, text: "I am Ada")
        #expect(try await room.ask(stolen, node: 66) == ChatReply.error(.session))
        #expect(try await room.ask(.keepAlive(session: ada.session &+ 1)) == ChatReply.error(.session))
        #expect(try await room.ask(.login(ChatLogin(nickname: ""))) == ChatReply.error(.nickname))
        #expect(try await room.ask(.login(ChatLogin(nickname: "New", protocolVersion: 6))).prefix(4) == Data([0, 1, 0, 5]))
        // Not a chat request at all.
        let other = room.ask(ChatRequest.time.encoded(), userBytes: 1)
        _ = try await room.ask(.time)
        #expect(await room.answer(other) == nil)
        await room.server.stop()
    }

    @Test func aSilentClientTimesOut() async throws {
        let room = try await ChatServerFixture()
        let ada = try await room.logIn("Ada")
        room.advance(.seconds(91))
        #expect(await room.sleeps.finish(.seconds(5)))
        #expect(await eventually { await room.server.snapshot().users.first?.presence == .timedOut })
        #expect(try await room.ask(.keepAlive(session: ada.session)) == ChatReply.error(.session))
        await room.server.stop()
    }

    @Test func aClientOfVersionOneNeedNotCountLines() async throws {
        let room = try await ChatServerFixture()
        let reply = try await room.ask(.login(ChatLogin(nickname: "Old", protocolVersion: 1)))
        #expect(reply.count == 10)
        let request = ChatRequest.lines(session: reply.readUInt32(at: 2), waits: false, after: nil).encoded(version: 1)
        #expect(try ChatReply.readLines(await room.wait(for: room.ask(request))).map(\.text) == ["Old"])
        #expect(try ChatReply.readLines(await room.wait(for: room.ask(request))) == [])
        await room.server.stop()
    }

    @Test func theHostWritesInTheRoom() async throws {
        let room = try await ChatServerFixture(nickname: "Host")
        try await room.server.post("/me opens the door")
        #expect(await room.server.snapshot().lines.map(\.summary) == ["Host joined", "* Host opens the door"])
        await #expect(throws: ChatServerError.emptyMessage) { try await room.server.post(" ") }
        let longest = String(repeating: "x", count: GlobalTalkChat.maxTextLength)
        await #expect(throws: ChatServerError.messageTooLong) { try await room.server.post(longest + "x") }
        #expect(await room.server.snapshot().lines.count == 2)
        try await room.server.post(longest + " ")
        #expect(await room.server.snapshot().lines.last?.text == longest)
        // A Mac with GlobalTalk Chat gets the quote in the text, and sees that the end is missing.
        let quoted = try #require(await room.server.snapshot().lines.last)
        try await room.server.post(longest, about: quoted.id)
        let ada = try await room.logIn("Ada")
        let request = ChatRequest.lines(session: ada.session, waits: false, after: quoted.id)
        #expect(try await ChatReply.readLines(room.ask(request)).first?.text.hasSuffix("x…") == true)
        #expect(try await room.ask(.login(ChatLogin(nickname: "HOST"))) == ChatReply.error(.nickname))
        await room.server.stop()
        await #expect(throws: ChatServerError.notRunning) { try await room.server.post("Hello?") }
        let silent = try await ChatServerFixture()
        await #expect(throws: ChatServerError.noNickname) { try await silent.server.post("Hello?") }
        await silent.server.stop()
    }

    @Test func usersAndTheirMacsAreListed() async throws {
        let room = try await ChatServerFixture()
        let ada = try await room.logIn("Ada")
        let ben = try await room.logIn("Ben", node: 11)
        _ = try await room.ask(.logout(session: ben.session), node: 11)
        func names(_ filter: ChatUserFilter) async throws -> [String] {
            try ChatReply.readUsers(await room.ask(.users(session: ada.session, filter: filter))).map(\.nickname)
        }
        #expect(try await names(.online) == ["Ada"])
        #expect(try await names(.active) == ["Ada", "Ben"])
        #expect(try await names(.all) == ["Ada", "Ben"])
        let info = try ChatReply.readUserInfo(await room.ask(.userInfo(session: ada.session, user: ada.user)))
        #expect(info.nickname == "Ada" && info.sessions.map(\.node) == [10])
        #expect(try await room.ask(.userInfo(session: ada.session, user: 99)) == ChatReply.error(.parameters))
        await room.server.stop()
    }

    @Test(arguments: ["", "a:b", "a=b", "=", "two@home", "an ≈ sign", "日本", String(repeating: "x", count: 27)])
    func badRoomNamesAreRefused(name: String) {
        #expect(throws: ChatServerError.invalidRoomName) { try ChatServerConfiguration(roomName: name) }
    }
}

@Suite("Chat client and server", .timeLimit(.minutes(1)))
struct ChatClientTests {
    @Test func directMessagesStayBetweenRoomVisits() async throws {
        let ether = VirtualEthernet()
        let nodes = [ether.node(1), ether.node(2), ether.node(3), ether.node(4)]
        for node in nodes { try await node.start() }
        let server = ChatServer(node: nodes[0], interface: "test", configuration: try ChatServerConfiguration(roomName: "Test"))
        try await server.start()
        try await server.enter(as: "Host", takesDirectMessages: true)
        let address = try #require(await server.snapshot().places.first).address
        var clients: [ChatClient] = []
        var recipients: [UInt32] = []
        for (node, name) in zip(nodes.dropFirst(), ["Ada", "Ben", "Ben"]) {
            let socket = try await node.openSocket(nil)
            let client = ChatClient(io: socket, socket: socket.number, room: address)
            let joined = try await client.joinRoomIfSupported(as: name)
            #expect(joined)
            let news = try await client.pollRoom(idle: false)
            recipients.append(try #require(news.people.first { $0.isMe }).id)
            clients.append(client)
        }
        let people = try #require(await server.hostNews(after: 0)).people
        let (ada, ben) = (recipients[0], recipients[1])
        #expect(ben != recipients[2])
        #expect(people.count { $0.name == "Ben" && $0.takesDirectMessages } == 2)
        let host = try #require(people.first { $0.isMe }).id
        try await clients[0].postRoom("Private", styles: .plain, to: ben, about: 0, reaction: false)
        try await clients[1].postRoom("For Host", styles: .plain, to: host, about: 0, reaction: false)
        try await server.sendDirect("For Ada", styles: .plain, to: ada, about: 0, reaction: false)
        try await server.post("Public")
        await clients[0].typeInRoom(true, to: ben)
        let first = try await clients[0].pollRoom(idle: false)
        #expect(first.letters[host]?.last?.text == "For Ada")
        #expect(first.letters[ben]?.last?.text == "Private")
        let second = try await clients[1].pollRoom(idle: false)
        #expect(second.letters[ada]?.last?.text == "Private")
        #expect(second.typing[ada] == true)
        let third = try await clients[2].pollRoom(idle: false)
        #expect(third.letters.isEmpty)
        #expect(third.typing[ada] == nil)
        #expect(third.lines.filter { $0.event == .message }.map(\.text) == ["Public"])
        #expect(await server.hostNews(after: 0)?.letters[ben]?.last?.text == "For Host")
        #expect(await server.snapshot().lines.filter { $0.event == .message }.map(\.text) == ["Public"])
        for client in clients { await client.leave() }
        await server.stop()
        for node in nodes { node.close() }
    }

    /// Three clients of the real client code, each on a node of its own.
    @Test func threePeopleTalk() async throws {
        let ether = VirtualEthernet()
        func node(_ number: UInt8) async throws -> AppleTalkNode {
            let node = ether.node(number)
            try await node.start()
            return node
        }
        let server = ChatServer(
            node: try await node(1), interface: "test", configuration: try ChatServerConfiguration(roomName: "Test")
        )
        try await server.start()
        let address = try #require(await server.snapshot().places.first).address
        var visits: [(client: ChatClient, lines: AsyncThrowingStream<ChatLine, any Error>, node: AppleTalkNode)] = []
        for (number, name) in [(UInt8(2), "Ada"), (3, "Ben"), (4, "Cem")] {
            let node = try await node(number)
            let socket = try await node.openSocket(nil)
            let client = ChatClient(io: socket, socket: socket.number, room: address)
            visits.append((client, try await client.join(as: name), node))
        }
        for visit in visits { try await visit.client.send("Hello") }
        for visit in visits {
            var greetings: [String] = []
            for try await line in visit.lines where line.event == .message {
                greetings.append(line.nickname)
                if greetings.count == 3 { break }
            }
            #expect(greetings == ["Ada", "Ben", "Cem"])
            #expect(await visit.client.users.count == 3)
        }
        for visit in visits { await visit.client.leave() }
        #expect(await server.snapshot().sessionCount == 0)
        await server.stop()
        for visit in visits { visit.node.close() }
    }

    private func visit(
        _ ether: VirtualEthernet, node number: UInt8, as name: String, room: AppleTalkAddress
    ) async throws -> (client: ChatClient, lines: AsyncThrowingStream<ChatLine, any Error>, node: AppleTalkNode) {
        let node = ether.node(number)
        try await node.start()
        let socket = try await node.openSocket(nil)
        let client = ChatClient(io: socket, socket: socket.number, room: room)
        return (client, try await client.join(as: name), node)
    }

    /// The interfaces of this computer, each plugged into an Ethernet of the test.
    private final class Interfaces: Sendable {
        let ethers: Mutex<[String: VirtualEthernet]>
        init(_ ethers: [String: VirtualEthernet]) { self.ethers = Mutex(ethers) }

        func networks() -> AppleTalkNetworks {
            AppleTalkNetworks(find: { self.ethers.withLock { $0.keys.sorted() } }, make: { interface in
                guard let ether = self.ethers.withLock({ $0[interface] }) else { throw CancellationError() }
                let mac = [0x02, 0, 0, 0, 0] + [interface.utf8.first!]
                return AppleTalkNetwork(
                    interface: interface, io: LocalAppleTalkService(device: ether.attach(mac: mac), mac: mac)
                )
            })
        }
    }

    /// The networks are not connected.
    @Test func oneRoomOnTwoNetworks() async throws {
        let ethers = [VirtualEthernet(), VirtualEthernet()]
        let interfaces = Interfaces(["a": ethers[0], "b": ethers[1]])
        let server = ChatServer(on: interfaces.networks(), configuration: try ChatServerConfiguration(roomName: "Test"))
        try await server.start()
        let places = await server.snapshot().places
        #expect(places.map(\.interface) == ["a", "b"])
        let ada = try await visit(ethers[0], node: 2, as: "Ada", room: places[0].address)
        let ben = try await visit(ethers[1], node: 2, as: "Ben", room: places[1].address)
        let tooLong = String(repeating: "x", count: GlobalTalkChat.maxTextLength + 1)
        await #expect(throws: ChatServerError.messageTooLong) { try await ada.client.send(tooLong) }
        try await ada.client.send("Hello")
        for try await line in ben.lines where line.event == .message {
            #expect(line.nickname == "Ada" && line.text == "Hello")
            break
        }
        #expect(await server.snapshot().sessionCount == 2)

        interfaces.ethers.withLock { $0["b"] = nil }
        #expect(await eventually(within: .seconds(20)) {
            await server.snapshot().sessions.map(\.login.nickname) == ["Ada"]
        })
        #expect(await server.snapshot().networks.map(\.interface) == ["a"])
        await ada.client.leave()
        await server.stop()
        #expect(await !server.snapshot().isRunning)
        for node in [ada.node, ben.node] { node.close() }
    }

    @Test func aRoomWaitsForANetwork() async throws {
        let interfaces = Interfaces([:])
        let server = ChatServer(
            on: interfaces.networks(), configuration: try ChatServerConfiguration(roomName: "Test", nickname: "Ada")
        )
        try await server.start()
        #expect(await server.snapshot().isRunning)
        #expect(await server.snapshot().places.isEmpty)
        try await server.post("Anyone?")
        interfaces.ethers.withLock { $0["a"] = VirtualEthernet() }
        #expect(await eventually(within: .seconds(20)) { await server.snapshot().places.map(\.interface) == ["a"] })
        #expect(await server.snapshot().messageCount == 1)
        await server.stop()
    }

    @Test func theHostComesAndGoes() async throws {
        var configuration = try ChatServerConfiguration(roomName: "Test")
        configuration.computerName = "Alan"
        let server = ChatServer(
            link: AppleTalkServerLink(io: FakeLink(address: AppleTalkAddress(network: 1, node: 5, socket: 0)), interface: "test"),
            socketNumber: nil,
            configuration: configuration
        )
        await #expect(throws: ChatServerError.notRunning) { try await server.enter(as: "Ada") }
        try await server.start()
        await #expect(throws: ChatServerError.noNickname) { try await server.post("Hello") }
        try await server.enter(as: "Ada")
        try await server.enter(as: "ADA") // The same person
        try await server.post("Hello")
        #expect(await server.snapshot().nickname == "ADA")
        try await server.enter(as: "Grace")
        #expect(await server.snapshot().sessions.map(\.login.nickname) == ["Grace"])
        await server.leave()
        await #expect(throws: ChatServerError.noNickname) { try await server.post("Hello") }
        await #expect(throws: ChatServerError.emptyMessage) { try await server.visit(saying: " ") }
        try await server.visit(saying: "Hi")
        let snapshot = await server.snapshot()
        #expect(snapshot.nickname == nil && snapshot.isRunning)
        #expect(snapshot.lines.map(\.summary) == ["Ada joined", "ADA: Hello", "Grace joined", "ADA left", "Grace left", "Alan joined", "Alan: Hi", "Alan left"])
        let hi = try #require(snapshot.lines.last { $0.text == "Hi" })
        for expected in [[["Alan"]], []] {
            try await server.visit(reacting: "👍", to: hi.id)
            #expect(ChatReaction.all(in: await server.snapshot().lines)[hi.id]?.map(\.nicknames) == expected)
        }
        await server.stop()
    }

    @Test("The name of a computer becomes a nickname that classic Macs can show", arguments: [
        ("Studio", "Studio"), ("Eric’s MacBook Pro", "Eric’s MacBook Pro"), ("Bu\u{308}ro 🏢", "Büro"), ("A/C Mac", "A-C Mac"),
        ("A computer with a very long name", "A computer with a very long na"), ("日本", "AfterTalk"), ("lobby", "AfterTalk"), ("", "AfterTalk"),
    ])
    func nicknameOfComputer(_ name: String, _ nickname: String) throws {
        #expect(ChatServerConfiguration.nickname(forComputer: name) == nickname)
        #expect(try ChatServerConfiguration.checked(nickname: nickname) == nickname)
        #expect(LobbyPerson(name: nickname).isUser(of: LobbyText.clean(name) ?? ""))
    }

    @Test func aVisitGoesOnAfterTheRoomStartsAgain() async throws {
        let ether = VirtualEthernet()
        let nodes = (host: ether.node(1), guest: ether.node(2))
        try await nodes.host.start()
        try await nodes.guest.start()
        var configuration = try ChatServerConfiguration(roomName: "Test", nickname: "Host", socket: 205)
        configuration.pollTimeout = .seconds(1)
        let server = ChatServer(node: nodes.host, interface: "test", configuration: configuration)
        try await server.start()
        let room = try #require(await server.snapshot().places.first).address
        let socket = try await nodes.guest.openSocket(nil)
        let client = ChatClient(io: socket, socket: socket.number, room: room)
        var lines = try await client.join(as: "Ada").makeAsyncIterator()
        while let line = try await lines.next(), line.nickname != "Ada" {}
        try await Task.sleep(for: .milliseconds(200)) // It asks for the next line now
        await server.stop()
        try await server.start()
        #expect(await eventually(within: .seconds(20)) { await server.snapshot().sessionCount == 1 })
        try await server.post("Welcome back")
        while let line = try await lines.next(), line.text != "Welcome back" {}
        await client.leave()
        await server.stop()
        nodes.host.close()
        nodes.guest.close()
    }

    @Test func aNewLoginDoesNotRepeatTheHistory() async throws {
        let ether = VirtualEthernet()
        let nodes = (host: ether.node(1), guest: ether.node(2))
        try await nodes.host.start()
        try await nodes.guest.start()
        var configuration = try ChatServerConfiguration(roomName: "Test", nickname: "Host", socket: 205)
        configuration.pollTimeout = .seconds(1)
        let sleeps = ManualSleep()
        let later = Mutex(Duration.zero)
        let server = ChatServer(
            link: .shared(nodes.host), socketNumber: 205, interface: "test", configuration: configuration,
            now: { .now + later.withLock { $0 } }, sleep: sleeps.sleep
        )
        try await server.start()
        let room = try #require(await server.snapshot().places.first).address
        let socket = try await nodes.guest.openSocket(nil)
        let client = ChatClient(io: socket, socket: socket.number, room: room)
        var lines = try await client.join(as: "Ada").makeAsyncIterator()
        try await server.post("Once")
        // Once Ada only waits for lines, the time of silence passes and the room's next sweep ends the visit. A sweep
        // that comes while she asks for something spares her, so it is repeated.
        #expect(await eventually { sleeps.pending.contains(.seconds(1)) })
        let linesAboutAda: @Sendable () async -> Int = { await server.snapshot().lines.count { $0.nickname == "Ada" } }
        repeat {
            later.withLock { $0 += configuration.limits.sessionTimeout }
            try #require(await sleeps.finish(.seconds(5)))
            try #require(await eventually { sleeps.pending.contains(.seconds(5)) })
        } while await linesAboutAda() < 2
        // The client notices it after three seconds and comes in again.
        #expect(await eventually(within: .seconds(30)) { await linesAboutAda() >= 3 })
        try await server.post("End")
        var texts: [String] = []
        while let line = try await lines.next(), line.text != "End" { texts.append(line.text) }
        #expect(texts.count { $0 == "Once" } == 1)
        await client.leave()
        await server.stop()
        nodes.host.close()
        nodes.guest.close()
    }

    @Test(arguments: ["", "日本", String(repeating: "x", count: 31)])
    func aNicknameIsNotChanged(nickname: String) async throws {
        let client = ChatClient(io: FakeLink(address: nil), socket: 200, room: AppleTalkAddress(network: 1, node: 5, socket: 205))
        await #expect(throws: ChatServerError.invalidNickname) { try await client.join(as: nickname) }
    }
}
