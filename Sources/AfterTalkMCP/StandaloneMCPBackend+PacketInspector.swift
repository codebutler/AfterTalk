// StandaloneMCPBackend+PacketInspector.swift
// AfterTalkMCP
//
// One-shot AppleTalk packet sniffer (`talk_sniff`), 2,000-packet live ring buffer
// queries (`talk_packets`), stateless raw Ethernet/DDP packet dissector
// (`talk_decode_packet`), and `aftertalk://packets` resource snapshots.

#if !os(WASI)
public import Foundation
public import MCP
public import AppleTalkCore
public import AfterTalkDaemon
import Shared

extension StandaloneMCPBackend {

    // MARK: - Packet Inspector

    /// Whether a capture on `spec` only listens to a network that this computer is on. A tunnel would send to a
    /// host of the client's choice, and a serial port would open a file of its choice.
    /// Without a named network the default one is checked, because it can be a tunnel too.
    /// - Parameter isGiven: Whether the client named a network, also one that could not be read.
    nonisolated func listensHere(_ spec: TransportSpec?, isGiven: Bool) -> Bool {
        // A default that does not work gets its own error when the capture starts.
        guard let spec = isGiven ? spec : TransportSpec(), let (transport, _) = try? spec.resolveNetworkTransport(
            defaultInterface: configuration.defaultInterface, defaultTransportType: configuration.defaultTransportType
        ) else { return !isGiven }
        switch transport {
        case .etherTalk(let interface):
            return !isGiven || PlatformFactory.interfaceIndex(interface) != 0
        case .ltoUDP(let group, _):
            return LToUDPConstants.isMulticastGroup(group)
        default:
            return false
        }
    }

    public func sniffPackets(
        transport: TransportSpec?,
        protocols: [String]?,
        maxPackets: Int,
        durationSeconds: Double,
        includeHex: Bool,
        redactCredentials: Bool
    ) async throws -> Value {
        let allowed = Self.parseProtocolFilter(protocols)
        let tx = try resolveAppleTalkTransport(transport)
        let opened = try await openDatagramIO(transport: tx, replySocket: 0x20)
        var captured: [DecodedAppleTalkPacket] = []
        let deadline = ContinuousClock.now + MCPArgument.duration(seconds: durationSeconds)
        var nextID: UInt64 = 1

        try await withCleanup({ await opened.io.close() }) {
            while captured.count < maxPackets && ContinuousClock.now < deadline && !Task.isCancelled {
                if let localEther = opened.localEtherTalk {
                    if let frame = try await localEther.readFrame() {
                        await localEther.clearPendingDatagrams()
                        if let pkt = AppleTalkPacketDecoder.decodeFrame(
                            frame,
                            timestamp: Date(),
                            interface: opened.interface,
                            id: nextID
                        ) {
                            nextID += 1
                            if allowed.isEmpty || allowed.contains(pkt.protocolKind) {
                                captured.append(pkt)
                            }
                        }
                    } else {
                        try await Task.sleep(for: .milliseconds(5))
                    }
                } else {
                    if let dg = try await opened.io.readDDP() {
                        let pkt = AppleTalkPacketDecoder.decodeDatagram(
                            dg,
                            timestamp: Date(),
                            interface: opened.interface,
                            id: nextID
                        )
                        nextID += 1
                        if allowed.isEmpty || allowed.contains(pkt.protocolKind) {
                            captured.append(pkt)
                        }
                    } else {
                        try await Task.sleep(for: .milliseconds(10))
                    }
                }
            }
        }

        return .object([
            "interface": .string(opened.interface),
            "captured_count": .int(captured.count),
            "packets": .array(captured.map {
                Self.encodePacket($0, includeDetails: true, includeHex: includeHex, redactCredentials: redactCredentials)
            }),
        ])
    }

