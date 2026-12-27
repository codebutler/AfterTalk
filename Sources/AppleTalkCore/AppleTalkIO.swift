#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif

public protocol AppleTalkDatagramIO: Sendable {
    func open(interface: String, promiscuous: Bool) async throws
    func close() async
    func setLocalAddress(network: UInt16, node: UInt8) async throws
    func sendDDP(
        destination: AppleTalkAddress,
        sourceSocket: UInt8,
        protocolType: UInt8,
        payload: Data
    ) async throws
    func sendDDPBatch(
        destination: AppleTalkAddress,
        sourceSocket: UInt8,
        protocolType: UInt8,
        payloads: [Data]
    ) async throws
    func readDDP() async throws -> AppleTalkDatagram?
}

/// Datagram I/O that acquires its own AppleTalk local address during
/// `open(interface:promiscuous:)` (for example, an XPC proxy whose helper
/// daemon performs AARP binding, LToUDP LLAP ENQ/ACK acquisition, or an AURP
/// exterior router peer).
public protocol AppleTalkSelfAddressingIO: AppleTalkDatagramIO {
    func acquiredLocalAddress() async -> AppleTalkAddress?
}

/// Datagram I/O that supports configuring a discovered local router (`A-ROUTER`)
/// for off-network DDP next-hop forwarding.
public protocol AppleTalkRouterConfigurable: AppleTalkDatagramIO {
    func setRouter(_ router: AppleTalkRouterInfo?) async
}

public protocol AppleTalkFrameIO: Sendable {
    func sendFrame(_ frame: Data) async throws
    func readFrame() async throws -> Data?
    /// Read one frame, waiting no later than `deadline` for it on devices
    /// that park instead of blocking. Returns nil if none arrived.
    func readFrame(until deadline: ContinuousClock.Instant) async throws -> Data?
}

extension AppleTalkFrameIO {
    public func readFrame(until deadline: ContinuousClock.Instant) async throws -> Data? {
        try await readFrame()
    }
}
