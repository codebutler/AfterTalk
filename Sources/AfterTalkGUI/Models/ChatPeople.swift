// ChatPeople.swift
// AfterTalkGUI
//
// The rows of the list of people in a chat window.

import AfterTalkChat
import AfterTalkClient
import Foundation

extension ChatSession {
    /// The model of the Mac that someone uses. `nil` for the user of this computer.
    var macModel: String? {
        guard node != nil else { return nil }
        if !login.machineName.isEmpty { return login.machineName }
        return Int32(exactly: login.machine).flatMap(VintageHardwareIconCatalog.machineName) ?? "Macintosh"
    }
}

/// A row in the list of people: someone in the room, or the AfterTalk computer that they use.
@MainActor
struct ChatPersonRow: Equatable {
    enum Kind: Equatable {
        case person
        /// An AfterTalk computer and who uses it, with the people at Macs behind it in the rows below.
        case computer
        /// Someone behind the computer above.
        case member
    }

    /// An AfterTalk computer of someone else in the Lobby.
    struct Computer: Equatable {
        /// The Lobby ID.
        let id: Data
        let name: String
        /// Whether someone there is in the Lobby now. Messages and trust requests wait for who is away.
        var isHere = true
    }

    enum Presence: Equatable {
        case here
        /// Has not used the mouse or keyboard for a while.
        case idle
        /// Has left the Lobby.
        case away
        case blocked
    }

    let kind: Kind
    /// The name alone, as the list draws it.
    let title: String
    /// The model of the Mac that someone uses.
    var device: String?
    var presence = Presence.here
    /// Whether this row is the computer of the user.
    var isThisComputer = false
    /// More about this row, in the tooltip.
    var detail = ""
    /// The AfterTalk computer that this row is or belongs to, if it is another one in the Lobby.
    var computer: Computer?
    /// Who gets a message for this row: the one who uses AfterTalk there. Nobody can write to people at Macs
    /// behind it, whose program has no messages to one person.
    var correspondent: ChatCorrespondent?
    /// The nickname with which a message can call this person. `nil` for the user, and for computers
    /// without anyone at them.
    var nickname: String?
    /// Who this is, with the model of a vintage Mac. `nil` for computers and the user.
    var person: LobbyPerson?
    /// AfterTalk Room §4 addresses one running program, even when two use the same nickname.
    var recipient: UInt32?

    static func room(_ people: [RoomPerson]) -> [ChatPersonRow] {
        people.filter { $0.id != 0 }.map { person in
            let device = person.machine.isEmpty || person.machine == ChatClient.machineName ? nil : shown(person.machine)
            return ChatPersonRow(
                kind: .person, title: shown(person.name), device: device, presence: person.isIdle ? .idle : .here,
                nickname: person.isMe ? nil : person.name, person: person.isMe ? nil : LobbyPerson(name: person.name),
                recipient: person.takesDirectMessages && !person.isMe ? person.id : nil
            )
        }
    }

    /// An ID for each row that stays the same while others come and go, and while its person is idle.
    static func ids(of rows: [ChatPersonRow]) -> [String] {
        var seen: [String: Int] = [:]
        return rows.map { row in
            if let recipient = row.recipient { return "room-\(recipient)" }
            let node = row.isThisComputer ? "this" : row.computer.map { $0.id.base64EncodedString() } ?? ""
            let id = [node, row.kind == .computer ? "computer" : row.title, row.device ?? ""].joined(separator: "\n")
            seen[id, default: 0] += 1
            return "\(id)\n\(seen[id] ?? 0)"
        }
    }

    /// The whole row as one line of text.
    var name: String {
        let end = switch presence {
        case .idle: " (idle)"
        case .away: kind == .computer ? ", away" : ""
        case .blocked: ", blocked"
        case .here: ""
        }
        return title + (isThisComputer ? ", this computer" : "") + end + (device.map { ", \($0)" } ?? "")
    }

    /// One row for each name, for a room without a tree.
    ///
    /// - Parameter user: The nickname of the user.
    static func list(_ people: [(name: String, device: String?, isIdle: Bool)], user: String) -> [ChatPersonRow] {
        people.map { person in
            let name = EmojiPictures.readable(person.name)
            return ChatPersonRow(
                kind: .person, title: name, device: person.device.map(shown), presence: person.isIdle ? .idle : .here,
                detail: person.isIdle ? "\(name) \(idleDetail)" : "",
                nickname: person.name == user ? nil : person.name,
                person: person.name == user ? nil : LobbyPerson(name: person.name)
            )
        }
    }

    private static let idleDetail = "has not used the mouse or keyboard for \(Int(ChatRoomService.idleTime / 60)) minutes."

