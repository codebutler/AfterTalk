// ATPPacketValidator.swift
// AfterTalk
//
// Pure functions for validating and classifying ATP packets
// These functions are network-independent and fully testable

import BinaryParsing
#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif

/// Pure functions for validating ATP packets
public enum ATPPacketValidator {

    // MARK: - Validation Results

    /// Result of validating an ATP packet
    public enum ValidationResult: Sendable, Equatable {
        case valid(ATPPacketInfo)
        case invalidSize(actual: Int, minimum: Int)
        case invalidFunctionType(controlByte: UInt8)
    }

    /// Information extracted from a valid ATP packet
    public struct ATPPacketInfo: Sendable, Equatable {
        public let functionType: ATPFunctionType
        public let control: UInt8
        public let bitmapOrSequence: UInt8
        public let transactionID: UInt16
        public let userBytes: UInt32
        public let payloadSize: Int

        /// Whether this is a request with exactly-once (XO) semantics
        public var isExactlyOnce: Bool {
            ATPPacketBuilder.isExactlyOnce(control)
        }

        /// Whether this is a response with end-of-message flag
        public var isEndOfMessage: Bool {
            ATPPacketBuilder.isEndOfMessage(control)
        }
    }

    // MARK: - Validation Functions

    /// Validate an ATP packet from raw data
    /// - Parameter data: Raw ATP packet data (must be at least 8 bytes)
    /// - Returns: Validation result with packet info if valid
    public static func validate(_ data: Data) -> ValidationResult {
        guard data.count >= ATPPacketBuilder.headerSize else {
            return .invalidSize(actual: data.count, minimum: ATPPacketBuilder.headerSize)
        }

        do {
            let info = try data.withParserSpan { input in
                let control = try UInt8(parsing: &input)
                let functionType = ATPPacketBuilder.functionType(from: control)

                guard functionType != .unknown else {
                    throw ATPValidationError.invalidFunctionType(control)
                }

                let bitmapOrSeq = try UInt8(parsing: &input)
                let tid = try UInt16(parsingBigEndian: &input)
                let userBytes = try UInt32(parsingBigEndian: &input)

                return ATPPacketInfo(
                    functionType: functionType,
                    control: control,
                    bitmapOrSequence: bitmapOrSeq,
                    transactionID: tid,
                    userBytes: userBytes,
                    payloadSize: data.count - ATPPacketBuilder.headerSize
                )
            }
            return .valid(info)
        } catch let error as ATPValidationError {
            switch error {
            case .invalidFunctionType(let control):
                return .invalidFunctionType(controlByte: control)
            }
        } catch {
            // ParsingError - shouldn't happen with size check above
            return .invalidSize(actual: data.count, minimum: ATPPacketBuilder.headerSize)
        }
    }

    /// Internal error for validation flow control
    private enum ATPValidationError: Error {
        case invalidFunctionType(UInt8)
    }

    /// Quick check if data could be a valid ATP packet (size only)
    public static func isValidSize(_ data: Data) -> Bool {
        return data.count >= ATPPacketBuilder.headerSize
    }

    /// Check if data represents an ATP packet of a specific type
    public static func isPacketType(_ data: Data, type: ATPFunctionType) -> Bool {
        guard data.count >= 1 else { return false }
        return ATPPacketBuilder.functionType(from: data[data.startIndex]) == type
    }
}

// MARK: - Response Classification

extension ATPPacketValidator {

    /// Classification of an ATP response for handling
    public enum ResponseClassification: Sendable, Equatable {
        /// Single-packet response, can be delivered immediately
        case singlePacket

        /// Multi-packet response, needs assembly
        case multiPacket

        /// Not a response packet
        case notResponse
    }

    /// Classify a response packet for handling
    /// - Parameters:
    ///   - info: Validated packet info
    /// - Returns: Classification for determining how to handle the response
    public static func classifyResponse(_ info: ATPPacketInfo) -> ResponseClassification {
        guard info.functionType == .response else {
            return .notResponse
        }

        // Single-packet response: EOM flag set and sequence 0
        // Classic Mac quirk: may not set EOM on single-packet responses if payload fits
        let isSinglePacket = info.isEndOfMessage &&
                            info.bitmapOrSequence == 0 &&
                            info.payloadSize <= ATPPacketBuilder.maxUserData

        return isSinglePacket ? .singlePacket : .multiPacket
    }

    /// Classify response from raw packet data
    public static func classifyResponse(data: Data) -> ResponseClassification {
        guard case .valid(let info) = validate(data) else {
            return .notResponse
        }
        return classifyResponse(info)
    }
}

// MARK: - Request Validation

extension ATPPacketValidator {

    /// Validation result for requests with specific requirements
    public enum RequestValidation: Sendable, Equatable {
        case valid
        case notRequest
        case invalidBitmap
        case payloadTooLarge(size: Int, max: Int)
    }

    /// Validate a request packet
    /// - Parameter info: Validated packet info
    /// - Returns: Request-specific validation result
    public static func validateRequest(_ info: ATPPacketInfo) -> RequestValidation {
        guard info.functionType == .request else {
            return .notRequest
        }

        // Check payload size
        if info.payloadSize > ATPPacketBuilder.maxUserData {
            return .payloadTooLarge(size: info.payloadSize, max: ATPPacketBuilder.maxUserData)
        }

        // Bitmap should have at least one bit set for valid request
        if info.bitmapOrSequence == 0 {
            return .invalidBitmap
        }

        return .valid
    }
}

// MARK: - Transaction ID Matching

extension ATPPacketValidator {

    /// Check if a response matches an expected transaction ID
    /// - Parameters:
    ///   - data: Response packet data
    ///   - expectedTID: Expected transaction ID
    /// - Returns: true if this is a matching response
    public static func responseMatchesTransaction(data: Data, expectedTID: UInt16) -> Bool {
        guard case .valid(let info) = validate(data) else {
            return false
        }

        return info.functionType == .response && info.transactionID == expectedTID
    }

    /// Extract transaction ID from packet data if valid
    /// - Parameter data: ATP packet data
    /// - Returns: Transaction ID if packet is valid, nil otherwise
    public static func extractTransactionID(from data: Data) -> UInt16? {
        guard case .valid(let info) = validate(data) else {
            return nil
        }
        return info.transactionID
    }
}

// MARK: - DDP Protocol Type Check

extension ATPPacketValidator {

    /// Standard DDP protocol type for ATP
    public static let ddpProtocolType: UInt8 = 0x03

    /// Check if a DDP protocol type indicates ATP
    public static func isATPProtocolType(_ type: UInt8) -> Bool {
        return type == ddpProtocolType
    }
}
