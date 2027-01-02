// MacIPGatewayService+MCP.swift
// AfterTalkGUI

import AfterTalkDaemon
import AfterTalkMCP
import MacIPGateway
import MCP

extension MacIPGatewayService: MCPService {
    var mcpName: String { "macip" }
    var mcpKind: String { "macip" }

    func mcpStatus() async -> DaemonValue? {
        guard let snapshot = liveSnapshot else { return nil }
        return DaemonServiceSnapshots.encodeMacIPSnapshot(await snapshot(), serviceID: mcpID)
    }
}
