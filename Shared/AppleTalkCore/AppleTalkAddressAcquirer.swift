import Foundation

public enum AppleTalkAddressAcquirer {
    public static func acquire(interface: String, io: AppleTalkDatagramIO) async throws -> AppleTalkAddress {
        guard let frameIO = io as? AppleTalkFrameIO else {
            return AppleTalkAddress(network: 0, node: 1, socket: 0)
        }
        let spec = AppleTalkInterfaceSpec.parse(interface)
        let sourceMac = try AppleTalkNetworkInterfaces.macAddress(for: spec.sendInterface)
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
            let receive = normalizeReceiveInterface(parts[1])
            return AppleTalkInterfaceSpec(sendInterface: parts[0], receiveInterface: receive)
        }
        return AppleTalkInterfaceSpec(sendInterface: value, receiveInterface: nil)
    }

    private static func normalizeReceiveInterface(_ value: String) -> String {
        if value == "pktap" {
            return "pktap,all"
        }
        return value
    }
}

enum AppleTalkNetworkInterfaces {
    static func macAddress(for interface: String) throws -> MacAddress {
        var ifaddrsPointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrsPointer) == 0, let first = ifaddrsPointer else {
            throw NSError(domain: "AppleTalkCore", code: 3, userInfo: [NSLocalizedDescriptionKey: "Unable to query interfaces"])
        }
        defer { freeifaddrs(ifaddrsPointer) }

        var current = first
        while true {
            let name = String(cString: current.pointee.ifa_name)
            if name == interface,
               let addr = current.pointee.ifa_addr,
               addr.pointee.sa_family == UInt8(AF_LINK) {
                let sdl = addr.withMemoryRebound(to: sockaddr_dl.self, capacity: 1) { $0.pointee }
                let length = Int(sdl.sdl_alen)
                guard length == 6 else {
                    throw NSError(domain: "AppleTalkCore", code: 4, userInfo: [NSLocalizedDescriptionKey: "Invalid MAC length"])
                }
                let addressStart = Int(sdl.sdl_nlen)
                let bytes = withUnsafePointer(to: sdl.sdl_data) { dataPtr -> [UInt8] in
                    let base = UnsafeRawPointer(dataPtr).assumingMemoryBound(to: UInt8.self)
                    return (0..<length).map { index in
                        base[addressStart + index]
                    }
                }
                return MacAddress(bytes: bytes)
            }
            guard let next = current.pointee.ifa_next else { break }
            current = next
        }
        throw NSError(domain: "AppleTalkCore", code: 5, userInfo: [NSLocalizedDescriptionKey: "Interface not found"])
    }
}
