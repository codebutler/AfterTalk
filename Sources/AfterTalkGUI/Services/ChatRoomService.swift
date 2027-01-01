// ChatRoomService.swift
// AfterTalkGUI
//
// The chat room that this computer opens for Macs with GlobalTalk Chat, and the visits to rooms: its
// own and the ones of others.

import AfterTalkChat
import AppleTalkCore
import Foundation
import SwiftImGui

/// Hosts a chat room, and keeps the open chat windows.
///
/// The room is open whether or not someone at this computer is in it: opening its window enters it, and
/// closing the window leaves it.
@MainActor
final class ChatRoomService {
    static let settings = StoredSettings<ChatRoomService>(
        key: "AfterTalkGUI.ChatRoomConfig.v1",
        fields: [
            .value("roomName", \.roomName),
            .value("nickname", \.nickname),
            .value("autoStart", \.autoStart),
        ]
    )

    private let runner = ServiceRunner()
    /// The running room. `nil` while it is closed.
    private(set) var server: ChatServer?

    @State var roomName: String = ChatServerConfiguration.defaultRoomName()
    /// The name of the person at this computer, in every room.
    @State var nickname: String = ""
    @State var autoStart: Bool = false

    @State var isRunning: Bool = false
    @State var isStarting: Bool = false
    @State var errorMessage: String = ""
    @State var snapshot: ChatServerSnapshot?

    @State var windows: [ChatWindow] = []
    /// The open Get Info windows.
    @State var infos: [ChatInfo] = []

    /// The Lobby of this computer, or why nobody can be in it now.
    enum LobbyAccess {
        case open(LobbyRoom)
        case closed(String)
    }

    /// Asked again and again while the Lobby's window is open.
    var lobbyAccess: () -> LobbyAccess = { .closed("This computer has no Lobby.") }
    /// Asks a computer in the Lobby, by its Lobby ID, to become a trusted peer. The name is of who asks.
    var requestLink: (Data, String) async throws -> Void = { _, _ in throw LobbyService.Problem.isOff }

    /// The Peer ID of a computer in the Lobby, if it is a trusted peer.
    var peerID: (Data) -> String? = { _ in nil }
    func isPeer(_ computer: Data) -> Bool { peerID(computer) != nil }
    /// The IDs of this computer.
    var ownIDs: () -> ComputerIDs = { ComputerIDs() }

    /// Tells a linked peer that the user is writing to it, or not any more.
    var sendTyping: (Bool, Data) async -> Void = { _, _ in }
    /// Whether the user is in a window now.
    var isInFront: (ChatWindow) -> Bool = { _ in false }

    /// Who has not used the mouse or keyboard for this long is idle.
    static let idleTime: TimeInterval = 300
    private var lastInput = ContinuousClock.now

    /// The messages to one person, once Peer Sharing has run.
    var mail: LobbyMail?
    var mailWatch: Task<Void, Never>?
    @State var messages: [LobbyMessageToOne] = []
    @State var blocks: [LobbyMail.Block] = []
    /// When the notifications of the last minute were shown.
    var notificationTimes: [NotificationKind: [ContinuousClock.Instant]] = [:]
    @State var showsBlocks: Bool = false
    @State var selectedBlock: Int32 = -1

    init() {
        Self.settings.load(into: self)
    }

    func persistConfig() {
        Self.settings.save(self)
    }

    // MARK: - What the user does

    /// Call it in each frame.
    func noteInput() {
        if UI.hasUserInput { lastInput = .now }
    }

    /// How long ago the user last did something in any program, where the system tells. A test sets its own.
    var secondsSinceInput: @MainActor () -> TimeInterval? = { PlatformBridge.secondsSinceInput }

    private var isIdle: Bool {
        secondsSinceInput().map { $0 >= Self.idleTime } ?? (.now - lastInput >= .seconds(Self.idleTime))
    }

    /// Tells the others when the user changes what is in the message field. Not in the Lobby, where strangers
    /// would see it, and not in rooms of other computers, which GlobalTalk Chat's protocol gives no way to tell.
    func noteTyping(in window: ChatWindow) {
        guard window.phase == .joined, window.draft != window.notedDraft else { return }
        window.notedDraft = window.draft
        let isTyping = !window.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if let told = window.toldTyping {
            // The others forget it after twice that time.
            if isTyping, .now - told < ChatServer.typingTime / 2 { return }
        } else if !isTyping {
            return
        }
        window.toldTyping = isTyping ? .now : nil
        switch window.place {
        case .own: if let server { Task { await server.setTyping(isTyping) } }
        case .person(let person):
            if person.address.guest == nil { Task { [sendTyping] in await sendTyping(isTyping, person.address.node) } }
        case .lobby, .network: break
        }
    }

