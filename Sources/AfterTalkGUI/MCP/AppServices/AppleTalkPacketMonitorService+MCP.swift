// AppleTalkPacketMonitorService+MCP.swift
// AfterTalkGUI

import AfterTalkDaemon
import AfterTalkMCP
import AppleTalkCore
import Foundation
import MCP

/// The Packet Monitor, which only AI assistants use as a service.
extension AppleTalkPacketMonitorService: MCPService {
    var mcpName: String { "packet_monitor" }
    var mcpKind: String { "packet_monitor" }
    var isRunning: Bool { isCapturing }
    var isStartingForMCP: Bool { false }

    /// Nothing to do: `GUIMCPBackend.startService` starts it, because it needs a network.
    func startForMCP(in app: AppState) {}
    func stopForMCP(graceSeconds: Int?, message: String?) async -> Bool {
        stop()
        return true
    }

    func mcpStatus() async -> DaemonValue? { DaemonServiceSnapshots.encodePacketBuffer(bufferSnapshot) }

    nonisolated func performMCPAction(_ call: MCPServiceCall) async throws -> MCP.Value? {
        var answer: [String: DaemonValue] = ["service_id": .string(call.serviceID)]
        switch call.action {
        case "clear":
            await clear()
            answer["action"] = "clear"
            answer["ok"] = true
        case "select_packet":
            var packetID: UInt64?
            if let value = call.params["packet_id"], !value.isNull {
                guard let number = value.intValue, let exact = UInt64(exactly: number) else {
                    throw AfterTalkMCPError.invalidArgument("'packet_id' must be a whole number from 0.")
                }
                packetID = exact
            }
            await MainActor.run { [packetID] in selectedPacketID = packetID }
            answer["selected_packet_id"] = packetID.map { .int(Int($0)) } ?? .null
        case "set_filters":
            let protocols = call.params["protocols"]?.arrayValue?.compactMap(\.stringValue)
            let filter = try await MainActor.run {
                try showOnly(protocols)
                return bufferSnapshot.activeProtocolFilter
            }
            answer["action"] = "set_filters"
            answer["active_filters"] = .array(filter.map(\.displayLabel).sorted().map { .string($0) })
            answer["ok"] = true
        default:
            return nil
        }
        await call.backend.eventBus.notifyResourceUpdated("aftertalk://packets")
        return DaemonValue.object(answer).toMCPValue()
    }

    /// Shows only packets of these protocols, or all packets if there are none.
    func showOnly(_ protocols: [String]?) throws {
        let parsed: Set<AppleTalkPacketProtocol>
        do {
            parsed = try AppleTalkPacketProtocol.filter(named: protocols ?? [])
        } catch {
            throw AfterTalkMCPError.invalidArgument(error.localizedDescription)
        }
        // No protocol means all of them.
        func shows(_ kinds: AppleTalkPacketProtocol...) -> Bool {
            parsed.isEmpty || kinds.contains(where: parsed.contains)
        }
        filterAARP = shows(.aarp)
        filterRTMP = shows(.rtmp)
        filterZIP = shows(.zip)
        filterNBP = shows(.nbp)
        filterASP = shows(.asp, .atp)
        filterPAP = shows(.pap)
        filterAEP = shows(.aep)
        filterADSP = shows(.adsp)
        filterDDP = shows(.ddp)
    }
}
