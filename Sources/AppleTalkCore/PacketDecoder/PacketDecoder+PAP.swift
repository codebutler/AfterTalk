// PacketDecoder+PAP.swift
// AppleTalkCore
//
// Printer Access Protocol (PAP) over ATP dissector (Inside AppleTalk 2nd Ed., Ch. 10).

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
import Utilities

extension AppleTalkPacketDecoder {
    // MARK: - PAP-over-ATP Dissector

    /// Heuristically identify and dissect a Printer Access Protocol (PAP) packet riding inside ATP
    /// per *Inside AppleTalk, Second Edition*, Ch. 10 (pp. 10-12–10-16, **Figs. 10-3–10-6**;
    /// ATP user byte 0 = `ConnID`, user byte 1 = PAP function `1...9`), avoiding false positives
    /// with ASP packets (Ch. 11) that share ATP transport.
    static func tryDecodePAP(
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

}
