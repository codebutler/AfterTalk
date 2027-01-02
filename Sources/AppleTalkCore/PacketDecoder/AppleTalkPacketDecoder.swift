// AppleTalkPacketDecoder.swift
// AppleTalkCore
//
// Pure-Swift, bounds-checked, WASI-safe AppleTalk protocol dissector for live
// packet inspection (`aft talk sniff` and the Platinum GUI Packet Monitor).
//
// Decodes raw Ethernet/802.3 SNAP (and IEEE 802.1Q VLAN) frames as well as
// DDP datagrams across the full Inside AppleTalk, Second Edition (1990) stack:
// - AARP (Ch. 2, pp. 2-1 to 2-12) and ELAP / IEEE 802.3 SNAP (Ch. 3, pp. 3-1 to 3-12)
// - DDP short & extended headers (Ch. 4, pp. 4-13 to 4-17, Figs. 4-3 & 4-4)
// - RTMP Request / Data / Response (Ch. 5, pp. 5-1 to 5-26)
// - AEP Echo Request / Echo Reply (Ch. 6, pp. 6-1 to 6-4, Fig. 6-1; App. C p. C-9)
// - NBP BrRq / LkUp / LkUp-Reply / FwdReq (Ch. 7, pp. 7-1 to 7-17)
// - ZIP DDP & ZIP-over-ATP queries/replies (Ch. 8, pp. 8-1 to 8-24)
// - ATP TReq / TResp / TRel (Ch. 9, pp. 9-13 to 9-15, Fig. 9-7; App. C p. C-10)
// - PAP OpenConn / Data / Tickle / Close / Status (Ch. 10, pp. 10-12 to 10-16, Figs. 10-3 to 10-6)
// - ASP / AFP with credential redaction (Ch. 11 & Ch. 13; AFP 2.1–3.x)
// - ADSP Control & Data headers (Ch. 12, pp. 12-1 to 12-39)

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
import Utilities

// MARK: - Protocol Classification

/// AppleTalk protocol classification produced by ``AppleTalkPacketDecoder``.
public enum AppleTalkPacketProtocol: String, CaseIterable, Sendable, Hashable {
    case aarp
    case rtmp
    case zip
    case nbp
    case atp
    case asp
    case pap
    case aep
    case adsp
    case ddp

    /// Short uppercase label suitable for table columns and CLI output.
    public var displayLabel: String {
        switch self {
        case .aarp: return "AARP"
        case .rtmp: return "RTMP"
        case .zip:  return "ZIP"
        case .nbp:  return "NBP"
        case .atp:  return "ATP"
        case .asp:  return "ASP"
        case .pap:  return "PAP"
        case .aep:  return "AEP"
        case .adsp: return "ADSP"
        case .ddp:  return "DDP"
        }
    }

    /// Parse a single protocol filter token (case-insensitive).
    /// Accepts `"afp"` as an alias for `.asp`.
    public init?(filterToken: String) {
        let normalized = filterToken.trimmingWhitespace().lowercased()
        if normalized == "afp" {
            self = .asp
            return
        }
        guard let matched = AppleTalkPacketProtocol(rawValue: normalized) else {
            return nil
        }
        self = matched
    }

    /// Parse a comma-separated filter list (e.g. `"aarp,nbp,asp"`).
    /// Returns the parsed set of protocols and any unrecognized tokens.
    public static func parseFilterList(_ text: String) -> (protocols: Set<AppleTalkPacketProtocol>, invalidTokens: [String]) {
        var result: Set<AppleTalkPacketProtocol> = []
        var invalid: [String] = []
        for part in text.split(separator: ",", omittingEmptySubsequences: true) {
            let token = part.trimmingWhitespace()
            guard !token.isEmpty else { continue }
            if let proto = AppleTalkPacketProtocol(filterToken: token) {
                result.insert(proto)
            } else {
                invalid.append(token)
            }
        }
        return (result, invalid)
    }