    /// The people in the Lobby under their AfterTalk computers, this one first. Who uses AfterTalk has the name of
    /// the computer, so its row stands for both: below it are only the people at Macs behind it. "Away" means that
    /// nobody is at the computer itself.
    ///
    /// - Parameters:
    ///   - known: Who the user has a conversation with. Those whose computers are not here come last.
    ///   - writers: Who wrote in the room lately. Those who are not here come last too, so that they can be
    ///     answered or blocked.
    static func tree(
        _ nodes: [LobbyNode], known: [ChatCorrespondent] = [], writers: [LobbyWriter] = []
    ) -> [ChatPersonRow] {
        let present = Set(nodes.map(\.id))
        let away = known.filter { !present.contains($0.address.node) }.flatMap { person in
            awayRows(
                person, title: shown(person.node), computer: Computer(id: person.address.node, name: person.node, isHere: false)
            )
        }
        let listed = Set(nodes.map(\.id)).union(known.map(\.address.node))
        let gone = writers.filter { !listed.contains($0.id) }.flatMap { writer -> [ChatPersonRow] in
            let node = LobbyNode(id: writer.id, name: writer.name, isSelf: false, people: [])
            let computer = Computer(id: writer.id, name: writer.name, isHere: false)
            let user = writer.user.map { ChatCorrespondent(node: node, person: $0) }
            let others = [writer.user, writer.person == writer.user ? nil : writer.person].compactMap(\.self)
                .filter { !$0.isUser(of: writer.name) }
            let heading = ChatPersonRow(
                kind: .computer, title: shown(writer.name), presence: .away,
                detail: "\(shown((others.last ?? writer.person).name)) wrote here and has left.", computer: computer, correspondent: user
            )
            return [heading] + others.map { person in
                ChatPersonRow(
                    kind: .member, title: shown(person.name), device: person.computer.map(shown), presence: .away,
                    detail: "\(shown(person.name)) wrote here and has left.", computer: computer,
                    correspondent: person == writer.user ? user : nil, person: person
                )
            }
        }
        return (nodes.filter(\.isSelf) + nodes.filter { !$0.isSelf }).flatMap { node -> [ChatPersonRow] in
            let name = shown(node.name)
            var computer = node.isSelf ? nil : Computer(id: node.id, name: node.name)
            if node.isBlocked {
                return [ChatPersonRow(kind: .computer, title: name, presence: .blocked, detail: "You don't see what people on \(name) write.", computer: computer)]
            }
            let user = node.people.first { $0.computer == nil }
            let isIdle = user.map(node.idle.contains) ?? false
            let correspondent = node.isSelf ? nil : user.map { ChatCorrespondent(node: node, person: $0) }
            let macs = node.people.filter { $0.computer != nil }
            let behind = macs.isEmpty ? "" : " \(PlatinumForm.plural(macs.count, "person", "people")) at Macs on its network."
            var rows: [ChatPersonRow]
            if node.isSelf {
                rows = [ChatPersonRow(
                    kind: .computer, title: name, presence: isIdle ? .idle : .here, isThisComputer: true,
                    detail: "This is how others see you.\(behind)"
                )]
            } else if user != nil {
                rows = [ChatPersonRow(
                    kind: .computer, title: name, presence: isIdle ? .idle : .here,
                    detail: "\(name) runs AfterTalk.\(behind)" + (isIdle ? " Its user \(idleDetail)" : ""), computer: computer,
                    correspondent: correspondent, nickname: user?.name
                )]
            } else {
                computer?.isHere = false
                let person = known.first { $0.address.node == node.id }
                rows = person.map { awayRows($0, title: name, computer: computer) } ?? [ChatPersonRow(
                    kind: .computer, title: name, presence: .away, detail: "Nobody at \(name) is in the Lobby now.\(behind)", computer: computer
                )]
            }
            // Only programs that are not like ours have someone with another name here.
            if let user, !user.isUser(of: node.name) {
                rows.append(ChatPersonRow(
                    kind: .member, title: shown(user.name), presence: isIdle ? .idle : .here,
                    detail: "\(shown(user.name)) uses AfterTalk on \(name).",
                    computer: computer, correspondent: correspondent, nickname: node.isSelf ? nil : user.name,
                    person: node.isSelf ? nil : user
                ))
            }
            return rows + macs.map { person in
                let (who, mac) = (shown(person.name), shown(person.computer ?? ""))
                let isIdle = node.idle.contains(person)
                return ChatPersonRow(
                    kind: .member, title: who, device: mac, presence: isIdle ? .idle : .here,
                    detail: "\(who) uses a \(mac) behind \(node.isSelf ? "this computer" : name)."
                        + (isIdle ? " \(who) \(idleDetail)" : ""),
                    computer: computer, nickname: person.name, person: person
                )
            }
        } + away + gone
    }

    /// Someone who gets a message when they come back.
    private static func awayRows(_ person: ChatCorrespondent, title: String, computer: Computer?) -> [ChatPersonRow] {
        let name = shown(person.name), isUser = LobbyPerson(name: person.name).isUser(of: person.node)
        let detail = "\(isUser ? title : name) is not in the Lobby now. A message waits up to seven days."
        let heading = ChatPersonRow(kind: .computer, title: title, presence: .away, detail: detail, computer: computer, correspondent: person)
        return isUser ? [heading] : [
            heading, ChatPersonRow(
                kind: .member, title: name, presence: .away, detail: detail, computer: computer, correspondent: person,
                person: LobbyPerson(name: person.name)
            ),
        ]
    }

    private static func shown(_ name: String) -> String { EmojiPictures.readable(name) }
}
