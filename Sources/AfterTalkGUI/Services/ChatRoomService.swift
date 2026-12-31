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
            .value("selectedInterface", \.selectedInterface),
            .value("nickname", \.nickname),
            .value("autoStart", \.autoStart),
        ]
    )

    private let runner = ServiceRunner()
    /// The running room. `nil` while it is closed.
    private(set) var server: ChatServer?

    @State var roomName: String = ChatServerConfiguration.defaultRoomName()
    @State var selectedInterface: String = ""
    /// The name of the person at this computer, in every room.
    @State var nickname: String = ""
    @State var autoStart: Bool = false

    @State var isRunning: Bool = false
    @State var isStarting: Bool = false
    @State var errorMessage: String = ""
    @State var snapshot: ChatServerSnapshot?
    /// The interface of the running room.
    @State var interface: String = ""

    @State var windows: [ChatWindow] = []

    init() {
        Self.settings.load(into: self)
    }

    func persistConfig() {
        Self.settings.save(self)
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

    var addressString: String {
        snapshot?.boundAddress.map { "\($0.network).\($0.node).\($0.socket)" } ?? ""
    }

    /// The state of the room in one line.
    var statusLine: String {
        guard isRunning, let snapshot else { return "" }
        return "\"\(snapshot.roomName)\", \(PlatinumForm.plural(userCount, "person", "people")), "
            + PlatinumForm.plural(snapshot.messageCount, "message")
    }

    // MARK: - The room of this computer

    func start(availableInterfaces: [String], useXPC: (String) -> Bool = { _ in false }) {
        guard !isRunning, !isStarting else { return }
        errorMessage = ""
        let configuration: ChatServerConfiguration
        do {
            configuration = try ChatServerConfiguration(roomName: roomName)
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        let valid = availableInterfaces.filter { !$0.isEmpty && $0 != "(none)" }
        if !valid.contains(selectedInterface) {
            guard let first = valid.first else {
                errorMessage = "No AppleTalk interface is available for the chat room."
                return
            }
            selectedInterface = first
        }
        let interface = selectedInterface
        let useXPC = useXPC(interface)

        autoStart = true
        persistConfig()
        isStarting = true
        runner.start { [self] run in
            let server = try Self.makeServer(configuration, interface: interface, useXPC: useXPC, for: run)
            run.onStop { await server.stop() }
            try await server.start()
            try run.checkWanted()
            Self.roomsChanged()
            let snapshot = await server.snapshot()
            try run.checkWanted()
            self.server = server
            self.interface = interface
            isStarting = false
            isRunning = true
            show(snapshot)
            await run.poll { await server.snapshot() } show: { self.show($0) }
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
        guard let window = windows.first(where: { $0.room == nil }), window.phase == .joined else { return }
        window.show(
            snapshot.lines, people: snapshot.users.filter { $0.presence == .online }.map(\.nickname)
        )
    }

    private func showStopped() {
        server = nil
        snapshot = nil
        interface = ""
        isStarting = false
        isRunning = false
        Self.roomsChanged()
        if let window = windows.first(where: { $0.room == nil }), window.phase != .nickname {
            window.end("The room is closed.")
        }
    }

    // MARK: - Windows

    /// Opens the window of this computer's room.
    func openOwnRoom() {
        if let window = windows.first(where: { $0.room == nil }) {
            if case .ended = window.phase { join(window) }
            return focus(window)
        }
        open(ChatWindow(title: snapshot?.roomName ?? roomName, room: nil, usesHelper: false))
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
            window.room = room
            join(window)
            return focus(window)
        }
        let window = ChatWindow(title: room.displayName, room: room, usesHelper: useXPC(interface))
        window.interface = interface
        open(window)
    }

    /// Whether a room that was found on the network is the one of this computer.
    func isOwn(_ room: DiscoveredServer) -> Bool {
        guard let snapshot, let address = snapshot.boundAddress else { return false }
        return address == AppleTalkAddress(network: room.network, node: room.node, socket: room.socket)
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
        guard Self.isUsable(nickname: nickname) else {
            window.nicknameDraft = nickname
            window.phase = .nickname
            window.asksNickname = true
            return
        }
        let nickname = nickname
        window.phase = .joining
        window.nickname = nickname
        window.status = "Joining as \(nickname)..."
        guard let room = window.room else { return joinOwnRoom(window, as: nickname) }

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
            window.show([], people: Self.online(people))
            for try await line in lines {
                let people = await chat.users
                try run.checkWanted()
                window.add(line, people: Self.online(people))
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

    /// Sends what is written in a window.
    func send(from window: ChatWindow) {
        let text = window.draft
        guard window.canSend else { return }
        window.draft = ""
        window.sendError = ""
        window.unsent += 1
        Task {
            do {
                if let chat = window.chat {
                    try await chat.send(text)
                } else {
                    guard let server else { throw ChatServerError.notRunning }
                    try await server.post(text)
                    await refresh()
                }
            } catch {
                // Give the text back, unless the next message is being written.
                if window.draft.isEmpty {
                    window.draft = text
                    window.fieldVersion += 1
                    window.focusesField = true
                }
                window.sendError = "Not sent: \(Self.message(error))"
            }
            window.unsent -= 1
        }
    }

    /// Leaves the rooms whose windows were closed.
    func removeClosedWindows() {
        guard windows.contains(where: { !$0.isOpen }) else { return }
        for window in windows where !window.isOpen {
            window.runner.stop()
            if window.room == nil, let server { Task { await server.leave() } }
        }
        windows.removeAll { !$0.isOpen }
    }

    /// Leaves all rooms because the app quits.
    func leaveAllRooms() {
        for window in windows { window.isOpen = false }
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
            return (try? room.logIn(login, from: node, date: now - minutesAgo * 60))?.session.id ?? 0
        }
        func say(_ text: String, _ session: UInt32, isAction: Bool = false, minutesAgo: Double) {
            _ = try? room.post(text, isAction: isAction, in: session, date: now - minutesAgo * 60)
            messages += 1
        }
        let ada = come("Ada", nil, machine: "", system: 0, minutesAgo: 14)
        let grace = come("Grace", 42, machine: "Macintosh SE/30", system: 0x0755, minutesAgo: 12)
        say("Hello! Is anyone else on the LAN tonight?", grace, minutesAgo: 11)
        say("I am, from my desk.", ada, minutesAgo: 10)
        let alan = come("Alan", 87, machine: "Quadra 650", system: 0x0810, minutesAgo: 8)
        say("waves", alan, isAction: true, minutesAgo: 8)
        say("Ada, did the new ImageWriter ribbon arrive?", alan, minutesAgo: 6)
        say("Yes, and it prints again. I put the page in the shared folder.", ada, minutesAgo: 4)
        say("Nice, I will copy it to the Quadra.", alan, minutesAgo: 3)
        roomName = "Lounge"
        nickname = "Ada"
        selectedInterface = interface
        self.interface = interface
        errorMessage = ""
        guard let configuration = try? ChatServerConfiguration(roomName: roomName) else { return }
        isRunning = true
        show(ChatServerSnapshot(
            configuration: configuration, room: room, nickname: nickname,
            networks: [ChatNetwork(interface: interface, address: AppleTalkAddress(network: 65280, node: 12, socket: 130))],
            startedAt: now, messageCount: messages
        ))
    }

    /// Opens the window of the demo room, or the question for a nickname.
    func openDemoWindow(asksNickname: Bool = false) {
        let window = ChatWindow(title: roomName, room: nil, usesHelper: false)
        window.nickname = nickname
        window.phase = asksNickname ? .nickname : .joined
        window.asksNickname = asksNickname
        windows = [window]
        if let snapshot, !asksNickname { show(snapshot) }
        focus(window)
    }

    func clearDemo() {
        windows = []
        showStopped()
        roomName = ChatServerConfiguration.defaultRoomName()
        nickname = ""
    }

    // MARK: - Texts

    static func isUsable(nickname: String) -> Bool {
        (try? ChatServerConfiguration(roomName: "Room", nickname: nickname))?.nickname != nil
    }

    private static func online(_ people: [ChatWireUser]) -> [String] {
        people.filter { $0.presence == .online }.map(\.nickname)
    }

    static func message(_ error: any Error) -> String {
        switch error {
        case let code as ChatErrorCode: code.description
        case ATPRequesterError.timeout: "The room does not answer."
        default: PlatinumForm.friendlyError(error)
        }
    }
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

    nonisolated let id = UUID()
    let title: String
    /// Where the room was found. `nil` for the room of this computer.
    var room: DiscoveredServer?
    let usesHelper: Bool
    var interface = ""

    fileprivate let runner = ServiceRunner()
    fileprivate var chat: ChatClient?

    @State var isOpen: Bool = true
    @State var phase: Phase = .joining
    @State var status: String = ""
    @State var sendError: String = ""
    /// The name of this visit. The one in Settings can change meanwhile.
    var nickname = ""
    @State var nicknameDraft: String = ""
    @State var draft: String = ""
    /// Goes up when the program changes the draft. A field with the cursor in it would ignore that, so it
    /// is replaced by a new one.
    var fieldVersion = 0
    /// Messages that the room has not confirmed yet.
    @State var unsent: Int = 0
    @State var lines: [ChatLine] = []
    @State var people: [String] = []
    @State var selectedPerson: Int32 = -1

    let transcriptState = SelectableTextState()
    private(set) var transcript: ChatTranscript = ChatTranscript([])
    private var shownNote = ""
    /// The window shows the last line at the next frame.
    var scrollsToEnd = false
    /// The cursor goes to the message field at the next frame.
    var focusesField = true
    /// Opens the dialog for the nickname at the next frame.
    @State var asksNickname: Bool = false

    init(title: String, room: DiscoveredServer?, usesHelper: Bool) {
        self.title = title
        self.room = room
        self.usesHelper = usesHelper
    }

    var windowID: String { "###chat_room_\(id.uuidString)" }
    var windowTitle: String { "Chat — \(title)" }

    /// Bytes that the message takes on the network.
    var draftLength: Int { ChatText.parse(draft).text.unicodeScalars.count }

    var canSend: Bool {
        phase == .joined && draftLength <= GlobalTalkChat.maxTextLength
            && !ChatText.parse(draft).text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func show(_ lines: [ChatLine], people: [String]) {
        if self.people != people { self.people = people }
        guard lines != self.lines else { return }
        self.lines = lines
        transcript = ChatTranscript(lines, note: note)
        shownNote = note
        scrollsToEnd = true
    }

    /// What the last line of the conversation says about this window, such as why a message was not sent.
    var note: String {
        switch phase {
        case .nickname: ""
        case .joining: status
        case .ended(let reason): reason
        case .joined where draftLength > GlobalTalkChat.maxTextLength:
            "The message is too long: \(draftLength) of \(GlobalTalkChat.maxTextLength) characters."
        case .joined: sendError
        }
    }

    /// Shows a note that changed since the last frame.
    func updateTranscript() {
        guard note != shownNote else { return }
        shownNote = note
        transcript = ChatTranscript(lines, note: note)
        scrollsToEnd = true
    }

    func add(_ line: ChatLine, people: [String]) {
        show(Array((lines + [line]).suffix(1000)), people: people)
    }

    func end(_ reason: String) {
        chat = nil
        people = []
        phase = .ended(reason)
    }
}
