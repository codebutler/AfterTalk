#if !os(WASI)
public import Foundation
#endif

/// Errors from AppleTalk link I/O (devices, AARP, address acquisition).
public enum AppleTalkIOError: Error, Sendable, Equatable, CustomStringConvertible {
    /// The IO has no device: `open(interface:promiscuous:)` was not called,
    /// or the IO was closed.
    case deviceNotOpen
    /// The device was closed while reading or writing.
    case deviceClosed
    /// This platform has no raw Ethernet devices; inject a `RawFrameDevice`.
    case rawDevicesUnavailable
    /// The IO cannot report its hardware address.
    case hardwareAddressUnavailable
    /// Every AARP probe for a node address met a conflict.
    case addressAcquisitionFailed
    /// Unicast AARP address resolution failed after all retries (Classic Mac OS
    /// `EtherTalk Phase 2` `atlk:10` `0x5d8..0x632` error `-95`: packet dropped rather
    /// than broadcast to `09-00-07-FF-FF-FF`).
    case addressUnresolved(AppleTalkAddress)

    public var description: String {
        switch self {
        case .deviceNotOpen: "Device not open"
        case .deviceClosed: "Device closed"
        case .rawDevicesUnavailable: "No raw Ethernet devices on this platform; inject a frame device"
        case .hardwareAddressUnavailable: "The IO has no hardware address"
        case .addressAcquisitionFailed: "Unable to acquire AppleTalk node ID via AARP"
        case .addressUnresolved(let address):
            "AARP address resolution failed for \(address.network).\(address.node) (dropped; error -95)"
        }
    }
}

#if !os(WASI)
extension AppleTalkIOError: LocalizedError {
    public var errorDescription: String? { description }
}
#endif
