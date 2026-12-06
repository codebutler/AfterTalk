// AEPPacketBuilder.swift
// AfterTalk
//
// Pure functions for AEP (AppleTalk Echo Protocol) packet building and parsing
// These functions are network-independent and fully testable

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
import AppleTalkCore

/// Constants for AEP (AppleTalk Echo Protocol)
public enum AEPConstants {
    /// DDP protocol type for AEP
    public static let protocolType: UInt8 = 0x04

    /// Well-known Echoer socket number
    public static let echoerSocket: UInt8 = 4

    /// AEP function code: Echo Request
    public static let echoRequest: UInt8 = 1

    /// AEP function code: Echo Reply
    public static let echoReply: UInt8 = 2

    /// Minimum valid AEP packet size (1 byte for function code)
    public static let minimumPacketSize = 1
}

/// Pure functions for building and parsing AEP packets
public enum AEPPacketBuilder {

    // MARK: - Validation

    /// Result of validating an incoming datagram for AEP processing
    public enum ValidationResult: Equatable, Sendable {
        /// Not an AEP packet
        case notAEP
        /// AEP packet but not an echo request
        case notEchoRequest
        /// Invalid packet (too short)
        case invalid
        /// Valid echo request with the data payload (excluding function byte)
        case echoRequest(echoData: Data)
    }

    /// Validate an incoming datagram as an AEP echo request
    /// - Parameter datagram: The incoming AppleTalk datagram
    /// - Returns: Validation result
    public static func validateEchoRequest(_ datagram: AppleTalkDatagram) -> ValidationResult {
        // Check protocol type
        guard datagram.protocolType == AEPConstants.protocolType else {
            return .notAEP
        }

        // Check minimum size
        guard datagram.payload.count >= AEPConstants.minimumPacketSize else {
            return .invalid
        }

        // Check function code (slice-safe via startIndex)
        guard datagram.payload[datagram.payload.startIndex] == AEPConstants.echoRequest else {
            return .notEchoRequest
        }

        // Extract echo data (everything after the function byte)
        let echoData = datagram.payload.count > 1
            ? Data(datagram.payload.dropFirst())
            : Data()

        return .echoRequest(echoData: echoData)
    }

    /// Check if a datagram is an AEP echo request (quick check)
    /// - Parameter datagram: The incoming datagram
    /// - Returns: true if this is an AEP echo request
    public static func isEchoRequest(_ datagram: AppleTalkDatagram) -> Bool {
        guard datagram.protocolType == AEPConstants.protocolType,
              datagram.payload.count >= AEPConstants.minimumPacketSize,
              datagram.payload[datagram.payload.startIndex] == AEPConstants.echoRequest else {
            return false
        }
        return true
    }

    // MARK: - Packet Building

    /// Build an AEP echo request packet
    /// - Parameter echoData: Optional data to include in the echo request
    /// - Returns: Echo request payload (function byte + echo data)
    public static func echoRequestPacket(echoData: Data = Data()) -> Data {
        var packet = Data(capacity: 1 + echoData.count)
        packet.append(AEPConstants.echoRequest)
        packet.append(echoData)
        return packet
    }

    /// Build an AEP echo reply packet
    /// - Parameter echoData: The echo data from the request (to be echoed back)
    /// - Returns: Echo reply payload (function byte + echo data)
    public static func echoReplyPacket(echoData: Data) -> Data {
        var packet = Data(capacity: 1 + echoData.count)
        packet.append(AEPConstants.echoReply)
        packet.append(echoData)
        return packet
    }

    /// Build an echo reply from a request payload
    /// - Parameter requestPayload: The complete request payload (including function byte)
    /// - Returns: Complete reply payload, or nil if the request is invalid
    public static func buildReplyFromRequest(_ requestPayload: Data) -> Data? {
        guard requestPayload.count >= AEPConstants.minimumPacketSize,
              requestPayload[requestPayload.startIndex] == AEPConstants.echoRequest else {
            return nil
        }

        let echoData = requestPayload.count > 1
            ? Data(requestPayload.dropFirst())
            : Data()

        return echoReplyPacket(echoData: echoData)
    }

    // MARK: - Response Address Calculation

    /// Calculate the destination address for an echo reply
    /// - Parameters:
    ///   - datagram: The incoming datagram with the echo request
    ///   - localNode: The local node address (fallback if source node is 0)
    /// - Returns: Address to send the reply to
    public static func replyDestination(
        for datagram: AppleTalkDatagram,
        localNode: UInt8
    ) -> AppleTalkAddress {
        // If source node is 0 (broadcast origin), use localNode
        let destNode = datagram.sourceNode != 0 ? datagram.sourceNode : localNode
        return AppleTalkAddress(
            network: datagram.sourceNet,
            node: destNode,
            socket: datagram.sourceSocket
        )
    }

    // MARK: - Parsing

    /// Parse an AEP packet
    /// - Parameter payload: The AEP payload
    /// - Returns: Parsed AEP packet, or nil if invalid
    public static func parse(_ payload: Data) -> AEPPacket? {
        guard payload.count >= AEPConstants.minimumPacketSize else {
            return nil
        }

        let functionCode = payload[payload.startIndex]
        let echoData = payload.count > 1
            ? Data(payload.dropFirst())
            : Data()

        switch functionCode {
        case AEPConstants.echoRequest:
            return .request(echoData: echoData)
        case AEPConstants.echoReply:
            return .reply(echoData: echoData)
        default:
            return nil
        }
    }
}

/// Parsed AEP packet
public enum AEPPacket: Equatable, Sendable {
    /// Echo request with optional data
    case request(echoData: Data)
    /// Echo reply with echoed data
    case reply(echoData: Data)

    /// Check if this is a request
    public var isRequest: Bool {
        if case .request = self { return true }
        return false
    }

    /// Check if this is a reply
    public var isReply: Bool {
        if case .reply = self { return true }
        return false
    }

    /// The echo data in this packet
    public var echoData: Data {
        switch self {
        case .request(let data), .reply(let data):
            return data
        }
    }
}