    /// The protocols in a list of names. Each can hold several names, separated by commas.
    /// - Throws: ``UnknownPacketProtocol`` for a name that is none of them. A filter that left it out would show
    ///   the packets of every protocol.
    public static func filter(named names: [String]) throws -> Set<AppleTalkPacketProtocol> {
        let (protocols, invalid) = parseFilterList(names.joined(separator: ","))
        guard let unknown = invalid.first else { return protocols }
        throw UnknownPacketProtocol(name: unknown)
    }
}

/// A packet filter names a protocol that the packet decoder does not know.
public struct UnknownPacketProtocol: LocalizedError {
    public let name: String

    public var errorDescription: String? {
        let known = AppleTalkPacketProtocol.allCases.map(\.rawValue).joined(separator: ", ")
        return "Unknown protocol '\(name)'. Use \(known) or afp."
    }
}

// MARK: - Decoded Packet Model

/// A single decoded AppleTalk frame or DDP datagram with structured field details
/// and a redaction-aware hex/ASCII dump helper.
public struct DecodedAppleTalkPacket: Identifiable, Sendable {
    public let id: UInt64
    public let timestamp: Date
    public let interface: String
    public let protocolKind: AppleTalkPacketProtocol
    public let sourceAddress: String
    public let destinationAddress: String
    public let sourceMAC: String?
    public let destinationMAC: String?
    public let length: Int
    public let summary: String
    public let details: [(field: String, value: String)]
    public let rawPayload: Data
    /// Byte index ranges inside `rawPayload` containing sensitive credential bytes
    /// (e.g. AFP passwords / auth material) that must be masked in hex/ASCII dumps.
    public let redactedByteRanges: [Range<Int>]

    public init(
        id: UInt64,
        timestamp: Date,
        interface: String,
        protocolKind: AppleTalkPacketProtocol,
        sourceAddress: String,
        destinationAddress: String,
        sourceMAC: String?,
        destinationMAC: String?,
        length: Int,
        summary: String,
        details: [(field: String, value: String)],
        rawPayload: Data,
        redactedByteRanges: [Range<Int>] = []
    ) {
        self.id = id
        self.timestamp = timestamp
        self.interface = interface
        self.protocolKind = protocolKind
        self.sourceAddress = sourceAddress
        self.destinationAddress = destinationAddress
        self.sourceMAC = sourceMAC
        self.destinationMAC = destinationMAC
        self.length = length
        self.summary = summary
        self.details = details
        self.rawPayload = rawPayload
        self.redactedByteRanges = redactedByteRanges
    }

    /// Return a copy of this packet with a new capture sequence ID.
    public func withID(_ newID: UInt64) -> DecodedAppleTalkPacket {
        DecodedAppleTalkPacket(
            id: newID,
            timestamp: timestamp,
            interface: interface,
            protocolKind: protocolKind,
            sourceAddress: sourceAddress,
            destinationAddress: destinationAddress,
            sourceMAC: sourceMAC,
            destinationMAC: destinationMAC,
            length: length,
            summary: summary,
            details: details,
            rawPayload: rawPayload,
            redactedByteRanges: redactedByteRanges
        )
    }

    /// Returns true if the packet matches the given protocol filter and case-insensitive search query.
    public func matches(protocols: Set<AppleTalkPacketProtocol>, searchQuery: String) -> Bool {
        if !protocols.isEmpty && !protocols.contains(protocolKind) {
            return false
        }
        let needle = searchQuery.trimmingWhitespace().lowercased()
        guard !needle.isEmpty else { return true }
        if protocolKind.displayLabel.lowercased().contains(needle) { return true }
        if sourceAddress.lowercased().contains(needle) { return true }
        if destinationAddress.lowercased().contains(needle) { return true }
        if summary.lowercased().contains(needle) { return true }
        if let srcMAC = sourceMAC, srcMAC.lowercased().contains(needle) { return true }
        if let dstMAC = destinationMAC, dstMAC.lowercased().contains(needle) { return true }
        for item in details {
            if item.field.lowercased().contains(needle) || item.value.lowercased().contains(needle) {
                return true
            }
        }
        return false
    }

