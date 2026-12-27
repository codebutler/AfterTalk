// PacketDecoder+ZIP_RTMP.swift
// AppleTalkCore
//
// RTMP and ZIP (DDP & ZIP-over-ATP) packet dissectors (Inside AppleTalk 2nd Ed., Ch. 5 & Ch. 8).

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
import Utilities

extension AppleTalkPacketDecoder {
    // MARK: - RTMP Dissector

    /// Dissect an RTMP Data or Response packet (DDP protocol type `1`) per
    /// *Inside AppleTalk, Second Edition*, Ch. 5 (pp. 5-1–5-26: Phase 2 extended 6-byte range
    /// tuples `[startNet:2][0x80|dist:1][endNet:2][ver:1]` vs Phase 1 3-byte tuples).
    static func decodeRTMPData(_ payload: Data) -> UpperLayerResult {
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
    static func decodeRTMPRequest(_ payload: Data) -> UpperLayerResult {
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
    static func decodeDDPZIP(_ payload: Data) -> UpperLayerResult {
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


    // MARK: - ZIP-over-ATP Dissector

    /// Dissect a ZIP-over-ATP transaction targeting SAS socket `6` (ZIS) per
    /// *Inside AppleTalk, Second Edition*, Ch. 8 (pp. 8-6–8-8: ATP user byte 0 = `7` GetMyZone,
    /// `8` GetZoneList, `9` GetLocalZones; user bytes 2–3 = 1-based start index).
    static func decodeZIPOverATP(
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

}
