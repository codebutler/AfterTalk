// TimeServerService+MCP.swift
// AfterTalkGUI

import AfterTalkDaemon
import AfterTalkMCP
import MCP
import TimeServer

extension TimeServerService: MCPService {
    var mcpName: String { "time_server" }
    var mcpKind: String { "time_server" }

    func mcpStatus() async -> DaemonValue? {
        guard isRunning else { return nil }
        return DaemonServiceSnapshots.encodeTimeServerSnapshot(
            timeLord: await timeLordSnapshot?(),
            sntp: await sntpServer?.snapshot(),
            serviceID: mcpID
        )
    }
}
