// AppleTalkPacketRouter.swift
// AfterTalk
//
// Pure functions for AppleTalk packet routing and classification
// These functions are network-independent and fully testable

import Foundation
import AppleTalkCore

// MARK: - Packet Filtering

/// Pure functions for filtering AppleTalk packets
public enum AppleTalkPacketFilter {

    /// Check if a packet is a self-echo (should be filtered out)
    /// Self-echoed packets are common in broadcast UDP tunnel mode
    /// - Parameters:
    ///   - localNode: Our local node address (0 if not yet assigned)
    ///   - sourceNode: The source node of the incoming packet
    /// - Returns: true if this packet is a self-echo and should be filtered out
    public static func isSelfEcho(localNode: UInt8, sourceNode: UInt8) -> Bool {
        // Only filter if we have a local node assigned and it matches
        return localNode != 0 && sourceNode == localNode
    }

    /// Check if a datagram is a self-echo
    /// - Parameters:
    ///   - datagram: The incoming datagram
    ///   - localNode: Our local node address
    /// - Returns: true if this datagram should be filtered out
    public static func isSelfEcho(datagram: AppleTalkDatagram, localNode: UInt8) -> Bool {
        return isSelfEcho(localNode: localNode, sourceNode: datagram.sourceNode)
    }
}

// MARK: - Write Key Generation

/// Pure functions for generating write continuation keys
public enum WriteKeyGenerator {

    /// Generate a unique key for a write continuation stream
    /// Combines session ID and sequence number into a single UInt32 key
    /// - Parameters:
    ///   - sessionID: ASP session identifier (8 bits)
    ///   - sequence: ASP sequence number (16 bits)
    /// - Returns: Combined key suitable for dictionary lookup
    public static func makeKey(sessionID: UInt8, sequence: UInt16) -> UInt32 {
        return UInt32(sessionID) << 16 | UInt32(sequence)
    }

    /// Extract session ID from a write key
    /// - Parameter key: Combined write key
    /// - Returns: Session ID component
    public static func sessionID(from key: UInt32) -> UInt8 {
        return UInt8((key >> 16) & 0xFF)
    }

    /// Extract sequence number from a write key
    /// - Parameter key: Combined write key
    /// - Returns: Sequence number component
    public static func sequence(from key: UInt32) -> UInt16 {
        return UInt16(key & 0xFFFF)
    }
}

// MARK: - ATP Response Routing

/// Pure functions for ATP response routing decisions
public enum ATPResponseRouter {

    /// Classification result for an ATP response
    public enum ResponseType: Equatable, Sendable {
        /// Single-packet response that can be delivered immediately
        case singlePacket
        /// Multi-packet response that requires assembly
        case multiPacket
        /// Not an ATP response (request, release, or other)
        case notResponse
    }

    /// Classify an ATP response based on its characteristics
    /// - Parameters:
    ///   - control: ATP control byte
    ///   - sequenceNumber: Packet sequence number (0 for first packet)
    ///   - payloadSize: Size of the payload
    ///   - hasAssemblerInProgress: Whether there's already an assembler for this transaction
    /// - Returns: Classification of the response type
    public static func classifyResponse(
        control: UInt8,
        sequenceNumber: UInt8,
        payloadSize: Int,
        hasAssemblerInProgress: Bool
    ) -> ResponseType {
        // Not a response at all
        guard ATPPacketBuilder.functionType(from: control) == .response else {
            return .notResponse
        }

        let hasEOM = ATPPacketBuilder.isEndOfMessage(control)
        let isSinglePacket = ATPResponseAssembler.isSinglePacketResponse(isEOM: hasEOM, payloadSize: payloadSize)

        // Single packet response: sequence 0, meets single-packet criteria, no assembler yet
        if isSinglePacket && sequenceNumber == 0 && !hasAssemblerInProgress {
            return .singlePacket
        }

        // Classic Mac OS may omit EOM on responses with no payload (e.g. ASP OpenSession).
        // A seq=0, empty-payload response with no assembler in progress is always complete.
        if sequenceNumber == 0 && payloadSize == 0 && !hasAssemblerInProgress {
            return .singlePacket
        }

        // Otherwise it's a multi-packet response
        return .multiPacket
    }

    /// Check if a datagram contains an ATP response packet
    /// - Parameter datagram: The datagram to check
    /// - Returns: true if this is an ATP response
    public static func isATPResponse(datagram: AppleTalkDatagram) -> Bool {
        guard datagram.protocolType == ATPConstants.protocolType,
              datagram.payload.count >= ATPPacketBuilder.headerSize else {
            return false
        }

        let control = datagram.payload[datagram.payload.startIndex]
        return ATPPacketBuilder.functionType(from: control) == .response
    }

