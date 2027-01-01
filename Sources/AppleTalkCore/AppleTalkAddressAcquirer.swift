#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif

/// Acquires a unique provisional AppleTalk Phase 2 node address via AARP probing per
/// *Inside AppleTalk, Second Edition*, Chapter 2 ("Address Acquisition", pp. 2-12–2-16),
/// verified against Apple's `EtherTalk Phase 2` (`atlk:10`, `0x134`, `0x7d8..0x816`, `0x43a`,
/// `0x4b8`) and Open Transport 1.1.2 `OTLib$ddp` (`CD20:20`, `FUN_10007ce4`, `FUN_10007d44`).
public enum AppleTalkAddressAcquirer {
    /// Provisional startup network range when no router is present: `0xFF00...0xFFFE`
    /// (*Inside AppleTalk, 2nd Ed.* Ch. 2 p. 2-12; `OTLib$ddp` `CD20:20` `FUN_10007d44`).
    public static let startupNetworkRange: ClosedRange<UInt16> = 0xFF00...0xFFFE

    /// Default AARP Probe count per tentative address: `10` probes
    /// (*Inside AppleTalk, 2nd Ed.* Ch. 2 p. 2-15; `EtherTalk Phase 2` `atlk:10` `0x134`, `0x7d8..0x816`).
    public static let defaultProbeCount: Int = 10

    /// Default interval between AARP Probes: `200 ms` (`12` Mac OS ticks = `2.0 s` total for 10 probes)
    /// (*Inside AppleTalk, 2nd Ed.* Ch. 2 p. 2-15; `EtherTalk Phase 2` `atlk:10` `0x7d8..0x816`).
    public static let defaultProbeIntervalSeconds: Double = 0.2

    /// Acquire a conflict-free AppleTalk address by broadcasting `probeCount` AARP Probes
    /// spaced by `probeIntervalSeconds` across tentative addresses drawn from `networkRange`
    /// and extended node IDs `1...253` (`0x01...0xFD`).
    ///
    /// - Parameters:
    ///   - interface: Interface specification (used only if `io` does not supply its own MAC).
    ///   - io: Underlying AppleTalk I/O transport; non-frame I/O returns `(0, 1, 0)`.
    ///   - probeCount: Probes transmitted per tentative address (default: ``defaultProbeCount`` = `10`).
    ///   - probeIntervalSeconds: Wait interval after each probe in seconds (default:
    ///     ``defaultProbeIntervalSeconds`` = `0.2`, matching `EtherTalk2` `atlk:10` `12` ticks;
    ///     unit tests may pass a smaller value to stay fast).
    ///   - maxCandidateAttempts: Maximum distinct `(network, node)` candidates attempted on conflict.
    ///   - networkRange: Candidate network range (default: ``startupNetworkRange`` = `0xFF00...0xFFFE`,
    ///     matching `OTLib$ddp` `FUN_10007d44`).
    ///   - isAddressAvailable: Optional local reservation predicate returning `false` for `(network, node)`
    ///     pairs already claimed by another co-located node on the same interface (e.g., concurrent
    ///     `AfterTalkHelper` XPC bindings).
    /// - Returns: Acquired ``AppleTalkAddress`` with `socket == 0`.
    /// - Throws: ``AppleTalkIOError/addressAcquisitionFailed`` if every candidate collides.
    public static func acquire(
        interface: String,
        io: any AppleTalkDatagramIO,
        probeCount: Int = defaultProbeCount,
        probeIntervalSeconds: Double = defaultProbeIntervalSeconds,
        maxCandidateAttempts: Int = 10,
        networkRange: ClosedRange<UInt16> = startupNetworkRange,
        isAddressAvailable: (@Sendable (_ network: UInt16, _ node: UInt8) -> Bool)? = nil
    ) async throws -> AppleTalkAddress {
        guard let frameIO = io as? any AppleTalkFrameIO else {
            return AppleTalkAddress(network: 0, node: 1, socket: 0)
        }
        let sourceMac: MacAddress
        if let provider = io as? any AppleTalkHardwareAddressProviding {
            sourceMac = try MacAddress(bytes: await provider.hardwareAddress())
        } else {
            #if os(WASI)
            throw AppleTalkIOError.hardwareAddressUnavailable
            #else
            let spec = AppleTalkInterfaceSpec.parse(interface)
            sourceMac = try MacAddress(bytes: PlatformFactory.macAddress(for: spec.sendInterface))
            #endif
        }

        let probesPerCandidate = max(1, probeCount)
        let attempts = max(1, maxCandidateAttempts)

        for _ in 0..<attempts {
            try Task.checkCancellation()
            guard let (network, node) = pickCandidateAddress(
                in: networkRange,
                isAddressAvailable: isAddressAvailable
            ) else {
                throw AppleTalkIOError.addressAcquisitionFailed
            }
            let protocolAddress = [UInt8(0), UInt8(network >> 8), UInt8(network & 0xFF), node]
            let probe = AARPHelper.buildProbe(sourceMac: sourceMac, sourceProto: protocolAddress)
            let frame = EtherTalkFramer.buildAARPFrame(
                destination: EtherTalkConstants.broadcastMac,
                source: sourceMac,
                payload: probe
            )

            var conflict = false
            for _ in 0..<probesPerCandidate {
                try Task.checkCancellation()
                try await frameIO.sendFrame(frame)
                if try await waitForAARPConflict(
                    frameIO: frameIO,
                    localMac: sourceMac,
                    protocolAddress: protocolAddress,
                    timeoutSeconds: probeIntervalSeconds
                ) {
                    conflict = true
                    break
                }
            }

            if !conflict {
                return AppleTalkAddress(network: network, node: node, socket: 0)
            }
        }
        throw AppleTalkIOError.addressAcquisitionFailed
    }