    /// Classic offset + hex + ASCII dump of `rawPayload`, masking any `redactedByteRanges`
    /// so plaintext passwords or auth secrets are never printed.
    public func formattedHexDump(bytesPerLine: Int = 16) -> String {
        Self.formatHexDump(rawPayload, bytesPerLine: bytesPerLine, redactedRanges: redactedByteRanges)
    }

    /// `rawPayload` with every byte in `redactedByteRanges` set to zero, for sending a packet to
    /// someone who may see the traffic but not the passwords in it. Length and layout are kept, so
    /// the receiver can still decode it.
    public var redactedPayload: Data {
        guard !redactedByteRanges.isEmpty else { return rawPayload }
        var bytes = [UInt8](rawPayload)
        for range in redactedByteRanges {
            for index in range.clamped(to: 0..<bytes.count) { bytes[index] = 0 }
        }
        return Data(bytes)
    }

    /// Format arbitrary bytes as an offset + hex + ASCII dump, masking specified ranges.
    public static func formatHexDump(
        _ data: Data,
        bytesPerLine: Int = 16,
        redactedRanges: [Range<Int>] = []
    ) -> String {
        let width = max(1, bytesPerLine)
        guard !data.isEmpty else { return "(empty payload)" }

        let base = data.startIndex
        let total = data.count
        var lines: [String] = []
        lines.reserveCapacity((total + width - 1) / width)

        func isRedacted(_ offset: Int) -> Bool {
            for range in redactedRanges where range.contains(offset) {
                return true
            }
            return false
        }

        var offset = 0
        while offset < total {
            let lineEnd = min(offset + width, total)
            var hexPart = ""
            hexPart.reserveCapacity(width * 3 + 2)
            var asciiPart = ""
            asciiPart.reserveCapacity(width)

            for i in 0..<width {
                if i == width / 2 && width >= 8 {
                    hexPart.append(" ")
                }
                let idx = offset + i
                if idx < lineEnd {
                    if isRedacted(idx) {
                        hexPart.append("** ")
                        asciiPart.append("*")
                    } else {
                        let byte = data[base + idx]
                        hexPart.append(byte.hex(2, uppercase: false))
                        hexPart.append(" ")
                        if byte >= 0x20 && byte <= 0x7E {
                            asciiPart.append(Character(UnicodeScalar(byte)))
                        } else {
                            asciiPart.append(".")
                        }
                    }
                } else {
                    hexPart.append("   ")
                }
            }

            let offsetStr = offset.hex(4, uppercase: false)
            lines.append("\(offsetStr)  \(hexPart) |\(asciiPart)|")
            offset += width
        }

        return lines.joined(separator: "\n")
    }
}

// MARK: - Protocol Dissector

/// Turns a captured AppleTalk packet into readable fields, from the Ethernet frame up to AFP.
///
/// *Inside AppleTalk, 2nd Ed.*: frames Ch. 2–3, DDP Ch. 4, RTMP Ch. 5, AEP Ch. 6, NBP Ch. 7, ZIP Ch. 8, ATP Ch. 9,
/// PAP Ch. 10, ASP Ch. 11, ADSP Ch. 12 and AFP Ch. 13. Also AFP 2.1–3.x.
public enum AppleTalkPacketDecoder {

    // MARK: - Public Entry Points

