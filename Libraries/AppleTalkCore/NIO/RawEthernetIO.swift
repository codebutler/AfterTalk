#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif

/// Protocol for platform-specific raw Ethernet frame I/O.
/// Implementations:
/// - `BPFDevice` on macOS (Berkeley Packet Filter)
/// - `AFPacketDevice` on Linux (AF_PACKET raw sockets)
public protocol RawEthernetIO: RawFrameDevice {
    /// The underlying file descriptor for use with NIO's Selector.
    var fileDescriptor: Int32 { get }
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
