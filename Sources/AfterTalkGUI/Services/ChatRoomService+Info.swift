// ChatRoomService+Info.swift
// AfterTalkGUI
//
// What is known about someone in a chat room, or about their computer, for Get Info.

import AfterTalkChat
import AppleTalkP2P
import AfterTalkClient
import Foundation
import SwiftImGui

/// An open Get Info window of a person or a computer in a chat room.
@MainActor
final class ChatInfo: Identifiable {
    enum LinkRequest: Equatable {
        case none, sending, sent
        case failed(String)
    }

    nonisolated let id = UUID()
    /// The person, or the computer if this is about one.
    let name: String
    let isComputer: Bool
    /// The AfterTalk computer that the person uses, or to which their Mac is connected. `nil` for this one, and in rooms
    /// that are not shared with other AfterTalk computers.
    let computer: ChatPersonRow.Computer?
    /// The model of a vintage Mac.
    let mac: String?
    /// Labels and values that stay the same while the window is open.
    let facts: [Fact]
    /// Whether this is about this computer, or someone at it or behind it, in the Lobby.
    let isHere: Bool
    /// The name that a trust request or a message gets.
    let nickname: String

    struct Fact: Equatable {
        let label: String
        let value: String
    }

    @State var isOpen: Bool = true
    /// Who gets a message. At a computer, someone may join AfterTalk's chat while the window is open.
    @State var correspondent: ChatCorrespondent?
    @State var asksLink: Bool = false
    @State var linkRequest: LinkRequest = .none
    /// The selections in the IDs.
    let (peerIDText, lobbyIDText) = (SelectableTextState(), SelectableTextState())

    var windowID: String { "###chat_info_\(id.uuidString)" }
    var windowTitle: String { "\(EmojiPictures.readable(name)) Info" }

    /// - Parameter room: The state of the room, if this computer runs it. Only then is more known about its Macs.
    init(_ row: ChatPersonRow, in window: ChatWindow, room: ChatServerSnapshot?) {
        let shown = EmojiPictures.readable
        isComputer = row.kind == .computer
        computer = row.computer
        correspondent = row.correspondent
        isHere = window.isLobby && row.computer == nil
        nickname = window.nickname
        let person = row.person?.name ?? window.nickname
        let place = row.computer?.name ?? window.computerName ?? "This computer"
        name = isComputer ? place : person

        // The Macs of other computers only tell their model.
        let session = isComputer || row.computer != nil ? nil : room.flatMap { room in
            let user = room.users.first { $0.guest == nil && $0.nickname == person }
            return room.sessions.first { $0.user == user?.id && $0.node != nil }
        }
        let model = session.map(Self.model) ?? row.person?.computer
        // Who joined with AfterTalk itself, such as with `aft chat`, is at no vintage Mac.
        let mac = model == ChatClient.machineName ? nil : model
        self.mac = mac
        var facts = [Fact(label: "Kind:", value: isComputer ? "Computer with AfterTalk" : mac != nil ? "Person at a vintage Mac" : "Person")]
        if let mac { facts.append(Fact(label: "Mac:", value: shown(mac))) }
        if let system = session?.login.systemVersion { facts.append(Fact(label: "System:", value: "Mac OS \(system)")) }
        if let node = session?.node { facts.append(Fact(label: "Address:", value: "\(node.network).\(node.node)")) }
        if !window.isLobby {
            facts.append(Fact(label: "Room:", value: shown(window.title)))
        } else if !isComputer {
            facts.append(Fact(label: model == nil ? "Computer:" : "Connected to:", value: shown(place)))
        }
        self.facts = facts
    }

    /// The model of the Mac of a session.
    static func model(of session: ChatSession) -> String {
        let login = session.login
        if !login.machineName.isEmpty { return login.machineName }
        return Int32(exactly: login.machine).flatMap(VintageHardwareIconCatalog.machineName) ?? "Unknown"
    }
}

extension ChatRoomService {
    /// The two IDs of a computer in the Lobby, as 64 hex digits. Strangers never learn the Peer ID.
    struct ComputerIDs: Equatable {
        var peerID: String?
        var lobbyID: String?
    }

    /// Opens the information about a row of the list of people, or brings its window to the front.
    func showInfo(about row: ChatPersonRow, in window: ChatWindow) {
        let info = ChatInfo(row, in: window, room: window.isOwn ? snapshot : window.snapshot)
        let same = infos.first { old in
            old.isOpen && old.name == info.name && old.isComputer == info.isComputer
                && old.computer?.id == info.computer?.id && old.facts == info.facts
        }
        if let same { same.correspondent = info.correspondent } else { infos.append(info) }
        SetWindowFocus.now((same ?? info).windowID)
    }

    /// The IDs that tell one computer from another with the same name.
    func ids(for info: ChatInfo) -> ComputerIDs {
        if info.isHere { return ownIDs() }
        guard let computer = info.computer else { return ComputerIDs() }
        if let peerID = peerID(computer.id) { return ComputerIDs(peerID: peerID) }
        return ComputerIDs(lobbyID: computer.id.p2pHexString)
    }

    /// Whether the computer of an information window is a peer. `nil` where that is not a question.
    func status(of info: ChatInfo) -> String? {
        guard let computer = info.computer else { return nil }
        if isBlocked(computer.id) { return "Blocked" }
        if isPeer(computer.id) { return "Trusted peer" }
        return switch info.linkRequest {
        case .none: "Not a trusted peer"
        case .sending: "Not a trusted peer, asking..."
        case .sent: "Not a trusted peer, waiting for the person there to agree"
        case .failed(let reason): "Not a trusted peer, not asked: \(reason)"
        }
    }

    /// Asks the computer of an information window to become a trusted peer.
    func askToLink(from info: ChatInfo) {
        guard let computer = info.computer else { return }
        info.linkRequest = .sending
        Task {
            do {
                try await requestLink(computer.id, info.nickname)
                info.linkRequest = .sent
            } catch {
                info.linkRequest = .failed(Self.message(error))
            }
        }
    }
}
