// ATPPacketBuilder.swift
// AppleTalkCore
//
// Pure functions for building ATP (AppleTalk Transaction Protocol) packets
// These functions are network-independent and fully testable

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
import Utilities

/// Pure functions for building ATP packets
public enum ATPPacketBuilder {

    // MARK: - Constants

    /// ATP header size in bytes
    public static let headerSize = 8

    /// Maximum user data per ATP packet
    public static let maxUserData = 578

    /// Most packets in one response, numbered 0 to 7 (*Inside AppleTalk*, 2nd Ed., Ch. 9 p. 9-10).
    public static let maxResponsePackets = 8

    /// Control byte for transaction request
    public static let requestControl: UInt8 = 0x40

    /// Control byte for transaction response
    public static let responseControl: UInt8 = 0x80

    /// Control byte for transaction release
    public static let releaseControl: UInt8 = 0xC0

    /// Mask for extracting control field type
    public static let controlMask: UInt8 = 0xC0

    /// Exactly-Once flag bit
    public static let exactlyOnceBit: UInt8 = 0x20

    /// End-Of-Message flag bit
    public static let endOfMessageBit: UInt8 = 0x10

    /// Send-Transmission-Status flag bit (in a TResp: send the TReq again now)
    public static let sendTransmissionStatusBit: UInt8 = 0x08

    /// Mask for extracting the 3-bit `TRel` timeout indicator (bits `2..0`) in a `TReq`
    /// control byte (*Inside AppleTalk, 2nd Ed.* Ch. 9 Fig. 9-7 pp. 9-14–9-16; Classic `.ATP`
    /// `DRVR:10` `0x854..0x86a`; Open Transport 1.1.2 `OTLib$atp` `CD25:25` `FUN_10001568`/`2188`).
    public static let tRelTimeoutMask: UInt8 = 0x07

    /// Bitmap requesting zero response packets (used by ASP `SPTickle` per System 7.6.1
    /// `.XPP` `DRVR:40` `0x488..0x4b4` and *Inside AppleTalk, 2nd Ed.* Ch. 11 p. 11-35).
    public static let bitmapNone: UInt8 = 0x00

    /// Bitmap to request only packet 0
    public static let bitmapSingle: UInt8 = 0x01

    /// Bitmap to request all 8 packets
    public static let bitmapAll: UInt8 = 0xFF

    // MARK: - Control Byte Construction

    /// Build a `TReq` control byte (*Inside AppleTalk, 2nd Ed.* Ch. 9 Fig. 9-7 pp. 9-14–9-16;
    /// Classic `.ATP` `DRVR:10` `0x854..0x86a`; `OTLib$atp` `CD25:25` `FUN_10001568`).
    ///
    /// - Parameters:
    ///   - exactlyOnce: Whether to set the `XO` (`0x20`) bit for exactly-once semantics.
    ///   - tRelTimeout: Responder `TRel` release-timer indicator encoded in bits `2..0`
    ///     (`0 = 30s`, `1 = 1m`, `2 = 2m`, `3 = 4m`, `4 = 8m`; default `.seconds30` = `0`).
    /// - Returns: Control byte for transaction request (`EOM` is never set on `TReq`).
    public static func requestControlByte(
        exactlyOnce: Bool,
        tRelTimeout: ATPReleaseTimeout = .seconds30
    ) -> UInt8 {
        // Bits 7..6 = 01 (TReq), Bit 5 = XO, Bits 2..0 = TRel timeout indicator (0..4).
        return requestControl
            | (exactlyOnce ? exactlyOnceBit : 0)
            | (tRelTimeout.rawValue & tRelTimeoutMask)
    }

    /// Build a TResp control byte
    /// - Parameter endOfMessage: Whether this is the last packet in the response
    /// - Returns: Control byte for transaction response
    public static func responseControlByte(endOfMessage: Bool) -> UInt8 {
        return responseControl | (endOfMessage ? endOfMessageBit : 0)
    }

