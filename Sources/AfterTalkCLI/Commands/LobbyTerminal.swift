// LobbyTerminal.swift
// AfterTalkCLI
//
// The chat Lobby in the terminal of `aft p2p run --join-lobby`.

import AfterTalkChat
import AppleTalkP2P
import ArgumentParser
import Foundation
import Utilities

/// Shows what people say in the Lobby, and sends what the person types there.
struct LobbyTerminal: Sendable {
    let manager: P2PManager
    let room: LobbyRoom
    let output: P2PRunOutput

    /// - Returns: What goes on until the person leaves. Cancel it then.
    func enter() async throws -> [Task<Void, Never>] {
        let lobby = manager.lobby
        try await room.enter()
        output.line("You are in the Lobby as \(ChatServerConfiguration.nickname(forComputer: await lobby.nodeName)). People beyond your own peers can see you and read what you write.")
        let updates = await lobby.updates()
        for line in await lobby.lines.suffix(20) { show(line) }
        let mail = await manager.lobbyMail.updates()
        for message in await manager.lobbyMail.messages.suffix(20) { await show(message) }
        return [
            Task { await follow(mail) },
            Task { await follow(updates) },
            Task { await readCommands() },
        ]
    }

    /// Shows the messages to and from single people.
    private func follow(_ mail: AsyncStream<LobbyMail.Update>) async {
        var steps: [LobbyStamp: LobbyTransfer.Step] = [:]
        for await update in mail {
            switch update {
            case .message(let message): await show(message)
            case .file(let id):
                // It also comes for each piece.
                guard let message = await manager.lobbyMail.message(id), let step = message.transfer?.step,
                      steps.updateValue(step, forKey: id) != step else { continue }
                await show(message)
            case .typing, .blocked: break
            }
        }
    }

    /// Shows what is said in the room, and tells a program who is there.
    private func follow(_ updates: AsyncStream<LobbyService.Update>) async {
        for await update in updates {
            switch update {
            case .line(let line): show(line)
            case .sealed: break
            case .people:
                let nodes = await manager.lobby.nodes
                output.event("lobby_people", [
                    "nodes": nodes.map { ["name": $0.name, "people": $0.people.map(\.name)] as [String: Any] },
                ])
            }
        }
    }

    private func readCommands() async {
        while let line = await TerminalHelpers.readLineAsync() {
            do {
                try await carryOut(line)
            } catch { complain(error) }
        }
    }

    private func show(_ line: LobbyLine) {
        output.event("lobby_line", [
            "name": line.person.name, "node": line.node, "text": line.text,
            "kind": line.kind.rawValue, "about": line.about?.text ?? "", "isOwn": line.isOwn,
        ])
        let time = line.date.formatted(date: .omitted, time: .shortened)
        let name = line.person.isUser(of: line.node) ? line.node : "\(line.person.name)/\(line.node)"
        output.line("[\(time)] " + line.kind.summary(of: line.text, by: name, about: line.about))
    }

    private func show(_ message: LobbyMessageToOne) async {
        guard message.guest == nil else { return }
        let isPeer = await manager.isLobbyPeer(message.correspondent.node)
        output.event("lobby_message", [
            "name": message.name, "node": message.node, "text": message.text,
            "kind": message.kind.rawValue, "about": message.about?.text ?? "", "isOwn": message.isOwn,
            "isPeer": isPeer, "file": message.transfer.map { ["state": $0.step.rawValue, "path": $0.path ?? ""] } ?? [:],
        ])
        let time = message.date.formatted(date: .omitted, time: .shortened)
        let person = LobbyPerson(name: message.name).isUser(of: message.node) ? message.node : "\(message.name)/\(message.node)"
        let writer = message.isOwn ? "You" : person
        output.line(
            "[\(time)] (\(message.isOwn ? "only to \(person)\(isPeer ? "" : ", not a peer")" : "only to you")) "
                + (message.file.map { "\(writer): \(Self.fileLine($0, message))" }
                    ?? message.kind.summary(of: message.text, by: writer, about: message.about))
        )
    }

    private static func url(_ path: String) -> URL { URL(fileURLWithPath: NSString(string: path).expandingTildeInPath) }

    /// A file in the messages, and what can be done with it.
    private static func fileLine(_ file: LobbyFile, _ message: LobbyMessageToOne) -> String {
        let computer = message.node.contains(" ") ? "\"\(message.node)\"" : message.node
        let state = switch message.transfer?.step {
        case .offered where !message.isOwn: "type \"/save \(computer)\" to get it, or \"/stop \(computer) \(message.text)\" to decline"
        case .offered, nil: "offered"
        case .accepted: "on its way"
        case .arrived: message.isOwn ? "delivered" : "saved as \(message.transfer?.path ?? "")"
        case .ended:
            switch message.transfer?.reason {
            case .declined: "declined"
            case .gone: "the file is not there any more, or has changed"
            case .notSaved: "could not be saved"
            case .withdrawn: message.isOwn ? "taken back" : "taken back by the sender"
            case .stopped, nil: "stopped"
            }
        }
        return "File \"\(message.text)\", \(SizeFormatter.formatLong(file.total)), \(state)"
    }

    /// Sends what was typed in the Lobby, or carries out a command that begins with a slash.
    private func carryOut(_ line: String) async throws {
        let words = LobbyCommand(line)
        switch words.name {
        case "trust":
            let name = try await manager.requestLink(toLobbyNodeNamed: words.computer)
            output.event("lobby_trust_requested", ["node": name])
            output.line("\(name) becomes a trusted peer once the person there agrees.")
        case "msg":
            try await manager.sendLobbyMessage(words.text, toNodeNamed: words.computer)
        case "send":
            guard !words.text.isEmpty else { throw ValidationError("Use /send with a computer and a file, such as /send Studio ~/Read Me") }
            try await manager.sendLobbyFile(Self.url(words.text), toNodeNamed: words.computer)
        case "save":
            _ = try await manager.saveLobbyFile(
                fromNodeNamed: words.computer, in: words.text.isEmpty ? PeerFiles.downloads : Self.url(words.text)
            )
        case "stop":
            _ = try await manager.stopLobbyFile(named: words.text.isEmpty ? nil : words.text, ofNodeNamed: words.computer)
        case "block", "unblock":
            let isBlocked = words.name == "block"
            let name = try await manager.setLobbyBlocked(isBlocked, nodeNamed: words.computer)
            output.event("lobby_blocked", ["node": name, "isBlocked": isBlocked])
            output.line(isBlocked ? "You no longer see what comes from \(name)." : "You see what comes from \(name) again.")
        case "picture":
            try await room.post(ChatPicture(path: NSString(string: words.computer).expandingTildeInPath))
        case "", "me":
            try await room.post(line.trimmingCharacters(in: .whitespaces))
        default:
            // A mistyped "/msg" must not go to everybody.
            throw ValidationError("There is no command \"/\(words.name)\" in the Lobby. Use /me, /picture, /msg, /send, /save, /stop, /trust, /block or /unblock.")
        }
    }
}
