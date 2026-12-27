// PacketDecoder+ADSP.swift
// AppleTalkCore
//
// AppleTalk Data Stream Protocol (ADSP) dissector (Inside AppleTalk 2nd Ed., Ch. 12).

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
import Utilities

extension AppleTalkPacketDecoder {
    /// Dissect an ADSP packet (DDP type 7) per *Inside AppleTalk, Second Edition*, Chapter 12:
    /// - 13-byte fixed header & descriptor flags ("Packet format", pp. 12-12–12-13, Fig. 12-2)
    /// - Control codes 0–8 ("Control packets", pp. 12-14–12-15)
    /// - 8-byte open-connection parameters ("Open-connection Control packet format",
    ///   pp. 12-27–12-29, Fig. 12-11)
    /// - Attention messages & ACKs ("Attention messages", pp. 12-19–12-22, Fig. 12-7)
    static func decodeADSP(_ payload: Data) -> UpperLayerResult {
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

}
