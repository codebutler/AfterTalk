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
import FoundationEssentials
#else
import Foundation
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
        let normalized = trimWhitespace(filterToken).lowercased()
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
            let token = trimWhitespace(String(part))
            guard !token.isEmpty else { continue }
            if let proto = AppleTalkPacketProtocol(filterToken: token) {
                result.insert(proto)
            } else {
                invalid.append(token)
            }
        }
        return (result, invalid)
    }
}

private func trimWhitespace(_ string: String) -> String {
    guard let first = string.firstIndex(where: { !$0.isWhitespace }),
          let last = string.lastIndex(where: { !$0.isWhitespace }) else {
        return ""
    }
    return String(string[first...last])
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
        let needle = trimWhitespace(searchQuery).lowercased()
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

/// Pure-Swift, stateless AppleTalk packet dissector covering Ethernet/802.3 SNAP L2 framing
/// (*Inside AppleTalk, 2nd Ed.*, Ch. 2–3) through DDP (Ch. 4) and all upper-layer protocols
/// (RTMP Ch. 5, AEP Ch. 6, NBP Ch. 7, ZIP Ch. 8, ATP Ch. 9, PAP Ch. 10, ASP Ch. 11,
/// ADSP Ch. 12, and AFP Ch. 13 / AFP 2.1–3.x).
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
        guard frame.count >= 14, let parsed = EtherTalkFramer.parse(frame) else {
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
        let isEthernetII = (typeOrLen == EtherTalkConstants.appleTalkPID || typeOrLen == EtherTalkConstants.aarpPID)
        let payloadStartInFrame = typeOffset + 2 + (isEthernetII ? 0 : 8)

        var l2Details: [(field: String, value: String)] = [
            ("Source MAC", srcMAC),
            ("Destination MAC", dstMAC),
            ("Framing", isEthernetII ? "Ethernet II (Phase 1)" : "802.3 LLC/SNAP (Phase 2)"),
        ]
        if let vlanID {
            l2Details.append(("VLAN ID", "\(vlanID)"))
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
        guard let ddp = DDPHelper.parse(parsed.payload) else {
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
        let ddpLenWord = readUInt16BE(parsed.payload, at: 0) ?? 0
        let ddpLength = Int(ddpLenWord & DDPConstants.lengthMask)
        let isLongDDP = ddpLength >= DDPConstants.longHeaderSize && parsed.payload.count >= DDPConstants.longHeaderSize
        let ddpHeaderSize = isLongDDP ? DDPConstants.longHeaderSize : DDPConstants.shortHeaderSize
        let hopCount = isLongDDP ? Int((ddpLenWord >> 10) & 0x0F) : 0
        let checksum = isLongDDP ? (readUInt16BE(parsed.payload, at: 2) ?? 0) : 0
        let ddpPayloadOffsetInFrame = payloadStartInFrame + ddpHeaderSize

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

    private struct UpperLayerResult {
        let protocolKind: AppleTalkPacketProtocol
        let summary: String
        let details: [(field: String, value: String)]
        let redactedRanges: [Range<Int>]
    }

    // MARK: - RTMP Dissector

    /// Dissect an RTMP Data or Response packet (DDP protocol type `1`) per
    /// *Inside AppleTalk, Second Edition*, Ch. 5 (pp. 5-1–5-26: Phase 2 extended 6-byte range
    /// tuples `[startNet:2][0x80|dist:1][endNet:2][ver:1]` vs Phase 1 3-byte tuples).
    private static func decodeRTMPData(_ payload: Data) -> UpperLayerResult {
        guard let header = RTMPParser.parseData(payload) else {
            return UpperLayerResult(
                protocolKind: .rtmp,
                summary: "RTMP Data (malformed, \(payload.count) bytes)",
                details: [("RTMP", "Malformed or truncated RTMP Data")],
                redactedRanges: []
            )
        }

        let tupleCount = countRTMPTuples(payload, isExtended: header.isExtended)
        let routerStr = "\(header.routerNet).\(header.routerNode)"
        let rangeStr = "\(header.networkRange.start)-\(header.networkRange.end)"
        let modeStr = header.isExtended ? "Extended (Phase 2)" : "Non-extended (Phase 1)"

        var details: [(field: String, value: String)] = [
            ("RTMP Kind", payload.count == 4 ? "Response" : "Data"),
            ("RTMP Mode", modeStr),
            ("Router", routerStr),
            ("THIS-NET-RANGE", rangeStr),
            ("Route Tuples", "\(tupleCount)"),
        ]

        let summary: String
        if header.isExtended {
            summary = "RTMP Data: Router \(routerStr), Range \(rangeStr) (\(tupleCount) \(tupleCount == 1 ? "tuple" : "tuples"))"
        } else if payload.count == 4 {
            summary = "RTMP Response: Router \(routerStr) (Net \(header.routerNet))"
        } else {
            summary = "RTMP Data (Phase 1): Router \(routerStr), Net \(header.routerNet) (\(tupleCount) \(tupleCount == 1 ? "tuple" : "tuples"))"
        }

        // Summarize up to the first 3 non-local routing tuples if present
        let routes = parseRTMPTuples(payload, isExtended: header.isExtended, limit: 4)
        for (idx, route) in routes.enumerated() {
            details.append(("Tuple[\(idx)]", route))
        }

        return UpperLayerResult(protocolKind: .rtmp, summary: summary, details: details, redactedRanges: [])
    }

    /// Dissect an RTMP Request or Route Data Request packet (DDP protocol type `5`) per
    /// *Inside AppleTalk, Second Edition*, Ch. 5 (`0x01`=Request, `0x02`=RDR split horizon,
    /// `0x03`=RDR no split horizon).
    private static func decodeRTMPRequest(_ payload: Data) -> UpperLayerResult {
        guard let fn = payload.first else {
            return UpperLayerResult(
                protocolKind: .rtmp,
                summary: "RTMP Request (empty)",
                details: [("RTMP Function", "Missing (0 bytes)")],
                redactedRanges: []
            )
        }
        let name: String
        switch fn {
        case RTMPConstants.requestFunction:
            name = "RTMP Request"
        case RTMPConstants.routeDataRequestSplitHorizon:
            name = "RDR (Split Horizon)"
        case RTMPConstants.routeDataRequestNoSplitHorizon:
            name = "RDR (No Split Horizon)"
        default:
            name = "Unknown (0x\(fn.hex(2)))"
        }
        return UpperLayerResult(
            protocolKind: .rtmp,
            summary: "RTMP \(name)",
            details: [("RTMP Function", "\(name) (0x\(fn.hex(2)))")],
            redactedRanges: []
        )
    }

    private static func countRTMPTuples(_ data: Data, isExtended: Bool) -> Int {
        guard data.count > 4 else { return 0 }
        let base = data.startIndex
        var offset = isExtended ? 4 : 7
        if !isExtended && data.count < 7 { return 0 }
        var count = 0
        while offset + 3 <= data.count {
            let distByte = data[base + offset + 2]
            if (distByte & 0x80) != 0 {
                guard offset + 6 <= data.count else { break }
                count += 1
                offset += 6
            } else {
                count += 1
                offset += 3
            }
        }
        return count
    }

    private static func parseRTMPTuples(_ data: Data, isExtended: Bool, limit: Int) -> [String] {
        guard data.count > 4 else { return [] }
        let base = data.startIndex
        var offset = isExtended ? 4 : 7
        if !isExtended && data.count < 7 { return [] }
        var out: [String] = []
        while offset + 3 <= data.count && out.count < limit {
            let startNet = (UInt16(data[base + offset]) << 8) | UInt16(data[base + offset + 1])
            let distByte = data[base + offset + 2]
            let dist = distByte & 0x1F
            if (distByte & 0x80) != 0 {
                guard offset + 6 <= data.count else { break }
                let endNet = (UInt16(data[base + offset + 3]) << 8) | UInt16(data[base + offset + 4])
                out.append("\(startNet)-\(endNet) (dist \(dist))")
                offset += 6
            } else {
                out.append("\(startNet) (dist \(dist))")
                offset += 3
            }
        }
        return out
    }

    // MARK: - DDP ZIP Dissector

    /// Dissect a Zone Information Protocol (ZIP) DDP packet (DDP protocol type `6`) per
    /// *Inside AppleTalk, Second Edition*, Ch. 8 (pp. 8-1–8-24: `1`=Query, `2`=Reply,
    /// `5`=GetNetInfo Request, `6`=GetNetInfo Reply, `7`=Notify, `8`=Extended Reply).
    private static func decodeDDPZIP(_ payload: Data) -> UpperLayerResult {
        guard let fn = payload.first else {
            return UpperLayerResult(
                protocolKind: .zip,
                summary: "ZIP (empty)",
                details: [("ZIP Function", "Missing (0 bytes)")],
                redactedRanges: []
            )
        }
        let base = payload.startIndex

        switch fn {
        case ZIPConstants.getNetInfoRequest:
            // Byte 0 = 5, bytes 1..5 = 5 reserved zero bytes, byte 6 = zoneLen, bytes 7.. = zoneName
            var requestedZone = ""
            if payload.count >= 7 {
                let zLen = Int(payload[base + 6])
                if 7 + zLen <= payload.count {
                    requestedZone = AppleTalkNameCodec.decode(payload[(base + 7)..<(base + 7 + zLen)])
                }
            }
            let zoneLabel = requestedZone.isEmpty ? "(default)" : requestedZone
            return UpperLayerResult(
                protocolKind: .zip,
                summary: "ZIP GetNetInfo Request (zone: \(zoneLabel))",
                details: [
                    ("ZIP Function", "GetNetInfo Request (5)"),
                    ("Requested Zone", zoneLabel),
                ],
                redactedRanges: []
            )

        case ZIPConstants.getNetInfoReply:
            guard let reply = ZIPParser.parseGetNetInfoReply(payload) else {
                return UpperLayerResult(
                    protocolKind: .zip,
                    summary: "ZIP GetNetInfo Reply (malformed, \(payload.count) bytes)",
                    details: [("ZIP Function", "GetNetInfo Reply (6) — malformed")],
                    redactedRanges: []
                )
            }
            var flagNames: [String] = []
            if reply.zoneInvalid { flagNames.append("ZoneInvalid") }
            if reply.useBroadcast { flagNames.append("UseBroadcast") }
            if reply.onlyOneZone { flagNames.append("OnlyOneZone") }
            let flagsDesc = flagNames.isEmpty ? "None (0x\(reply.flags.hex(2)))" : "\(flagNames.joined(separator: ", ")) (0x\(reply.flags.hex(2)))"
            let rangeStr = "\(reply.networkRange.start)-\(reply.networkRange.end)"
            let mcastStr = reply.multicastAddress.isEmpty ? "(none)" : formatMAC(reply.multicastAddress)

            var details: [(field: String, value: String)] = [
                ("ZIP Function", "GetNetInfo Reply (6)"),
                ("Flags", flagsDesc),
                ("Cable Range", rangeStr),
                ("Requested Zone", reply.requestedZoneName.isEmpty ? "(none)" : reply.requestedZoneName),
                ("Multicast MAC", mcastStr),
            ]
            if let defZone = reply.defaultZoneName {
                details.append(("Default Zone", defZone))
            }
            let zoneSummary = reply.effectiveZone.map { ", Zone '\($0)'" } ?? ""
            return UpperLayerResult(
                protocolKind: .zip,
                summary: "ZIP GetNetInfo Reply: Range \(rangeStr)\(zoneSummary)",
                details: details,
                redactedRanges: []
            )

        case 1: // ZIP Query
            let count = payload.count >= 2 ? Int(payload[base + 1]) : 0
            var nets: [String] = []
            var offset = 2
            for _ in 0..<count where offset + 2 <= payload.count {
                let net = (UInt16(payload[base + offset]) << 8) | UInt16(payload[base + offset + 1])
                nets.append("\(net)")
                offset += 2
            }
            var details: [(field: String, value: String)] = [
                ("ZIP Function", "Query (1)"),
                ("Network Count", "\(count)"),
            ]
            if !nets.isEmpty {
                details.append(("Networks", nets.prefix(8).joined(separator: ", ")))
            }
            return UpperLayerResult(
                protocolKind: .zip,
                summary: "ZIP Query (\(count) \(count == 1 ? "network" : "networks"))",
                details: details,
                redactedRanges: []
            )

        case 2, 8: // ZIP Reply / Extended Reply
            let isExt = (fn == 8)
            let count = payload.count >= 2 ? Int(payload[base + 1]) : 0
            var entries: [String] = []
            var offset = 2
            while offset + 3 <= payload.count && entries.count < 16 {
                let net = (UInt16(payload[base + offset]) << 8) | UInt16(payload[base + offset + 1])
                let zLen = Int(payload[base + offset + 2])
                offset += 3
                guard offset + zLen <= payload.count else { break }
                let zone = AppleTalkNameCodec.decode(payload[(base + offset)..<(base + offset + zLen)])
                offset += zLen
                entries.append("\(net)=\(zone)")
            }
            let label = isExt ? "Extended Reply" : "Reply"
            var details: [(field: String, value: String)] = [
                ("ZIP Function", "\(label) (\(fn))"),
                ("Count", "\(count)"),
            ]
            if !entries.isEmpty {
                details.append(("Zones", entries.joined(separator: ", ")))
            }
            return UpperLayerResult(
                protocolKind: .zip,
                summary: "ZIP \(label) (\(entries.isEmpty ? "\(count)" : entries.prefix(3).joined(separator: ", ")))",
                details: details,
                redactedRanges: []
            )

        case 7: // ZIP Notify
            return UpperLayerResult(
                protocolKind: .zip,
                summary: "ZIP Notify (\(payload.count) bytes)",
                details: [("ZIP Function", "Notify (7)")],
                redactedRanges: []
            )

        default:
            return UpperLayerResult(
                protocolKind: .zip,
                summary: "ZIP Function \(fn) (\(payload.count) bytes)",
                details: [("ZIP Function", "Unknown (\(fn))")],
                redactedRanges: []
            )
        }
    }

    // MARK: - NBP Dissector

    /// Dissect a Name Binding Protocol (NBP) packet (DDP protocol type `2`) per
    /// *Inside AppleTalk, Second Edition*, Ch. 7 (pp. 7-1–7-17: byte 0 = `[Func:4][TupleCount:4]`,
    /// byte 1 = `NBP ID`; functions `1`=BrRq, `2`=LkUp, `3`=LkUp-Reply, `4`=FwdReq).
    private static func decodeNBP(_ payload: Data) -> UpperLayerResult {
        guard payload.count >= 2 else {
            return UpperLayerResult(
                protocolKind: .nbp,
                summary: "NBP (malformed, \(payload.count) bytes)",
                details: [("NBP", "Truncated NBP header (\(payload.count) bytes)")],
                redactedRanges: []
            )
        }

        let base = payload.startIndex
        let fn = payload[base] >> 4
        let tupleCount = Int(payload[base] & 0x0F)
        let nbpID = payload[base + 1]

        let fnName: String
        switch fn {
        case NBPConstants.brRq:        fnName = "BrRq"
        case NBPConstants.lookup:      fnName = "LkUp"
        case NBPConstants.lookupReply: fnName = "LkUp-Reply"
        case NBPConstants.fwdReq:      fnName = "FwdReq"
        default:                       fnName = "Op(\(fn))"
        }

        // Reuse NBPParser for LkUp and LkUp-Reply; parse BrRq/FwdReq with the identical tuple wire layout
        let tuples: [NBPTuple]
        if fn == NBPConstants.lookup, let req = NBPParser.parseLookupRequest(payload) {
            tuples = [req.tuple]
        } else if fn == NBPConstants.lookupReply {
            tuples = NBPParser.parseLookupReply(payload)
        } else {
            tuples = parseNBPTuples(payload, count: tupleCount)
        }

        var details: [(field: String, value: String)] = [
            ("NBP Function", "\(fnName) (\(fn))"),
            ("NBP ID", "\(nbpID)"),
            ("Tuple Count", "\(tupleCount) (decoded \(tuples.count))"),
        ]

        var formattedTuples: [String] = []
        for (i, t) in tuples.enumerated() {
            let entity = "\(t.object):\(t.type)@\(t.zone)"
            let addr = "\(t.network).\(t.node):\(t.socket)"
            formattedTuples.append(entity)
            details.append(("Tuple[\(i)]", "\(entity) (\(addr))"))
        }

        let summary: String
        if let first = formattedTuples.first {
            if tuples.count > 1 {
                summary = "NBP \(fnName) ID=\(nbpID): \(first) (+\(tuples.count - 1) more)"
            } else if fn == NBPConstants.lookupReply, let t = tuples.first {
                summary = "NBP \(fnName) ID=\(nbpID): \(first) -> \(t.network).\(t.node):\(t.socket)"
            } else {
                summary = "NBP \(fnName) ID=\(nbpID): \(first)"
            }
        } else {
            summary = "NBP \(fnName) ID=\(nbpID) (\(tupleCount) \(tupleCount == 1 ? "tuple" : "tuples"))"
        }

        return UpperLayerResult(protocolKind: .nbp, summary: summary, details: details, redactedRanges: [])
    }

    private static func parseNBPTuples(_ data: Data, count: Int) -> [NBPTuple] {
        guard data.count >= 2 else { return [] }
        let base = data.startIndex
        var offset = 2
        var tuples: [NBPTuple] = []
        tuples.reserveCapacity(count)

        for _ in 0..<count {
            guard offset + 5 <= data.count else { break }
            let net = (UInt16(data[base + offset]) << 8) | UInt16(data[base + offset + 1])
            let node = data[base + offset + 2]
            let socket = data[base + offset + 3]
            offset += 5 // includes enumerator

            guard offset < data.count else { break }
            let objLen = Int(data[base + offset])
            offset += 1
            guard offset + objLen <= data.count else { break }
            let obj = AppleTalkNameCodec.decode(data[(base + offset)..<(base + offset + objLen)])
            offset += objLen

            guard offset < data.count else { break }
            let typeLen = Int(data[base + offset])
            offset += 1
            guard offset + typeLen <= data.count else { break }
            let type = AppleTalkNameCodec.decode(data[(base + offset)..<(base + offset + typeLen)])
            offset += typeLen

            guard offset < data.count else { break }
            let zoneLen = Int(data[base + offset])
            offset += 1
            guard offset + zoneLen <= data.count else { break }
            let zone = AppleTalkNameCodec.decode(data[(base + offset)..<(base + offset + zoneLen)])
            offset += zoneLen

            tuples.append(NBPTuple(network: net, node: node, socket: socket, object: obj, type: type, zone: zone))
        }
        return tuples
    }

    // MARK: - ATP / ZIP-over-ATP / PAP / ASP Dissector

    /// Dissect an ATP packet (DDP protocol type `3`) and its upper-layer ZIP, PAP, or ASP/AFP payload
    /// per *Inside AppleTalk, Second Edition*, Ch. 9 (pp. 9-13–9-15, **Fig. 9-7** p. 9-14),
    /// Ch. 8 (ZIP-over-ATP), Ch. 10 (PAP), and Ch. 11/13 (ASP/AFP).
    private static func decodeATP(
        datagram: AppleTalkDatagram,
        payloadBaseOffset: Int
    ) -> UpperLayerResult {
        let payload = datagram.payload
        // Ch. 9 Fig. 9-7 (p. 9-14): fixed 8-byte ATP header (CI, Bitmap/Seq, TID[2], UserBytes[4]).
        guard payload.count >= 8 else {
            return UpperLayerResult(
                protocolKind: .atp,
                summary: "ATP (malformed, \(payload.count) bytes)",
                details: [("ATP", "Truncated ATP header (\(payload.count) bytes, expected >= 8)")],
                redactedRanges: []
            )
        }

        let base = payload.startIndex
        let ctrl = payload[base]                                                // Byte 0: Control Information
        let bitmapOrSeq = payload[base + 1]                                     // Byte 1: Bitmap (TReq) / SeqNo 0..7 (TResp)
        let tid = (UInt16(payload[base + 2]) << 8) | UInt16(payload[base + 3])  // Bytes 2..3: 16-bit BE Transaction ID
        let u0 = payload[base + 4]                                              // Bytes 4..7: 4 ATP User Bytes
        let u1 = payload[base + 5]
        let u2 = payload[base + 6]
        let u3 = payload[base + 7]
        let atpBody = payload.count > 8 ? Data(payload[(base + 8)..<payload.endIndex]) : Data()
        let atpBodyBaseOffset = payloadBaseOffset + 8

        // Control Information bitmasks (Ch. 9 Fig. 9-7 & p. 9-15):
        // Bits 7..6 (0xC0): 01=TReq (0x40), 10=TResp (0x80), 11=TRel (0xC0)
        // Bit 5 (0x20)=XO, Bit 4 (0x10)=EOM, Bit 3 (0x08)=STS, Bits 2..0=TRel timeout indicator
        let ctrlType = ctrl & 0xC0
        let isTReq = (ctrlType == 0x40)
        let isTResp = (ctrlType == 0x80)
        let isTRel = (ctrlType == 0xC0)
        let xo = (ctrl & 0x20) != 0
        let eom = (ctrl & 0x10) != 0
        let sts = (ctrl & 0x08) != 0

        let ctrlDesc = formatATPControl(ctrl)
        let userBytesHex = "\(u0.hex(2)) \(u1.hex(2)) \(u2.hex(2)) \(u3.hex(2))"

        var atpDetails: [(field: String, value: String)] = [
            ("ATP Control", "\(ctrlDesc) (0x\(ctrl.hex(2)))"),
            (isTReq ? "ATP Bitmap" : "ATP SeqNum", isTReq ? "0x\(bitmapOrSeq.hex(2))" : "\(bitmapOrSeq)"),
            ("ATP TID", "\(tid) (0x\(tid.hex(4)))"),
            ("ATP User Bytes", userBytesHex),
        ]

        // 1. ZIP-over-ATP (Socket 6 = ZIS)
        if datagram.sourceSocket == ZIPConstants.socket || datagram.destinationSocket == ZIPConstants.socket {
            return decodeZIPOverATP(
                payload: payload,
                isTReq: isTReq,
                isTResp: isTResp,
                isTRel: isTRel,
                tid: tid,
                u0: u0,
                u2: u2,
                u3: u3,
                atpDetails: atpDetails
            )
        }

        // 2. PAP-over-ATP detection (distinct from ASP using PAP function codes in u1,
        //    ATP direction, ConnID/SeqNo/EOF/status framing, and payload validation).
        if let papResult = tryDecodePAP(
            isTReq: isTReq,
            isTResp: isTResp,
            xo: xo,
            eom: eom,
            bitmapOrSeq: bitmapOrSeq,
            tid: tid,
            u0: u0,
            u1: u1,
            u2: u2,
            u3: u3,
            body: atpBody,
            atpDetails: atpDetails
        ) {
            return papResult
        }

        // 3. ASP-over-ATP detection (with AFP command & credential redaction)
        if let aspResult = tryDecodeASP(
            isTReq: isTReq,
            isTResp: isTResp,
            xo: xo,
            bitmapOrSeq: bitmapOrSeq,
            tid: tid,
            u0: u0,
            u1: u1,
            u2: u2,
            u3: u3,
            body: atpBody,
            bodyBaseOffset: atpBodyBaseOffset,
            atpDetails: atpDetails
        ) {
            return aspResult
        }

        // 4. Generic ATP
        if sts {
            atpDetails.append(("ATP STS", "True"))
        }
        let bodyNote = atpBody.isEmpty ? "" : ", \(atpBody.count)B"
        let seqLabel = isTReq ? "bitmap=0x\(bitmapOrSeq.hex(2))" : (isTResp ? "seq=\(bitmapOrSeq)" : "")
        let summaryParts = [ctrlDesc, "TID=\(tid)", seqLabel].filter { !$0.isEmpty }.joined(separator: " ")
        return UpperLayerResult(
            protocolKind: .atp,
            summary: "ATP \(summaryParts) [\(userBytesHex)]\(bodyNote)",
            details: atpDetails,
            redactedRanges: []
        )
    }

    private static func formatATPControl(_ ctrl: UInt8) -> String {
        let base: String
        switch ctrl & 0xC0 {
        case 0x40: base = "TReq"
        case 0x80: base = "TResp"
        case 0xC0: base = "TRel"
        default:   base = "Unknown"
        }
        var flags: [String] = [base]
        if (ctrl & 0x20) != 0 { flags.append("XO") }
        if (ctrl & 0x10) != 0 { flags.append("EOM") }
        if (ctrl & 0x08) != 0 { flags.append("STS") }
        return flags.joined(separator: "+")
    }

    // MARK: - ZIP-over-ATP Dissector

    /// Dissect a ZIP-over-ATP transaction targeting SAS socket `6` (ZIS) per
    /// *Inside AppleTalk, Second Edition*, Ch. 8 (pp. 8-6–8-8: ATP user byte 0 = `7` GetMyZone,
    /// `8` GetZoneList, `9` GetLocalZones; user bytes 2–3 = 1-based start index).
    private static func decodeZIPOverATP(
        payload: Data,
        isTReq: Bool,
        isTResp: Bool,
        isTRel: Bool,
        tid: UInt16,
        u0: UInt8,
        u2: UInt8,
        u3: UInt8,
        atpDetails: [(field: String, value: String)]
    ) -> UpperLayerResult {
        var details = atpDetails

        if isTReq {
            let startIndex = (UInt16(u2) << 8) | UInt16(u3)
            let fnName: String
            switch u0 {
            case ZIPConstants.atpGetMyZone:     fnName = "GetMyZone"
            case ZIPConstants.atpGetZoneList:   fnName = "GetZoneList"
            case ZIPConstants.atpGetLocalZones: fnName = "GetLocalZones"
            default:                            fnName = "ATP Function \(u0)"
            }
            details.append(("ZIP Function", "\(fnName) (\(u0))"))
            if u0 == ZIPConstants.atpGetZoneList || u0 == ZIPConstants.atpGetLocalZones {
                details.append(("Start Index", "\(startIndex)"))
                return UpperLayerResult(
                    protocolKind: .zip,
                    summary: "ZIP \(fnName) (start=\(startIndex), TID=\(tid))",
                    details: details,
                    redactedRanges: []
                )
            }
            return UpperLayerResult(
                protocolKind: .zip,
                summary: "ZIP \(fnName) (TID=\(tid))",
                details: details,
                redactedRanges: []
            )
        }

        if isTResp, let reply = ZIPParser.parseATPQueryReply(payload) {
            details.append(("ZIP Reply", "LastPacket=\(reply.isLastPacket), Count=\(reply.count)"))
            if !reply.zones.isEmpty {
                details.append(("Zones", reply.zones.joined(separator: ", ")))
            }
            let preview = reply.zones.prefix(3).joined(separator: ", ")
            let suffix = reply.zones.count > 3 ? " (+\(reply.zones.count - 3) more)" : ""
            let zonesStr = preview.isEmpty ? "\(reply.count) zones" : "\(preview)\(suffix)"
            return UpperLayerResult(
                protocolKind: .zip,
                summary: "ZIP Reply (TID=\(tid)): \(zonesStr)\(reply.isLastPacket ? " [Last]" : "")",
                details: details,
                redactedRanges: []
            )
        }

        if isTRel {
            return UpperLayerResult(
                protocolKind: .zip,
                summary: "ZIP TRel (TID=\(tid))",
                details: details,
                redactedRanges: []
            )
        }

        return UpperLayerResult(
            protocolKind: .zip,
            summary: "ZIP over ATP (TID=\(tid))",
            details: details,
            redactedRanges: []
        )
    }

    // MARK: - PAP-over-ATP Dissector

    /// Heuristically identify and dissect a Printer Access Protocol (PAP) packet riding inside ATP
    /// per *Inside AppleTalk, Second Edition*, Ch. 10 (pp. 10-12–10-16, **Figs. 10-3–10-6**;
    /// ATP user byte 0 = `ConnID`, user byte 1 = PAP function `1...9`), avoiding false positives
    /// with ASP packets (Ch. 11) that share ATP transport.
    private static func tryDecodePAP(
        isTReq: Bool,
        isTResp: Bool,
        xo: Bool,
        eom: Bool,
        bitmapOrSeq: UInt8,
        tid: UInt16,
        u0: UInt8,
        u1: UInt8,
        u2: UInt8,
        u3: UInt8,
        body: Data,
        atpDetails: [(field: String, value: String)]
    ) -> UpperLayerResult? {
        guard (1...9).contains(u1) else { return nil }
        var details = atpDetails

        switch u1 {
        case 1: // OpenConn (TReq)
            // U = [ConnID, 0x01, 0, 0], Data = [Rw(1), FlowQuantum(1..8), WaitTime(2)]
            guard isTReq, u2 == 0, u3 == 0, body.count == 4 else { return nil }
            let s = body.startIndex
            let flowQuantum = body[s + 1]
            guard (1...8).contains(flowQuantum) else { return nil }
            let rw = body[s]
            let waitTime = (UInt16(body[s + 2]) << 8) | UInt16(body[s + 3])
            details.append(("PAP Function", "OpenConn (1)"))
            details.append(("PAP ConnID", "\(u0)"))
            details.append(("Workstation Socket", "\(rw)"))
            details.append(("Flow Quantum", "\(flowQuantum)"))
            details.append(("Wait Time", "\(waitTime)s"))
            return UpperLayerResult(
                protocolKind: .pap,
                summary: "PAP OpenConn ConnID=\(u0) Rw=\(rw) Quantum=\(flowQuantum)",
                details: details,
                redactedRanges: []
            )

        case 2: // OpenConnReply (TResp)
            // U = [ConnID, 0x02, 0, 0], Data = [Rs(1), FlowQuantum(1), Result(2), PascalStatus]
            guard isTResp, u2 == 0, u3 == 0, body.count >= 5 else { return nil }
            let s = body.startIndex
            let rs = body[s]
            let flowQuantum = body[s + 1]
            let resultCode = (UInt16(body[s + 2]) << 8) | UInt16(body[s + 3])
            guard resultCode == 0x0000 || resultCode == 0xFFFF else { return nil }
            guard let status = decodePascalString(body, offset: 4) else { return nil }
            let resultStr = resultCode == 0x0000 ? "NoError (0x0000)" : "PrinterBusy (0xFFFF)"
            details.append(("PAP Function", "OpenConnReply (2)"))
            details.append(("PAP ConnID", "\(u0)"))
            details.append(("Server Socket", "\(rs)"))
            details.append(("Flow Quantum", "\(flowQuantum)"))
            details.append(("Result", resultStr))
            details.append(("Status", status))
            return UpperLayerResult(
                protocolKind: .pap,
                summary: "PAP OpenConnReply ConnID=\(u0) Rs=\(rs) \(resultCode == 0 ? "OK" : "Busy") \"\(status)\"",
                details: details,
                redactedRanges: []
            )

        case 3: // SendData (TReq, XO=1, Data=0B)
            guard isTReq, xo, body.isEmpty else { return nil }
            // Avoid misclassifying ASP OpenSess (u0=4, u2..u3=0x0100, bitmap=0x01) or ASP CloseSess (u0=1, u2..u3=0, bitmap=0x01)
            if u0 == 4 && u2 == 0x01 && u3 == 0x00 && bitmapOrSeq == 0x01 { return nil }
            if u0 == 1 && u2 == 0 && u3 == 0 && bitmapOrSeq == 0x01 { return nil }
            let seqNo = (UInt16(u2) << 8) | UInt16(u3)
            details.append(("PAP Function", "SendData (3)"))
            details.append(("PAP ConnID", "\(u0)"))
            details.append(("PAP SeqNo", "\(seqNo)"))
            return UpperLayerResult(
                protocolKind: .pap,
                summary: "PAP SendData ConnID=\(u0) Seq=\(seqNo) (TID=\(tid))",
                details: details,
                redactedRanges: []
            )

        case 4: // Data (TResp, seq 0..7, u2=EOF(0/1), u3=0, payload <= 512)
            guard isTResp, bitmapOrSeq < 8, u3 == 0, u2 <= 1, body.count <= 512 else { return nil }
            // Empty PAP Data packet is only valid when EOF is signaled
            guard !body.isEmpty || u2 == 1 else { return nil }
            let eof = (u2 != 0)
            details.append(("PAP Function", "Data (4)"))
            details.append(("PAP ConnID", "\(u0)"))
            details.append(("Packet Seq", "\(bitmapOrSeq)"))
            details.append(("EOF", eof ? "True" : "False"))
            details.append(("Data Length", "\(body.count) bytes"))
            let eofTag = eof ? " [EOF]" : ""
            return UpperLayerResult(
                protocolKind: .pap,
                summary: "PAP Data ConnID=\(u0) Seq=\(bitmapOrSeq) (\(body.count)B)\(eofTag)",
                details: details,
                redactedRanges: []
            )

        case 5: // Tickle (TReq, ALO, bitmap=0, u2=0, u3=0, Data=0B)
            // Distinguish from ASP Tickle (where u0 == 5)
            guard isTReq, !xo, bitmapOrSeq == 0, u2 == 0, u3 == 0, body.isEmpty, u0 != 5 else { return nil }
            details.append(("PAP Function", "Tickle (5)"))
            details.append(("PAP ConnID", "\(u0)"))
            return UpperLayerResult(
                protocolKind: .pap,
                summary: "PAP Tickle ConnID=\(u0)",
                details: details,
                redactedRanges: []
            )

        case 6: // CloseConn (TReq, ALO, u2=0, u3=0, Data=0B)
            // Avoid colliding with ASP Attention (u0 == 8) or ASP Tickle (u0 == 5, bitmap == 0)
            guard isTReq, !xo, bitmapOrSeq == 0x01, u2 == 0, u3 == 0, body.isEmpty, u0 != 8 else { return nil }
            details.append(("PAP Function", "CloseConn (6)"))
            details.append(("PAP ConnID", "\(u0)"))
            return UpperLayerResult(
                protocolKind: .pap,
                summary: "PAP CloseConn ConnID=\(u0)",
                details: details,
                redactedRanges: []
            )

        case 7: // CloseConnReply (TResp, EOM, seq=0, u2=0, u3=0, Data=0B)
            guard isTResp, eom, bitmapOrSeq == 0, u2 == 0, u3 == 0, body.isEmpty else { return nil }
            details.append(("PAP Function", "CloseConnReply (7)"))
            details.append(("PAP ConnID", "\(u0)"))
            return UpperLayerResult(
                protocolKind: .pap,
                summary: "PAP CloseConnReply ConnID=\(u0)",
                details: details,
                redactedRanges: []
            )

        case 8: // SendStatus (TReq, u0=0, u2=0, u3=0, Data=0B)
            guard isTReq, u0 == 0, u2 == 0, u3 == 0, body.isEmpty else { return nil }
            details.append(("PAP Function", "SendStatus (8)"))
            return UpperLayerResult(
                protocolKind: .pap,
                summary: "PAP SendStatus (TID=\(tid))",
                details: details,
                redactedRanges: []
            )

        case 9: // Status (TResp, u0=0, u2=0, u3=0, Data=[0,0,0,0, PascalStatus])
            guard isTResp, u0 == 0, u2 == 0, u3 == 0, body.count >= 5 else { return nil }
            guard let status = decodePascalString(body, offset: 4) else { return nil }
            details.append(("PAP Function", "Status (9)"))
            details.append(("Printer Status", status))
            return UpperLayerResult(
                protocolKind: .pap,
                summary: "PAP Status: \"\(status)\"",
                details: details,
                redactedRanges: []
            )

        default:
            return nil
        }
    }

    // MARK: - ASP / AFP Dissector

    /// Heuristically identify and dissect an AppleTalk Session Protocol (ASP) packet riding inside ATP
    /// per *Inside AppleTalk, Second Edition*, Ch. 11 (pp. 11-1–11-39: ATP user byte 0 = ASP function
    /// `1` CloseSess .. `8` Attention) and its embedded AFP command (Ch. 13 / AFP 2.1–3.x) with
    /// automatic credential redaction for login and password-change commands.
    private static func tryDecodeASP(
        isTReq: Bool,
        isTResp: Bool,
        xo: Bool,
        bitmapOrSeq: UInt8,
        tid: UInt16,
        u0: UInt8,
        u1: UInt8,
        u2: UInt8,
        u3: UInt8,
        body: Data,
        bodyBaseOffset: Int,
        atpDetails: [(field: String, value: String)]
    ) -> UpperLayerResult? {
        var details = atpDetails

        if isTReq {
            guard (1...8).contains(u0) else { return nil }
            let fnName = DDPHelper.aspFunctionName(u0)
            let word23 = (UInt16(u2) << 8) | UInt16(u3)

            switch u0 {
            case 1: // CloseSess
                guard u2 == 0 && u3 == 0 && body.isEmpty else { return nil }
                details.append(("ASP Function", "\(fnName) (1)"))
                details.append(("ASP Session ID", "\(u1)"))
                return UpperLayerResult(
                    protocolKind: .asp,
                    summary: "ASP CloseSess Sess=\(u1)",
                    details: details,
                    redactedRanges: []
                )

            case 2: // Command
                guard !body.isEmpty else { return nil }
                details.append(("ASP Function", "\(fnName) (2)"))
                details.append(("ASP Session ID", "\(u1)"))
                details.append(("ASP SeqNo", "\(word23)"))
                let afp = decodeAFPCommand(body, baseOffset: bodyBaseOffset)
                details.append(contentsOf: afp.details)
                return UpperLayerResult(
                    protocolKind: .asp,
                    summary: "ASP Command Sess=\(u1) Seq=\(word23): \(afp.summary)",
                    details: details,
                    redactedRanges: afp.redactedRanges
                )

            case 3: // GetStatus
                guard u1 == 0 && u2 == 0 && u3 == 0 && body.isEmpty else { return nil }
                details.append(("ASP Function", "\(fnName) (3)"))
                return UpperLayerResult(
                    protocolKind: .asp,
                    summary: "ASP GetStatus (TID=\(tid))",
                    details: details,
                    redactedRanges: []
                )

            case 4: // OpenSess
                guard word23 == 0x0100 && body.isEmpty else { return nil }
                details.append(("ASP Function", "\(fnName) (4)"))
                details.append(("WSS Socket", "\(u1)"))
                details.append(("ASP Version", "0x\(word23.hex(4))"))
                return UpperLayerResult(
                    protocolKind: .asp,
                    summary: "ASP OpenSess WSS=\(u1) v1.0",
                    details: details,
                    redactedRanges: []
                )

            case 5: // Tickle
                guard !xo && bitmapOrSeq == 0 && u2 == 0 && u3 == 0 && body.isEmpty else { return nil }
                details.append(("ASP Function", "\(fnName) (5)"))
                details.append(("ASP Session ID", "\(u1)"))
                return UpperLayerResult(
                    protocolKind: .asp,
                    summary: "ASP Tickle Sess=\(u1)",
                    details: details,
                    redactedRanges: []
                )

            case 6: // Write
                guard !body.isEmpty else { return nil }
                details.append(("ASP Function", "\(fnName) (6)"))
                details.append(("ASP Session ID", "\(u1)"))
                details.append(("ASP SeqNo", "\(word23)"))
                // ASP Write may carry raw AFP command at offset 0 or a 2-byte big-endian cbSize prefix
                var afpSlice = body
                var afpBaseOffset = bodyBaseOffset
                if afpCommandName(body[body.startIndex]) == nil, body.count >= 3 {
                    let cbSize = Int((UInt16(body[body.startIndex]) << 8) | UInt16(body[body.startIndex + 1]))
                    if cbSize > 0, cbSize <= body.count - 2, afpCommandName(body[body.startIndex + 2]) != nil {
                        afpSlice = Data(body[(body.startIndex + 2)..<body.endIndex])
                        afpBaseOffset = bodyBaseOffset + 2
                        details.append(("ASP Write CBSize", "\(cbSize) bytes"))
                    }
                }
                let afp = decodeAFPCommand(afpSlice, baseOffset: afpBaseOffset)
                details.append(contentsOf: afp.details)
                return UpperLayerResult(
                    protocolKind: .asp,
                    summary: "ASP Write Sess=\(u1) Seq=\(word23): \(afp.summary)",
                    details: details,
                    redactedRanges: afp.redactedRanges
                )

            case 7: // WriteCont
                guard body.count == 2 else { return nil }
                let availSize = (UInt16(body[body.startIndex]) << 8) | UInt16(body[body.startIndex + 1])
                details.append(("ASP Function", "\(fnName) (7)"))
                details.append(("ASP Session ID", "\(u1)"))
                details.append(("ASP SeqNo", "\(word23)"))
                details.append(("Available Size", "\(availSize) bytes"))
                return UpperLayerResult(
                    protocolKind: .asp,
                    summary: "ASP WriteCont Sess=\(u1) Seq=\(word23) Avail=\(availSize)B",
                    details: details,
                    redactedRanges: []
                )

            case 8: // Attention
                guard body.isEmpty else { return nil }
                details.append(("ASP Function", "\(fnName) (8)"))
                details.append(("ASP Session ID", "\(u1)"))
                details.append(("Attention Code", "0x\(word23.hex(4))"))
                return UpperLayerResult(
                    protocolKind: .asp,
                    summary: "ASP Attention Sess=\(u1) Code=0x\(word23.hex(4))",
                    details: details,
                    redactedRanges: []
                )

            default:
                return nil
            }
        }

        if isTResp {
            let userWord = (UInt32(u0) << 24) | (UInt32(u1) << 16) | (UInt32(u2) << 8) | UInt32(u3)
            let cmdResult = Int32(bitPattern: userWord)
            // Recognize AFP error codes (-5063...-5000) in ATP response user bytes
            if (-5063 ... -5000).contains(cmdResult) {
                details.append(("ASP Reply", "Command Error"))
                details.append(("AFP Result", "\(cmdResult)"))
                return UpperLayerResult(
                    protocolKind: .asp,
                    summary: "ASP Reply (TID=\(tid)) AFP Error \(cmdResult)",
                    details: details,
                    redactedRanges: []
                )
            }
            // Recognize ASP OpenSessReply: empty body, non-zero SSS & SessionID, ErrorCode == 0 or ASP error (-1075...-1066)
            let openErr = Int16(bitPattern: (UInt16(u2) << 8) | UInt16(u3))
            if body.isEmpty && u0 >= 128 && u1 > 0 && (openErr == 0 || (-1075 ... -1066).contains(openErr)) {
                details.append(("ASP Reply", "OpenSessReply"))
                details.append(("Server Socket (SSS)", "\(u0)"))
                details.append(("ASP Session ID", "\(u1)"))
                details.append(("ASP Error", "\(openErr)"))
                let statusStr = openErr == 0 ? "OK" : "Error \(openErr)"
                return UpperLayerResult(
                    protocolKind: .asp,
                    summary: "ASP OpenSessReply SSS=\(u0) Sess=\(u1) \(statusStr)",
                    details: details,
                    redactedRanges: []
                )
            }
        }

        return nil
    }

    // MARK: - AFP Command Dissector (with Password Redaction)

    private struct AFPCommandDecoded {
        let summary: String
        let details: [(field: String, value: String)]
        let redactedRanges: [Range<Int>]
    }

    /// Dissect an AFP command block inside ASP `Command` / `Write` (Ch. 13 & AFP 2.1–3.x),
    /// recording exact byte ranges inside `rawPayload` for sensitive auth material (`FPLogin`,
    /// `FPLoginCont`, `FPLoginExt`, `FPChangePassword`, `FPOpenVol` volume password) so hex dumps
    /// mask credentials as `**`.
    private static func decodeAFPCommand(_ afp: Data, baseOffset: Int) -> AFPCommandDecoded {
        guard !afp.isEmpty else {
            return AFPCommandDecoded(summary: "AFP (empty)", details: [], redactedRanges: [])
        }
        let s = afp.startIndex
        let code = afp[s]
        let name = afpCommandName(code) ?? "AFP(\(code))"
        var details: [(field: String, value: String)] = [
            ("AFP Command", "\(name) (\(code))"),
        ]
        var redacted: [Range<Int>] = []

        switch code {
        case 18: // FPLogin: cmd(1), afpVersion(pstr), uam(pstr), userAuthInfo...
            var offset = 1
            let version = readPascalString(afp, offset: &offset)
            let uam = readPascalString(afp, offset: &offset)
            if let version { details.append(("AFP Version", version)) }
            if let uam { details.append(("AFP UAM", uam)) }

            let authStart = offset
            if let uam {
                let uamLower = uam.lowercased()
                if uamLower == "no user authent" {
                    details.append(("AFP Auth", "Guest (No User Authent)"))
                    return AFPCommandDecoded(
                        summary: "FPLogin (\(version ?? "?"), Guest)",
                        details: details,
                        redactedRanges: []
                    )
                } else if uamLower.contains("cleartxt") {
                    if let user = readPascalString(afp, offset: &offset) {
                        details.append(("AFP User", user))
                        if offset % 2 != 0 && offset < afp.count { offset += 1 }
                        if offset < afp.count {
                            redacted.append((baseOffset + offset)..<(baseOffset + afp.count))
                            details.append(("AFP Password", "<redacted>"))
                        }
                        return AFPCommandDecoded(
                            summary: "FPLogin (\(version ?? "?"), \(uam), user=\(user), password=<redacted>)",
                            details: details,
                            redactedRanges: redacted
                        )
                    }
                } else if let user = readPascalString(afp, offset: &offset) {
                    details.append(("AFP User", user))
                    if offset < afp.count {
                        redacted.append((baseOffset + offset)..<(baseOffset + afp.count))
                        details.append(("AFP Auth Info", "<redacted (\(afp.count - offset) bytes)>"))
                    }
                    return AFPCommandDecoded(
                        summary: "FPLogin (\(version ?? "?"), \(uam), user=\(user))",
                        details: details,
                        redactedRanges: redacted
                    )
                }
            }
            // Fallback: conservatively redact all remaining bytes after UAM (or after cmd byte)
            let redactFrom = min(authStart, afp.count)
            if redactFrom < afp.count {
                redacted.append((baseOffset + redactFrom)..<(baseOffset + afp.count))
                details.append(("AFP Auth Info", "<redacted>"))
            }
            return AFPCommandDecoded(
                summary: "FPLogin (\(uam ?? "auth redacted"))",
                details: details,
                redactedRanges: redacted
            )

        case 19: // FPLoginCont: cmd(1), pad(1), id(2), authData...
            if afp.count >= 4 {
                let contID = (UInt16(afp[s + 2]) << 8) | UInt16(afp[s + 3])
                details.append(("Continuation ID", "\(contID)"))
            }
            if afp.count > 4 {
                redacted.append((baseOffset + 4)..<(baseOffset + afp.count))
                details.append(("AFP Auth Data", "<redacted (\(afp.count - 4) bytes)>"))
            }
            return AFPCommandDecoded(
                summary: "FPLoginCont (<redacted>)",
                details: details,
                redactedRanges: redacted
            )

        case 63: // FPLoginExt: cmd(1), pad(1), flags(2), afpVersion(pstr), uam(pstr), user(typed), path(typed), pad, authInfo...
            var offset = 4
            if afp.count >= 4 {
                let version = readPascalString(afp, offset: &offset)
                let uam = readPascalString(afp, offset: &offset)
                if let version { details.append(("AFP Version", version)) }
                if let uam { details.append(("AFP UAM", uam)) }
                let user = readAFPTypedString(afp, offset: &offset)
                _ = readAFPTypedString(afp, offset: &offset) // directory service path
                if let user, !user.isEmpty { details.append(("AFP User", user)) }
                if offset % 2 != 0 && offset < afp.count { offset += 1 }
                if offset < afp.count {
                    redacted.append((baseOffset + offset)..<(baseOffset + afp.count))
                    details.append(("AFP Auth Info", "<redacted (\(afp.count - offset) bytes)>"))
                }
                let uamSummary = uam ?? "?"
                return AFPCommandDecoded(
                    summary: "FPLoginExt (\(version ?? "?"), \(uamSummary)\(user.map { ", user=\($0)" } ?? ""))",
                    details: details,
                    redactedRanges: redacted
                )
            }
            if afp.count > 1 {
                redacted.append((baseOffset + 1)..<(baseOffset + afp.count))
                details.append(("AFP Auth Info", "<redacted>"))
            }
            return AFPCommandDecoded(summary: "FPLoginExt (<redacted>)", details: details, redactedRanges: redacted)

        case 36: // FPChangePassword: cmd(1), pad(1), uam(pstr), pad, user(pstr), pad, old/new passwords...
            var offset = 2
            var uam: String?
            var user: String?
            if afp.count >= 2 {
                uam = readPascalString(afp, offset: &offset)
                if offset % 2 != 0 && offset < afp.count { offset += 1 }
                user = readPascalString(afp, offset: &offset)
                if offset % 2 != 0 && offset < afp.count { offset += 1 }
            }
            if let uam { details.append(("AFP UAM", uam)) }
            if let user { details.append(("AFP User", user)) }
            let redactStart = min(offset, afp.count)
            if redactStart < afp.count {
                redacted.append((baseOffset + redactStart)..<(baseOffset + afp.count))
                details.append(("AFP Passwords", "<redacted>"))
            }
            return AFPCommandDecoded(
                summary: "FPChangePassword (\(user.map { "user=\($0), " } ?? "")passwords=<redacted>)",
                details: details,
                redactedRanges: redacted
            )

        case 24: // FPOpenVol: cmd(1), pad(1), bitmap(2), volName(pstr), [pad, password(8B)]
            var offset = 4
            var volName: String?
            if afp.count >= 4 {
                let bitmap = (UInt16(afp[s + 2]) << 8) | UInt16(afp[s + 3])
                details.append(("Volume Bitmap", "0x\(bitmap.hex(4))"))
                volName = readPascalString(afp, offset: &offset)
                if let volName { details.append(("Volume Name", volName)) }
                if offset % 2 != 0 && offset < afp.count { offset += 1 }
                if offset < afp.count {
                    redacted.append((baseOffset + offset)..<(baseOffset + afp.count))
                    details.append(("Volume Password", "<redacted>"))
                }
            }
            let pwdNote = redacted.isEmpty ? "" : ", password=<redacted>"
            return AFPCommandDecoded(
                summary: "FPOpenVol(\"\(volName ?? "?")\"\(pwdNote))",
                details: details,
                redactedRanges: redacted
            )

        default:
            return AFPCommandDecoded(
                summary: "\(name) (\(afp.count)B)",
                details: details,
                redactedRanges: []
            )
        }
    }

    /// Standard AFP command name lookup (AFP 2.1 / 2.2 / 3.x).
    public static func afpCommandName(_ code: UInt8) -> String? {
        switch code {
        case 1:  return "FPByteRangeLock"
        case 2:  return "FPCloseVol"
        case 3:  return "FPCloseDir"
        case 4:  return "FPCloseFork"
        case 5:  return "FPCopyFile"
        case 6:  return "FPCreateDir"
        case 7:  return "FPCreateFile"
        case 8:  return "FPDelete"
        case 9:  return "FPEnumerate"
        case 10: return "FPFlush"
        case 11: return "FPFlushFork"
        case 14: return "FPGetForkParms"
        case 15: return "FPGetSrvrInfo"
        case 16: return "FPGetSrvrParms"
        case 17: return "FPGetVolParms"
        case 18: return "FPLogin"
        case 19: return "FPLoginCont"
        case 20: return "FPLogout"
        case 21: return "FPMapID"
        case 22: return "FPMapName"
        case 23: return "FPMoveAndRename"
        case 24: return "FPOpenVol"
        case 25: return "FPOpenDir"
        case 26: return "FPOpenFork"
        case 27: return "FPRead"
        case 28: return "FPRename"
        case 29: return "FPSetDirParms"
        case 30: return "FPSetFileParms"
        case 31: return "FPSetForkParms"
        case 32: return "FPSetVolParms"
        case 33: return "FPWrite"
        case 34: return "FPGetFileDirParms"
        case 35: return "FPSetFileDirParms"
        case 36: return "FPChangePassword"
        case 37: return "FPGetUserInfo"
        case 38: return "FPGetSrvrMsg"
        case 39: return "FPCreateID"
        case 40: return "FPDeleteID"
        case 41: return "FPResolveID"
        case 42: return "FPExchangeFiles"
        case 43: return "FPCatSearch"
        case 48: return "FPOpenDT"
        case 49: return "FPCloseDT"
        case 51: return "FPGetIcon"
        case 52: return "FPGetIconInfo"
        case 53: return "FPAddAPPL"
        case 54: return "FPRmvAPPL"
        case 55: return "FPGetAPPL"
        case 56: return "FPAddComment"
        case 57: return "FPRmvComment"
        case 58: return "FPGetComment"
        case 59: return "FPByteRangeLockExt"
        case 60: return "FPReadExt"
        case 61: return "FPWriteExt"
        case 63: return "FPLoginExt"
        case 64: return "FPGetSessionToken"
        case 65: return "FPDisconnectOldSession"
        case 66: return "FPEnumerateExt"
        case 67: return "FPCatSearchExt"
        case 68: return "FPEnumerateExt2"
        case 76: return "FPSyncDir"
        case 77: return "FPSyncFork"
        case 78: return "FPZzzzz"
        default: return nil
        }
    }

    // MARK: - AEP & ADSP Dissectors

    /// Dissect an AppleTalk Echo Protocol (AEP) payload (DDP protocol type `4`) per
    /// *Inside AppleTalk, Second Edition*, Ch. 6 (pp. 6-2–6-4, **Fig. 6-1** p. 6-3) and
    /// App. C (*AEP parameters*, p. C-9).
    ///
    /// Wire layout inside DDP Data:
    /// - Byte `0`: Echo function (`1` = Echo Request, `2` = Echo Reply)
    /// - Bytes `1..<N`: `0...585` bytes of opaque AEP echo data (`total <= 586` bytes per Ch. 4 p. 4-13)
    private static func decodeAEP(_ payload: Data) -> UpperLayerResult {
        // Ch. 6 p. 6-3: an empty DDP payload (length 0) is invalid and discarded by the Echoer.
        guard let fn = payload.first else {
            return UpperLayerResult(
                protocolKind: .aep,
                summary: "AEP (empty)",
                details: [("AEP Function", "Missing (0 bytes)")],
                redactedRanges: []
            )
        }
        // AEP echo data excludes the 1-byte Echo function header (max 585 bytes, App. C p. C-9).
        let dataLen = max(0, payload.count - 1)
        let fnName: String
        switch fn {
        case AEPConstants.echoRequest: fnName = "Echo Request" // Ch. 6 Fig. 6-1: 0x01
        case AEPConstants.echoReply:   fnName = "Echo Reply"   // Ch. 6 Fig. 6-1: 0x02
        default:                       fnName = "Unknown (\(fn))"
        }
        var details: [(field: String, value: String)] = [
            ("AEP Function", "\(fnName) (\(fn))"),
            ("Echo Data Length", "\(dataLen) bytes"),
        ]
        // Flag packets exceeding the 586-byte DDP maximum data length (Ch. 4 p. 4-13; App. C p. C-6).
        if payload.count > AEPConstants.maxPacketSize {
            details.append(("Warning", "Exceeds DDP maximum (\(AEPConstants.maxPacketSize) bytes)"))
        }
        return UpperLayerResult(
            protocolKind: .aep,
            summary: "AEP \(fnName) (\(dataLen) \(dataLen == 1 ? "byte" : "bytes"))",
            details: details,
            redactedRanges: []
        )
    }

    /// Dissect an ADSP packet (DDP type 7) per *Inside AppleTalk, Second Edition*, Chapter 12:
    /// - 13-byte fixed header & descriptor flags ("Packet format", pp. 12-12–12-13, Fig. 12-2)
    /// - Control codes 0–8 ("Control packets", pp. 12-14–12-15)
    /// - 8-byte open-connection parameters ("Open-connection Control packet format",
    ///   pp. 12-27–12-29, Fig. 12-11)
    /// - Attention messages & ACKs ("Attention messages", pp. 12-19–12-22, Fig. 12-7)
    private static func decodeADSP(_ payload: Data) -> UpperLayerResult {
        var details: [(field: String, value: String)] = [
            ("ADSP Length", "\(payload.count) bytes"),
        ]
        let packet: ADSPPacket
        do {
            packet = try ADSPWire.decode(payload)
        } catch {
            // Even when malformed (e.g., reserved control code 9..15 or bad length), surface
            // raw Source ConnID and Descriptor bytes if the 13-byte header is present (Fig. 12-2).
            if payload.count >= ADSPConstants.headerSize {
                let s = payload.startIndex
                let cid = (UInt16(payload[s]) << 8) | UInt16(payload[s + 1])
                let desc = payload[s + 12]
                details.append(("Source ConnID", "\(cid)"))
                details.append(("Descriptor", "0x\(desc.hex(2)) (Invalid)"))
            }
            details.append(("ADSP Error", "\(error)"))
            return UpperLayerResult(
                protocolKind: .adsp,
                summary: "ADSP Malformed (\(payload.count) bytes)",
                details: details,
                redactedRanges: []
            )
        }

        let hdr = packet.header
        let desc = hdr.descriptor
        details.append(("Source ConnID", "\(hdr.sourceConnID)"))
        details.append(("Descriptor", "0x\(desc.rawValue.hex(2)) (\(desc.description))"))

        // Decode descriptor flag bits per Fig. 12-2 (p. 12-13):
        // 0x80 Control, 0x40 AckRequest, 0x20 EOM, 0x10 Attention.
        var flags: [String] = []
        if desc.isControl { flags.append("Control") }
        if desc.isAckRequest { flags.append("AckReq") }
        if desc.isEOM { flags.append("EOM") }
        if desc.isAttention { flags.append("Attention") }
        if !flags.isEmpty {
            details.append(("Flags", flags.joined(separator: ", ")))
        }

        switch packet.body {
        case .data(let data):
            // Client Data packet (Fig. 12-2, p. 12-13; 0..572 bytes payload).
            details.append(("First Byte Seq", "\(hdr.firstByteSeq)"))
            details.append(("Next Recv Seq", "\(hdr.nextRecvSeq)"))
            details.append(("Recv Window", "\(hdr.recvWindow)"))
            details.append(("Data Length", "\(data.count) bytes"))

            var dataFlags: [String] = []
            if desc.isEOM { dataFlags.append("EOM") }
            if desc.isAckRequest { dataFlags.append("AckReq") }
            let flagSuffix = dataFlags.isEmpty ? "" : " [\(dataFlags.joined(separator: ","))]"
            let summary = "ADSP Data CID=\(hdr.sourceConnID) seq=\(hdr.firstByteSeq) ack=\(hdr.nextRecvSeq) wdw=\(hdr.recvWindow)\(flagSuffix) (\(data.count) \(data.count == 1 ? "byte" : "bytes"))"
            return UpperLayerResult(
                protocolKind: .adsp,
                summary: summary,
                details: details,
                redactedRanges: []
            )

        case .open(let params):
            // Open Connection control packet (codes 1..4; Fig. 12-11 p. 12-29, table p. 12-28).
            let code = desc.controlCode ?? .openRequest
            details.append(("Control Code", "\(code.description) (\(code.rawValue))"))
            details.append(("First Byte Seq", "\(hdr.firstByteSeq)"))
            details.append(("Next Recv Seq", "\(hdr.nextRecvSeq)"))
            details.append(("Recv Window", "\(hdr.recvWindow)"))
            details.append(("ADSP Version", "0x\(params.version.hex(4))"))
            details.append(("Destination ConnID", "\(params.destinationConnID)"))
            details.append(("Attn Recv Seq", "\(params.attnRecvSeq)"))

            let summary: String
            if code == .openDenial {
                summary = "ADSP OpenDenial -> CID=\(params.destinationConnID) (v0x\(params.version.hex(4)))"
            } else {
                summary = "ADSP \(code.description) CID=\(hdr.sourceConnID) -> \(params.destinationConnID) (v0x\(params.version.hex(4)), wdw=\(hdr.recvWindow))"
            }
            return UpperLayerResult(
                protocolKind: .adsp,
                summary: summary,
                details: details,
                redactedRanges: []
            )

        case .control:
            // Header-only Control packet ("Control packets", pp. 12-14–12-15):
            // code 0 is Probe when AckRequest=1 (0xC0) or Ack when AckRequest=0 (0x80).
            let code = desc.controlCode ?? .probeOrAck
            let kindName: String
            if code == .probeOrAck {
                kindName = desc.isAckRequest ? "Probe" : "Ack"
            } else {
                kindName = code.description
            }
            details.append(("Control Code", "\(kindName) (\(code.rawValue))"))
            details.append(("First Byte Seq", "\(hdr.firstByteSeq)"))
            details.append(("Next Recv Seq", "\(hdr.nextRecvSeq)"))
            details.append(("Recv Window", "\(hdr.recvWindow)"))

            let summary = "ADSP \(kindName) CID=\(hdr.sourceConnID) seq=\(hdr.firstByteSeq) ack=\(hdr.nextRecvSeq) wdw=\(hdr.recvWindow)"
            return UpperLayerResult(
                protocolKind: .adsp,
                summary: summary,
                details: details,
                redactedRanges: []
            )

        case .attention(let msg):
            // Attention Data packet (0x50; Fig. 12-7 p. 12-20): header holds attention sequence
            // numbers and PktAttnRecvWdw = 0; payload is 2-byte AttnCode + 0..570 bytes AttnData.
            // Codes 0xF000...0xFFFF are reserved by Apple ("Attention messages", p. 12-19).
            let isReservedCode = msg.code > ADSPConstants.maxAttentionCode
            let codeStr = isReservedCode ? "0x\(msg.code.hex(4)) (reserved)" : "0x\(msg.code.hex(4))"
            details.append(("Attn Send Seq", "\(hdr.firstByteSeq)"))
            details.append(("Attn Recv Seq", "\(hdr.nextRecvSeq)"))
            details.append(("Attn Recv Window", "\(hdr.recvWindow)"))
            details.append(("Attention Code", codeStr))
            details.append(("Attention Data Length", "\(msg.data.count) bytes"))

            let summary = "ADSP Attention CID=\(hdr.sourceConnID) code=0x\(msg.code.hex(4)) aseq=\(hdr.firstByteSeq) aack=\(hdr.nextRecvSeq) (\(msg.data.count) \(msg.data.count == 1 ? "byte" : "bytes"))"
            return UpperLayerResult(
                protocolKind: .adsp,
                summary: summary,
                details: details,
                redactedRanges: []
            )

        case .attentionAck:
            // Attention Ack control packet (0x90; p. 12-12, p. 12-22): header-only.
            details.append(("Attn Send Seq", "\(hdr.firstByteSeq)"))
            details.append(("Attn Recv Seq", "\(hdr.nextRecvSeq)"))
            details.append(("Attn Recv Window", "\(hdr.recvWindow)"))

            let summary = "ADSP AttentionAck CID=\(hdr.sourceConnID) aseq=\(hdr.firstByteSeq) aack=\(hdr.nextRecvSeq)"
            return UpperLayerResult(
                protocolKind: .adsp,
                summary: summary,
                details: details,
                redactedRanges: []
            )
        }
    }

    // MARK: - Formatting & Safe Parsing Helpers

    private static func formatDDPAddress(network: UInt16, node: UInt8, socket: UInt8) -> String {
        "\(network).\(node):\(socket)"
    }

    private static func formatMAC(_ bytes: [UInt8]) -> String {
        bytes.hex(separator: ":")
    }

    private static func formatAARPProto(_ proto: [UInt8]) -> String {
        guard proto.count == 4 else { return proto.hex(separator: ":") }
        let net = (UInt16(proto[1]) << 8) | UInt16(proto[2])
        let node = proto[3]
        return "\(net).\(node)"
    }

    private static func readUInt16BE(_ data: Data, at offset: Int) -> UInt16? {
        guard offset >= 0, offset + 2 <= data.count else { return nil }
        let s = data.startIndex + offset
        return (UInt16(data[s]) << 8) | UInt16(data[s + 1])
    }

    private static func decodePascalString(_ data: Data, offset: Int) -> String? {
        guard offset >= 0, offset < data.count else { return nil }
        let s = data.startIndex + offset
        let len = Int(data[s])
        guard offset + 1 + len <= data.count else { return nil }
        return AppleTalkNameCodec.decode(data[(s + 1)..<(s + 1 + len)])
    }

    private static func readPascalString(_ data: Data, offset: inout Int) -> String? {
        guard offset >= 0, offset < data.count else { return nil }
        let s = data.startIndex + offset
        let len = Int(data[s])
        guard offset + 1 + len <= data.count else { return nil }
        let str = AppleTalkNameCodec.decode(data[(s + 1)..<(s + 1 + len)])
        offset += 1 + len
        return str
    }

    private static func readAFPTypedString(_ data: Data, offset: inout Int) -> String? {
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
