// WriteContinuePacketMatcher.swift
// AfterTalk
//
// Recognizes the server's requests for data during an ASP write.

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif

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
