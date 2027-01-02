// ChatRoomService+Messages.swift
// AfterTalkGUI
//
// Conversations with one person in the Lobby, and the computers that the user has blocked.

import AfterTalkChat
import Foundation

/// Someone who uses AfterTalk at another computer in the Lobby.
struct ChatCorrespondent: Equatable {
    let address: LobbyAddress
    let name: String
    /// The name of their computer.
    let node: String

    init(node: LobbyNode, person: LobbyPerson) {
        (address, name, self.node) = (LobbyAddress(node: node.id, person: person), person.name, node.name)
    }

    init(_ message: LobbyMessageToOne) {
        (address, name, node) = (message.correspondent, message.name, message.node)
    }

    var title: String { EmojiPictures.readable(LobbyPerson(name: name).isUser(of: node) ? node : "\(name), \(node)") }
}

extension ChatRoomService {
    /// Strangers can open this many windows before the user answers one of them.
    static let maxStrangerWindows = 5
    static let maxNotificationsPerMinute = 5

    /// Shows the messages that this computer gets, from now on. Call it before the Lobby is opened, so that
    /// nothing is missed.
    func follow(_ mail: LobbyMail) async {
        guard self.mail !== mail else { return }
        mailWatch?.cancel()
        self.mail = mail
        let updates = await mail.updates()
        await mail.load()
        let (messages, blocks) = (await mail.messages, await mail.blocks)
        // Another one can have come meanwhile.
        guard self.mail === mail else { return }
        (self.messages, self.blocks) = (messages, blocks)
        mailWatch = Task { [weak self] in
            for await update in updates {
                let (messages, blocks, progress) = (await mail.messages, await mail.blocks, await mail.progress)
                guard let self, !Task.isCancelled else { return }
                (self.messages, self.blocks, fileProgress) = (messages, blocks, progress)
                updateTransfers()
                switch update {
                case .message(let message): show(message)
                case .file(let id):
                    guard let message = messages.first(where: { $0.id == id }) else { continue }
                    showTransfers(of: [message])
                    guard let window = conversation(with: message.correspondent) else { continue }
                    window.files = files(in: window, of: self.messages(with: message.correspondent))
                case .typing:
                    let typing = await mail.typing
                    for window in windows {
                        guard let person = window.correspondent else { continue }
                        window.typing = typing.contains(person.address.node) ? [person.name] : []
                    }
                case .blocked: break
                }
            }
        }
    }

    /// Opens the conversation with someone in the Lobby, or brings its window to the front.
    func openConversation(with person: ChatCorrespondent) {
        if let window = conversation(with: person.address) { return focus(window) }
        let window = ChatWindow(title: person.title, place: .person(person))
        windows.append(window)
        join(window)
        focus(window)
    }

    /// The messages of a conversation.
    private func messages(with address: LobbyAddress) -> [LobbyMessageToOne] {
        messages.filter { $0.guest == nil && $0.correspondent == address }
    }

    private func conversation(with address: LobbyAddress) -> ChatWindow? {
        windows.first { $0.isOpen && $0.correspondent?.address == address }
    }

    func showConversation(in window: ChatWindow) {
        guard let address = window.correspondent?.address else { return }
        let all = messages(with: address), known = Set(all.map(\.id))
        let lines = all.map { message in
            ChatLine(
                id: window.number(of: message.id), date: message.date, event: message.kind.event,
                user: message.isOwn ? 1 : 2, nickname: message.isOwn ? window.nickname : message.name,
                text: message.text, styles: message.styles,
                about: message.about.map {
                    ChatQuote(line: known.contains($0.to) ? window.number(of: $0.to) : 0, nickname: $0.name, text: $0.text)
                }
            )
        }
        window.files = files(in: window, of: all)
        showTransfers(of: all)
        window.show(lines, people: [])
    }

    private func show(_ message: LobbyMessageToOne) {
        guard message.guest == nil else { return }
        if let window = conversation(with: message.correspondent) {
            showConversation(in: window)
        } else if !showTransfers(of: [message]) {
            guard !message.isOwn else { return }
            let person = ChatCorrespondent(message)
            guard mayOpenWindow(for: message.correspondent) else {
                windows.first(where: \.isLobby)?.notice = "\(person.title) wrote to you. Double-click the name to read it."
                return
            }
            let window = ChatWindow(title: person.title, place: .person(person), opensBehind: true)
            window.nickname = nickname
            window.phase = .joined
            windows.append(window)
            showConversation(in: window)
        }
        if !message.isOwn, message.kind != .unreact, mayNotify(of: .message) {
            PlatformBridge.postBackgroundNotification(
                title: message.name, body: message.file != nil ? "Offers you the file \"\(message.text)\""
                    : message.kind == .react ? "Reacted \(message.text)" : message.text
            )
        }
    }