    /// Decode a raw Ethernet / IEEE 802.3 SNAP (or IEEE 802.1Q VLAN-tagged) frame into a
    /// structured ``DecodedAppleTalkPacket``.
    ///
    /// Handles both Phase 1 Ethernet II (`EtherType 0x809B` AppleTalk / `0x80F3` AARP) and
    /// Phase 2 IEEE 802.3 + 802.2 LLC/SNAP (*Inside AppleTalk, 2nd Ed.*, Ch. 3 pp. 3-5–3-8),
    /// computing exact DDP header length (13-byte extended vs 5-byte short, Ch. 4 Figs. 4-3/4-4)
    /// so credential redaction offsets align accurately with `rawPayload`.
    /// Returns `nil` if the frame is not an AppleTalk (EtherTalk / AARP) frame.
    public static func decodeFrame(
        _ frame: Data,
        timestamp: Date = Date(),
        interface: String = "",
        id: UInt64 = 0
    ) -> DecodedAppleTalkPacket? {
        guard frame.count >= 14, let parsed = EtherTalkFramer.parseDetailed(frame) else {
            return nil
        }

        let base = frame.startIndex
        let dstMACBytes = Array(frame[base..<(base + 6)])
        let srcMACBytes = Array(frame[(base + 6)..<(base + 12)])
        let dstMAC = formatMAC(dstMACBytes)
        let srcMAC = formatMAC(srcMACBytes)

        // Inspect L2 framing: optional 4-byte IEEE 802.1Q VLAN tag (TPID 0x8100), then
        // Phase 1 Ethernet II (no LLC/SNAP) vs Phase 2 802.3 + 8-byte LLC/SNAP (Ch. 3 pp. 3-5–3-8).
        var typeOffset = 12
        var vlanID: UInt16?
        let firstType = readUInt16BE(frame, at: typeOffset) ?? 0
        if firstType == EtherTalkConstants.vlanEtherType, frame.count >= 18 {
            if let tci = readUInt16BE(frame, at: 14) {
                // IEEE 802.1Q TCI bits 11..0 hold the 12-bit VLAN Identifier (VID).
                vlanID = tci & 0x0FFF
            }
            typeOffset = 16
        }
        let typeOrLen = readUInt16BE(frame, at: typeOffset) ?? 0
        let isEthernetII = (parsed.framing == .phase1EthernetII)
        let payloadStartInFrame = typeOffset + 2 + (isEthernetII ? 0 : 8)

        var l2Details: [(field: String, value: String)] = [
            ("Source MAC", srcMAC),
            ("Destination MAC", dstMAC),
            ("Framing", isEthernetII ? "Ethernet II (Phase 1)" : "802.3 LLC/SNAP (Phase 2)"),
        ]
        if let vlanID {
            l2Details.append(("VLAN ID", "\(vlanID)"))
        }
        if parsed.hadPadded8023Length {
            l2Details.append(("Wire Doctor", "Tolerated 4-byte-padded 802.3 length (\(typeOrLen)B -> \(8 + parsed.payload.count)B; BlueSCSI-v2 #400)"))
        }

        if !parsed.isAppleTalk {
            return decodeAARP(
                payload: parsed.payload,
                frame: frame,
                srcMAC: srcMAC,
                dstMAC: dstMAC,
                l2Details: l2Details,
                timestamp: timestamp,
                interface: interface,
                id: id
            )
        }

        // AppleTalk DDP inside EtherTalk frame (Ch. 4 pp. 4-13–4-17).
        // EtherTalk Phase 1 (Ethernet II 0x809B) prepends a 3-byte LLAP header [dstNode, srcNode, lapType]
        // before the DDP header (*Inside AppleTalk, 1st Ed.*; Ch. 1 Fig. 1-2 p. 1-7).
        let ddpRawBytes: Data
        let llapOffset: Int
        let parsedDDP: DDPDatagram?
        if isEthernetII,
           let llap = EtherTalkFramer.parsePhase1LLAPPayload(parsed.payload),
           let llapDDP = DDPHelper.parse(llap.ddpData, lapType: llap.lapType) {
            l2Details.append(("LLAP", "src=\(llap.sourceNode) dst=\(llap.destinationNode) type=\(llap.lapType == 1 ? "Short DDP (1)" : "Long DDP (2)")"))
            ddpRawBytes = llap.ddpData
            llapOffset = 3
            parsedDDP = llapDDP
        } else {
            ddpRawBytes = parsed.payload
            llapOffset = 0
            parsedDDP = DDPHelper.parse(parsed.payload)
        }

        guard let ddp = parsedDDP else {
            var details = l2Details
            details.append(("DDP", "Malformed or truncated (\(parsed.payload.count) bytes)"))
            return DecodedAppleTalkPacket(
                id: id,
                timestamp: timestamp,
                interface: interface,
                protocolKind: .ddp,
                sourceAddress: srcMAC,
                destinationAddress: dstMAC,
                sourceMAC: srcMAC,
                destinationMAC: dstMAC,
                length: frame.count,
                summary: "Malformed DDP (\(parsed.payload.count) bytes)",
                details: details,
                rawPayload: frame
            )
        }

        // Extract DDP header metadata per Inside AppleTalk Ch. 4 Figs. 4-3 & 4-4 (pp. 4-15–4-17):
        // Bytes 0..1: bits 15..14 reserved 0, bits 13..10 = 4-bit hop count (0..15), bits 9..0 = 10-bit length.
        // Extended (long) 13-byte headers are always required on EtherTalk/extended networks (Ch. 4 p. 4-14).
        let ddpLenWord = readUInt16BE(ddpRawBytes, at: 0) ?? 0
        let ddpLength = Int(ddpLenWord & DDPConstants.lengthMask)
        let isLongDDP = !ddp.isShortHeader && ddpLength >= DDPConstants.longHeaderSize && ddpRawBytes.count >= DDPConstants.longHeaderSize
        let ddpHeaderSize = isLongDDP ? DDPConstants.longHeaderSize : DDPConstants.shortHeaderSize
        let hopCount = isLongDDP ? Int((ddpLenWord >> 10) & 0x0F) : 0
        let checksum = isLongDDP ? (readUInt16BE(ddpRawBytes, at: 2) ?? 0) : 0
        let ddpPayloadOffsetInFrame = payloadStartInFrame + llapOffset + ddpHeaderSize

        let datagram = AppleTalkDatagram(
            sourceNet: ddp.source.network,
            sourceNode: ddp.source.node,
            sourceSocket: ddp.source.socket,
            destinationNet: ddp.destination.network,
            destinationNode: ddp.destination.node,
            destinationSocket: ddp.destination.socket,
            protocolType: ddp.protocolType,
            payload: ddp.payload,
            linkSource: srcMACBytes
        )

        var headerDetails = l2Details
        headerDetails.append(("DDP Header", isLongDDP ? "Long (\(ddpLength)B, hops \(hopCount), cksum 0x\(checksum.hex(4)))" : "Short (\(ddpLength)B)"))

        return decodeDatagramInternal(
            datagram,
            rawPayload: frame,
            payloadBaseOffset: ddpPayloadOffsetInFrame,
            sourceMAC: srcMAC,
            destinationMAC: dstMAC,
            prefixDetails: headerDetails,
            timestamp: timestamp,
            interface: interface,
            id: id
        )
    }

