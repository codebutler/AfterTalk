// PacketDecoder+NBP.swift
// AppleTalkCore
//
// Name Binding Protocol (NBP) packet dissector (Inside AppleTalk 2nd Ed., Ch. 7).

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
import Utilities

extension AppleTalkPacketDecoder {
    // MARK: - NBP Dissector

    /// Dissect a Name Binding Protocol (NBP) packet (DDP protocol type `2`) per
    /// *Inside AppleTalk, Second Edition*, Ch. 7 (pp. 7-1–7-17: byte 0 = `[Func:4][TupleCount:4]`,
    /// byte 1 = `NBP ID`; functions `1`=BrRq, `2`=LkUp, `3`=LkUp-Reply, `4`=FwdReq).
    static func decodeNBP(_ payload: Data) -> UpperLayerResult {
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

}
