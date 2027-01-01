// DSIFramer.swift
// AfterTalk
//
// DSI packet framing - accumulates incoming data and extracts complete packets
// This is a pure state machine with no network dependencies
//
// Every DSI packet starts with a 16-byte header whose bytes 8 to 11 give the length of the data that
// follows (Apple Filing Protocol Specification, *DSI Packet Format*; layout in `DSIHeader.swift`).

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
import Utilities

/// Accumulates incoming data and extracts complete DSI packets
/// This allows testing of frame parsing without network I/O
public struct DSIFramer: Sendable {
    /// Maximum allowed DSI payload size (16 MiB) to prevent memory exhaustion from hostile peers
    public static let maxPayloadSize: Int = 16 * 1024 * 1024
    /// Maximum allowed internal accumulation buffer size
    public static let maxBufferSize: Int = maxPayloadSize + DSIHeader.size

    private var buffer: Data
    private let payloadLimit: Int

    /// Represents a complete DSI packet
    public struct Packet: Sendable, Equatable {
        public let header: DSIHeader
        public let payload: Data

        public init(header: DSIHeader, payload: Data) {
            self.header = header
            self.payload = payload
        }
    }

    /// Error from framing
    public enum FramingError: Error, Sendable, Equatable {
        case invalidHeader
        case payloadTooLarge(UInt32)
    }

    /// - Parameter maxPayloadSize: Refuse packets with a larger payload.
    public init(maxPayloadSize: Int = DSIFramer.maxPayloadSize) {
        self.buffer = Data()
        self.payloadLimit = min(maxPayloadSize, Self.maxPayloadSize)
    }

    /// Feed incoming data and extract any complete packets
    /// - Parameter data: New data received from the network
    /// - Returns: Array of complete packets extracted from the buffer
    /// - Throws: If the buffer contains an invalid or oversized header that cannot be recovered
    public mutating func feed(_ data: Data) throws -> [Packet] {
        guard data.count <= Self.maxBufferSize - buffer.count else {
            buffer.removeAll()
            throw FramingError.payloadTooLarge(UInt32(clamping: buffer.count + data.count))
        }
        buffer.append(data)
        return try extractPackets()
    }

    /// Extract all complete packets from the current buffer
    private mutating func extractPackets() throws -> [Packet] {
        var packets: [Packet] = []

        // Need at least 16 bytes for header
        while buffer.count >= DSIHeader.size {
            // Try to parse header
            let header: DSIHeader
            do {
                header = try DSIHeader(data: buffer)
            } catch DSIError.unknownCommand, DSIError.invalidHeader {
                // Invalid command or flags - clear buffer and throw
                buffer.removeAll()
                throw FramingError.invalidHeader
            } catch {
                // Other parse error - likely incomplete data
                break
            }

            // Enforce payload upper bound before adding header size
            guard UInt64(header.totalLength) <= UInt64(payloadLimit) else {
                buffer.removeAll()
                throw FramingError.payloadTooLarge(header.totalLength)
            }

            let totalNeeded = DSIHeader.size + Int(header.totalLength)
            guard buffer.count >= totalNeeded else {
                // Wait for more data
                break
            }

            // Extract the complete packet using startIndex-relative indexing
            let packetStart = buffer.startIndex
            let headerEnd = buffer.index(packetStart, offsetBy: DSIHeader.size)
            let packetEnd = buffer.index(packetStart, offsetBy: totalNeeded)

            // Extract payload
            let payload = header.totalLength > 0
                ? Data(buffer[headerEnd..<packetEnd])
                : Data()

            // Remove processed data
            buffer.discardFirst(totalNeeded)

            packets.append(Packet(header: header, payload: payload))
        }

        return packets
    }

    /// Current buffer size (for diagnostics)
    public var pendingBytes: Int {
        return buffer.count
    }

    /// Clear the internal buffer
    public mutating func reset() {
        buffer.removeAll()
    }
}
