// ASPPacketBuilder.swift
// AfterTalk
//
// Pure functions for building ASP (AppleTalk Session Protocol) packets
// These functions are network-independent and fully testable

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif

/// Pure functions for building ASP packets and user bytes
public enum ASPPacketBuilder {

    // MARK: - ASP Function Codes

    /// ASP function codes
    public enum FunctionCode: UInt8 {
        case closeSession = 1
        case command = 2
        case getStatus = 3
        case openSession = 4
        case tickle = 5
        case write = 6
        case writeContinue = 7
        case attention = 8
    }

    /// ASP version for open session
    public static let version: UInt16 = 0x0100

    // MARK: - User Bytes Construction

    /// Build user bytes for ASP OpenSession request
    /// - Parameters:
    ///   - wssSocket: Workstation Session Socket number
    ///   - version: ASP version (default 1.0)
    /// - Returns: 4-byte user bytes value
    public static func openSessionUserBytes(wssSocket: UInt8, version: UInt16 = 0x0100) -> UInt32 {
        return UInt32(FunctionCode.openSession.rawValue) << 24 |
               UInt32(wssSocket) << 16 |
               UInt32(version)
    }

    /// Build user bytes for ASP Command/Write requests
    /// - Parameters:
    ///   - function: ASP function code
    ///   - sessionID: Session identifier
    ///   - sequence: Sequence number
    /// - Returns: 4-byte user bytes value
    public static func commandUserBytes(
        function: FunctionCode,
        sessionID: UInt8,
        sequence: UInt16
    ) -> UInt32 {
        return UInt32(function.rawValue) << 24 |
               UInt32(sessionID) << 16 |
               UInt32(sequence)
    }

    /// Build user bytes for ASP GetStatus request
    /// - Returns: 4-byte user bytes value
    public static func getStatusUserBytes() -> UInt32 {
        return UInt32(FunctionCode.getStatus.rawValue) << 24
    }

    /// Build user bytes for ASP CloseSess: the function, the session ID and
    /// two bytes of 0 (Inside AppleTalk figure 11-10)
    public static func closeSessionUserBytes(sessionID: UInt8) -> UInt32 {
        return UInt32(FunctionCode.closeSession.rawValue) << 24 |
               UInt32(sessionID) << 16
    }

    /// Build user bytes for ASP Tickle
    /// - Parameter sessionID: Session identifier
    /// - Returns: 4-byte user bytes value
    public static func tickleUserBytes(sessionID: UInt8) -> UInt32 {
        return UInt32(FunctionCode.tickle.rawValue) << 24 |
               UInt32(sessionID) << 16
    }

    /// Build user bytes for ASP Attention
    /// - Parameters:
    ///   - sessionID: Session identifier
    ///   - attentionCode: Attention code
    /// - Returns: 4-byte user bytes value
    public static func attentionUserBytes(sessionID: UInt8, attentionCode: UInt16) -> UInt32 {
        return UInt32(FunctionCode.attention.rawValue) << 24 |
               UInt32(sessionID) << 16 |
               UInt32(attentionCode)
    }

    // MARK: - Write Payload

    /// Build ASP Write payload with command block size prefix
    /// - Parameter commandBlock: The AFP command data
    /// - Returns: Payload with 2-byte size prefix
    public static func writePayload(commandBlock: Data) -> Data {
        var payload = Data()
        payload.append(UInt8((commandBlock.count >> 8) & 0xFF))
        payload.append(UInt8(commandBlock.count & 0xFF))
        payload.append(commandBlock)
        return payload
    }

    /// Build inline payload combining command block and write data
    /// This is similar to DSI Write - command and data concatenated without framing
    /// - Parameters:
    ///   - commandBlock: The AFP command data
    ///   - writeData: The data to write
    /// - Returns: Combined payload (commandBlock + writeData)
    public static func inlinePayload(commandBlock: Data, writeData: Data) -> Data {
        var payload = Data(capacity: commandBlock.count + writeData.count)
        payload.append(commandBlock)
        payload.append(writeData)
        return payload
    }

    // MARK: - User Bytes Parsing

    /// Extract function code from user bytes
    public static func functionCode(from userBytes: UInt32) -> UInt8 {
        return UInt8((userBytes >> 24) & 0xFF)
    }

    /// Extract session ID from user bytes
    public static func sessionID(from userBytes: UInt32) -> UInt8 {
        return UInt8((userBytes >> 16) & 0xFF)
    }

    /// Extract sequence number from user bytes
    public static func sequenceNumber(from userBytes: UInt32) -> UInt16 {
        return UInt16(userBytes & 0xFFFF)
    }

    /// Extract WSS socket from open session user bytes
    public static func wssSocket(from userBytes: UInt32) -> UInt8 {
        return UInt8((userBytes >> 16) & 0xFF)
    }

    /// Extract error code from open session response
    public static func errorCode(from userBytes: UInt32) -> UInt16 {
        return UInt16(userBytes & 0xFFFF)
    }
}

// MARK: - ASP Sequence Counter

/// Generates ASP sequence numbers, starting at 0, wrapping, and skipping 0 after wrap
public struct ASPSequenceCounter: Sendable {
    private var sequence: UInt16 = 0
    private var firstUse: Bool = true

    public init() {}

    /// Get the next sequence number
    /// - Returns: Sequence number (starts at 0, then 1, 2, ..., wraps skipping 0)
    public mutating func next() -> UInt16 {
        if firstUse {
            firstUse = false
            return 0  // First command uses seq 0
        }

        sequence &+= 1
        if sequence == 0 {
            sequence = 1  // Skip 0 after wrap
        }
        return sequence
    }

    /// Reset the counter (for new session)
    public mutating func reset() {
        sequence = 0
        firstUse = true
    }
}

// MARK: - ASP Response Parser

/// Pure functions for parsing ASP response user bytes
public enum ASPResponseParser {

    /// Parsed open session response
    public struct OpenSessionResponse: Sendable, Equatable {
        public let sss: UInt8      // Server Session Socket
        public let sessionID: UInt8
        public let error: UInt16

        public var isSuccess: Bool { error == 0 }

        public init(sss: UInt8, sessionID: UInt8, error: UInt16) {
            self.sss = sss
            self.sessionID = sessionID
            self.error = error
        }
    }

    /// Parse open session response from ATP user bytes
    /// - Parameter userBytes: 4-byte user bytes from ATP response
    /// - Returns: Parsed open session response
    public static func parseOpenSessionResponse(_ userBytes: UInt32) -> OpenSessionResponse {
        // Classic Mac format: SSS (byte 0), SessionID (byte 1), Error (bytes 2-3)
        let sss = UInt8((userBytes >> 24) & 0xFF)
        let sessionID = UInt8((userBytes >> 16) & 0xFF)
        let error = UInt16(userBytes & 0xFFFF)
        return OpenSessionResponse(sss: sss, sessionID: sessionID, error: error)
    }

    /// Parse command/write response
    /// - Parameter userBytes: 4-byte user bytes from ATP response
    /// - Returns: Result code (AFP error code)
    public static func parseCommandResponse(_ userBytes: UInt32) -> Int32 {
        return Int32(bitPattern: userBytes)
    }
}
