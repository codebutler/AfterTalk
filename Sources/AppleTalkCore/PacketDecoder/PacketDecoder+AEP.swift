// PacketDecoder+AEP.swift
// AppleTalkCore
//
// AppleTalk Echo Protocol (AEP) dissector (Inside AppleTalk 2nd Ed., Ch. 6).

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
import Utilities

extension AppleTalkPacketDecoder {
    // MARK: - AEP & ADSP Dissectors

    /// Dissect an AppleTalk Echo Protocol (AEP) payload (DDP protocol type `4`) per
    /// *Inside AppleTalk, Second Edition*, Ch. 6 (pp. 6-2–6-4, **Fig. 6-1** p. 6-3) and
    /// App. C (*AEP parameters*, p. C-9).
    ///
    /// Wire layout inside DDP Data:
    /// - Byte `0`: Echo function (`1` = Echo Request, `2` = Echo Reply)
    /// - Bytes `1..<N`: `0...585` bytes of opaque AEP echo data (`total <= 586` bytes per Ch. 4 p. 4-13)
    static func decodeAEP(_ payload: Data) -> UpperLayerResult {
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

}
