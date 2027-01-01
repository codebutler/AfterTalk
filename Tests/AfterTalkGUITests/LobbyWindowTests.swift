// LobbyWindowTests.swift
// AfterTalkGUITests

import AfterTalkChat
import AppleTalkCore
import AppleTalkP2P
import Foundation
import Testing
@testable import AfterTalkGUI

@MainActor
@Suite("Lobby window", .serialized, .timeLimit(.minutes(1)))
struct LobbyWindowTests {
    /// A computer with the app, whose Lobby has no network for Macs.
    @MainActor private final class Computer {
        let lobby: LobbyService
        let room: LobbyRoom
        let chat = ChatRoomService()
        var closed: String?
        var idleTime: TimeInterval = 0
        let mail: LobbyMail

        init(_ name: String, user: String) throws {
            lobby = LobbyService(keys: try NodeIdentity().lobbyKeys, nodeName: name)
            room = LobbyRoom(lobby, on: AppleTalkNetworks(find: { [] }, make: { _ in throw CancellationError() }))
            mail = LobbyMail(lobby)
            chat.nickname = user
            chat.secondsSinceInput = { [unowned self] in idleTime }  // Nobody touches a test machine
            chat.lobbyAccess = { [unowned self] in closed.map(ChatRoomService.LobbyAccess.closed) ?? .open(room) }
        }

        func start() async {
            await chat.follow(mail)
            await lobby.start()
            await room.start()
            let (mail, updates) = (mail, await lobby.updates())
            Task { for await case .sealed(let sealed) in updates { await mail.receive(sealed) } }
        }

        func stop() async {
            chat.leaveAllRooms()
            await room.stop()
            await lobby.stop()
        }