    /// Decode a DDP datagram (e.g. received from `XPCDDPDatagramIO` or `AppleTalkUDPTunnelService`).
    public static func decodeDatagram(
        _ datagram: AppleTalkDatagram,
        timestamp: Date = Date(),
        interface: String = "",
        id: UInt64 = 0
    ) -> DecodedAppleTalkPacket {
        let srcMAC = datagram.linkSource.map(formatMAC)
        var prefixDetails: [(field: String, value: String)] = []
        if let srcMAC {
            prefixDetails.append(("Source MAC", srcMAC))
        }
        return decodeDatagramInternal(
            datagram,
            rawPayload: datagram.payload,
            payloadBaseOffset: 0,
            sourceMAC: srcMAC,
            destinationMAC: nil,
            prefixDetails: prefixDetails,
            timestamp: timestamp,
            interface: interface,
            id: id
        )
    }

    // MARK: - AARP Dissector

    /// Dissect an AppleTalk Address Resolution Protocol (AARP) packet (`EtherType/SNAP PID 0x80F3`)
    /// per *Inside AppleTalk, Second Edition*, Ch. 2 (pp. 2-1–2-12: function `1`=Request,
    /// `2`=Response, `3`=Probe; 4-byte `[0x00, netHi, netLo, node]` protocol addresses).
    private static func decodeAARP(
        payload: Data,
        frame: Data,
        srcMAC: String,
        dstMAC: String,
        l2Details: [(field: String, value: String)],
        timestamp: Date,
        interface: String,
        id: UInt64
    ) -> DecodedAppleTalkPacket {
        var details = l2Details
        guard let aarp = AARPHelper.parse(payload) else {
            details.append(("AARP", "Malformed or truncated (\(payload.count) bytes)"))
            return DecodedAppleTalkPacket(
                id: id,
                timestamp: timestamp,
                interface: interface,
                protocolKind: .aarp,
                sourceAddress: srcMAC,
                destinationAddress: dstMAC,
                sourceMAC: srcMAC,
                destinationMAC: dstMAC,
                length: frame.count,
                summary: "Malformed AARP (\(payload.count) bytes)",
                details: details,
                rawPayload: frame
            )
        }

        let opName: String
        switch aarp.function {
        case 1: opName = "Request"
        case 2: opName = "Response"
        case 3: opName = "Probe"
        default: opName = "Unknown(\(aarp.function))"
        }

        let srcProto = formatAARPProto(aarp.sourceProto)
        let tgtProto = formatAARPProto(aarp.targetProto)
        let senderMAC = formatMAC(aarp.sourceMac.bytes)
        let targetMAC = formatMAC(aarp.targetMac.bytes)

        details.append(("AARP Operation", "\(opName) (\(aarp.function))"))
        details.append(("Sender Protocol", srcProto))
        details.append(("Sender Hardware", senderMAC))
        details.append(("Target Protocol", tgtProto))
        details.append(("Target Hardware", targetMAC))

        let summary: String
        switch aarp.function {
        case 1:
            summary = "AARP Request: Who has \(tgtProto)? Tell \(srcProto)"
        case 2:
            summary = "AARP Response: \(srcProto) is at \(senderMAC)"
        case 3:
            summary = "AARP Probe: Claiming \(tgtProto) from \(senderMAC)"
        default:
            summary = "AARP Op \(aarp.function): \(srcProto) -> \(tgtProto)"
        }

        return DecodedAppleTalkPacket(
            id: id,
            timestamp: timestamp,
            interface: interface,
            protocolKind: .aarp,
            sourceAddress: srcProto,
            destinationAddress: aarp.function == 2 ? tgtProto : dstMAC,
            sourceMAC: srcMAC,
            destinationMAC: dstMAC,
            length: frame.count,
            summary: summary,
            details: details,
            rawPayload: frame
        )
    }

