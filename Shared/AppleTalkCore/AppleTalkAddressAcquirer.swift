import Foundation

public enum AppleTalkAddressAcquirer {
    public static func acquire(interface: String, io: AppleTalkDatagramIO) async throws -> AppleTalkAddress {
        guard let frameIO = io as? AppleTalkFrameIO else {
            return AppleTalkAddress(network: 0, node: 1, socket: 0)
        }
        let spec = AppleTalkInterfaceSpec.parse(interface)
        let sourceMac = try MacAddress(bytes: PlatformFactory.macAddress(for: spec.sendInterface))
        let network: UInt16 = 0xFF00
        for _ in 0..<10 {
            let node = randomNodeID()
            let protocolAddress = [UInt8(0), UInt8(network >> 8), UInt8(network & 0xFF), node]
            let probe = AARPHelper.buildProbe(sourceMac: sourceMac, sourceProto: protocolAddress)
            let frame = EtherTalkFramer.buildAARPFrame(
                destination: EtherTalkConstants.broadcastMac,
                source: sourceMac,
                payload: probe
            )
            try await frameIO.sendFrame(frame)

            let conflict = try await waitForAARPConflict(
                frameIO: frameIO,
                localMac: sourceMac,
                protocolAddress: protocolAddress,
                timeoutSeconds: 0.1
            )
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
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if let frame = try await frameIO.readFrame() {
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
            // No sleep needed - BPF 1ms timeout provides natural pacing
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
