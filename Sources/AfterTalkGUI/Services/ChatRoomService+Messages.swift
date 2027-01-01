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
                let (messages, blocks) = (await mail.messages, await mail.blocks)
                guard let self, !Task.isCancelled else { return }
                (self.messages, self.blocks) = (messages, blocks)
                switch update {
                case .message(let message): show(message)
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

    private func conversation(with address: LobbyAddress) -> ChatWindow? {
        windows.first { $0.isOpen && $0.correspondent?.address == address }
    }

    func showConversation(in window: ChatWindow) {
        guard let address = window.correspondent?.address else { return }
        let lines = messages.filter { $0.guest == nil && $0.correspondent == address }.enumerated().map { index, message in
            ChatLine(
                id: UInt32(index + 1), date: message.date, event: message.isAction ? .action : .message,
                user: message.isOwn ? 1 : 2, nickname: message.isOwn ? window.nickname : message.name,
                text: message.text, styles: message.styles
            )
        }
        window.show(lines, people: [])
    }

    private func show(_ message: LobbyMessageToOne) {
        guard message.guest == nil else { return }
        if let window = conversation(with: message.correspondent) {
            showConversation(in: window)
        } else {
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
        if !message.isOwn, mayNotify(of: .message) {
            PlatformBridge.postBackgroundNotification(title: message.name, body: message.text)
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
    func send(_ text: String, _ styles: ChatStyles, to person: ChatCorrespondent, as nickname: String) async throws {
        guard let mail else { throw LobbyService.Problem.isOff }
        let parsed = ChatText.parse(text, styles)
        try await mail.send(
            parsed.text, styles: parsed.styles, to: LobbyPerson(name: person.name), at: person.address.node, named: person.node,
            as: LobbyPerson(name: nickname), isAction: parsed.isAction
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
