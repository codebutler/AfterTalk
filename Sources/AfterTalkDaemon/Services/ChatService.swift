// ChatService.swift
// AfterTalkDaemon

#if !os(WASI)

public import AfterTalkChat
import AFPSession
import Foundation
public import AppleTalkP2P

/// A chat room that classic Macs join with GlobalTalk Chat.
final class ChatService: ManagedService {
    static let kind = DaemonServiceKind.chat
    static let fileParameters = ["picture"]

    let id: String
    private let server: ChatServer

    init(_ start: ServiceStart, parts: inout ServiceParts) async throws {
        var (config, transport) = try DaemonServiceConfigParser.parseChat(start.config)
        config.computerName = start.computerName
        let server = ChatServer(on: try start.networks(transport), configuration: config)
        parts.add { await server.stop() }
        try await server.start()
        id = start.id
        self.server = server
    }

    func status() async -> DaemonValue {
        DaemonServiceSnapshots.encodeChatSnapshot(await server.snapshot(), serviceID: id)
    }

    func perform(_ action: ServiceAction) async throws -> DaemonValue? {
        try await ChatRoomActions.perform(action.name, action.params, on: server).map(answer)
    }
}

/// The actions of any chat room, also of the one that the desktop app opened.
public enum ChatRoomActions {
    /// Carries out one action.
    ///
    /// - Returns: The answer without the ID of the service, or `nil` for an unknown action.
    public static func perform(
        _ name: String, _ params: [String: DaemonValue], on server: ChatServer
    ) async throws -> [String: DaemonValue]? {
        switch name {
        case "list_messages":
            let after = try DaemonServiceConfigParser.optionalInteger(params["after"], "after") as UInt32? ?? 0
            let limit = try DaemonServiceConfigParser.integer(params["limit"], "limit", default: 100, in: 1...500)
            let lines = await server.snapshot().lines.filter { $0.id > after }.suffix(limit)
            return ["messages": .array(lines.map(DaemonServiceSnapshots.encodeChatLine))]
        case "send_message":
            let answered = try DaemonServiceConfigParser.optionalInteger(params["reply_to"], "reply_to") as UInt32?
            let line = try DaemonServiceConfigParser.optionalInteger(params["react_to"], "react_to") as UInt32?
            if let path = params["picture"] {
                guard params["text"] == nil, params["runs"] == nil, line == nil else {
                    throw DaemonError.invalidArgument("A 'picture' goes alone, or with 'reply_to'.")
                }
                guard let path = path.stringValue, !path.isEmpty else { throw DaemonError.invalidArgument("'picture' must be the path of a file.") }
                do {
                    try await server.visit(showing: ChatPicture(path: path), about: answered ?? 0)
                } catch let error as ChatServerError {
                    throw DaemonError.invalidArgument(error.localizedDescription)
                }
                return ["sent": .bool(true)]
            }
            let (text, styles) = try message(in: params)
            guard answered == nil || line == nil else {
                throw DaemonError.invalidArgument("Use either 'reply_to' or 'react_to', not both.")
            }
            do {
                if let line {
                    try await server.visit(reacting: text, to: line)
                } else {
                    try await server.visit(saying: text, styles: styles, about: answered ?? 0)
                }
            } catch let error as ChatServerError {
                throw DaemonError.invalidArgument(error.localizedDescription)
            }
            return ["sent": .bool(true)]
        default: return nil
        }
    }

    /// The message to send: a plain `text`, or `runs` with styles as `list_messages` shows them.
    private static func message(in params: [String: DaemonValue]) throws -> (String, ChatStyles) {
        guard let value = params["runs"] else {
            guard let text = params["text"]?.stringValue else {
                throw DaemonError.invalidArgument("'text' or 'runs' is required for send_message.")
            }
            return (text, .plain)
        }
        guard params["text"] == nil else { throw DaemonError.invalidArgument("Use either 'text' or 'runs', not both.") }
        guard let values = value.arrayValue else { throw DaemonError.invalidArgument("'runs' must be a list.") }
        let runs = try values.map { value in
            guard let fields = value.objectValue, let text = fields["text"]?.stringValue else {
                throw DaemonError.invalidArgument("Each of 'runs' needs a 'text'.")
            }
            var style = ChatStyle.plain
            for (name, one) in ChatStyle.names {
                guard let isOn = fields[name] else { continue }
                guard let isOn = isOn.boolValue else { throw DaemonError.invalidArgument("'\(name)' must be true or false.") }
                if isOn { style.insert(one) }
            }
            if let name = fields["color"] {
                guard let color = name.stringValue.flatMap(ChatColor.init(name:)) else {
                    throw DaemonError.invalidArgument(
                        "'color' must be one of \(ChatColor.allCases.map(\.name).joined(separator: ", "))."
                    )
                }
                style = style.with(color)
            }
            return ChatRun(text, style)
        }
        return (runs.map(\.text).joined(), ChatStyles(runs))
    }

