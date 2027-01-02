// ChatTransfer.swift
// AfterTalkGUI
//
// The window of each file that a trusted peer and this computer send each other.

import AfterTalkChat
import Foundation
import SwiftImGui

/// The window of a file that is offered or on its way.
@MainActor
final class ChatTransfer: Identifiable {
    nonisolated let id = UUID()
    let person: ChatCorrespondent
    @State var file: ChatFile
    /// Why the last try to save it failed.
    @State var problem: String = ""
    @State var isOpen: Bool = true
    /// Opens the question whether to stop it at the next frame.
    @State var asksToStop: Bool = false

    init(_ file: ChatFile, with person: ChatCorrespondent) {
        self.person = person
        self.file = file
    }

    var windowID: String { "###chat_transfer_\(id.uuidString)" }
    var windowTitle: String { "File \(file.isOwn ? "to" : "from") \(EmojiPictures.readable(person.node))" }

    /// Closes the window, after a question while the file is still offered or on its way.
    func close() {
        if file.canStop { asksToStop = true } else { isOpen = false }
    }

    /// What the button that ends it is called, in the window and in the question.
    var stopTitle: String {
        guard file.transfer.step == .offered else { return "Stop" }
        return file.isOwn ? "Take Back" : "Decline"
    }

    var question: (message: String, detail: String) {
        let name = EmojiPictures.readable(file.file.name), computer = EmojiPictures.readable(person.node)
        let later = "You can still save it later from the conversation."
        return switch (file.transfer.step, file.isOwn) {
        case (.offered, true): ("Take back \"\(name)\"?", "\(computer) has not answered yet.")
        case (.offered, false): ("Decline \"\(name)\"?", later)
        case (_, true): ("Stop sending \"\(name)\"?", "\(computer) will not get the file.")
        case (_, false): ("Stop saving \"\(name)\"?", later)
        }
    }
}

extension ChatRoomService {
    /// Offers that nobody has answered open this many windows. The conversation shows the others.
    static let maxOfferWindows = 10

    var openTransfers: [ChatTransfer] { transfers.filter { $0.isOpen && !isBlocked($0.person.address.node) } }

    /// Opens a window for each of these files that is offered or on its way, and has none yet.
    /// - Returns: Whether the last one has a window.
    @discardableResult
    func showTransfers(of messages: [LobbyMessageToOne]) -> Bool {
        var isShown = false
        for message in messages where message.guest == nil {
            guard let file = file(of: message), file.canStop else { continue }
            isShown = transfers.contains { $0.file.id == file.id }
            guard !isShown else { continue }
            if !file.isOwn, file.transfer.step == .offered {
                let waiting = transfers.count { $0.isOpen && !$0.file.isOwn && $0.file.transfer.step == .offered }
                guard waiting < Self.maxOfferWindows else { continue }
            }
            transfers.append(ChatTransfer(file, with: ChatCorrespondent(message)))
            isShown = true
        }
        return isShown
    }

    /// Shows how far the files are. A window closes by itself when its file is there, or when the user here ended it.
    func updateTransfers() {
        for transfer in transfers {
            guard let file = messages.first(where: { $0.id == transfer.file.id }).flatMap({ file(of: $0) }) else {
                transfer.isOpen = false
                continue
            }
            let wasRunning = transfer.file.canStop
            transfer.file = file
            if wasRunning, !file.canStop, file.transfer.step == .arrived || file.wasEndedHere { transfer.isOpen = false }
        }
        removeClosedTransfers()
    }

    /// One that was closed while its file had not ended yet is kept until then, so that it does not open again.
    func removeClosedTransfers() {
        let isOver = { (transfer: ChatTransfer) in
            !transfer.isOpen && !(transfer.file.canStop && self.messages.contains { $0.id == transfer.file.id })
        }
        if transfers.contains(where: isOver) { transfers.removeAll(where: isOver) }
    }

    /// Saves a file that was offered, and shows how far it is.
    func save(_ file: ChatFile, from person: ChatCorrespondent) {
        let transfer = transfers.first { $0.file.id == file.id } ?? ChatTransfer(file, with: person)
        if !transfers.contains(where: { $0 === transfer }) { transfers.append(transfer) }
        transfer.isOpen = true
        transfer.problem = ""
        Task {
            do {
                try await acceptFile(file.id)
            } catch {
                transfer.problem = "Not saved: \(Self.message(error))"
            }
        }
    }

    func stop(_ file: ChatFile) {
        transfers.first { $0.file.id == file.id }?.isOpen = false
        Task { [stopFile] in await stopFile(file.id) }
    }
}
