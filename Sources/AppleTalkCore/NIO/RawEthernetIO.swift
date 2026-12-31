/// Protocol for platform-specific raw Ethernet frame I/O.
/// Implementations:
/// - `BPFDevice` on macOS (Berkeley Packet Filter)
/// - `AFPacketDevice` on Linux (AF_PACKET raw sockets)
public protocol RawEthernetIO: RawFrameDevice {
    /// The underlying file descriptor for use with NIO's Selector.
    var fileDescriptor: Int32 { get }
}
