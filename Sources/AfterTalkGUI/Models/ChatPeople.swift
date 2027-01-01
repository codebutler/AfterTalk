// ChatPeople.swift
// AfterTalkGUI
//
// The rows of the list of people in a chat window.

import AfterTalkChat
import Foundation

/// A row in the list of people: someone in the room, or the AfterTalk computer that they use.
@MainActor
struct ChatPersonRow: Equatable {
    enum Kind: Equatable {
        case person
        /// An AfterTalk computer, with the people who use it in the rows below.
        case computer
        /// Someone who uses the computer above.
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

    let kind: Kind
    let name: String
    /// More about this row, in the tooltip.
    var detail = ""
    /// The AfterTalk computer that this row is or belongs to, if it is another one in the Lobby.
    var computer: Computer?
    /// Who gets a message for this row: the one who uses AfterTalk there. Nobody can write to people at Macs
    /// behind it, whose program has no messages to one person.
    var correspondent: ChatCorrespondent?
    /// The nickname with which a message can call this person. `nil` for computers and the user.
    var nickname: String?
    /// Who this is, with the model of a vintage Mac. `nil` for computers and the user.
    var person: LobbyPerson?

    /// One row for each name, for a room without a tree.
    ///
    /// - Parameter user: The nickname of the user.
    static func list(_ people: [(name: String, isIdle: Bool)], user: String) -> [ChatPersonRow] {
        people.map { person in
            let name = EmojiPictures.readable(person.name)
            return ChatPersonRow(
                kind: .person, name: name + (person.isIdle ? idle : ""), detail: person.isIdle ? "\(name) \(idleDetail)" : "",
                nickname: person.name == user ? nil : person.name,
                person: person.name == user ? nil : LobbyPerson(name: person.name)
            )
        }
    }

    /// Not "away": that is who has left the Lobby.
    private static let idle = " (idle)"
    private static let idleDetail = "has not used the mouse or keyboard for \(Int(ChatRoomService.idleTime / 60)) minutes."

    /// The people in the Lobby under their AfterTalk computers, this one first. A computer with one person has
    /// a row of its own too: "Radia, Studio" would look like someone at a Mac called Studio.
    ///
    /// - Parameters:
    ///   - known: Who the user has a conversation with. Those who are not here come last.
    ///   - writers: Who wrote in the room lately. Those who are not here come last too, so that they can be
    ///     answered or blocked.
    static func tree(
        _ nodes: [LobbyNode], known: [ChatCorrespondent] = [], writers: [LobbyWriter] = []
    ) -> [ChatPersonRow] {
        let shown = EmojiPictures.readable
        let present = Set(nodes.filter { node in node.isBlocked || node.people.contains { $0.computer == nil } }.map(\.id))
        let away = known.filter { !present.contains($0.address.node) }.flatMap { person -> [ChatPersonRow] in
            let computer = ChatPersonRow.Computer(id: person.address.node, name: person.node, isHere: false)
            let (name, place) = (shown(person.name), shown(person.node))
            let detail = "\(name) is not in the Lobby now. A message waits up to seven days."
            return [
                ChatPersonRow(kind: .computer, name: "\(place), away", detail: detail, computer: computer, correspondent: person),
                ChatPersonRow(
                    kind: .member, name: name, detail: detail, computer: computer, correspondent: person,
                    person: LobbyPerson(name: person.name)
                ),
            ]
        }
        let listed = Set(nodes.map(\.id)).union(known.map(\.address.node))
        let gone = writers.filter { !listed.contains($0.id) }.flatMap { writer -> [ChatPersonRow] in
            let node = LobbyNode(id: writer.id, name: writer.name, isSelf: false, people: [writer.user ?? writer.person])
            let computer = ChatPersonRow.Computer(id: writer.id, name: writer.name, isHere: false)
            let user = writer.user.map { ChatCorrespondent(node: node, person: $0) }
            let people = [writer.user, writer.person == writer.user ? nil : writer.person].compactMap(\.self)
            let title = ChatPersonRow(
                kind: .computer, name: "\(shown(writer.name)), away",
                detail: "\(shown(writer.person.name)) wrote here and has left.", computer: computer, correspondent: user
            )
            return [title] + people.map { person in
                ChatPersonRow(
                    kind: .member, name: [person.name, person.computer].compactMap { $0.map(shown) }.joined(separator: ", "),
                    detail: "\(shown(person.name)) wrote here and has left.", computer: computer,
                    correspondent: person == writer.user ? user : nil, person: person
                )
            }
        }
        return (nodes.filter(\.isSelf) + nodes.filter { !$0.isSelf }).flatMap { node -> [ChatPersonRow] in
            let computer = node.isSelf ? nil : ChatPersonRow.Computer(id: node.id, name: node.name)
            let place = node.isSelf ? "this computer" : shown(node.name)
            if node.isBlocked {
                return [ChatPersonRow(kind: .computer, name: "\(place), blocked", detail: "You don't see what people on \(place) write.", computer: computer)]
            }
            let user = node.isSelf ? nil : node.people.first { $0.computer == nil }.map { ChatCorrespondent(node: node, person: $0) }
            let title = node.isSelf ? "This computer" : shown(node.name)
            return [ChatPersonRow(kind: .computer, name: title, detail: "\(title) runs AfterTalk. \(PlatinumForm.plural(node.people.count, "person", "people")) here.", computer: computer, correspondent: user)]
                + (node.people.filter { $0.computer == nil } + node.people.filter { $0.computer != nil }).map { person in
                    let (name, mac) = (shown(person.name), person.computer.map(shown))
                    let isIdle = node.idle.contains(person)
                    return ChatPersonRow(
                        kind: .member, name: [name + (isIdle ? idle : ""), mac].compactMap(\.self).joined(separator: ", "),
                        detail: "\(name) uses \(mac.map { "a \($0) behind \(place)" } ?? "AfterTalk on \(place)")."
                            + (isIdle ? " \(name) \(idleDetail)" : ""),
                        computer: computer, correspondent: person.computer == nil ? user : nil,
                        nickname: node.isSelf && person.computer == nil ? nil : person.name,
                        person: node.isSelf && person.computer == nil ? nil : person
                    )
                }
        } + away + gone
    }
}
