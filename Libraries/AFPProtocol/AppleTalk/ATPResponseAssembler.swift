// ATPResponseAssembler.swift
// AfterTalk
//
// Pure functions for assembling multi-packet ATP responses
// These functions are network-independent and fully testable

import Foundation

/// Assembles multi-packet ATP responses into a single payload
public struct ATPResponseAssembler: Sendable {

    /// Received packet data keyed by sequence number
    private var packets: [UInt8: Data]

    /// Whether we've received the end-of-message packet
    private var eomReceived: Bool

    /// Sequence number of EOM packet
    private var eomSequence: UInt8?

    public init() {
        self.packets = [:]
        self.eomReceived = false
        self.eomSequence = nil
    }

    /// Add a response packet
    /// - Parameters:
    ///   - sequence: Packet sequence number (0-7)
    ///   - data: Packet payload
    ///   - isEOM: Whether this packet has the EOM flag
    /// - Returns: Assembled complete payload if all packets received, nil otherwise
    public mutating func addPacket(sequence: UInt8, data: Data, isEOM: Bool) -> Data? {
        // Per Inside AppleTalk Ch. 9: ATP transactions carry at most 8 response packets (sequence 0...7)
        guard sequence < 8 else {
            return nil
        }
        packets[sequence] = data

        if isEOM {
            eomReceived = true
            eomSequence = sequence
        }

        // Check if we have all packets
        guard eomReceived, let lastSeq = eomSequence else {
            return nil
        }

        // Verify we have all packets 0 through lastSeq
        for seq in 0...lastSeq {
            if packets[seq] == nil {
                return nil
            }
        }

        // Assemble complete payload
        return assemblePayload(through: lastSeq)
    }

    /// Check if response is complete
    public var isComplete: Bool {
        guard eomReceived, let lastSeq = eomSequence else {
            return false
        }

        for seq in 0...lastSeq {
            if packets[seq] == nil {
                return false
            }
        }
        return true
    }

    /// Get the number of packets received
    public var packetCount: Int {
        return packets.count
    }

    /// Get which sequence numbers are missing
    public var missingSequences: [UInt8] {
        guard let lastSeq = eomSequence else {
            return []  // Don't know what's missing yet
        }

        var missing: [UInt8] = []
        for seq in 0...lastSeq {
            if packets[seq] == nil {
                missing.append(seq)
            }
        }
        return missing
    }

    /// Build bitmap of missing packets for retry
    public var missingBitmap: UInt8 {
        guard let lastSeq = eomSequence else {
            return 0xFF  // Request all
        }

        var bitmap: UInt8 = 0
        for seq in 0...lastSeq {
            if packets[seq] == nil {
                bitmap |= (1 << seq)
            }
        }
        return bitmap
    }

    /// Reset the assembler for a new transaction
    public mutating func reset() {
        packets.removeAll()
        eomReceived = false
        eomSequence = nil
    }

    // MARK: - Private

    private func assemblePayload(through lastSequence: UInt8) -> Data {
        var result = Data()
        for seq in 0...lastSequence {
            if let data = packets[seq] {
                result.append(data)
            }
        }
        return result
    }
}

// MARK: - Response Classification

extension ATPResponseAssembler {

    /// Check if a response is a single-packet response (common case)
    /// - Parameters:
    ///   - isEOM: Whether the packet has EOM flag
    ///   - payloadSize: Size of the payload
    /// - Returns: true if this is a complete single-packet response
    public static func isSinglePacketResponse(isEOM: Bool, payloadSize: Int) -> Bool {
        // Single packet response: EOM flag set and data fits in one packet
        return isEOM && payloadSize <= ATPPacketBuilder.maxUserData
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
