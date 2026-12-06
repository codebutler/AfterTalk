import Foundation

public enum AppleTalkAddressAcquirer {
    /// Inside AppleTalk Ch. 2: startup network range is 0xFF00...0xFFFE
    public static let startupNetworkRange: ClosedRange<UInt16> = 0xFF00...0xFFFE

    public static func acquire(
        interface: String,
        io: AppleTalkDatagramIO,
        probeCount: Int = 10,
        probeIntervalSeconds: Double = 0.2,
        maxCandidateAttempts: Int = 10,
        networkRange: ClosedRange<UInt16> = startupNetworkRange
    ) async throws -> AppleTalkAddress {
        guard let frameIO = io as? AppleTalkFrameIO else {
            return AppleTalkAddress(network: 0, node: 1, socket: 0)
        }
        let spec = AppleTalkInterfaceSpec.parse(interface)
        let sourceMac = try MacAddress(bytes: PlatformFactory.macAddress(for: spec.sendInterface))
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
        throw NSError(domain: "AppleTalkCore", code: 10, userInfo: [NSLocalizedDescriptionKey: "Unable to acquire AppleTalk node ID via AARP."])
    }

    private static func waitForAARPConflict(
        frameIO: AppleTalkFrameIO,
        localMac: MacAddress,
        protocolAddress: [UInt8],
        timeoutSeconds: Double
    ) async throws -> Bool {
        let deadline = Date().addingTimeInterval(max(0, timeoutSeconds))
        let pollIntervalNs: UInt64 = 5_000_000 // 5ms async pacing (avoids busy-spin)

        while true {
            try Task.checkCancellation()
            var receivedAny = false
            while let frame = try await frameIO.readFrame() {
                receivedAny = true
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

            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 {
                return false
            }
            if !receivedAny {
                let sleepNs = min(pollIntervalNs, UInt64(remaining * 1_000_000_000))
                if sleepNs > 0 {
                    try await Task.sleep(nanoseconds: sleepNs)
                }
            }
        }
    }

    private static func randomNodeID() -> UInt8 {
        UInt8.random(in: 1...253)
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
