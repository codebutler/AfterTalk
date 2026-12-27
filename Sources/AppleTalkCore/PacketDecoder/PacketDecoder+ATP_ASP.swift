// PacketDecoder+ATP_ASP.swift
// AppleTalkCore
//
// ATP and ASP packet dissectors (Inside AppleTalk 2nd Ed., Ch. 9 & Ch. 11).

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
import Utilities

extension AppleTalkPacketDecoder {
    // MARK: - ATP / ZIP-over-ATP / PAP / ASP Dissector

    /// Dissect an ATP packet (DDP protocol type `3`) and its upper-layer ZIP, PAP, or ASP/AFP payload
    /// per *Inside AppleTalk, Second Edition*, Ch. 9 (pp. 9-13–9-15, **Fig. 9-7** p. 9-14),
    /// Ch. 8 (ZIP-over-ATP), Ch. 10 (PAP), and Ch. 11/13 (ASP/AFP).
    static func decodeATP(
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
        // Inside AppleTalk Ch. 9 pp. 9-15–9-16; Classic .ATP (DRVR:10, 0x854..0x86a);
        // OTLib$atp (CD25:25, FUN_10002188): TReq bits 2..0 carry the TRel timeout indicator.
        if isTReq && (xo || (ctrl & 0x07) != 0) {
            let tRelBits = ctrl & 0x07
            atpDetails.append(("ATP TRel Timeout", "\(DDPHelper.atpReleaseTimeoutName(tRelBits)) (\(tRelBits))"))
        }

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
        let ctrlType = ctrl & 0xC0
        let base: String
        switch ctrlType {
        case 0x40: base = "TReq"
        case 0x80: base = "TResp"
        case 0xC0: base = "TRel"
        default:   base = "Unknown"
        }
        var flags: [String] = [base]
        if (ctrl & 0x20) != 0 { flags.append("XO") }
        if (ctrl & 0x10) != 0 { flags.append("EOM") }
        if (ctrl & 0x08) != 0 { flags.append("STS") }
        if ctrlType == 0x40 {
            let tRelBits = ctrl & 0x07
            if tRelBits != 0 {
                flags.append("TRel=\(DDPHelper.atpReleaseTimeoutName(tRelBits))")
            }
        }
        return flags.joined(separator: "+")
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

}
