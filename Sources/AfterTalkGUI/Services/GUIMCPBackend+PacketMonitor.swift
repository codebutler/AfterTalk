#if !os(WASI)
// GUIMCPBackend+PacketMonitor.swift
// AfterTalkGUI
//
// Live Packet Monitor integration for `GUIMCPBackend`: prefers the GUI's
// `AppleTalkPacketMonitorService` ring buffer when active or populated, and
// falls back cleanly to `StandaloneMCPBackend`.

import Foundation
import MCP
import AfterTalkMCP
import AppleTalkCore

extension GUIMCPBackend {

    func sniffPackets(
        transport: TransportSpec?,
        protocols: [String]?,
        maxPackets: Int,
        durationSeconds: Double,
        includeHex: Bool,
        redactCredentials: Bool
    ) async throws -> Value {
        try await standalone.sniffPackets(
            transport: transport,
            protocols: protocols,
            maxPackets: maxPackets,
            durationSeconds: durationSeconds,
            includeHex: includeHex,
            redactCredentials: redactCredentials
        )
    }

    func queryPackets(
        packetID: String?,
        protocols: [String]?,
        search: String?,
        source: String?,
        destination: String?,
        sinceID: UInt64?,
        limit: Int,
        includeDetails: Bool,
        includeHex: Bool,
        redactCredentials: Bool
    ) async throws -> Value {
        // Prefer the live GUI Packet Monitor buffer whenever it has captured packets or is actively capturing
        let guiState = await MainActor.run { [weak appState] () -> (active: Bool, packets: [DecodedAppleTalkPacket], total: UInt64, selectedID: UInt64?, iface: String, mode: String)? in
            guard let appState else { return nil }
            let pm = appState.packetMonitor
            guard pm.isCapturing || !pm.packets.isEmpty else { return nil }
            return (pm.isCapturing, pm.packets, pm.totalCapturedCount, pm.selectedPacketID, pm.activeInterface, pm.captureModeLabel)
        }

        if let guiState {
            if let pidStr = packetID {
                let targetID: UInt64?
                if pidStr.lowercased() == "selected" {
                    targetID = guiState.selectedID
                } else {
                    targetID = UInt64(pidStr)
                }
                guard let id = targetID, let pkt = guiState.packets.first(where: { $0.id == id }) else {
                    throw AfterTalkMCPError.invalidArgument("Packet '\(pidStr)' not found in AfterTalk Packet Monitor.")
                }
                return StandaloneMCPBackend.encodePacket(pkt, includeDetails: true, includeHex: true, redactCredentials: redactCredentials)
            }

            let protoSet: Set<AppleTalkPacketProtocol> = {
                guard let protocols, !protocols.isEmpty else { return [] }
                return AppleTalkPacketProtocol.parseFilterList(protocols.joined(separator: ",")).protocols
            }()
            let query = search?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let srcFilter = source?.lowercased()
            let dstFilter = destination?.lowercased()

            let matched = guiState.packets.filter { pkt in
                if let since = sinceID, pkt.id <= since { return false }
                if !protoSet.isEmpty && !protoSet.contains(pkt.protocolKind) { return false }
                if !query.isEmpty && !pkt.matches(protocols: [], searchQuery: query) { return false }
                if let src = srcFilter, !pkt.sourceAddress.lowercased().contains(src) { return false }
                if let dst = dstFilter, !pkt.destinationAddress.lowercased().contains(dst) { return false }
                return true
            }
            let capped = Array(matched.suffix(max(1, min(limit, 500))))
            return .object([
                "source": .string("gui_packet_monitor"),
                "is_capturing": .bool(guiState.active),
                "interface": .string(guiState.iface),
                "mode": .string(guiState.mode),
                "total_captured": .int(Int(guiState.total)),
                "selected_packet_id": guiState.selectedID.map { .int(Int($0)) } ?? .null,
                "returned_count": .int(capped.count),
                "packets": .array(capped.map {
                    StandaloneMCPBackend.encodePacket($0, includeDetails: includeDetails, includeHex: includeHex, redactCredentials: redactCredentials)
                }),
            ])
        }

        return try await standalone.queryPackets(
            packetID: packetID,
            protocols: protocols,
            search: search,
            source: source,
            destination: destination,
            sinceID: sinceID,
            limit: limit,
            includeDetails: includeDetails,
            includeHex: includeHex,
            redactCredentials: redactCredentials
        )
    }

    func decodeRawPacket(data: String, layer: String, redactCredentials: Bool) throws -> Value {
        try standalone.decodeRawPacket(data: data, layer: layer, redactCredentials: redactCredentials)
    }

    func packetsResourceSnapshot() async -> Value {
        let guiSnap = await MainActor.run { [weak appState] () -> Value? in
            guard let appState else { return nil }
            let pm = appState.packetMonitor
            guard pm.isCapturing || !pm.packets.isEmpty else { return nil }
            let recent = pm.packets.suffix(50).map {
                StandaloneMCPBackend.encodePacket($0, includeDetails: false, includeHex: false, redactCredentials: true)
            }
            return .object([
                "source": .string("gui_packet_monitor"),
                "is_capturing": .bool(pm.isCapturing),
                "interface": .string(pm.activeInterface),
                "mode": .string(pm.captureModeLabel),
                "total_captured": .int(Int(pm.totalCapturedCount)),
                "buffered_count": .int(pm.packets.count),
                "selected_packet_id": pm.selectedPacketID.map { .int(Int($0)) } ?? .null,
                "recent_packets": .array(recent),
            ])
        }
        if let guiSnap { return guiSnap }
        return await standalone.packetsResourceSnapshot()
    }
}
#endif
