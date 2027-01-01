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

    let id: String
    private let server: ChatServer

    init(_ start: ServiceStart, parts: inout ServiceParts) async throws {
        let (config, transport) = try DaemonServiceConfigParser.parseChat(start.config)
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
    /// - Parameter visitor: Who writes a message when nobody at this computer is in the room.
    /// - Returns: The answer without the ID of the service, or `nil` for an unknown action.
    public static func perform(
        _ name: String, _ params: [String: DaemonValue], on server: ChatServer, visitor: String? = nil
    ) async throws -> [String: DaemonValue]? {
        switch name {
        case "list_messages":
            let after = try DaemonServiceConfigParser.optionalInteger(params["after"], "after") as UInt32? ?? 0
            let limit = try DaemonServiceConfigParser.integer(params["limit"], "limit", default: 100, in: 1...500)
            let lines = await server.snapshot().lines.filter { $0.id > after }.suffix(limit)
            return ["messages": .array(lines.map(DaemonServiceSnapshots.encodeChatLine))]
        case "send_message":
            guard let text = params["text"]?.stringValue else {
                throw DaemonError.invalidArgument("'text' is required for send_message.")
            }
            do {
                if let visitor {
                    try await server.post(text, visitingAs: visitor)
                } else {
                    try await server.post(text)
                }
            } catch let error as ChatServerError {
                throw DaemonError.invalidArgument(error.localizedDescription)
            }
            return ["sent": .bool(true)]
        default: return nil
        }
    }

    /// Carries out one action in the Lobby that trusted peers share. A message needs the `nickname` under
    /// which it is sent.
    public static func perform(
        _ name: String, _ params: [String: DaemonValue], inLobbyOf manager: P2PManager, visitor: String? = nil
    ) async throws -> [String: DaemonValue]? {
        guard let server = await manager.lobbyRoom?.server else {
            throw DaemonError.invalidArgument("The Lobby is turned off, or the connection to peers is.")
        }
        return try await perform(name, params, on: server, visitor: params["nickname"]?.stringValue ?? visitor)
    }
}

#endif