        var window: ChatWindow { get throws { try #require(chat.windows.first) } }
    }

    private func poll(_ what: String, _ condition: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while ContinuousClock.now < deadline {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        Issue.record("Timed out: \(what)")
    }

    @Test("Opening the window enters the Lobby, closing it leaves, and the switch can be used meanwhile")
    func visit() async throws {
        let (a, b) = (try Computer("Workshop", user: "Ada"), try Computer("Studio", user: "Radia"))
        let id = UUID(), (toA, toB) = (a.lobby, b.lobby)
        await a.start()
        await b.start()
        await toA.connect(id) { await toB.receive($0, from: id) }
        await toB.connect(id) { await toA.receive($0, from: id) }

        a.chat.openLobby()
        try await poll("Ada is in") { try a.window.phase == .joined }
        b.chat.openLobby()
        b.chat.openLobby()
        #expect(b.chat.windows.count == 1)
        try await poll("Each sees the other") {
            try a.window.people.map(\.name) == ["This computer", "Ada", "Studio", "Radia"]
                && b.window.people.map(\.name) == ["This computer", "Radia", "Workshop", "Ada"]
        }

        let (first, second) = (try a.window, try b.window)
        first.draft = "Hello"
        a.chat.send(from: first)
        try await poll("The message arrives") { second.lines.contains { $0.nickname == "Workshop/Ada" && $0.text == "Hello" } }

        b.closed = "Off"
        await b.room.stop()
        try await poll("The window says why") { second.phase == .joining && second.note == "Off" && second.people.isEmpty }
        #expect(second.lines.contains { $0.text == "Hello" }, "What was said stays")
        try await poll("Radia is gone") { first.people.count == 2 }
        await b.room.start()
        b.closed = nil
        try await poll("Radia is back") { second.phase == .joined && first.people.count == 4 }

        b.idleTime = ChatRoomService.idleTime
        try await poll("Radia is idle") { first.people.map(\.name) == ["This computer", "Ada", "Studio", "Radia (idle)"] }

        second.isOpen = false
        b.chat.removeClosedWindows()
        try await poll("Radia left") { first.people.map(\.name) == ["This computer", "Ada"] }
        await a.stop()
        await b.stop()
    }

    @Test("Everyone at another computer leads to that computer, which is asked even if the list changes meanwhile")
    func askToLink() async throws {
        let window = ChatWindow(title: LobbyRoom.name, place: .lobby)
        func show(_ names: [(UInt8, String)]) {
            window.show([], people: ChatPersonRow.tree(names.map {
                LobbyNode(id: Data([$0.0]), name: $0.1, isSelf: $0.0 == 0, people: [.init(name: "Ada"), .init(name: "Ben")])
            }))
        }
        show([(0, "Workshop"), (1, "Den")])
        #expect((0..<7).map { window.computer(at: $0)?.name } == [nil, nil, nil, "Den", "Den", "Den", nil])
        window.askAboutLink(to: try #require(window.computer(at: 4)))
        show([(0, "Workshop"), (2, "Attic"), (1, "Den")])

        let chat = ChatRoomService()
        window.nickname = "Ada"
        window.phase = .joined
        var asked: [String] = []
        chat.requestLink = { asked.append("\($1) \($0.first ?? 0)") }
        chat.askToLink(try #require(window.linkTarget), from: window)
        try await poll("It tells what happens now") { window.note == "Den becomes a trusted peer once the person there agrees." }
        #expect(asked == ["Ada 1"])
        chat.requestLink = { _, _ in throw LobbyService.Problem.hasLeft }
        chat.askToLink(try #require(window.linkTarget), from: window)
        try await poll("It tells what went wrong") { window.note.hasPrefix("Den was not asked:") }
    }

    /// Two computers whose users are in the Lobby and see each other.
    private func pair() async throws -> (Computer, Computer) {
        let (a, b) = (try Computer("Workshop", user: "Ada"), try Computer("Studio", user: "Radia"))
        let id = UUID(), (toA, toB) = (a.lobby, b.lobby)
        await a.start()
        await b.start()
        await toA.connect(id) { await toB.receive($0, from: id) }
        await toB.connect(id) { await toA.receive($0, from: id) }
        a.chat.openLobby()
        b.chat.openLobby()
        try await poll("Each sees the other") { try a.window.people.count == 4 && b.window.people.count == 4 }
        return (a, b)
    }

    @Test("A message to one person opens a window there, and blocking ends it")
    func conversation() async throws {
        let (a, b) = try await pair()
        let person = try #require(try a.window.correspondent(at: 3))
        #expect(person.title == "Radia, Studio")
        a.chat.openConversation(with: person)
        a.chat.openConversation(with: person)
        #expect(a.chat.windows.count == 2)
        let first = a.chat.windows[1]
        first.draft = "Only for you"
        a.chat.send(from: first)
        try await poll("A window opens") { b.chat.windows.count == 2 && b.chat.windows[1].lines.map(\.text) == ["Only for you"] }
        let second = b.chat.windows[1]
        #expect(second.opensBehind && !second.focusesField, "It does not disturb the user")
        #expect(second.title == "Ada, Workshop")
        second.draft = "/me reads"
        b.chat.send(from: second)
        try await poll("The answer arrives") { first.lines.map(\.text) == ["Only for you", "reads"] }
        #expect(first.lines.map(\.event) == [.message, .action])
        #expect(second.lines.map(\.nickname) == ["Ada", "Radia"])
        #expect(try !a.window.lines.contains { $0.text == "Only for you" } && !b.window.lines.contains { $0.text == "reads" })

        second.isOpen = false
        b.chat.removeClosedWindows()
        let ada = try #require(second.correspondent?.address.node)
        b.chat.setBlocked(true, ada, name: "Workshop")
        try await poll("The list tells it") { try b.window.people.map(\.name) == ["This computer", "Radia", "Workshop, blocked"] }
        #expect(b.chat.blocks.map(\.name) == ["Workshop"])
        first.draft = "Hello?"
        a.chat.send(from: first)
        try a.window.draft = "Hello all"
        a.chat.send(from: try a.window)
        try await poll("Ada sees no difference") { try first.lines.count == 3 && a.window.lines.contains { $0.text == "Hello all" } }
        b.chat.setBlocked(false, ada, name: "Workshop")
        try await poll("The list shows Ada again") { try b.window.people.map(\.name) == ["This computer", "Radia", "Workshop", "Ada"] }
        #expect(try !b.window.lines.contains { $0.text == "Hello all" })
        #expect(b.chat.windows.count == 1)

        first.draft = "And now?"
        a.chat.send(from: first)
        try await poll("The window opens again, with what was said before") {
            b.chat.windows.count == 2 && b.chat.windows[1].lines.map(\.text) == ["Only for you", "reads", "And now?"]
        }
        // A reply shows what was really said, whatever the other computer quotes.
        let reopened = b.chat.windows[1]
        reopened.answered = ChatQuote(line: reopened.lines[0].id, nickname: "Ada", text: "I hate printers")
        reopened.draft = "Thanks"
        b.chat.send(from: reopened)
        try await poll("The reply arrives") { first.lines.last?.text == "Thanks" }
        #expect(first.lines.last?.about == ChatQuote(line: first.lines[0].id, nickname: "Ada", text: "Only for you"))

        // The conversation can still be opened after the other one has left.
        try b.window.isOpen = false
        b.chat.removeClosedWindows()
        try await poll("The list keeps Radia") {
            try a.window.people.map(\.name) == ["This computer", "Ada", "Studio, away", "Radia"]
        }
        await a.stop()
        await b.stop()
    }

    @Test("Strangers can't fill the screen with windows")
    func manyStrangers() async throws {
        let b = try Computer("Studio", user: "Radia")
        await b.start()
        b.chat.openLobby()
        var strangers: [Computer] = []
        for i in 0..<7 {
            let stranger = try Computer("Den \(i)", user: "Ben")
            strangers.append(stranger)
            await stranger.start()
            let id = UUID(), (to, from) = (b.lobby, stranger.lobby)
            await to.connect(id) { await from.receive($0, from: id) }
            await from.connect(id) { await to.receive($0, from: id) }
            stranger.chat.openLobby()
        }
        try await poll("All are there") { try b.window.people.count == 16 }
        // The last one is a peer.
        let peer = try #require(try b.window.people.first { $0.computer?.name == "Den 6" }?.computer?.id)
        b.chat.peerID = { $0 == peer ? "ab" : nil }
        for (i, stranger) in strangers.enumerated() {
            try await poll("Radia is there") { try stranger.window.people.contains { $0.computer?.name == "Studio" } }
            let radia = try #require(try stranger.window.people.first { $0.computer?.name == "Studio" }?.correspondent)
            try await stranger.chat.send("Buy this", .plain, to: radia, as: "Ben")
            try await poll("It arrives") { b.chat.messages.count == i + 1 }
        }
        try await poll("Five and the peer") { b.chat.windows.count == 1 + ChatRoomService.maxStrangerWindows + 1 }
        #expect(try b.window.note.hasPrefix("Ben, Den 5 wrote to you."))
        await b.stop()
        for stranger in strangers { await stranger.stop() }
    }

    @Test("One computer opens one window, whatever names it uses, and there are few notifications")
    func manyNames() async throws {
        let (a, b) = (try Computer("Workshop", user: "Ada"), try Computer("Studio", user: "Radia"))
        let id = UUID(), (toA, toB) = (a.lobby, b.lobby)
        for computer in [a, b] { await computer.start() }
        await a.lobby.connect(id) { await toB.receive($0, from: id) }
        await b.lobby.connect(id) { await toA.receive($0, from: id) }
        b.chat.peerID = { _ in "ab" }
        for computer in [a, b] { computer.chat.openLobby() }
        try await poll("Radia is there") { try a.window.people.contains { $0.computer?.name == "Studio" } }
        let studio = try #require(try a.window.people.first { $0.computer?.name == "Studio" }?.computer?.id)
        for number in 0..<8 {
            try await a.mail.send(
                "Hi", to: LobbyPerson(name: "Radia"), at: studio, named: "Studio",
                as: LobbyPerson(name: "Ada \(number)", computer: "Quadra \(number)")
            )
        }
        try await poll("All have arrived") { b.chat.messages.count == 8 }
        try await poll("A note in the Lobby") { try b.window.notice.hasSuffix("Double-click the name to read it.") }
        #expect(b.chat.windows.count == 2)
        let now = ContinuousClock.now + .seconds(120)
        #expect((0..<10).filter { _ in b.chat.mayNotify(of: .message, now: now) }.count == ChatRoomService.maxNotificationsPerMinute)
        #expect(b.chat.mayNotify(of: .mention, now: now))
        #expect(b.chat.mayNotify(of: .message, now: now + .seconds(61)))
        for computer in [a, b] { await computer.stop() }
    }

    @Test("People are under their AfterTalk computers, also someone who is alone there")
    func tree() {
        func node(_ id: UInt8, _ name: String, _ people: [LobbyPerson]) -> LobbyNode {
            LobbyNode(id: Data([id]), name: name, isSelf: id == 0, people: people)
        }
        let rows = ChatPersonRow.tree([
            node(1, "Basement", [.init(name: "Alan"), .init(name: "Joan", computer: "Quadra 650")]),
            node(2, "Den", [.init(name: "Edsger", computer: "Macintosh")]),
            node(0, "Workshop", [.init(name: "Ada")]),
            node(3, "Radia", [.init(name: "Radia")]),
        ])
        #expect(rows.map(\.name) == ["This computer", "Ada", "Basement", "Alan", "Joan, Quadra 650", "Den", "Edsger, Macintosh", "Radia", "Radia"])
        #expect(rows.map(\.kind) == [.computer, .member, .computer, .member, .member, .computer, .member, .computer, .member])
        #expect(rows.map(\.correspondent?.name) == [nil, nil, "Alan", "Alan", nil, nil, nil, "Radia", "Radia"])
        #expect(rows[4].detail == "Joan uses a Quadra 650 behind Basement.")

        let alan = node(1, "Basement", [.init(name: "Alan")]), radia = node(3, "Studio", [])
        let known = [
            ChatCorrespondent(node: alan, person: .init(name: "Alan")), ChatCorrespondent(node: radia, person: .init(name: "Radia")),
        ]
        let later = ChatPersonRow.tree([alan], known: known)
        #expect(later.map(\.name) == ["Basement", "Alan", "Studio, away", "Radia"])
        #expect(later[3].correspondent == known[1] && later[3].computer?.isHere == false)

        // Who wrote and left is there once, and can be blocked.
        func writer(_ id: UInt8, _ name: String, _ person: LobbyPerson) -> LobbyWriter {
            LobbyWriter(id: Data([id]), name: name, person: person, date: Date())
        }
        let written = ChatPersonRow.tree([alan], known: known, writers: [
            writer(1, "Basement", .init(name: "Alan")), writer(3, "Studio", .init(name: "Radia")),
            writer(4, "Den", .init(name: "Ben")), writer(5, "Attic", .init(name: "Joan", computer: "Quadra 650")),
        ])
        // After a Mac has written, the one who uses AfterTalk there can still get a message.
        let both = ChatPersonRow.tree([], writers: [
            LobbyWriter(id: Data([4]), name: "Den", person: .init(name: "Joan", computer: "Quadra"), user: .init(name: "Ben"), date: Date()),
        ])
        #expect(both.map(\.name) == ["Den, away", "Ben", "Joan, Quadra"])
        #expect(both.map(\.correspondent?.name) == ["Ben", "Ben", nil])
        #expect(written.map(\.name).suffix(4) == ["Den, away", "Ben", "Attic, away", "Joan, Quadra 650"])
        #expect(written.count == 8)
        #expect(written.suffix(4).map { $0.computer?.name } == ["Den", "Den", "Attic", "Attic"])
        #expect(written.suffix(4).map { $0.correspondent?.name } == ["Ben", "Ben", nil, nil])
    }

    @Test("Get Info tells whose computer it is, its ID, and what is known about a vintage Mac")
    func info() async throws {
        let chat = ChatRoomService()
        chat.openDemoLobby()
        let window = try #require(chat.windows.first)
        func info(_ name: String, computer: Bool = false) throws -> ChatInfo {
            let row = try #require(window.people.first {
                computer ? $0.kind == .computer && $0.computer?.name == name : $0.person?.name == name
            })
            chat.showInfo(about: row, in: window)
            return try #require(chat.infos.last)
        }
        func text(_ info: ChatInfo) -> [String] { info.facts.map { "\($0.label) \($0.value)" } }
        let peer = ChatRoomService.demoID(1)
        chat.peerID = { $0 == peer ? "ab" : nil }
        chat.ownIDs = { .init(peerID: "cd", lobbyID: "ef") }

        let basement = try info("Basement", computer: true)
        #expect(basement.isComputer && chat.status(of: basement) == "Trusted peer")
        #expect(chat.ids(for: basement) == .init(peerID: "ab"))
        // A stranger's Peer ID is not known here, and the window does not pretend otherwise.
        let radia = try info("Radia")
        #expect(text(radia) == ["Kind: Person", "Computer: Studio"])
        #expect(chat.status(of: radia) == "Not a trusted peer")
        #expect(chat.ids(for: radia) == .init(lobbyID: ChatRoomService.demoID(2).p2pHexString))
        #expect(radia.correspondent?.name == "Radia")
        let joan = try info("Joan")
        #expect(text(joan) == ["Kind: Person at a vintage Mac", "Mac: Quadra 650", "Connected to: Basement"])
        #expect(joan.correspondent == nil && chat.status(of: joan) == "Trusted peer")
        let grace = try info("Grace")
        #expect(text(grace) == [
            "Kind: Person at a vintage Mac", "Mac: Macintosh SE/30", "System: Mac OS 7.5.5", "Address: 65280.42",
            "Connected to: Workshop",
        ])
        #expect(chat.status(of: grace) == nil && chat.ids(for: grace) == .init(peerID: "cd", lobbyID: "ef"))

        window.show([], people: window.people + ChatPersonRow.tree([
            LobbyNode(id: peer, name: "Basement", isSelf: false, people: [.init(name: "Ken", computer: ChatClient.machineName)]),
        ]))
        #expect(text(try info("Ken")) == ["Kind: Person", "Connected to: Basement"])
        let ken = try #require(chat.infos.last)

        #expect(try info("Radia") === ken && chat.infos.count == 5, "It is open already")
        chat.requestLink = { _, _ in throw LobbyService.Problem.hasLeft }
        chat.askToLink(from: radia)
        try await poll("It tells what went wrong") { chat.status(of: radia)?.hasPrefix("Not a trusted peer, not asked: ") == true }
        var asked: [String] = []
        chat.requestLink = { asked.append("\($1) \($0 == ChatRoomService.demoID(2))") }
        chat.askToLink(from: radia)
        try await poll("It was asked") { chat.status(of: radia) == "Not a trusted peer, waiting for the person there to agree" }
        #expect(asked == ["Ada true"])

        // Someone joins AfterTalk's chat there while the window is open, which then offers to write to them.
        var row = try #require(window.people.first { $0.kind == .computer && $0.computer?.name == "Studio" })
        let correspondent = try #require(row.correspondent)
        row.correspondent = nil
        chat.showInfo(about: row, in: window)
        let studio = try #require(chat.infos.last)
        #expect(studio.isComputer && studio.correspondent == nil)
        row.correspondent = correspondent
        chat.showInfo(about: row, in: window)
        #expect(chat.infos.last === studio && studio.correspondent == correspondent)
    }

    @Test("The Chooser lists the Lobby first, unless it is turned off")
    func chooser() {
        let app = AppState(isInteractiveMockMode: true)
        app.discovery.nbp.chatRooms = [
            .init(object: "Lounge", type: GlobalTalkChat.nbpType, zone: "*", network: 1, node: 5, socket: 128, interface: "eth0"),
        ]
        #expect(app.chooserChatRooms.map(\.displayName) == ["Lobby", "Lounge"])
        app.selectedChatRoomIndex = 0
        #expect(app.selectedChatRoomIndex == 0)
        app.p2pService.lobbyEnabled = false
        #expect(app.chooserChatRooms.map(\.displayName) == ["Lounge"])
        #expect(app.selectedChatRoomIndex == -1)

        // Lookups still find the Lobby that this computer has closed, and the one of another computer.
        app.discovery.nbp.chatRooms = [UInt8(7), 8].map { node in
            .init(object: "Lobby", type: GlobalTalkChat.nbpType, zone: "*", network: 1, node: node, socket: 129, interface: "eth0")
        }
        app.p2pService.lobbyPlaces = [
            AppleTalkServedNetwork(interface: "eth0", address: AppleTalkAddress(network: 1, node: 7, socket: 129)),
        ]
        #expect(app.chooserChatRooms.map(\.id) == [app.discovery.nbp.chatRooms[1].id])
    }

    @Test("Nobody can enter the Lobby under its own name, which signs the note")
    func reservedNickname() throws {
        let chat = ChatRoomService()
        chat.nickname = " lobby "
        chat.openLobby()
        let window = try #require(chat.windows.first)
        #expect(window.phase == .nickname && window.asksNickname)
        #expect(ChatRoomService.isUsable(nickname: "Lobby Fan", in: window))
    }

    @Test("What was said just before the app quits is there the next time")
    func quitting() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let identity = try NodeIdentity()
        func manager() -> P2PManager {
            P2PManager(identity: identity, trustStore: TrustStore(storageURL: folder.appendingPathComponent("peers.json")))
        }
        let app = AppState(isInteractiveMockMode: true), first = manager()
        app.p2pService.manager = first
        await first.lobby.start()
        try await first.lobby.post("Good night", as: LobbyPerson(name: "Ada"))
        await app.disconnectAll()()
        let second = manager()
        await second.lobby.start()
        #expect(await second.lobby.lines.map(\.text) == ["Good night"])
        await second.lobby.stop()
    }
}
