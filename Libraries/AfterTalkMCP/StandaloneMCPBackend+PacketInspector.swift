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

extension StandaloneMCPBackend {

    // MARK: - Packet Inspector

    public func sniffPackets(
        transport: TransportSpec?,
        protocols: [String]?,
        maxPackets: Int,
        durationSeconds: Double,
        includeHex: Bool,
        redactCredentials: Bool
    ) async throws -> Value {
        let allowed = parseProtocolFilter(protocols)
        let tx = try resolveAppleTalkTransport(transport)
        let opened = try await openDatagramIO(transport: tx, replySocket: 0x20)
        var captured: [DecodedAppleTalkPacket] = []
        let deadline = ContinuousClock.now + .milliseconds(Int((durationSeconds * 1000.0).rounded()))
        var nextID: UInt64 = 1

        do {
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
            await opened.io.close()
        } catch {
            await opened.io.close()
            throw error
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
        if let pidStr = packetID {
            let targetID: UInt64?
            if pidStr.lowercased() == "selected" {
                targetID = packetBuffer.selectedPacketID
            } else {
                targetID = UInt64(pidStr)
            }
            guard let id = targetID, let match = packetBuffer.packets.first(where: { $0.id == id }) else {
                throw AfterTalkMCPError.invalidArgument("Packet '\(pidStr)' not found in ring buffer.")
            }
            return Self.encodePacket(match, includeDetails: true, includeHex: includeHex, redactCredentials: redactCredentials)
        }

        let explicitFilter = parseProtocolFilter(protocols)
        let allowed = explicitFilter.isEmpty ? packetBuffer.activeProtocolFilter : explicitFilter
        let query = search?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let filtered = packetBuffer.packets.filter { pkt in
            if let since = sinceID, pkt.id <= since { return false }
            if !allowed.isEmpty && !allowed.contains(pkt.protocolKind) { return false }
            if !query.isEmpty && !pkt.matches(protocols: [], searchQuery: query) { return false }
            if let src = source, !src.isEmpty, !pkt.sourceAddress.localizedCaseInsensitiveContains(src) { return false }
            if let dst = destination, !dst.isEmpty, !pkt.destinationAddress.localizedCaseInsensitiveContains(dst) { return false }
            return true
        }
        let slice = Array(filtered.suffix(limit))
        return .object([
            "is_capturing": .bool(packetBuffer.isCapturing),
            "interface": .string(packetBuffer.interface),
            "total_captured": .int(Int(packetBuffer.totalCaptured)),
            "buffered_count": .int(packetBuffer.packets.count),
            "matched_count": .int(filtered.count),
            "selected_packet_id": packetBuffer.selectedPacketID.map { .int(Int($0)) } ?? .null,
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
            guard rawBytes.count >= 13 else {
                throw AfterTalkMCPError.invalidArgument("DDP datagram must be at least 13 bytes (Long DDP header).")
            }
            let destNet = UInt16(rawBytes[4]) << 8 | UInt16(rawBytes[5])
            let srcNet = UInt16(rawBytes[6]) << 8 | UInt16(rawBytes[7])
            let destNode = rawBytes[8]
            let srcNode = rawBytes[9]
            let destSocket = rawBytes[10]
            let srcSocket = rawBytes[11]
            let proto = rawBytes[12]
            let payload = rawBytes.count > 13 ? rawBytes.subdata(in: 13..<rawBytes.count) : Data()
            let dg = AppleTalkDatagram(
                sourceNet: srcNet,
                sourceNode: srcNode,
                sourceSocket: srcSocket,
                destinationNet: destNet,
                destinationNode: destNode,
                destinationSocket: destSocket,
                protocolType: proto,
                payload: payload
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
        let recent = packetBuffer.packets.suffix(50).map {
            Self.encodePacket($0, includeDetails: false, includeHex: false, redactCredentials: true)
        }
        return .object([
            "is_capturing": .bool(packetBuffer.isCapturing),
            "interface": .string(packetBuffer.interface),
            "mode": .string(packetBuffer.modeLabel),
            "active_filters": .array(packetBuffer.activeProtocolFilter.map(\.displayLabel).sorted().map { .string($0) }),
            "total_captured": .int(Int(packetBuffer.totalCaptured)),
            "buffered_count": .int(packetBuffer.packets.count),
            "selected_packet_id": packetBuffer.selectedPacketID.map { .int(Int($0)) } ?? .null,
            "recent_packets": .array(recent),
        ])
    }

    // MARK: - Ring Buffer & Formatting Helpers

    func allocatePacketID() -> UInt64 {
        let id = packetBuffer.nextID
        packetBuffer.nextID += 1
        return id
    }

    func appendBufferedPacket(_ pkt: DecodedAppleTalkPacket) {
        packetBuffer.totalCaptured += 1
        packetBuffer.packets.append(pkt)
        if packetBuffer.packets.count > PacketBufferState.capacity {
            packetBuffer.packets.removeFirst(packetBuffer.packets.count - PacketBufferState.capacity)
        }
    }

    func parseProtocolFilter(_ list: [String]?) -> Set<AppleTalkPacketProtocol> {
        guard let list, !list.isEmpty else { return [] }
        return AppleTalkPacketProtocol.parseFilterList(list.joined(separator: ",")).protocols
    }

    public nonisolated static func encodePacket(
        _ pkt: DecodedAppleTalkPacket,
        includeDetails: Bool,
        includeHex: Bool,
        redactCredentials: Bool
    ) -> Value {
        var obj: [String: Value] = [
            "id": .int(Int(pkt.id)),
            "timestamp": .string(ISO8601DateFormatter().string(from: pkt.timestamp)),
            "interface": .string(pkt.interface),
            "protocol": .string(pkt.protocolKind.displayLabel),
            "source": .string(pkt.sourceAddress),
            "destination": .string(pkt.destinationAddress),
            "length": .int(pkt.length),
            "summary": .string(pkt.summary),
            "has_redacted_credentials": .bool(!pkt.redactedByteRanges.isEmpty),
        ]
        if let sMac = pkt.sourceMAC { obj["source_mac"] = .string(sMac) }
        if let dMac = pkt.destinationMAC { obj["destination_mac"] = .string(dMac) }
        if includeDetails {
            obj["details"] = .array(pkt.details.map { .object(["field": .string($0.field), "value": .string($0.value)]) })
        }
        if includeHex {
            let dump = redactCredentials
                ? pkt.formattedHexDump()
                : DecodedAppleTalkPacket.formatHexDump(pkt.rawPayload, redactedRanges: [])
            obj["hex_dump"] = .string(dump)
        }
        return .object(obj)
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