    /// Selects a candidate `(network, node)` inside `networkRange` that satisfies `isAddressAvailable`.
    /// Samples randomly first, then falls back to scanning node IDs `1...253` on a chosen network so
    /// small single-network routed cables find an unreserved node deterministically.
    private static func pickCandidateAddress(
        in networkRange: ClosedRange<UInt16>,
        isAddressAvailable: (@Sendable (_ network: UInt16, _ node: UInt8) -> Bool)?
    ) -> (UInt16, UInt8)? {
        guard let isAddressAvailable else {
            return (UInt16.random(in: networkRange), randomNodeID())
        }
        for _ in 0..<64 {
            let network = UInt16.random(in: networkRange)
            let node = randomNodeID()
            if isAddressAvailable(network, node) {
                return (network, node)
            }
        }
        let network = UInt16.random(in: networkRange)
        let startNode = Int(randomNodeID())
        for offset in 0..<253 {
            let candidate = UInt8(((startNode - 1 + offset) % 253) + 1)
            if isAddressAvailable(network, candidate) {
                return (network, candidate)
            }
        }
        return nil
    }

    private static func waitForAARPConflict(
        frameIO: any AppleTalkFrameIO,
        localMac: MacAddress,
        protocolAddress: [UInt8],
        timeoutSeconds: Double
    ) async throws -> Bool {
        let clampedMs = max(0, Int((timeoutSeconds * 1000.0).rounded()))
        let deadline = ContinuousClock.now + .milliseconds(clampedMs)
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            if let frame = try await frameIO.readFrame(until: deadline) {
                if let parsed = EtherTalkFramer.parse(frame), !parsed.isAppleTalk,
                   let message = AARPHelper.parse(parsed.payload) {
                    // Our own probe, sent back to us. Answers and requests with this hardware address
                    // come from another program on this computer, which has the address already.
                    if message.sourceMac == localMac, message.function == 3 {
                        continue
                    }
                    if message.targetProto == protocolAddress || message.sourceProto == protocolAddress {
                        return true
                    }
                }
            }
            // No sleep: `readFrame(until:)` waits for a frame or the deadline.
        }
        return false
    }

    private static func randomNodeID() -> UInt8 {
        var node = UInt8.random(in: 1...253)
        if node == 0xFE || node == 0xFF {
            node = 1
        }
        return node
    }
}

/// Interface setting that may name one interface for sending and another for receiving, as
/// `send,receive`.
struct AppleTalkInterfaceSpec {
    let sendInterface: String
    let receiveInterface: String?

    static func parse(_ value: String) -> AppleTalkInterfaceSpec {
        let parts = value.split(separator: ",", maxSplits: 1).map(String.init)
        if parts.count == 2 {
            return AppleTalkInterfaceSpec(sendInterface: parts[0], receiveInterface: parts[1])
        }
        return AppleTalkInterfaceSpec(sendInterface: value, receiveInterface: nil)
    }
}
