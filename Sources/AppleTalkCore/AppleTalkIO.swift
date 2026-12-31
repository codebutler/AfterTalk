#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif

/// Sends and receives DDP datagrams on one socket, whatever the link below is (*Inside AppleTalk, 2nd
/// Ed.*, Ch. 4).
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

    /// `true` when this transport represents a non-extended LocalTalk link (`LToUDP` / `TashTalk`).
    ///
    /// Per *Inside AppleTalk, 2nd Ed.*, Ch. 4 p. 4-7 & Ch. 7 p. 7-11, a non-extended LocalTalk
    /// network belongs to at most one zone (already validated by any internet router before
    /// broadcasting `NBP LkUp`), so end nodes on non-extended transports MUST ignore the zone
    /// field in incoming `NBP LkUp` packets (also required for Classic System 6 Chooser 3.6
    /// drivers such as `LaserWriter`, `ImageWriter`, and `tardis`, which transmit Chooser's
    /// `STR -4096` placeholder `"Reserved for use by the Chooser."` on unrouted LocalTalk links).
    nonisolated var isNonExtendedLocalTalk: Bool { get }
    /// `true` when this transport is bound to a single fixed DDP socket and cannot transmit
    /// from or receive on arbitrary dynamic sockets (e.g., `XPCDDPDatagramIO` over `AfterTalkHelper`).
    nonisolated var isSingleSocketBound: Bool { get }
}

extension AppleTalkDatagramIO {
    public nonisolated var isNonExtendedLocalTalk: Bool { false }
    public nonisolated var isSingleSocketBound: Bool { false }

    /// Sends one packet after the other. A transport that can do better, such as by resolving the
    /// link address once, has its own.
    public func sendDDPBatch(
        destination: AppleTalkAddress,
        sourceSocket: UInt8,
        protocolType: UInt8,
        payloads: [Data]
    ) async throws {
        for payload in payloads {
            try await sendDDP(
                destination: destination,
                sourceSocket: sourceSocket,
                protocolType: protocolType,
                payload: payload
            )
        }
    }
}

/// Datagram I/O that acquires its own AppleTalk local address during
/// `open(interface:promiscuous:)` (for example, an XPC proxy whose helper
/// daemon performs AARP binding, LToUDP LLAP ENQ/ACK acquisition, an AURP
/// exterior router peer, or `P2PAppleTalkService`).
public protocol AppleTalkSelfAddressingIO: AppleTalkDatagramIO {
    func acquiredLocalAddress() async -> AppleTalkAddress?
    /// Local AppleTalk zone name owned by this self-addressing transport, if known
    /// (for example, `P2PNodeConfig.zoneName` on standalone `P2PAppleTalkService` so
    /// hosted services such as `AFPServerCore` match named-zone NBP lookups per
    /// *Inside AppleTalk, 2nd Ed.*, Ch. 7 p. 7-10 & Ch. 8 pp. 8-18–8-20).
    func localZoneName() async -> String?
}

public extension AppleTalkSelfAddressingIO {
    func localZoneName() async -> String? { nil }
}

/// Datagram I/O that supports configuring a discovered local router (`A-ROUTER`)
/// for off-network DDP next-hop forwarding.
public protocol AppleTalkRouterConfigurable: AppleTalkDatagramIO {
    func setRouter(_ router: AppleTalkRouterInfo?) async
}

/// Sends and receives whole Ethernet frames, for code that builds its own link headers.
public protocol AppleTalkFrameIO: Sendable {
    func sendFrame(_ frame: Data) async throws
    func readFrame() async throws -> Data?
    /// Read one frame, waiting no later than `deadline` for it. Returns nil if none arrived.
    func readFrame(until deadline: ContinuousClock.Instant) async throws -> Data?
}

extension AppleTalkFrameIO {
    /// Polls `readFrame()`, for I/O that cannot park until a frame arrives.
    public func readFrame(until deadline: ContinuousClock.Instant) async throws -> Data? {
        while true {
            if let frame = try await readFrame() { return frame }
            let next = ContinuousClock.now + .milliseconds(2)
            guard next < deadline else {
                try await Task.sleep(until: deadline, clock: .continuous)
                return try await readFrame()
            }
            try await Task.sleep(until: next, clock: .continuous)
        }
    }
}