    /// Who the user has a conversation with, by computer. Many strangers can't make the list too long.
    var knownCorrespondents: [ChatCorrespondent] {
        var latest: [LobbyAddress: (index: Int, person: ChatCorrespondent, isWanted: Bool)] = [:]
        let now = Date()
        for (index, message) in messages.enumerated()
            where message.guest == nil && !isBlocked(message.correspondent.node)
            && now.timeIntervalSince(message.date) <= LobbyMail.retention {
            let address = message.correspondent
            let isWanted = message.isOwn || latest[address]?.isWanted ?? isPeer(address.node)
            latest[address] = (index, ChatCorrespondent(message), isWanted)
        }
        return latest.values
            .sorted { $0.isWanted == $1.isWanted ? $0.index > $1.index : $0.isWanted }
            .prefix(50).map(\.person)
            .sorted { ($0.node.lowercased(), $0.name) < ($1.node.lowercased(), $1.name) }
    }

    /// Who of the others wrote in the last day, at most 50.
    func recent(_ writers: [LobbyWriter]) -> [LobbyWriter] {
        Array(writers.filter { -$0.date.timeIntervalSinceNow < 86_400 && !isBlocked($0.id) }.prefix(50))
    }

    /// Whether the user wrote to someone.
    private func hasAnswered(_ address: LobbyAddress) -> Bool {
        messages.contains { $0.isOwn && $0.correspondent == address }
    }

    /// Nobody can fill the screen with windows, by writing from many computers or under many names from one.
    private func mayOpenWindow(for address: LobbyAddress) -> Bool {
        if hasAnswered(address) { return true }
        let unanswered = windows.filter { $0.isOpen }.compactMap { $0.correspondent?.address }.filter { !hasAnswered($0) }
        if unanswered.contains(where: { $0.node == address.node }) { return false }
        return isPeer(address.node) || unanswered.count { !isPeer($0.node) } < Self.maxStrangerWindows
    }

    /// They are counted apart. Those of messages stay silent while AfterTalk is in front, and must not keep a
    /// mention from being noticed.
    enum NotificationKind { case message, mention }

    /// Whether one more notification is not too many.
    func mayNotify(of kind: NotificationKind, now: ContinuousClock.Instant = .now) -> Bool {
        let recent = (notificationTimes[kind] ?? []).filter { now - $0 < .seconds(60) }
        guard recent.count < Self.maxNotificationsPerMinute else { return false }
        notificationTimes[kind] = recent + [now]
        return true
    }

    /// Sends a message to the person of a conversation.
    ///
    /// - Parameter about: The message that it answers.
    func send(
        _ text: String, _ styles: ChatStyles, about: LobbyQuote? = nil, to person: ChatCorrespondent, as nickname: String
    ) async throws {
        let parsed = ChatText.parse(text, styles)
        try await send(
            parsed.text, parsed.styles, kind: parsed.isAction ? .do : .say, about: about, to: person, as: nickname
        )
    }

    /// Chooses an emoji for a message, or takes it back.
    func react(_ emoji: String, to line: UInt32, of person: ChatCorrespondent, in window: ChatWindow) async throws {
        guard let quote = window.quote(ofLine: line).flatMap(window.lobbyQuote) else { throw ChatServerError.noLine }
        let isOn = !(ChatReaction.all(in: window.lines)[line] ?? []).contains { $0.emoji == emoji && $0.users.contains(1) }
        try await send(emoji, .plain, kind: isOn ? .react : .unreact, about: quote, to: person, as: window.nickname)
    }

    private func send(
        _ text: String, _ styles: ChatStyles, kind: ChatPostKind, about: LobbyQuote?, to person: ChatCorrespondent, as nickname: String
    ) async throws {
        guard let mail else { throw LobbyService.Problem.isOff }
        try await mail.send(
            text, styles: styles, to: LobbyPerson(name: person.name), at: person.address.node, named: person.node,
            as: LobbyPerson(name: nickname), kind: kind, about: about
        )
    }

    // MARK: - Blocking

    func isBlocked(_ computer: Data) -> Bool { blocks.contains { $0.node == computer } }

    /// Hides what comes from a computer, or shows it again.
    func setBlocked(_ isBlocked: Bool, _ computer: Data, name: String) {
        guard let mail else { return }
        Task { await mail.setBlocked(isBlocked, computer, name: name) }
    }
}
