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

        init(_ name: String, user: String) throws {
            lobby = LobbyService(keys: try NodeIdentity().lobbyKeys, nodeName: name)
            room = LobbyRoom(lobby, on: AppleTalkNetworks(find: { [] }, make: { _ in throw CancellationError() }))
            chat.nickname = user
            chat.lobbyAccess = { [unowned self] in closed.map(ChatRoomService.LobbyAccess.closed) ?? .open(room) }
        }

        func start() async {
            await lobby.start()
            await room.start()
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
        try await poll("It tells what happens now") { window.note.hasPrefix("You asked Den to link.") }
        #expect(asked == ["Ada 1"])
        chat.requestLink = { _, _ in throw LobbyService.Problem.hasLeft }
        chat.askToLink(try #require(window.linkTarget), from: window)
        try await poll("It tells what went wrong") { window.note.hasPrefix("Den was not asked:") }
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
        #expect(rows[4].detail == "Joan uses a Quadra 650 behind Basement.")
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
