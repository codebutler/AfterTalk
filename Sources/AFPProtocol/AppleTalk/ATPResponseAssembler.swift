// ATPResponseAssembler.swift
// AfterTalk
//
// Pure functions for assembling multi-packet ATP responses
// These functions are network-independent and fully testable

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
public import AppleTalkCore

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

/// The requester's half of one ATP transaction (Inside AppleTalk 9-10 and
/// the state model on 9-22/23): the request's bitmap, the response packets
/// received, and the transaction bitmap of packets still wanted.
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

// MARK: - WriteContinue Packet Matcher

/// Validates and extracts data from ASP WriteContinue packets
public enum WriteContinuePacketMatcher {

    /// Check if this ATP packet is a WriteContinue for our session
    /// - Parameters:
    ///   - userBytes: ATP user bytes
    ///   - expectedSessionID: Our ASP session ID
    ///   - expectedSequence: Expected ASP sequence number
    /// - Returns: true if this is a matching WriteContinue
    public static func matches(
        userBytes: UInt32,
        expectedSessionID: UInt8,
        expectedSequence: UInt16
    ) -> Bool {
        let functionCode = ASPPacketBuilder.functionCode(from: userBytes)
        let sessionID = ASPPacketBuilder.sessionID(from: userBytes)
        let sequence = ASPPacketBuilder.sequenceNumber(from: userBytes)

        return functionCode == ASPPacketBuilder.FunctionCode.writeContinue.rawValue &&
               sessionID == expectedSessionID &&
               sequence == expectedSequence
    }

    /// Extract buffer size from WriteContinue payload
    /// - Parameter payload: ATP payload (at least 2 bytes)
    /// - Returns: Requested buffer size, or nil if payload too short
    public static func extractBufferSize(_ payload: Data) -> Int? {
        guard payload.count >= 2 else {
            return nil
        }
        let size = UInt16(payload[payload.startIndex]) << 8 |
                   UInt16(payload[payload.startIndex + 1])
        return Int(size)
    }

    /// Parsed WriteContinue request
    public struct WriteContinueRequest: Sendable {
        public let sessionID: UInt8
        public let sequence: UInt16
        public let bufferSize: Int

        public init(sessionID: UInt8, sequence: UInt16, bufferSize: Int) {
            self.sessionID = sessionID
            self.sequence = sequence
            self.bufferSize = bufferSize
        }
    }

    /// Parse a WriteContinue request
    /// - Parameters:
    ///   - userBytes: ATP user bytes
    ///   - payload: ATP payload
    /// - Returns: Parsed request, or nil if invalid
    public static func parseRequest(userBytes: UInt32, payload: Data) -> WriteContinueRequest? {
        let functionCode = ASPPacketBuilder.functionCode(from: userBytes)
        guard functionCode == ASPPacketBuilder.FunctionCode.writeContinue.rawValue else {
            return nil
        }

        guard let bufferSize = extractBufferSize(payload) else {
            return nil
        }

        return WriteContinueRequest(
            sessionID: ASPPacketBuilder.sessionID(from: userBytes),
            sequence: ASPPacketBuilder.sequenceNumber(from: userBytes),
            bufferSize: bufferSize
        )
    }
}