    /// Tells the user when someone calls them by name in a room whose window they are not in.
    private func alertMentions(in window: ChatWindow) {
        let lines = window.takeMentions()
        guard let last = lines.last, !isInFront(window), mayNotify(of: .mention) else { return }
        PlatformBridge.postBackgroundNotification(
            title: EmojiPictures.readable("\(last.nickname) in \(window.title)"), body: EmojiPictures.readable(last.text),
            alsoInFront: true
        )
    }

    /// Why the room can't be opened with the current settings. `nil` if it can.
    var problem: String? {
        do {
            _ = try ChatServerConfiguration(roomName: roomName)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// People who are in the room now.
    var userCount: Int { snapshot?.users.count { $0.presence == .online } ?? 0 }

    /// Why the room is not on some of the networks.
    var networkWarning: String { NetworkInterfaceDisplay.problems(of: snapshot?.networks ?? []) }

    /// The state of the room in one line.
    var statusLine: String {
        guard isRunning, let snapshot else { return "" }
        return "\"\(snapshot.roomName)\", \(PlatinumForm.plural(userCount, "person", "people")), "
            + PlatinumForm.plural(snapshot.messageCount, "message") + ", "
            + NetworkInterfaceDisplay.summary(of: snapshot.networks)
    }

    // MARK: - The room of this computer

    func start(on networks: AppleTalkNetworks) {
        guard !isRunning, !isStarting else { return }
        errorMessage = ""
        let configuration: ChatServerConfiguration
        do {
            configuration = try ChatServerConfiguration(roomName: roomName)
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        autoStart = true
        persistConfig()
        isStarting = true
        runner.start { [self] run in
            let server = Self.makeServer(configuration, on: networks)
            run.onStop { await server.stop() }
            try await server.start()
            try run.checkWanted()
            Self.roomsChanged()
            let snapshot = await server.snapshot()
            try run.checkWanted()
            self.server = server
            isStarting = false
            isRunning = true
            show(snapshot)
            await run.poll {
                await server.setIdle(self.isIdle)
                return await server.snapshot()
            } show: { self.show($0) }
        } ended: { [self] error in
            showStopped()
            errorMessage = error.map(Self.message) ?? ""
        }
    }

    func stop(persistStop: Bool = true) {
        if persistStop {
            autoStart = false
            persistConfig()
        }
        showStopped()
        runner.stop()
    }

    /// Asks the room for its state now, after something was written.
    private func refresh() async {
        guard let server else { return }
        let snapshot = await server.snapshot()
        if self.server === server { show(snapshot) }
    }

    private func show(_ snapshot: ChatServerSnapshot) {
        self.snapshot = snapshot
        guard let window = windows.first(where: \.isOwn), window.phase == .joined else { return }
        window.typing = snapshot.typing
        window.show(
            snapshot.lines, people: ChatPersonRow.list(
                snapshot.users.filter { $0.presence == .online }.map { ($0.nickname, $0.isIdle) }, user: window.nickname
            )
        )
        alertMentions(in: window)
    }

    private func showStopped() {
        server = nil
        snapshot = nil
        isStarting = false
        isRunning = false
        Self.roomsChanged()
        if let window = windows.first(where: \.isOwn), window.phase != .nickname {
            window.end("The room is closed.")
        }
    }

    // MARK: - Windows

    /// Opens the window of this computer's room.
    func openOwnRoom() {
        openOnly(\.isOwn) { ChatWindow(title: snapshot?.roomName ?? roomName, place: .own) }
    }

    /// Opens the window of the Lobby, which enters it.
    func openLobby() {
        openOnly(\.isLobby) { ChatWindow(title: LobbyRoom.name, place: .lobby) }
    }

    /// Brings a window to the front, and opens it first if there is none.
    private func openOnly(_ isIt: (ChatWindow) -> Bool, make: () -> ChatWindow) {
        guard let window = windows.first(where: isIt) else { return open(make()) }
        if case .ended = window.phase { join(window) }
        focus(window)
    }

    /// Opens a room of someone else, or brings its window to the front.
    func open(_ room: DiscoveredServer, defaultInterface: String, useXPC: (String) -> Bool) {
        if isOwn(room) { return openOwnRoom() }
        if let window = windows.first(where: { window in window.room.map { Self.isSame($0, room) } ?? false }) {
            if case .ended = window.phase { join(window) }
            return focus(window)
        }
        let interface = room.interface.isEmpty ? defaultInterface : room.interface
        // A room that opened again has the same name on the same network, but usually another socket.
        if let window = windows.first(where: { window in
            guard case .ended = window.phase, let old = window.room else { return false }
            return old.object == room.object && old.zone == room.zone && window.interface == interface
        }) {
            window.place = .network(room)
            join(window)
            return focus(window)
        }
        let window = ChatWindow(title: room.displayName, place: .network(room), usesHelper: useXPC(interface))
        window.interface = interface
        open(window)
    }

    /// Whether a room that was found on the network is the one of this computer.
    func isOwn(_ room: DiscoveredServer) -> Bool {
        guard let snapshot else { return false }
        let address = AppleTalkAddress(network: room.network, node: room.node, socket: room.socket)
        return snapshot.networks.contains { $0.address == address }
            && AppleTalkNameCodec.equalsCaseInsensitive(snapshot.roomName, room.object)
    }

    /// Whether two results are the same room. The address alone is not enough: networks that are not
    /// connected to each other can use the same ones.
    private static func isSame(_ a: DiscoveredServer, _ b: DiscoveredServer) -> Bool {
        (a.object, a.zone, a.network, a.node, a.socket) == (b.object, b.zone, b.network, b.node, b.socket)
    }

    private func open(_ window: ChatWindow) {
        windows.append(window)
        join(window)
        focus(window)
    }

    func focus(_ window: ChatWindow) {
        SetWindowFocus.now(window.windowID)
    }

    /// Saves the nickname and enters the room of a window that asked for it.
    func join(_ window: ChatWindow, as nickname: String) {
        self.nickname = nickname
        persistConfig()
        join(window)
    }

    /// Enters the room of a window. Asks for a nickname first if there is none that can be used.
    func join(_ window: ChatWindow) {
        guard Self.isUsable(nickname: nickname, in: window) else {
            window.nicknameDraft = nickname
            window.phase = .nickname
            window.asksNickname = true
            return
        }
        let nickname = nickname
        window.nickname = Self.shown(nickname: nickname, in: window)
        if window.correspondent != nil {
            window.phase = .joined
            return showConversation(in: window)
        }
        window.phase = .joining
        window.status = "Joining as \(nickname)..."
        let room: DiscoveredServer
        switch window.place {
        case .own: return joinOwnRoom(window, as: nickname)
        case .lobby: return joinLobby(window, as: nickname)
        case .person: return
        case .network(let found): room = found
        }

        let interface = window.interface, usesHelper = window.usesHelper
        window.runner.start { run in
            let io = PlatformBridge.makeAppleTalkDatagramIO(
                interface: interface, replySocket: .random(in: 0x80...0xFD), useXPC: usesHelper
            )
            run.onStop { await io.close() }
            let client = try await AppleTalkClient.open(io, interface: interface, replySocket: .random(in: 0x80...0xFD))
            let chat = ChatClient(
                io: client.io, socket: client.socket,
                room: AppleTalkAddress(network: room.network, node: room.node, socket: room.socket)
            )
            run.onStop { await chat.leave() }
            let lines = try await chat.join(as: nickname)
            let people = await chat.users
            try run.checkWanted()
            window.chat = chat
            window.phase = .joined
            window.show([], people: Self.online(people.map { ($0.nickname, $0.presence) }, user: nickname))
            for try await line in lines {
                let people = await chat.users
                try run.checkWanted()
                window.add(line, people: Self.online(people.map { ($0.nickname, $0.presence) }, user: nickname))
                self.alertMentions(in: window)
            }
        } ended: { error in
            window.end(error.map(Self.message) ?? "The room is closed.")
        }
    }

    private func joinOwnRoom(_ window: ChatWindow, as nickname: String) {
        guard let server else { return window.end("The room is closed.") }
        Task {
            do {
                try await server.enter(as: nickname)
                guard window.isOpen, self.server === server else { return await server.leave() }
                window.phase = .joined
                await refresh()
            } catch {
                window.end(Self.message(error))
            }
        }
    }

    /// Keeps a window in the Lobby until it is closed, also when Peer Sharing or the Lobby is turned off and
    /// on again.
    private func joinLobby(_ window: ChatWindow, as nickname: String) {
        window.runner.start { [self] run in
            var entered: LobbyRoom?
            run.onStop { await entered?.leave() }
            while true {
                try run.checkWanted()
                switch lobbyAccess() {
                case .closed(let reason):
                    entered = nil
                    window.wait(reason)
                case .open(let room):
                    if let snapshot = await room.snapshot {
                        try run.checkWanted()
                        // Someone else can have left for this computer, such as an agent that wrote a line.
                        if snapshot.nickname == nil {
                            entered = room
                            try await room.enter(as: nickname)
                            try run.checkWanted()
                        }
                        await room.setIdle(isIdle)
                        let (now, nodes, writers) = (await room.snapshot, await room.lobby.nodes, await room.lobby.writers)
                        try run.checkWanted()
                        if let now {
                            window.chat = room
                            window.phase = .joined
                            window.computerName = nodes.first(where: \.isSelf)?.name
                            window.snapshot = now
                            window.show(now.lines, people: ChatPersonRow.tree(
                                nodes, known: knownCorrespondents, writers: recent(writers)
                            ))
                            alertMentions(in: window)
                        }
                    } else {
                        try run.checkWanted()
                        window.wait("Opening the Lobby...")
                    }
                }
                try? await Task.sleep(for: .milliseconds(500))
            }
        } ended: { error in
            window.end(error.map(Self.message) ?? "You left the Lobby.")
        }
    }

    /// Asks a computer in the Lobby to become a trusted peer.
    func askToLink(_ computer: ChatPersonRow.Computer, from window: ChatWindow) {
        window.notice = ""
        Task {
            do {
                try await requestLink(computer.id, window.nickname)
                window.notice = "\(computer.name) becomes a trusted peer once the person there agrees."
            } catch {
                window.notice = "\(computer.name) was not asked: \(Self.message(error))"
            }
        }
    }

    /// Sends what is written in a window.
    func send(from window: ChatWindow) {
        let text = window.draft, styles = window.styleInput.styles, answered = window.answered
        guard window.canSend else { return }
        // A conversation that someone else began did not ask for it yet.
        if window.correspondent != nil, !Self.isUsable(nickname: window.nickname) { return join(window) }
        window.draft = ""
        window.answered = nil
        window.styleInput.reset()
        // The message itself ends it for the others.
        (window.notedDraft, window.toldTyping) = ("", nil)
        // A new field: the old one may hold the text and write it back, if Return also made it active.
        window.fieldVersion += 1
        window.notice = ""
        window.unsent += 1
        Task {
            do {
                if let person = window.correspondent {
                    try await send(text, styles, about: answered.flatMap(window.lobbyQuote), to: person, as: window.nickname)
                } else if let chat = window.chat {
                    try await chat.send(text, styles, about: answered?.line ?? 0)
                } else {
                    guard let server else { throw ChatServerError.notRunning }
                    try await server.post(text, styles: styles, about: answered?.line ?? 0)
                    await refresh()
                }
            } catch {
                // Give the text back, unless the next message is being written.
                if window.draft.isEmpty {
                    window.draft = text
                    window.answered = answered
                    window.styleInput.reset(text, styles)
                    window.notedDraft = text
                    window.fieldVersion += 1
                    window.focusesField = true
                }
                window.notice = "Not sent: \(Self.message(error))"
            }
            window.unsent -= 1
        }
    }

    /// Chooses an emoji for a line, or takes it back if the user had chosen it.
    func react(_ emoji: String, to line: UInt32, in window: ChatWindow) {
        window.notice = ""
        Task {
            do {
                if let person = window.correspondent {
                    try await react(emoji, to: line, of: person, in: window)
                } else if let chat = window.chat {
                    try await chat.react(emoji, to: line)
                } else {
                    guard let server else { throw ChatServerError.notRunning }
                    try await server.react(emoji, to: line)
                    await refresh()
                }
            } catch {
                window.notice = "Not sent: \(Self.message(error))"
            }
        }
    }

    /// Leaves the rooms whose windows were closed.
    func removeClosedWindows() {
        if infos.contains(where: { !$0.isOpen }) { infos.removeAll { !$0.isOpen } }
        guard windows.contains(where: { !$0.isOpen }) else { return }
        for window in windows where !window.isOpen {
            window.runner.stop()
            if window.isOwn, let server { Task { await server.leave() } }
        }
        windows.removeAll { !$0.isOpen }
    }

    /// Leaves all rooms because the app quits.
    func leaveAllRooms() {
        for window in windows { window.isOpen = false }
        infos = []
        removeClosedWindows()
    }

    // MARK: - Screenshots

    /// Shows an open room with people in it, without a network.
    func seedDemo(interface: String) {
        let now = Date()
        var room = ChatRoom()
        var messages = 0
        func come(_ nickname: String, _ node: UInt8?, machine: String, system: UInt32, minutesAgo: Double) -> UInt32 {
            let login = ChatLogin(nickname: nickname, system: system, machineName: machine)
            let node = node.map { ChatNode(network: 65280, node: $0) }
            let date = now - minutesAgo * 60
            guard let session = try? room.logIn(login, from: node, date: date).session.id else { return 0 }
            room.keepAlive(session, date: date)
            return session
        }
        func say(_ text: String, _ session: UInt32, styles: ChatStyles = .plain, isAction: Bool = false, minutesAgo: Double) {
            _ = try? room.post(text, styles: styles, isAction: isAction, in: session, date: now - minutesAgo * 60)
            messages += 1
        }
        let ada = come("Ada", nil, machine: "", system: 0, minutesAgo: 14)
        let grace = come("Grace", 42, machine: "Macintosh SE/30", system: 0x0755, minutesAgo: 12)
        say("Hello! 👋 Is anyone else on the LAN tonight?", grace, minutesAgo: 11)
        say("I am, from my desk.", ada, minutesAgo: 10)
        let alan = come("Alan", 87, machine: "Quadra 650", system: 0x0810, minutesAgo: 8)
        say("waves", alan, isAction: true, minutesAgo: 8)
        say("Ada, did the new ImageWriter ribbon arrive?", alan, minutesAgo: 6)
        let words = [
            ChatRun("Yes, and it prints "), ChatRun("again", .italic), ChatRun("! 🎉 I put the "),
            ChatRun("color", ChatStyle.bold.with(.red)), ChatRun(" page in the "), ChatRun("shared folder", .underline), ChatRun("."),
        ]
        say(words.map(\.text).joined(), ada, styles: ChatStyles(words), minutesAgo: 4)
        say("Nice 👍🏽 I will copy it to the Quadra. 💾", alan, minutesAgo: 3)
        say("@Ada can you print one for me too?", grace, minutesAgo: 2)
        let question = room.lines.last { $0.text.hasPrefix("Ada, did") }?.id ?? 0
        try? room.react("👍", to: room.lines.last?.id ?? 0, in: ada, date: now - 110)
        try? room.react("🎉", to: question + 1, in: grace, date: now - 100)
        try? room.react("🎉", to: question + 1, in: alan, date: now - 95)
        try? room.post("It goes to the Quadra too.", about: question + 2, in: grace, date: now - 90)
        room.setIdle(true, in: alan)
        roomName = "Lounge"
        nickname = "Ada"
        errorMessage = ""
        guard let configuration = try? ChatServerConfiguration(roomName: roomName) else { return }
        isRunning = true
        show(ChatServerSnapshot(
            configuration: configuration, room: room, nickname: nickname,
            networks: [AppleTalkServedNetwork(interface: interface, address: AppleTalkAddress(network: 65280, node: 12, socket: 130))],
            startedAt: now, messageCount: messages, typing: ["Grace"]
        ))
    }

    /// Opens the window of the demo room, or the question for a nickname.
    func openDemoWindow(asksNickname: Bool = false) {
        let window = ChatWindow(title: roomName, place: .own)
        window.nickname = nickname
        window.phase = asksNickname ? .nickname : .joined
        window.asksNickname = asksNickname
        windows = [window]
        if let snapshot, !asksNickname { show(snapshot) }
        if !asksNickname {
            let words = [
                ChatRun("Of course! "), ChatRun("Blue", ChatStyle.bold.with(.blue)), ChatRun(" or "),
                ChatRun("green", ChatStyle.italic.with(.green)),
            ]
            window.draft = words.map(\.text).joined()
            window.styleInput.reset(window.draft, ChatStyles(words))
        }
        focus(window)
    }

    /// A made-up ID of 32 bytes.
    static func demoID(_ seed: Int) -> Data {
        Data((0..<32).map { UInt8(truncatingIfNeeded: (seed + 3) * ($0 * 37 + 91) ^ ($0 * $0 * 13 + seed * 59)) })
    }

    /// Opens the window of the Lobby with people at three computers in it.
    func openDemoLobby() {
        func node(_ id: Int, _ name: String, _ people: [LobbyPerson], idle: Set<LobbyPerson> = []) -> LobbyNode {
            LobbyNode(id: Self.demoID(id), name: name, isSelf: id == 0, people: people, idle: idle)
        }
        let nodes = [
            node(0, "Workshop", [LobbyPerson(name: "Ada"), LobbyPerson(name: "Grace", computer: "Macintosh SE/30")]),
            node(1, "Basement", [
                LobbyPerson(name: "Alan"), LobbyPerson(name: "Joan", computer: "Quadra 650"),
                LobbyPerson(name: "Edsger", computer: "PowerBook 180"),
            ], idle: [LobbyPerson(name: "Joan", computer: "Quadra 650")]),
            node(2, "Studio", [LobbyPerson(name: "Radia")]),
        ]
        let now = Date()
        var room = ChatRoom(shared: (LobbyRoom.name, LobbyRoom.note))
        let ada = (try? room.logIn(ChatLogin(nickname: "Ada"), from: nil, date: now - 840))?.session.id ?? 0
        let mac = ChatNode(network: 65280, node: 42)
        let grace = (try? room.logIn(ChatLogin(nickname: "Grace", machine: 9, system: 0x755, machineName: "Macintosh SE/30"), from: mac, date: now - 720))?.session.id ?? 0
        room.keepAlive(grace, date: now - 720)
        func guest(_ name: String) -> ChatGuest { ChatGuest(computer: .init(id: name, name: name), name: name, nickname: name) }
        func say(_ name: String, _ text: String, isAction: Bool = false, minutesAgo: Double) {
            room.relay(ChatRelayedLine(author: .guest(guest(name)), text: text, kind: isAction ? .do : .say, date: now - minutesAgo * 60))
        }
        say("Basement/Alan", "Is the Lobby on at your place too?", minutesAgo: 11)
        _ = try? room.post("It is. Grace is here as well, on the SE/30.", in: ada, date: now - 600)
        _ = try? room.post("Hello from System 7.5!", in: grace, date: now - 540)
        say("Basement/Joan", "waves from a Quadra", isAction: true, minutesAgo: 8)
        say("Studio/Radia", "I only know Alan, but I can read all of you.", minutesAgo: 6)
        _ = try? room.post("That is the idea. Welcome!", in: ada, date: now - 240)
        let window = ChatWindow(title: LobbyRoom.name, place: .lobby)
        window.nickname = "Ada"
        window.phase = .joined
        let away = ChatCorrespondent(node: node(3, "Attic", []), person: LobbyPerson(name: "Barbara"))
        window.show(room.lines, people: ChatPersonRow.tree(nodes, known: [away]))
        window.selectedPerson = Int32(window.people.firstIndex { $0.computer?.name == "Basement" } ?? -1)
        window.computerName = "Workshop"
        window.snapshot = (try? ChatServerConfiguration(roomName: LobbyRoom.name, nickname: "Ada")).map {
            ChatServerSnapshot(configuration: $0, room: room, nickname: "Ada", networks: [], startedAt: now - 900, messageCount: 0)
        }
        windows = [window]
        focus(window)
    }

    /// Opens a conversation that someone at a computer in the Lobby began.
    func openDemoConversation(computer: String = "Studio") {
        let person = ChatCorrespondent(
            node: LobbyNode(id: Self.demoID(2), name: computer, isSelf: false, people: []), person: LobbyPerson(name: "Radia")
        )
        let window = ChatWindow(title: person.title, place: .person(person))
        window.nickname = "Ada"
        window.phase = .joined
        let now = Date()
        func line(_ id: UInt32, _ name: String, _ text: String, isAction: Bool = false) -> ChatLine {
            ChatLine(id: id, date: now - Double(9 - id) * 60, event: isAction ? .action : .message, user: 1, nickname: name, text: text)
        }
        window.show([
            line(1, "Radia", "Hello Ada! Alan says you have a working ImageWriter."),
            line(2, "Ada", "I do, and it is as loud as ever."),
            line(3, "Radia", "Could I print a page on it?"),
            line(4, "Ada", "Sure. Click Trust, then you find it in your Chooser."),
            line(5, "Radia", "looks for the button", isAction: true),
        ], people: [])
        windows = [window]
        focus(window)
    }

    /// Opens the list of blocked computers with one in it.
    func openDemoBlocks() {
        blocks = [LobbyMail.Block(node: Data([9]), name: "Noisy Den", isActive: true, date: Date())]
        selectedBlock = 0
        showsBlocks = true
    }

    func clearDemo() {
        blocks = []
        windows = []
        infos = []
        showStopped()
        roomName = ChatServerConfiguration.defaultRoomName()
        nickname = ""
    }

    // MARK: - Texts

    /// A nickname as the room shows it.
    static func shown(nickname: String, in window: ChatWindow) -> String {
        let name = (try? ChatServerConfiguration(roomName: "Room", nickname: nickname))?.nickname ?? nickname
        return window.isLobby ? name.split(separator: "/", omittingEmptySubsequences: false).joined(separator: "-") : name
    }

    /// Whether someone can use a nickname, in the room of `window` if given. In the Lobby, its own name signs the note.
    static func isUsable(nickname: String, in window: ChatWindow? = nil) -> Bool {
        guard let name = (try? ChatServerConfiguration(roomName: "Room", nickname: nickname))?.nickname else { return false }
        return !(window?.isLobby == true && AppleTalkNameCodec.equalsCaseInsensitive(name, LobbyRoom.name))
    }

    /// The people of a room with GlobalTalk Chat's protocol, which can't say who is idle.
    private static func online(_ people: [(name: String, presence: ChatPresence)], user: String) -> [ChatPersonRow] {
        ChatPersonRow.list(people.filter { $0.presence == .online }.map { ($0.name, false) }, user: user)
    }

    static func message(_ error: any Error) -> String {
        switch error {
        case let code as ChatErrorCode: code.description
        case ATPRequesterError.timeout: "The room does not answer."
        default: PlatinumForm.friendlyError(error)
        }
    }
}

/// A visit to a room, in which something can be said.
private protocol ChatVisit: Sendable {
    /// - Parameter about: The number of the line that it answers, or 0.
    func send(_ text: String, _ styles: ChatStyles, about: UInt32) async throws
    func react(_ emoji: String, to line: UInt32) async throws
}

extension ChatClient: ChatVisit {
    /// GlobalTalk Chat's protocol has no styles, replies and reactions.
    func send(_ text: String, _ styles: ChatStyles, about: UInt32) async throws { try await send(text) }
    func react(_ emoji: String, to line: UInt32) async throws { throw ChatServerError.noLine }
}

extension LobbyRoom: ChatVisit {
    func send(_ text: String, _ styles: ChatStyles, about: UInt32) async throws { try await post(text, styles: styles, about: about) }
}

/// One open chat room on this screen.
@MainActor
final class ChatWindow: Identifiable {
    enum Phase: Equatable {
        /// It asks for a nickname.
        case nickname
        case joining
        case joined
        /// The visit is over, and why.
        case ended(String)
    }

    enum Place {
        /// The room of this computer.
        case own
        /// The room shared with peers.
        case lobby
        /// A conversation with one person in the Lobby.
        case person(ChatCorrespondent)
        /// A room that was found on the network.
        case network(DiscoveredServer)
    }

    nonisolated let id = UUID()
    let title: String
    var place: Place
    let usesHelper: Bool
    var interface = ""

    fileprivate let runner = ServiceRunner()
    /// The visit, if it is not one of the room of this computer.
    fileprivate var chat: (any ChatVisit)?

    @State var isOpen: Bool = true
    @State var phase: Phase = .joining {
        didSet {
            if phase != .joined { (joinedAt, isCaughtUp, typing) = (nil, false, []) } else if joinedAt == nil { joinedAt = .now }
        }
    }
    @State var status: String = ""
    @State var notice: String = ""
    /// The name of this visit. The one in Settings can change meanwhile.
    var nickname = ""
    @State var nicknameDraft: String = ""
    let emojiInput = EmojiInput()
    let styleInput = StyleInput()
    @State var draft: String = ""
    /// The line that the draft is a reply to.
    @State var answered: ChatQuote?
    private var messageNumbers: [LobbyStamp: UInt32] = [:]
    /// The draft as ``ChatRoomService/noteTyping(in:)`` last saw it, and when it told the others.
    var notedDraft = ""
    var toldTyping: ContinuousClock.Instant?
    /// Who is writing something now.
    @State var typing: [String] = []
    /// The name of this computer in the Lobby.
    var computerName: String?
    /// The state of the Lobby's room on this computer.
    var snapshot: ChatServerSnapshot?
    /// The last line that was looked at for the user's name.
    private var checkedLine: UInt32 = 0
    private var joinedAt: Date?
    /// The lines from before the user came are there.
    private var isCaughtUp = false
    /// Goes up when the program changes the draft. A field with the cursor in it would ignore that, so it
    /// is replaced by a new one.
    var fieldVersion = 0
    /// Messages that the room has not confirmed yet.
    @State var unsent: Int = 0
    @State var lines: [ChatLine] = []
    @State var people: [ChatPersonRow] = []
    @State var selectedPerson: Int32 = -1
    /// The computer that the user is about to ask to link. People come and go while the question is open.
    private(set) var linkTarget: ChatPersonRow.Computer?
    /// Opens the question at the next frame.
    @State var asksLink: Bool = false

    let transcriptState = SelectableTextState()
    private(set) var transcript: ChatTranscript = ChatTranscript([])
    private var shownNote = ""
    /// The window shows the last line at the next frame.
    var scrollsToEnd = false
    /// The cursor goes to the message field at the next frame.
    var focusesField = true
    /// Opens the dialog for the nickname at the next frame.
    @State var asksNickname: Bool = false

    /// Whether it opened by itself, while the user may be typing elsewhere.
    let opensBehind: Bool

    init(title: String, place: Place, usesHelper: Bool = false, opensBehind: Bool = false) {
        self.title = title
        self.place = place
        self.usesHelper = usesHelper
        self.opensBehind = opensBehind
        focusesField = !opensBehind
    }

    var isOwn: Bool { if case .own = place { true } else { false } }
    var isLobby: Bool { if case .lobby = place { true } else { false } }
    var correspondent: ChatCorrespondent? { if case .person(let person) = place { person } else { nil } }
    /// Where the room was found.
    var room: DiscoveredServer? { if case .network(let room) = place { room } else { nil } }

    var windowID: String { "###chat_room_\(id.uuidString)" }
    var windowTitle: String { "Chat — \(title)" }

    /// The AfterTalk computer of someone in the list, if it is another one in the Lobby.
    func computer(at row: Int) -> ChatPersonRow.Computer? { people.indices.contains(row) ? people[row].computer : nil }

    /// Who in the list gets a message that the user writes.
    func correspondent(at row: Int) -> ChatCorrespondent? {
        people.indices.contains(row) ? people[row].correspondent : nil
    }

    func askAboutLink(to computer: ChatPersonRow.Computer) {
        linkTarget = computer
        asksLink = true
    }

    /// Whether others see the styles of a message. Rooms of other computers have GlobalTalk Chat's protocol.
    var canStyle: Bool { phase == .joined && room == nil }

    /// The line of a paragraph of the transcript, if one can answer it or react to it here.
    func quote(atParagraph index: Int) -> ChatQuote? {
        guard canStyle, transcript.lineOfParagraph.indices.contains(index), let id = transcript.lineOfParagraph[index] else {
            return nil
        }
        return quote(ofLine: id)
    }

    func quote(ofLine id: UInt32) -> ChatQuote? {
        lines.first { $0.id == id }.map { ChatQuote(line: id, nickname: $0.nickname, text: $0.text) }
    }

    /// The number of a message to or from the person of this conversation. It stays the same when older ones are
    /// deleted, so that a reply is about what the user chose.
    func number(of message: LobbyStamp) -> UInt32 {
        if let number = messageNumbers[message] { return number }
        let number = UInt32(messageNumbers.count + 1)
        messageNumbers[message] = number
        return number
    }

    /// What is quoted, as the other computer knows it.
    func lobbyQuote(_ quote: ChatQuote) -> LobbyQuote? {
        messageNumbers.first { $0.value == quote.line }.map { LobbyQuote(to: $0.key, name: quote.nickname, text: quote.text) }
    }

    /// Bytes that the message takes on the network.
    var draftLength: Int { ChatText.parse(draft).text.unicodeScalars.count }

    var canSend: Bool {
        phase == .joined && draftLength <= GlobalTalkChat.maxTextLength
            && !ChatText.parse(draft).text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func show(_ lines: [ChatLine], people: [ChatPersonRow]) {
        if self.people != people { self.people = people }
        guard lines != self.lines else { return }
        self.lines = lines
        makeTranscript()
        scrollsToEnd = true
    }

    private func makeTranscript() {
        shownNote = lastLine
        transcript = ChatTranscript(lines, note: lastLine, nickname: nickname, computer: computerName)
    }

    /// The new lines that call the user by name. Without what was said before they came.
    func takeMentions() -> [ChatLine] {
        // Rooms tell times in whole seconds. Friends can send old lines of the Lobby at any time.
        let oldest = isLobby && isCaughtUp ? Date.now - 600 : (joinedAt ?? .now) - 2
        isCaughtUp = true
        let new = lines.filter { $0.id > checkedLine }
        // The numbers start again when the room does.
        checkedLine = lines.last?.id ?? 0
        return new.filter { line in
            line.nickname != nickname && !line.text.isEmpty && line.date >= oldest
                && !ChatMention.ranges(of: nickname, at: computerName, in: line.text).isEmpty
        }
    }

    /// Who is writing, as the last line of the conversation.
    private var typingLine: String {
        let names = typing.map(EmojiPictures.readable)
        return switch names.count {
        case 0: ""
        case 1: "\(names[0]) is typing..."
        case 2: "\(names[0]) and \(names[1]) are typing..."
        default: "Several people are typing..."
        }
    }

    private var lastLine: String { note.isEmpty ? typingLine : note }

    /// What the last line of the conversation says about this window, such as why a message was not sent.
    var note: String {
        switch phase {
        case .nickname: ""
        case .joining: status
        case .ended(let reason): reason
        case .joined where draftLength > GlobalTalkChat.maxTextLength:
            "The message is too long: \(draftLength) of \(GlobalTalkChat.maxTextLength) characters."
        case .joined where !notice.isEmpty: notice
        case .joined: answered.map { "Your reply to \($0.summary). Press Esc to write to everyone." } ?? ""
        }
    }

    /// Shows a note that changed since the last frame. Who is typing does not move the text for someone who reads
    /// further up.
    func updateTranscript(isAtEnd: Bool) {
        guard lastLine != shownNote else { return }
        makeTranscript()
        if isAtEnd || !note.isEmpty { scrollsToEnd = true }
    }

    func add(_ line: ChatLine, people: [ChatPersonRow]) {
        show(Array((lines + [line]).suffix(1000)), people: people)
    }

    /// Says why the room can't be entered yet. What was said stays.
    func wait(_ reason: String) {
        chat = nil
        if !people.isEmpty { people = [] }
        if status != reason { status = reason }
        if phase != .joining { phase = .joining }
    }

    func end(_ reason: String) {
        chat = nil
        people = []
        phase = .ended(reason)
    }
}