    // MARK: - DDP Dispatch

    private static func decodeDatagramInternal(
        _ datagram: AppleTalkDatagram,
        rawPayload: Data,
        payloadBaseOffset: Int,
        sourceMAC: String?,
        destinationMAC: String?,
        prefixDetails: [(field: String, value: String)],
        timestamp: Date,
        interface: String,
        id: UInt64
    ) -> DecodedAppleTalkPacket {
        let srcAddr = formatDDPAddress(network: datagram.sourceNet, node: datagram.sourceNode, socket: datagram.sourceSocket)
        let dstAddr = formatDDPAddress(network: datagram.destinationNet, node: datagram.destinationNode, socket: datagram.destinationSocket)
        let ddpTypeName = DDPHelper.protocolTypeName(datagram.protocolType)

        var details = prefixDetails
        details.append(("DDP Source", srcAddr))
        details.append(("DDP Destination", dstAddr))
        details.append(("DDP Type", "\(datagram.protocolType) (\(ddpTypeName))"))
        details.append(("DDP Payload", "\(datagram.payload.count) bytes"))

        // Dispatch on DDP protocol type per Inside AppleTalk 2nd Ed., App. C Fig. C-3 (p. C-7):
        // 1=RTMP Data, 2=NBP, 3=ATP, 4=AEP, 5=RTMP Request, 6=ZIP, 7=ADSP.
        let decoded: UpperLayerResult
        switch datagram.protocolType {
        case DDPConstants.protocolRTMPData:
            decoded = decodeRTMPData(datagram.payload)
        case DDPConstants.protocolRTMPRequest:
            decoded = decodeRTMPRequest(datagram.payload)
        case DDPConstants.protocolZIP:
            decoded = decodeDDPZIP(datagram.payload)
        case DDPConstants.protocolNBP:
            decoded = decodeNBP(datagram.payload)
        case DDPConstants.protocolATP:
            decoded = decodeATP(
                datagram: datagram,
                payloadBaseOffset: payloadBaseOffset
            )
        case DDPConstants.protocolAEP:
            decoded = decodeAEP(datagram.payload)
        case DDPConstants.protocolADSP: // ADSP (DDP type 7, Inside AppleTalk 2nd Ed., Ch. 12 & App. C Fig. C-3 p. C-7)
            decoded = decodeADSP(datagram.payload)
        default:
            decoded = UpperLayerResult(
                protocolKind: .ddp,
                summary: "DDP Type \(datagram.protocolType) (\(datagram.payload.count) bytes)",
                details: [],
                redactedRanges: []
            )
        }

        details.append(contentsOf: decoded.details)

        return DecodedAppleTalkPacket(
            id: id,
            timestamp: timestamp,
            interface: interface,
            protocolKind: decoded.protocolKind,
            sourceAddress: srcAddr,
            destinationAddress: dstAddr,
            sourceMAC: sourceMAC,
            destinationMAC: destinationMAC,
            length: rawPayload.count,
            summary: decoded.summary,
            details: details,
            rawPayload: rawPayload,
            redactedByteRanges: decoded.redactedRanges
        )
    }

