#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif

public enum AppleTalkAddressAcquirer {
    /// Inside AppleTalk Ch. 2: startup network range is 0xFF00...0xFFFE
    public static let startupNetworkRange: ClosedRange<UInt16> = 0xFF00...0xFFFE

    public static func acquire(
        interface: String,
        io: AppleTalkDatagramIO,
        probeCount: Int = 10,
        probeIntervalSeconds: Double = 0.01,
        maxCandidateAttempts: Int = 10,
        networkRange: ClosedRange<UInt16> = startupNetworkRange
    ) async throws -> AppleTalkAddress {
        guard let frameIO = io as? AppleTalkFrameIO else {
            return AppleTalkAddress(network: 0, node: 1, socket: 0)
        }
        let sourceMac: MacAddress
        if let provider = io as? AppleTalkHardwareAddressProviding {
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
            let network = UInt16.random(in: networkRange)
            let node = randomNodeID()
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

    private static func waitForAARPConflict(
        frameIO: AppleTalkFrameIO,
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
                    if message.sourceMac == localMac {
                        continue
                    }
                    if message.targetProto == protocolAddress || message.sourceProto == protocolAddress {
                        return true
                    }
                }
            }
            // No sleep: a BPF read times out after 1 ms, and a queued
            // device parks until a frame or the deadline.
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
