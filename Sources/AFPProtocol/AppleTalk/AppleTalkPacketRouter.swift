// AppleTalkPacketRouter.swift
// AfterTalk
//
// Pure functions for AppleTalk packet routing and classification
// These functions are network-independent and fully testable

public import AppleTalkCore

// MARK: - Packet Filtering

/// Tells which incoming packets belong to this client.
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

/// Makes the key under which a write waits for the server's WriteContinue.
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