    struct UpperLayerResult {
        let protocolKind: AppleTalkPacketProtocol
        let summary: String
        let details: [(field: String, value: String)]
        let redactedRanges: [Range<Int>]
    }


    // MARK: - Formatting & Safe Parsing Helpers

    static func formatDDPAddress(network: UInt16, node: UInt8, socket: UInt8) -> String {
        "\(network).\(node):\(socket)"
    }

    static func formatMAC(_ bytes: [UInt8]) -> String {
        bytes.hex(separator: ":")
    }

    static func formatAARPProto(_ proto: [UInt8]) -> String {
        guard proto.count == 4 else { return proto.hex(separator: ":") }
        let net = (UInt16(proto[1]) << 8) | UInt16(proto[2])
        let node = proto[3]
        return "\(net).\(node)"
    }

    static func readUInt16BE(_ data: Data, at offset: Int) -> UInt16? {
        guard offset >= 0, offset + 2 <= data.count else { return nil }
        let s = data.startIndex + offset
        return (UInt16(data[s]) << 8) | UInt16(data[s + 1])
    }

    static func decodePascalString(_ data: Data, offset: Int) -> String? {
        guard offset >= 0, offset < data.count else { return nil }
        let s = data.startIndex + offset
        let len = Int(data[s])
        guard offset + 1 + len <= data.count else { return nil }
        return AppleTalkNameCodec.decode(data[(s + 1)..<(s + 1 + len)])
    }

    static func readPascalString(_ data: Data, offset: inout Int) -> String? {
        guard offset >= 0, offset < data.count else { return nil }
        let s = data.startIndex + offset
        let len = Int(data[s])
        guard offset + 1 + len <= data.count else { return nil }
        let str = AppleTalkNameCodec.decode(data[(s + 1)..<(s + 1 + len)])
        offset += 1 + len
        return str
    }

    static func readAFPTypedString(_ data: Data, offset: inout Int) -> String? {
        guard offset >= 0, offset < data.count else { return nil }
        let s = data.startIndex
        let pathType = data[s + offset]
        offset += 1
        if pathType == 3 { // UTF-8 typed name: 2-byte length
            guard offset + 2 <= data.count else { return nil }
            let len = Int((UInt16(data[s + offset]) << 8) | UInt16(data[s + offset + 1]))
            offset += 2
            guard offset + len <= data.count else { return nil }
            let str = String(decoding: data[(s + offset)..<(s + offset + len)], as: UTF8.self)
            offset += len
            return str
        } else {
            return readPascalString(data, offset: &offset)
        }
    }
}
