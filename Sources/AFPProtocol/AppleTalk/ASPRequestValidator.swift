// ASPRequestValidator.swift
// AfterTalk
//
// Pure functions for validating incoming ASP requests
// These functions are network-independent and fully testable

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
import AppleTalkCore

/// Pure functions for validating and parsing ASP requests
public enum ASPRequestValidator {

    // MARK: - Request Validation

    /// Validate an incoming ASP request
    /// - Parameters:
    ///   - userBytes: ATP user bytes
    ///   - expectedSessionID: Expected session ID (nil to skip session check)
    /// - Returns: Validation result
    public static func validate(
        userBytes: UInt32,
        expectedSessionID: UInt8? = nil
    ) -> ValidationResult {
        let functionCode = ASPPacketBuilder.functionCode(from: userBytes)
        let sessionID = ASPPacketBuilder.sessionID(from: userBytes)

        // Check function code is valid
        guard let function = ASPPacketBuilder.FunctionCode(rawValue: functionCode) else {
            return .invalidFunction(functionCode)
        }

        // Check session ID if expected
        if let expected = expectedSessionID {
            if !isSessionIndependentFunction(function) && sessionID != expected {
                return .sessionMismatch(expected: expected, actual: sessionID)
            }
        }

        return .valid(function: function, sessionID: sessionID)
    }

    /// Validation result
    public enum ValidationResult: Equatable {
        case valid(function: ASPPacketBuilder.FunctionCode, sessionID: UInt8)
        case invalidFunction(UInt8)
        case sessionMismatch(expected: UInt8, actual: UInt8)
    }

    /// Check if a function doesn't require session validation
    private static func isSessionIndependentFunction(_ function: ASPPacketBuilder.FunctionCode) -> Bool {
        switch function {
        case .getStatus, .openSession:
            return true
        default:
            return false
        }
    }

    // MARK: - Control Byte Validation

    /// Validate an ATP control byte
    /// - Parameter control: The control byte to validate
    /// - Returns: true if control byte is valid
    public static func validateControlByte(_ control: UInt8) -> Bool {
        let functionType = ATPPacketBuilder.functionType(from: control)
        return functionType != .unknown
    }

    // MARK: - Request Classification

    /// Classify an incoming ASP request
    /// - Parameter userBytes: ATP user bytes
    /// - Returns: Request type classification
    public static func classifyRequest(_ userBytes: UInt32) -> RequestType {
        let functionCode = ASPPacketBuilder.functionCode(from: userBytes)

        guard let function = ASPPacketBuilder.FunctionCode(rawValue: functionCode) else {
            return .unknown
        }

        switch function {
        case .openSession:
            return .openSession
        case .closeSession:
            return .closeSession
        case .command:
            return .command
        case .getStatus:
            return .getStatus
        case .tickle:
            return .tickle
        case .write:
            return .write
        case .writeContinue:
            return .writeContinue
        case .attention:
            return .attention
        }
    }

    /// Request type classification
    public enum RequestType {
        case openSession
        case closeSession
        case command
        case getStatus
        case tickle
        case write
        case writeContinue
        case attention
        case unknown
    }

    // MARK: - Tickle Validation

    /// Check if this is a valid tickle for our session
    /// - Parameters:
    ///   - userBytes: ATP user bytes
    ///   - expectedSessionID: Our session ID
    /// - Returns: true if valid tickle
    public static func isValidTickle(userBytes: UInt32, expectedSessionID: UInt8) -> Bool {
        let functionCode = ASPPacketBuilder.functionCode(from: userBytes)
        let sessionID = ASPPacketBuilder.sessionID(from: userBytes)

        return functionCode == ASPPacketBuilder.FunctionCode.tickle.rawValue &&
               sessionID == expectedSessionID
    }

    // MARK: - Attention Validation

    /// Parsed attention data
    public struct AttentionData: Sendable, Equatable {
        public let sessionID: UInt8
        public let code: UInt16

        public init(sessionID: UInt8, code: UInt16) {
            self.sessionID = sessionID
            self.code = code
        }

        /// Check if this is a server shutdown notification
        public var isShutdown: Bool {
            return (code & 0x8000) != 0
        }

        /// Check if this is a disconnect notification
        public var isDisconnect: Bool {
            return (code & 0x1000) != 0
        }
    }

    /// Parse an attention request
    /// - Parameter userBytes: ATP user bytes
    /// - Returns: Parsed attention data, or nil if not an attention
    public static func parseAttention(_ userBytes: UInt32) -> AttentionData? {
        let functionCode = ASPPacketBuilder.functionCode(from: userBytes)
        guard functionCode == ASPPacketBuilder.FunctionCode.attention.rawValue else {
            return nil
        }

        return AttentionData(
            sessionID: ASPPacketBuilder.sessionID(from: userBytes),
            code: ASPPacketBuilder.sequenceNumber(from: userBytes)  // Code stored in seq field
        )
    }
}
