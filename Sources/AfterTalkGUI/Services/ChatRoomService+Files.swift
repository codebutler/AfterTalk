// ChatRoomService+Files.swift
// AfterTalkGUI
//
// Files in a conversation with a trusted peer: offering one, and answering an offer.

import AfterTalkChat
import Foundation
import Utilities

/// A file in a conversation.
struct ChatFile: Equatable {
    /// Of the offer.
    let id: LobbyStamp
    let file: LobbyFile
    let transfer: LobbyTransfer
    let isOwn: Bool
    /// Bytes that are there, while it is on its way.
    var progress: Int64?
    /// It was accepted, and other files of the same peer come first.
    var isWaiting = false
    /// What is left, once it can be told.
    var secondsLeft: TimeInterval?

    init?(_ message: LobbyMessageToOne) {
        guard let file = message.file, let transfer = message.transfer else { return nil }
        (id, self.file, self.transfer, isOwn) = (message.id, file, transfer, message.isOwn)
    }

    /// The recipient can take it, also after it went wrong.
    var canSave: Bool { !isOwn && (transfer.step == .offered || transfer.step == .ended && transfer.reason != .gone && transfer.reason != .withdrawn) }
    var canStop: Bool { transfer.step == .offered || transfer.step == .accepted }
    /// The user of this computer ended it.
    var wasEndedHere: Bool {
        transfer.step == .ended && (isOwn ? transfer.reason == .withdrawn : transfer.reason == .declined || transfer.reason == .stopped)
    }
    /// Where it is on this computer.
    var savedFile: URL? { !isOwn && transfer.step == .arrived ? transfer.path.map { URL(fileURLWithPath: $0) } : nil }

    /// Its size and how far it is, as the conversation shows it after the name.
    @MainActor var state: String {
        let state = switch transfer.step {
        case .offered: isOwn ? "waiting for an answer" : "not saved yet"
        case .accepted: isOwn ? "on its way" : "being saved"
        case .arrived: isOwn ? "delivered" : "saved in \(savedFile?.deletingLastPathComponent().lastPathComponent ?? "")"
        case .ended:
            switch transfer.reason {
            case .declined: "declined"
            case .gone: isOwn ? "moved or changed, so it was not sent" : "not available any more"
            case .notSaved: "could not be saved"
            case .withdrawn: isOwn ? "taken back" : "taken back by the sender"
            case .stopped, nil: "stopped"
            }
        }
        return "\(Formatters.formatSize(file.total)), \(state)"
    }

    /// How far it is, in one line.
    @MainActor var progressLine: String {
        guard let progress else {
            return isWaiting ? "Waiting for other files to arrive." : "It goes on when both computers are connected."
        }
        if progress == file.total { return "Checking the file..." }
        let line = "\(Formatters.formatSize(progress)) of \(Formatters.formatSize(file.total))"
        guard let secondsLeft else { return line }
        let minutes = Int((secondsLeft / 60).rounded(.up))
        return line + ", " + (secondsLeft < 60 ? "less than a minute" : "about \(PlatinumForm.plural(minutes, "minute"))") + " left"
    }
}

extension ChatRoomService {
    /// Whether the person of a window can get files: they must be a trusted peer, and not at a Mac behind it.
    func canSendFiles(in window: ChatWindow) -> Bool {
        guard !PlatformBridge.isBrowserHosted, let person = window.correspondent, person.address.guest == nil else { return false }
        return isPeer(person.address.node) && !isBlocked(person.address.node)
    }

    func chooseFile(for window: ChatWindow) {
        PlatformBridge.chooseOpenURLsAsync(title: "Send File", prompt: "Send") { [self] urls in offerFiles(urls, in: window) }
    }

    /// Offers files that were chosen or dropped.
    func offerFiles(_ urls: [URL], in window: ChatWindow) {
        guard let person = window.correspondent, !urls.isEmpty else { return }
        guard canSendFiles(in: window) else {
            window.notice = "Files can only be sent to trusted peers."
            return
        }
        window.notice = ""
        Task {
            for url in urls {
                do {
                    try await sendFile(url, person, window.nickname)
                } catch {
                    window.notice = "Not sent: \(Self.message(error))"
                }
            }
        }
    }

    /// Opens a conversation with a trusted peer about two files: one is being saved, the other was just offered.
    func openDemoFiles() {
        openDemoConversation()
        guard let window = windows.first, let person = window.correspondent else { return }
        let now = Int64(Date().timeIntervalSince1970 * 1_000)
        peerID = { _ in "demo" }
        func message(_ number: UInt32, _ text: String, isOwn: Bool = false, size: Int64? = nil, _ step: LobbyTransfer.Step = .offered) -> LobbyMessageToOne {
            LobbyMessageToOne(
                id: LobbyStamp(time: now - Int64(9 - number) * 60_000, run: LobbyRun(author: Data([isOwn ? 1 : 2]), number: 1), number: number),
                correspondent: person.address, name: person.name, node: person.node, guest: nil, isOwn: isOwn, text: text,
                file: size.map { LobbyFile(name: text, size: $0, resourceSize: 0, digest: Data(count: 32)) },
                transfer: size.map { _ in LobbyTransfer(step, path: "/Users/workshop/Downloads/\(text)") }
            )
        }
        messages = [
            message(1, "Do you still have the photos from the workshop?"),
            message(2, "I do. Here they are.", isOwn: true),
            message(3, "Workshop Photos.sit", isOwn: true, size: 18_400_000, .arrived),
            message(4, "Thanks! And these are for you."),
            message(5, "HyperCard Stacks.sit", size: 42_100_000, .accepted),
            message(6, "ReadMe", size: 5_300),
        ]
        fileProgress = [messages[4].id: 26_500_000]
        fileStarts = [messages[4].id: (.now - .seconds(64), 0)]
        showConversation(in: window)
    }

    /// The files of a conversation, by the number of their line.
    func files(in window: ChatWindow, of messages: [LobbyMessageToOne]) -> [UInt32: ChatFile] {
        var files: [UInt32: ChatFile] = [:]
        for message in messages { files[window.number(of: message.id)] = file(of: message) }
        return files
    }

    /// The file of a message, and how far it is.
    func file(of message: LobbyMessageToOne) -> ChatFile? {
        guard var file = ChatFile(message) else { return nil }
        guard let progress = fileProgress[message.id] else {
            fileStarts[message.id] = nil
            // Files that come have progress only while the two computers are connected.
            file.isWaiting = !file.isOwn && file.transfer.step == .accepted && messages.contains {
                !$0.isOwn && $0.correspondent.node == message.correspondent.node && fileProgress[$0.id] != nil
            }
            return file
        }
        file.progress = progress
        // Counted from when it began to move, which can be far into the file.
        let start = fileStarts[message.id] ?? (.now, progress)
        fileStarts[message.id] = start
        let seconds = (ContinuousClock.now - start.time) / .seconds(1)
        if seconds > 2, progress > start.bytes {
            file.secondsLeft = Double(file.file.total - progress) * seconds / Double(progress - start.bytes)
        }
        return file
    }
}
