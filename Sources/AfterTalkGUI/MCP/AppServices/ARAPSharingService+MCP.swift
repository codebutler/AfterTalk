// ARAPSharingService+MCP.swift
// AfterTalkGUI

import AfterTalkDaemon
import AfterTalkMCP
import ARAPServer
import MCP

extension ARAPSharingService: MCPService {
    var mcpName: String { "arap" }
    var mcpKind: String { "arap" }

    func mcpStatus() async -> DaemonValue? {
        guard let server = activeServer else { return nil }
        return DaemonServiceSnapshots.encodeARAPSnapshot(await server.snapshot(), serviceID: mcpID)
    }

    nonisolated func performMCPAction(_ call: MCPServiceCall) async throws -> MCP.Value? {
        switch call.action {
        case "disconnect_client":
            let clientID = try call.text("client_id")
            let message = call.params["message"]?.stringValue ?? "Disconnected by administrator."
            let disconnected = await disconnectClient(id: clientID, message: message)
            return [
                "service_id": .string(call.serviceID), "client_id": .string(clientID), "disconnected": .bool(disconnected),
            ]
        case "list_serial_ports":
            return try await call.performStandalone()
        default:
            return nil
        }
    }
}