    public func queryPackets(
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
        try Self.queryPackets(
            in: await daemonSupervisor.packetBufferSnapshot(),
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

    /// Finds packets in `snap`, the buffer of the daemon's packet monitor or of the app's.
    ///
    /// - Parameter shownProtocols: What to find when `protocols` names none. `nil` stands for the
    ///   filter of `snap`, where an empty set means every protocol.
    public nonisolated static func queryPackets(
        in snap: DaemonSupervisor.PacketBufferSnapshot,
        shownProtocols: Set<AppleTalkPacketProtocol>? = nil,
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
    ) throws -> Value {
        if let pidStr = packetID {
            let targetID: UInt64?
            if pidStr.lowercased() == "selected" {
                targetID = snap.selectedPacketID
            } else {
                targetID = UInt64(pidStr)
            }
            guard let id = targetID, let match = snap.packets.first(where: { $0.id == id }) else {
                throw AfterTalkMCPError.invalidArgument("Packet '\(pidStr)' not found in ring buffer.")
            }
            return Self.encodePacket(match, includeDetails: true, includeHex: includeHex, redactCredentials: redactCredentials)
        }

        let explicitFilter = parseProtocolFilter(protocols)
        let active = shownProtocols ?? (snap.activeProtocolFilter.isEmpty ? nil : snap.activeProtocolFilter)
        let allowed = explicitFilter.isEmpty ? active : explicitFilter
        let query = search?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let filtered = snap.packets.filter { pkt in
            if let since = sinceID, pkt.id <= since { return false }
            if let allowed, !allowed.contains(pkt.protocolKind) { return false }
            if !query.isEmpty && !pkt.matches(protocols: [], searchQuery: query) { return false }
            if let src = source, !src.isEmpty, !pkt.sourceAddress.localizedCaseInsensitiveContains(src) { return false }
            if let dst = destination, !dst.isEmpty, !pkt.destinationAddress.localizedCaseInsensitiveContains(dst) { return false }
            return true
        }
        let slice = Array(filtered.suffix(limit))
        return .object([
            "is_capturing": .bool(snap.isCapturing),
            "interface": .string(snap.interface),
            "total_captured": .int(Int(snap.totalCaptured)),
            "buffered_count": .int(snap.packets.count),
            "matched_count": .int(filtered.count),
            "selected_packet_id": snap.selectedPacketID.map { .int(Int($0)) } ?? .null,
            "packets": .array(slice.map {
                Self.encodePacket($0, includeDetails: includeDetails, includeHex: includeHex, redactCredentials: redactCredentials)
            }),
        ])
    }

    public nonisolated func decodeRawPacket(data: String, layer: String, redactCredentials: Bool) throws -> Value {
        let rawBytes = try Self.parseHexOrBase64(data)
        let packet: DecodedAppleTalkPacket
        switch layer.lowercased() {
        case "ddp_datagram", "ddp":
            // LLAP type 2: always the 13-byte extended header (*Inside AppleTalk, 2nd Ed.*, Ch. 4).
            guard let ddp = DDPHelper.parse(rawBytes, lapType: 2) else {
                throw AfterTalkMCPError.invalidArgument("Not a whole DDP datagram with a long (13-byte) header.")
            }
            let dg = AppleTalkDatagram(
                sourceNet: ddp.source.network,
                sourceNode: ddp.source.node,
                sourceSocket: ddp.source.socket,
                destinationNet: ddp.destination.network,
                destinationNode: ddp.destination.node,
                destinationSocket: ddp.destination.socket,
                protocolType: ddp.protocolType,
                payload: ddp.payload
            )
            packet = AppleTalkPacketDecoder.decodeDatagram(dg, timestamp: Date(), interface: "raw", id: 1)

        default:
            guard let decoded = AppleTalkPacketDecoder.decodeFrame(rawBytes, timestamp: Date(), interface: "raw", id: 1) else {
                throw AfterTalkMCPError.invalidArgument("Bytes could not be decoded as an AppleTalk Ethernet/802.3 SNAP frame.")
            }
            packet = decoded
        }
        return Self.encodePacket(packet, includeDetails: true, includeHex: true, redactCredentials: redactCredentials)
    }

    public func packetsResourceSnapshot() async -> Value {
        await daemonSupervisor.packetsResourceSnapshot().toMCPValue()
    }

    // MARK: - Formatting Helpers

    private nonisolated static func parseProtocolFilter(_ list: [String]?) -> Set<AppleTalkPacketProtocol> {
        guard let list, !list.isEmpty else { return [] }
        return AppleTalkPacketProtocol.parseFilterList(list.joined(separator: ",")).protocols
    }

    private nonisolated static func encodePacket(
        _ pkt: DecodedAppleTalkPacket,
        includeDetails: Bool,
        includeHex: Bool,
        redactCredentials: Bool
    ) -> Value {
        DaemonServiceSnapshots.encodePacket(
            pkt, includeDetails: includeDetails, includeHex: includeHex, redactCredentials: redactCredentials
        ).toMCPValue()
    }

    public nonisolated static func parseHexOrBase64(_ input: String) throws -> Data {
        let stripped = input.replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "\n", with: "")
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\t", with: "")
            .replacingOccurrences(of: ":", with: "")
        let cleanHex = stripped.hasPrefix("0x") || stripped.hasPrefix("0X") ? String(stripped.dropFirst(2)) : stripped
        let hexChars = CharacterSet(charactersIn: "0123456789abcdefABCDEF")
        if !cleanHex.isEmpty && cleanHex.count % 2 == 0 && cleanHex.unicodeScalars.allSatisfy({ hexChars.contains($0) }) {
            var bytes = Data()
            bytes.reserveCapacity(cleanHex.count / 2)
            var idx = cleanHex.startIndex
            while idx < cleanHex.endIndex {
                let next = cleanHex.index(idx, offsetBy: 2)
                guard let byte = UInt8(cleanHex[idx..<next], radix: 16) else { break }
                bytes.append(byte)
                idx = next
            }
            if bytes.count == cleanHex.count / 2 {
                return bytes
            }
        }
        if let b64 = Data(base64Encoded: input.trimmingCharacters(in: .whitespacesAndNewlines)) {
            return b64
        }
        throw AfterTalkMCPError.invalidArgument("Input data must be valid hex or base64 bytes.")
    }
}
#endif
import AFPSession
import Utilities
