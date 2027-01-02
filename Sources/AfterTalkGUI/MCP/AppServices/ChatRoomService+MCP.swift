// ChatRoomService+MCP.swift
// AfterTalkGUI

import AfterTalkChat
import AfterTalkDaemon
import AfterTalkMCP
import MCP

extension ChatRoomService: MCPService {
    var mcpName: String { "chat" }
    var mcpKind: String { "chat" }

    func mcpStatus() async -> DaemonValue? {
        guard let server = server else { return nil }
        return DaemonServiceSnapshots.encodeChatSnapshot(await server.snapshot(), serviceID: mcpID)
    }

    nonisolated func performMCPAction(_ call: MCPServiceCall) async throws -> MCP.Value? {
        guard let server = await server else {
            throw AfterTalkMCPError.invalidArgument("The chat room is not open.")
        }
        let answer = try await ChatRoomActions.perform(
            call.action, call.params.mapValues(DaemonValue.fromMCPValue), on: server
        )
        return answer.map { fields in
            DaemonValue.object(fields.merging(["service_id": .string(call.serviceID)]) { _, new in new }).toMCPValue()
        }
    }
}
