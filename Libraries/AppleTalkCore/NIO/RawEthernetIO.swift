import Foundation

/// Protocol for platform-specific raw Ethernet frame I/O.
/// Implementations:
/// - `BPFDevice` on macOS (Berkeley Packet Filter)
/// - `AFPacketDevice` on Linux (AF_PACKET raw sockets)
public protocol RawEthernetIO: Sendable {
    /// The underlying file descriptor for use with NIO's Selector.
    var fileDescriptor: Int32 { get }

    /// Read a single Ethernet frame (non-blocking).
    /// Returns nil if no frame is available.
    func readFrame() throws -> Data?

    /// Read all available Ethernet frames (non-blocking).
    /// Returns empty array if no frames are available.
    func readFrames() throws -> [Data]

    /// Write an Ethernet frame.
    func writeFrame(_ frame: Data) throws

    /// Close the device and release resources.
    func close()
}

/// Packet with timestamp from raw device
public struct RawPacket: Sendable {
    public let data: Data
    public let timestamp: Double

    public init(data: Data, timestamp: Double) {
        self.data = data
        self.timestamp = timestamp
    }
}