    /// Carries out one action in the Lobby that trusted peers share. `request_trust` asks a computer there to
    /// become a trusted peer. `send_message`
    /// with a `computer` and `list_messages` with `private` are for messages to one person. `block` hides
    /// what comes from a computer.
    public static func perform(
        _ name: String, _ params: [String: DaemonValue], inLobbyOf manager: P2PManager
    ) async throws -> [String: DaemonValue]? {
        guard let server = await manager.lobbyRoom?.server else {
            throw DaemonError.invalidArgument("The Lobby is turned off, or the connection to peers is.")
        }
        let computer = params["computer"]?.stringValue
        // Otherwise a message that is meant for one person would go to everybody.
        if params["computer"] != nil, computer == nil {
            throw DaemonError.invalidArgument("'computer' must be a text. Leave it out to write to the whole room.")
        }
        do {
            switch name {
            case "list_messages" where params["private"]?.boolValue == true:
                let limit = try DaemonServiceConfigParser.integer(params["limit"], "limit", default: 100, in: 1...500)
                var id: Data?
                if let computer {
                    id = try await manager.lobbyID(ofMessagesFrom: computer)
                    if id == nil { return ["messages": .array([])] }
                }
                let messages = await manager.lobbyMail.messages.filter { [id] message in
                    message.guest == nil && (id == nil || message.correspondent.node == id)
                }
                return ["messages": .array(messages.suffix(limit).map(DaemonServiceSnapshots.encodeLobbyMessage))]
            case "send_message" where computer != nil:
                guard params["reply_to"] == nil, params["react_to"] == nil else {
                    throw DaemonError.invalidArgument("'reply_to' and 'react_to' are only for messages to the whole room.")
                }
                if let path = params["file"] {
                    guard params["text"] == nil, params["runs"] == nil, let path = path.stringValue, !path.isEmpty else {
                        throw DaemonError.invalidArgument("'file' must be the path of a file, and goes alone.")
                    }
                    let message = try await manager.sendLobbyFile(
                        URL(fileURLWithPath: NSString(string: path).expandingTildeInPath), toNodeNamed: computer ?? ""
                    )
                    return [
                        "offered": .bool(true), "file": .string(message.text), "to": .string(message.name),
                        "computer": .string(message.node),
                    ]
                }
                let (text, styles) = try message(in: params)
                let message = try await manager.sendLobbyMessage(text, styles: styles, toNodeNamed: computer ?? "")
                return [
                    "sent": .bool(true), "to": .string(message.name), "computer": .string(message.node),
                    "is_trusted_peer": .bool(await manager.isLobbyPeer(message.correspondent.node)),
                ]
            case "save_file", "stop_file":
                guard let computer else { throw DaemonError.invalidArgument("'computer' is required for \(name).") }
                let file = params["name"]?.stringValue
                let message = if name == "stop_file" {
                    try await manager.stopLobbyFile(named: file, ofNodeNamed: computer)
                } else {
                    try await manager.saveLobbyFile(named: file, fromNodeNamed: computer, in: params["folder"]?.stringValue.map {
                        URL(fileURLWithPath: NSString(string: $0).expandingTildeInPath)
                    } ?? PeerFiles.downloads)
                }
                let now = await manager.lobbyMail.message(message.id) ?? message
                return ["message": DaemonServiceSnapshots.encodeLobbyMessage(now)]
            case "request_trust", "block", "unblock":
                guard let computer else { throw DaemonError.invalidArgument("'computer' is required for \(name).") }
                if name == "request_trust" {
                    return ["asked": .string(try await manager.requestLink(toLobbyNodeNamed: computer))]
                }
                let isBlocked = name == "block"
                return [
                    "computer": .string(try await manager.setLobbyBlocked(isBlocked, nodeNamed: computer)),
                    "is_blocked": .bool(isBlocked),
                ]
            default: return try await perform(name, params, on: server)
            }
        } catch let error as DaemonError {
            throw error
        } catch let error as any LocalizedError {
            throw DaemonError.invalidArgument(error.localizedDescription)
        }
    }
}

#endif
