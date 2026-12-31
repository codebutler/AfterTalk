// GUIMCPBackend+PacketMonitor.swift
// AfterTalkGUI
//
// The app's packet monitor for `talk_packets` and `aftertalk://packets`. While it has never
// captured anything, they show the packets of a monitor that was started through MCP.

import AfterTalkDaemon
import AfterTalkMCP
import AppleTalkCore
import Foundation
import MCP

extension AppleTalkPacketMonitorService {
    /// The packets and the settings of the monitor, in the form that the daemon's monitor has.
    var bufferSnapshot: DaemonSupervisor.PacketBufferSnapshot {
        let enabled = enabledProtocols
        return DaemonSupervisor.PacketBufferSnapshot(
            isCapturing: isCapturing,
            interface: activeInterface,
            modeLabel: captureModeLabel,
            // The daemon has an empty filter when it shows all protocols.
            activeProtocolFilter: enabled.count == AppleTalkPacketProtocol.allCases.count ? [] : enabled,
            packets: packets,
            totalCaptured: totalCapturedCount,
            selectedPacketID: selectedPacketID
        )
    }
}

extension GUIMCPBackend {
    /// The app's packets and the protocols that its monitor shows, `nil` if it has none and captures none.
    private func appPackets() async -> (buffer: DaemonSupervisor.PacketBufferSnapshot, shown: Set<AppleTalkPacketProtocol>)? {
        await MainActor.run { [weak appState] in
            guard let monitor = appState?.packetMonitor,
                  monitor.isCapturing || !monitor.packets.isEmpty else { return nil }
            return (monitor.bufferSnapshot, monitor.enabledProtocols)
        }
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
        guard let packets = await appPackets() else {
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
        return try StandaloneMCPBackend.queryPackets(
            in: packets.buffer,
            shownProtocols: packets.shown,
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

    func packetsResourceSnapshot() async -> Value {
        guard let packets = await appPackets() else { return await standalone.packetsResourceSnapshot() }
        return DaemonServiceSnapshots.encodePacketBuffer(packets.buffer).toMCPValue()
    }
}