    // MARK: - Header Construction

    /// Build an ATP header (8 bytes)
    /// - Parameters:
    ///   - control: Control byte (includes function code and flags)
    ///   - bitmapOrSeq: Bitmap for requests, sequence number for responses
    ///   - transactionID: Transaction identifier
    ///   - userBytes: 4 bytes of user data (used by ASP)
    /// - Returns: 8-byte ATP header
    public static func header(
        control: UInt8,
        bitmapOrSeq: UInt8,
        transactionID: UInt16,
        userBytes: UInt32
    ) -> Data {
        var header = Data(capacity: headerSize)
        header.append(control)
        header.append(bitmapOrSeq)
        header.append(contentsOf: transactionID.bigEndianBytes)
        header.append(contentsOf: userBytes.bigEndianBytes)
        return header
    }

    // MARK: - Complete Packets

    /// Build a transaction request (`TReq`) packet (*Inside AppleTalk, 2nd Ed.* Ch. 9
    /// Fig. 9-7 pp. 9-14–9-16; Classic `.ATP` `DRVR:10` `0x854..0x86a`; `OTLib$atp` `FUN_10001568`).
    /// - Parameters:
    ///   - transactionID: Transaction identifier
    ///   - userBytes: 4 bytes of user data
    ///   - payload: Request payload
    ///   - exactlyOnce: Whether to use XO semantics
    ///   - bitmap: Response bitmap (default: request all packets)
    ///   - tRelTimeout: Responder `TRel` timeout indicator encoded in control bits `2..0` (default `.seconds30`)
    /// - Returns: Complete `TReq` packet
    public static func requestPacket(
        transactionID: UInt16,
        userBytes: UInt32,
        payload: Data,
        exactlyOnce: Bool = true,
        bitmap: UInt8 = bitmapAll,
        tRelTimeout: ATPReleaseTimeout = .seconds30
    ) -> Data {
        let headerData = header(
            control: requestControlByte(exactlyOnce: exactlyOnce, tRelTimeout: tRelTimeout),
            bitmapOrSeq: bitmap,
            transactionID: transactionID,
            userBytes: userBytes
        )
        var packet = headerData
        packet.append(payload)
        return packet
    }

    /// Build a transaction response (TResp) packet
    /// - Parameters:
    ///   - transactionID: Transaction identifier
    ///   - sequenceNumber: Packet sequence number (0-7)
    ///   - userBytes: 4 bytes of user data
    ///   - payload: Response payload
    ///   - endOfMessage: Whether this is the last packet
    /// - Returns: Complete TResp packet
    public static func responsePacket(
        transactionID: UInt16,
        sequenceNumber: UInt8,
        userBytes: UInt32,
        payload: Data,
        endOfMessage: Bool = true
    ) -> Data {
        let headerData = header(
            control: responseControlByte(endOfMessage: endOfMessage),
            bitmapOrSeq: sequenceNumber,
            transactionID: transactionID,
            userBytes: userBytes
        )
        var packet = headerData
        packet.append(payload)
        return packet
    }

    /// Split a response into packets of 578 bytes. The user bytes go into the first packet only, the
    /// others have zeros. The last packet has EOM set (*Inside AppleTalk*, 2nd Ed., Ch. 9 p. 9-15).
    /// - Precondition: The payload fits in 8 packets.
    public static func responsePackets(transactionID: UInt16, userBytes: UInt32, payload: Data) -> [Data] {
        let count = max(1, (payload.count + maxUserData - 1) / maxUserData)
        precondition(count <= maxResponsePackets, "An ATP response has at most 8 packets")
        return (0..<count).map { sequence in
            responsePacket(
                transactionID: transactionID,
                sequenceNumber: UInt8(sequence),
                userBytes: sequence == 0 ? userBytes : 0,
                payload: Data(payload.dropFirst(sequence * maxUserData).prefix(maxUserData)),
                endOfMessage: sequence == count - 1
            )
        }
    }

