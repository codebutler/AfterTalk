#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif

/// An Ethernet port that EtherTalk frames are read from and written to.
///
/// `RawEthernetIO` (BPF on macOS, AF_PACKET on Linux) refines this with the
/// file descriptor NIO's selector needs. A device with no descriptor, such as
/// a port on a host's virtual LAN (`QueuedFrameDevice`), implements only this.
public protocol RawFrameDevice: Sendable {
    /// Read every frame available now. Returns an empty array if none.
    ///
    /// BPF and AF_PACKET devices block here for their short read timeout,
    /// which is what paces the read loops above them.
    func readFrames() throws -> [Data]

    /// Write one Ethernet frame.
    func writeFrame(_ frame: Data) throws

    /// Close the device and release its resources.
    func close()

    /// Wait for frames after `readFrames()` returned none.
    ///
    /// A device whose reads block for a timeout has already waited, and
    /// returns `false` at once: the caller treats the read as "nothing yet",
    /// exactly as before this method existed. A device with no blocking read
    /// suspends until a frame arrives, `deadline` passes (`nil`: no
    /// deadline) or the task is cancelled, and returns `true`: the caller
    /// should read again.
    func waitForFrames(until deadline: ContinuousClock.Instant?) async throws -> Bool

    /// Optional device-owned 6-byte Ethernet MAC address.
    ///
    /// Virtual Ethernet transports such as ``UDPEthernetDevice`` supply their own
    /// unique locally administered hardware address per open socket so multiple
    /// instances or processes can coexist without querying host interface tables.
    /// Physical devices (`BPFDevice`, `AFPacketDevice`) return `nil`.
    var hardwareAddressBytes: [UInt8]? { get }
}

extension RawFrameDevice {
    public func waitForFrames(until deadline: ContinuousClock.Instant?) async throws -> Bool {
        false
    }

    public var hardwareAddressBytes: [UInt8]? {
        nil
    }
}

/// An IO that knows its own hardware address, so address acquisition does not
/// have to look the interface up on the host.
public protocol AppleTalkHardwareAddressProviding: Sendable {
    func hardwareAddress() async throws -> [UInt8]
}
