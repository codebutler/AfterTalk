// AppleTalkRouterService+MCP.swift
// AfterTalkGUI

import AfterTalkDaemon
import AfterTalkMCP
import AppleTalkRouter
import MCP

extension AppleTalkRouterService: MCPService {
    var mcpName: String { "router" }
    var mcpKind: String { "router" }

    func mcpStatus() async -> DaemonValue? {
        guard let router = activeRouter else { return nil }
        return DaemonServiceSnapshots.encodeRouterSnapshot(await router.snapshot(), serviceID: mcpID)
    }

    nonisolated func performMCPAction(_ call: MCPServiceCall) async throws -> MCP.Value? {
        guard call.action == "broadcast_rtmp" else { return nil }
        await broadcastRTMPNow()
        return ["service_id": .string(call.serviceID), "action": "broadcast_rtmp", "ok": true]
    }
}