    /// Build a transaction release (TRel) packet
    /// - Parameter transactionID: Transaction identifier to release
    /// - Returns: TRel packet (header only, no payload)
    public static func releasePacket(transactionID: UInt16) -> Data {
        return header(
            control: releaseControl,
            bitmapOrSeq: 0,
            transactionID: transactionID,
            userBytes: 0
        )
    }
}

// MARK: - Transaction ID Generator

/// Generates unique transaction IDs, wrapping and skipping 0
public struct ATPTransactionIDGenerator: Sendable {
    private var tid: UInt16

    public init(startValue: UInt16? = nil) {
        // Start with random TID to avoid conflicts with cached responses
        self.tid = startValue ?? UInt16.random(in: 1...65535)
    }

    /// Get the next transaction ID
    public mutating func next() -> UInt16 {
        let current = tid
        tid &+= 1
        if tid == 0 {
            tid = 1  // Skip 0
        }
        return current
    }
}

// MARK: - Control Byte Analysis

extension ATPPacketBuilder {

    /// Extract the function type from a control byte
    public static func functionType(from control: UInt8) -> ATPFunctionType {
        let masked = control & controlMask
        switch masked {
        case requestControl:
            return .request
        case responseControl:
            return .response
        case releaseControl:
            return .release
        default:
            return .unknown
        }
    }

    /// Check if control byte has exactly-once flag
    public static func isExactlyOnce(_ control: UInt8) -> Bool {
        return (control & exactlyOnceBit) != 0
    }

    /// Check if control byte has end-of-message flag
    public static func isEndOfMessage(_ control: UInt8) -> Bool {
        return (control & endOfMessageBit) != 0
    }

    /// Decode the 3-bit `TRel` release-timer indicator (bits `2..0`) from a `TReq` control byte
    /// (*Inside AppleTalk, 2nd Ed.* Ch. 9 pp. 9-15–9-16; Classic `.ATP` `DRVR:10` `0x854..0x86a`;
    /// `OTLib$atp` `CD25:25` `FUN_10002188`).
    ///
    /// Returns `nil` for reserved raw indicator values `5...7`.
    public static func releaseTimeout(from control: UInt8) -> ATPReleaseTimeout? {
        ATPReleaseTimeout(rawValue: control & tRelTimeoutMask)
    }
}

/// How long the other side keeps the response of an exactly-once request.
///
/// It is in bits 2 to 0 of the control byte of a `TReq` (*Inside AppleTalk, Second Edition*, Ch. 9 Fig. 9-7 and
/// pp. 9-15–9-16). System 7.6.1 and Open Transport 1.1.2 do the same:
/// `docs/reverse-engineering/09-appletalk-core-aurp.md` section 5.1.
public enum ATPReleaseTimeout: UInt8, Sendable, Equatable, CaseIterable {
    /// Default 30-second responder `TRel` timer (`0b000`).
    case seconds30 = 0
    /// 1-minute (60 s) responder `TRel` timer (`0b001`).
    case minutes1 = 1
    /// 2-minute (120 s) responder `TRel` timer (`0b010`).
    case minutes2 = 2
    /// 4-minute (240 s) responder `TRel` timer (`0b011`).
    case minutes4 = 3
    /// 8-minute (480 s) responder `TRel` timer (`0b100`).
    case minutes8 = 4

    /// Duration of this release timer in seconds.
    public var seconds: Int {
        switch self {
        case .seconds30: 30
        case .minutes1: 60
        case .minutes2: 120
        case .minutes4: 240
        case .minutes8: 480
        }
    }

    /// Short human-readable label for logging and packet dissection.
    public var label: String {
        switch self {
        case .seconds30: "30s"
        case .minutes1: "1m"
        case .minutes2: "2m"
        case .minutes4: "4m"
        case .minutes8: "8m"
        }
    }
}

/// ATP function types
public enum ATPFunctionType: Sendable {
    case request    // TReq
    case response   // TResp
    case release    // TRel
    case unknown
}
