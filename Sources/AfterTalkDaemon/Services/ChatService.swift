// ChatService.swift
// AfterTalkDaemon

#if !os(WASI)

import AfterTalkChat
import AFPSession
import Foundation

/// A chat room that classic Macs join with GlobalTalk Chat.
final class ChatService: ManagedService {
    static let kind = DaemonServiceKind.chat

    let id: String
    private let server: ChatServer

    init(_ start: ServiceStart, parts: inout ServiceParts) async throws {
        let (config, transport) = try DaemonServiceConfigParser.parseChat(start.config)
        let network = try await start.openAppleTalk(
            transport, socket: config.socket ?? ChatServerConfiguration.defaultStandaloneSocket, isServerNode: true,
            parts: &parts
        )
        let server = ChatServer(io: network.io, interface: network.interface, ownsIO: false, configuration: config)
        parts.add { await server.stop() }
        try await server.start()
        id = start.id
        self.server = server
    }

    func status() async -> DaemonValue {
        DaemonServiceSnapshots.encodeChatSnapshot(await server.snapshot(), serviceID: id)
    }

    func perform(_ action: ServiceAction) async throws -> DaemonValue? {
        switch action.name {
        case "list_messages":
            let after = try DaemonServiceConfigParser.optionalInteger(action.params["after"], "after") as UInt32? ?? 0
            let limit = try DaemonServiceConfigParser.integer(action.params["limit"], "limit", default: 100, in: 1...500)
            let lines = await server.snapshot().lines.filter { $0.id > after }.suffix(limit)
            return answer(["messages": .array(lines.map(DaemonServiceSnapshots.encodeChatLine))])
        case "send_message":
            guard let text = action.params["text"]?.stringValue else {
                throw DaemonError.invalidArgument("'text' is required for send_message.")
            }
            do {
                try await server.post(text)
            } catch let error as ChatServerError {
                throw DaemonError.invalidArgument(error.localizedDescription)
            }
            return answer(["sent": .bool(true)])
        default: return nil
        }
    }
}

#endif
