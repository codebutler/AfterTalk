#if os(WASI)
import FoundationEssentials
#else
import Foundation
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
/// daemon performs AARP or UDP node binding on the host side).
public protocol AppleTalkSelfAddressingIO: AppleTalkDatagramIO {
    func acquiredLocalAddress() async -> AppleTalkAddress?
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