    /// Check if a datagram contains an ATP request packet
    /// - Parameter datagram: The datagram to check
    /// - Returns: true if this is an ATP request
    public static func isATPRequest(datagram: AppleTalkDatagram) -> Bool {
        guard datagram.protocolType == ATPConstants.protocolType,
              datagram.payload.count >= ATPPacketBuilder.headerSize else {
            return false
        }

        let control = datagram.payload[datagram.payload.startIndex]
        return ATPPacketBuilder.functionType(from: control) == .request
    }
}

// MARK: - ATP Header Extraction

/// Pure functions for extracting ATP header data from datagrams
public enum ATPHeaderExtractor {

    /// Extract the ATP control byte from a datagram
    /// - Parameter datagram: DDP datagram containing ATP payload
    /// - Returns: Control byte, or nil if not ATP or too short
    public static func controlByte(from datagram: AppleTalkDatagram) -> UInt8? {
        guard datagram.protocolType == ATPConstants.protocolType,
              datagram.payload.count >= 1 else {
            return nil
        }
        return datagram.payload[datagram.payload.startIndex]
    }

    /// Extract the transaction ID from a datagram
    /// - Parameter datagram: DDP datagram containing ATP payload
    /// - Returns: Transaction ID, or nil if not ATP or too short
    public static func transactionID(from datagram: AppleTalkDatagram) -> UInt16? {
        guard datagram.protocolType == ATPConstants.protocolType,
              datagram.payload.count >= 4 else {
            return nil
        }
        let base = datagram.payload.startIndex
        return UInt16(datagram.payload[base + 2]) << 8 | UInt16(datagram.payload[base + 3])
    }

    /// Extract the bitmap/sequence field from a datagram
    /// - Parameter datagram: DDP datagram containing ATP payload
    /// - Returns: Bitmap (for requests) or sequence number (for responses), or nil if not ATP
    public static func bitmapOrSequence(from datagram: AppleTalkDatagram) -> UInt8? {
        guard datagram.protocolType == ATPConstants.protocolType,
              datagram.payload.count >= 2 else {
            return nil
        }
        return datagram.payload[datagram.payload.startIndex + 1]
    }

    /// Extract the user bytes from a datagram
    /// - Parameter datagram: DDP datagram containing ATP payload
    /// - Returns: 4-byte user bytes value, or nil if not ATP or too short
    public static func userBytes(from datagram: AppleTalkDatagram) -> UInt32? {
        guard datagram.protocolType == ATPConstants.protocolType,
              datagram.payload.count >= ATPPacketBuilder.headerSize else {
            return nil
        }
        let base = datagram.payload.startIndex
        return UInt32(datagram.payload[base + 4]) << 24 |
               UInt32(datagram.payload[base + 5]) << 16 |
               UInt32(datagram.payload[base + 6]) << 8 |
               UInt32(datagram.payload[base + 7])
    }

    /// Extract the ATP payload (after header) from a datagram
    /// - Parameter datagram: DDP datagram containing ATP payload
    /// - Returns: Payload data after ATP header, or nil if not ATP
    public static func payload(from datagram: AppleTalkDatagram) -> Data? {
        guard datagram.protocolType == ATPConstants.protocolType,
              datagram.payload.count >= ATPPacketBuilder.headerSize else {
            return nil
        }
        return datagram.payload.dropFirst(ATPPacketBuilder.headerSize)
    }

    /// Check if a datagram is an ATP packet
    /// - Parameter datagram: The datagram to check
    /// - Returns: true if this is an ATP packet
    public static func isATP(_ datagram: AppleTalkDatagram) -> Bool {
        return datagram.protocolType == ATPConstants.protocolType
    }
}

// MARK: - Early Response Cache

/// Pure logic for managing the early response cache
/// Early responses arrive before the waiter is registered
public enum EarlyResponseCache {

    /// Default maximum cache size
    public static let defaultMaxSize = 64

    /// Determine if a cache needs cleanup
    /// - Parameters:
    ///   - currentSize: Current number of entries
    ///   - maxSize: Maximum allowed entries
    /// - Returns: true if the cache should be cleared
    public static func needsCleanup(currentSize: Int, maxSize: Int = defaultMaxSize) -> Bool {
        return currentSize > maxSize
    }
}
