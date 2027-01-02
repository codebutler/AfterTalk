// AirPrintAppService+MCP.swift
// AfterTalkGUI

import AfterTalkDaemon
import AfterTalkMCP
import AirPrintBridge
import MCP

extension AirPrintAppService: MCPService {
    var mcpName: String { "airprint_bridge" }
    var mcpKind: String { "airprint_bridge" }
    var otherMCPKinds: [String] { ["airprint"] }

    func startForMCP(in app: AppState) { printing.startAirPrintBridge(on: app.serviceNetworks) }
    func stopForMCP(graceSeconds: Int?, message: String?) async -> Bool {
        printing.stopAirPrintBridge()
        return true
    }

    func mcpStatus() async -> DaemonValue? {
        guard let bridge = printing.airPrintBridge else { return nil }
        return DaemonServiceSnapshots.encodeAirPrintSnapshot(await bridge.snapshot(), serviceID: mcpID)
    }

    nonisolated func performMCPAction(_ call: MCPServiceCall) async throws -> MCP.Value? {
        let bridge = await printing.airPrintBridge
        let snapshot = if let bridge { await bridge.snapshot() } else { await printing.stoppedAirPrintSnapshot }
        let key: String
        let items: [[String: DaemonValue]]
        switch call.action {
        case "list_printers":
            key = "printers"
            items = snapshot.printers.map { DaemonServiceSnapshots.encodeAirPrintPrinter($0, of: snapshot) }
        case "list_jobs":
            key = "jobs"
            items = snapshot.recentJobs.map(DaemonServiceSnapshots.encodeAirPrintJob)
        default:
            return nil
        }
        let answer: DaemonValue = [
            "service_id": .string(call.serviceID), "count": .int(items.count), key: .array(items.map { .object($0) }),
        ]
        return answer.toMCPValue()
    }
}

extension PrintSharingService {
    /// The printers that the bridge shares when it starts.
    fileprivate var stoppedAirPrintSnapshot: AirPrintBridgeSnapshot {
        AirPrintBridgeSnapshot(
            isRunning: false,
            bindHost: airPrintBindHost,
            boundPort: 0,
            advertisedHost: "",
            bonjourEnabled: airPrintEnableBonjour,
            printers: sharedAirPrintPrinters,
            networks: [],
            recentJobs: []
        )
    }
}
