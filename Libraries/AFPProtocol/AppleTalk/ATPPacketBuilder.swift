// ATPPacketBuilder.swift
// AfterTalk
//
// Pure functions for building ATP (AppleTalk Transaction Protocol) packets
// These functions are network-independent and fully testable

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
import Utilities

/// Pure functions for building ATP packets
public enum ATPPacketBuilder {

    // MARK: - Constants

    /// ATP header size in bytes
    public static let headerSize = 8

    /// Maximum user data per ATP packet
    public static let maxUserData = 578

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

    /// Bitmap to request only packet 0
    public static let bitmapSingle: UInt8 = 0x01

    /// Bitmap to request all 8 packets
    public static let bitmapAll: UInt8 = 0xFF

    // MARK: - Control Byte Construction

    /// Build a TReq control byte
    /// - Parameter exactlyOnce: Whether to use XO (exactly-once) semantics
    /// - Returns: Control byte for transaction request
    /// - Note: Do NOT set EOM bit on TReq - EOM is for TResp only
    public static func requestControlByte(exactlyOnce: Bool) -> UInt8 {
        return requestControl | (exactlyOnce ? exactlyOnceBit : 0)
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

    /// Build a transaction request (TReq) packet
    /// - Parameters:
    ///   - transactionID: Transaction identifier
    ///   - userBytes: 4 bytes of user data
    ///   - payload: Request payload
    ///   - exactlyOnce: Whether to use XO semantics
    ///   - bitmap: Response bitmap (default: request all packets)
    /// - Returns: Complete TReq packet
    public static func requestPacket(
        transactionID: UInt16,
        userBytes: UInt32,
        payload: Data,
        exactlyOnce: Bool = true,
        bitmap: UInt8 = bitmapAll
    ) -> Data {
        let headerData = header(
            control: requestControlByte(exactlyOnce: exactlyOnce),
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
}

/// ATP function types
public enum ATPFunctionType: Sendable {
    case request    // TReq
    case response   // TResp
    case release    // TRel
    case unknown
}
