// ATPHeader.swift
// AppleTalkCore
//
// The packet format of the AppleTalk Transaction Protocol, shared by every client and server that
// speaks it: ASP, PAP, ZIP, TimeLord, MacIP, Apple II boot and Timbuktu.
//
// - Inside AppleTalk, Second Edition (1990), Chapter 9: AppleTalk Transaction Protocol
//   (Figure 9-7 p. 9-14, pp. 9-13 to 9-16) and Appendix C p. C-10

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
import Utilities

/// One ATP packet: the 8-byte header and the data after it (*Inside AppleTalk*, 2nd Ed., Ch. 9
/// Fig. 9-7 p. 9-14). It is the whole payload of a DDP datagram of type 3.
///
/// ```
/// Byte 0:    control: [function:2][XO:1][EOM:1][STS:1][TRel timer:3]
/// Byte 1:    bitmap (TReq), sequence number 0...7 (TResp), unused (TRel)
/// Byte 2..3: transaction ID, big-endian
/// Byte 4..7: user bytes, left to the protocol above
/// Byte 8...: data, at most 578 bytes
/// ```
///
/// Use ``ATPPacketBuilder`` to build the usual packets.
public struct ATPHeader: Equatable, Sendable {
    /// Function, flags and release timer. See the constants in ``ATPPacketBuilder``.
    public let control: UInt8
    /// Which response packets a TReq still wants (bit *n* for packet *n*), or the number of this
    /// packet in a TResp (Ch. 9 p. 9-10).
    public let bitmapOrSeq: UInt8
    /// Matches a TResp or TRel to its TReq. Only unique between two sockets (Ch. 9 p. 9-8).
    public let transactionID: UInt16
    /// The four user bytes as one big-endian number. The byte that is sent first is the highest.
    public let userBytes: UInt32
    /// The data after the header.
    public let payload: Data

    public init(control: UInt8, bitmapOrSeq: UInt8, transactionID: UInt16, userBytes: UInt32, payload: Data = Data()) {
        self.control = control
        self.bitmapOrSeq = bitmapOrSeq
        self.transactionID = transactionID
        self.userBytes = userBytes
        self.payload = payload
    }

    /// Parse the payload of a DDP datagram of type 3. `nil` if it is shorter than a header.
    public init?(data: Data) {
        guard data.count >= ATPPacketBuilder.headerSize else { return nil }
        let base = data.startIndex
        func byte(_ offset: Int) -> UInt8 { data[base + offset] }
        self.init(
            control: byte(0),
            bitmapOrSeq: byte(1),
            transactionID: UInt16(byte(2)) << 8 | UInt16(byte(3)),
            userBytes: Self.userBytes(byte(4), byte(5), byte(6), byte(7)),
            // A copy, so that the payload starts at index 0.
            payload: Data(data.dropFirst(ATPPacketBuilder.headerSize))
        )
    }

    /// The packet as sent.
    public func encode() -> Data {
        var packet = ATPPacketBuilder.header(
            control: control, bitmapOrSeq: bitmapOrSeq, transactionID: transactionID, userBytes: userBytes
        )
        packet.append(payload)
        return packet
    }

    // MARK: - Control byte (Ch. 9 p. 9-15)

    /// A transaction request (TReq).
    public var isRequest: Bool { ATPPacketBuilder.functionType(from: control) == .request }
    /// A transaction response (TResp).
    public var isResponse: Bool { ATPPacketBuilder.functionType(from: control) == .response }
    /// A transaction release (TRel).
    public var isRelease: Bool { ATPPacketBuilder.functionType(from: control) == .release }
    /// In a TReq: the request must be carried out only once (XO), however often it is repeated.
    public var isExactlyOnce: Bool { ATPPacketBuilder.isExactlyOnce(control) }
    /// In a TResp: this is the last packet of the response (EOM).
    public var isEndOfMessage: Bool { ATPPacketBuilder.isEndOfMessage(control) }
    /// In a TReq: how long the responder keeps its answer if no TRel arrives. The reserved values
    /// `5...7` count as 30 seconds.
    public var releaseTimeout: ATPReleaseTimeout { ATPPacketBuilder.releaseTimeout(from: control) ?? .seconds30 }

    // MARK: - User bytes

    /// The four user bytes as one number, from the order in which they are sent.
    public static func userBytes(_ first: UInt8, _ second: UInt8, _ third: UInt8, _ fourth: UInt8) -> UInt32 {
        UInt32(first) << 24 | UInt32(second) << 16 | UInt32(third) << 8 | UInt32(fourth)
    }

    /// One user byte, counted from 0 in the order in which they are sent.
    public func userByte(_ index: Int) -> UInt8 {
        precondition((0..<4).contains(index), "ATP has four user bytes")
        return UInt8(truncatingIfNeeded: userBytes >> UInt32(8 * (3 - index)))
    }
}
