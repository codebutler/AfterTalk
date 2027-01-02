// ATPResponseAssembler.swift
// AppleTalkCore
//
// Puts the packets of an ATP response back together.
//
// - Inside AppleTalk, Second Edition (1990), Chapter 9: AppleTalk Transaction Protocol
//   (bitmap and sequence number p. 9-10, the requester's part pp. 9-22 to 9-23)

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif

/// What one response packet did to a transaction (`ATPResponseAssembler.receive`).
public enum ATPResponseProgress: Equatable, Sendable {
    /// Not expected: its sequence number's bit is clear in the transaction
    /// bitmap (not asked for, already received, or past an EOM). Ignored.
    case ignored
    /// Expected and kept; packets the request asked for are still missing.
    case pending
    /// The transaction bitmap is now empty: the response is complete.
    case complete
}

/// Puts the response to an ATP request together from its packets.
///
/// It keeps the request's bitmap, the packets received and the transaction bitmap of those still wanted (*Inside
/// AppleTalk* 9-10 and the state model on 9-22/23).
///
/// - A packet is expected only if its sequence number's bit is set in the
///   transaction bitmap; anything else (a duplicate, a packet not asked
///   for, one past an EOM) is ignored.
/// - An expected packet clears its bit. A packet with EOM also clears every
///   higher bit: no packets with higher sequence numbers follow.
/// - The response is complete when the bitmap is empty: every requested
///   packet arrived, or every packet up to the one marked EOM did. A single
///   packet answering a request for one packet (bitmap 0x01) is complete
///   without EOM; a responder sends EOM only when it sends fewer packets
///   than were asked for.
/// - A retry re-requests exactly `missingBitmap`.
public struct ATPResponseAssembler: Sendable {

    /// The bitmap the request was first sent with.
    public let requestBitmap: UInt8

    /// The transaction bitmap: packets still wanted.
    public private(set) var missingBitmap: UInt8

    /// Received packet data keyed by sequence number
    private var packets: [UInt8: Data]

    /// User bytes of packet 0 (ASP: the command result), once it arrived.
    public private(set) var userBytes: UInt32?

    public init(requestBitmap: UInt8 = ATPPacketBuilder.bitmapAll) {
        self.requestBitmap = requestBitmap
        self.missingBitmap = requestBitmap
        self.packets = [:]
        self.userBytes = nil
    }

    /// Take one response packet.
    public mutating func receive(sequence: UInt8, userBytes: UInt32, data: Data, isEOM: Bool) -> ATPResponseProgress {
        // At most eight packets (bitmap bits 0-7); a set bit means wanted.
        guard sequence < 8, missingBitmap & (1 << sequence) != 0 else { return .ignored }
        missingBitmap &= ~(1 << sequence)
        packets[sequence] = data
        if sequence == 0 { self.userBytes = userBytes }
        if isEOM {
            // Clear every bit above `sequence`.
            missingBitmap &= UInt8(truncatingIfNeeded: (1 << (Int(sequence) + 1)) - 1)
        }
        return missingBitmap == 0 ? .complete : .pending
    }

    /// Add a response packet; the assembled payload once complete.
    public mutating func addPacket(sequence: UInt8, data: Data, isEOM: Bool) -> Data? {
        receive(sequence: sequence, userBytes: 0, data: data, isEOM: isEOM) == .complete ? payload : nil
    }

    /// Every bit of the transaction bitmap is clear.
    public var isComplete: Bool { missingBitmap == 0 }

    /// The number of packets received.
    public var packetCount: Int { packets.count }

    /// Sequence numbers still wanted, ascending.
    public var missingSequences: [UInt8] {
        (0..<UInt8(8)).filter { missingBitmap & (1 << $0) != 0 }
    }

    /// The received packets' data in sequence order.
    public var payload: Data {
        var result = Data()
        for seq in 0..<UInt8(8) {
            if let data = packets[seq] { result.append(data) }
        }
        return result
    }

    /// Forget every packet: the transaction is wanted again in full.
    public mutating func reset() {
        packets.removeAll()
        missingBitmap = requestBitmap
        userBytes = nil
    }
}
