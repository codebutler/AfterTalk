import Foundation

struct AppleTalkServer {
    let object: String
    let type: String
    let zone: String
    let address: String?

    var displayName: String {
        let components = [object, type, zone]
        let name = components.joined(separator: ":")
        if let address {
            return "\(name) (\(address))"
        }
        return name
    }
}

enum AppleTalkDiscoveryError: LocalizedError {
    case notAvailable(String)

    var errorDescription: String? {
        switch self {
        case .notAvailable(let message):
            return message
        }
    }
}

enum AppleTalkDiscovery {
    static func listServers(interface: String?, objectName: String?, zone: String?) async throws -> [AppleTalkServer] {
        let interface = interface ?? NetworkInterfaces.defaultEthernetInterface()
        let helper = try EtherTalkHelperClient()
        try await helper.open(interface: interface, promiscuous: true)

        defer { Task { await helper.close() } }

        let nodeID = try await acquireNodeID(helper: helper, interface: interface)
        try await helper.setLocalAddress(network: 0, node: nodeID)
        let nbpRequest = buildNBPLookup(objectName: objectName ?? "=", zone: zone ?? "*")
        try await helper.sendDDP(
            destinationNet: 0,
            destinationNode: 0xFF,
            destinationSocket: NBPConstants.nisSocket,
            sourceSocket: 0x20,
            protocolType: DDPConstants.protocolNBP,
            payload: nbpRequest
        )

        let tuples = try await receiveNBPReplies(helper: helper, timeoutSeconds: 2.0)
        return tuples.map { tuple in
            let address = "\(tuple.network).\(tuple.node).\(tuple.socket)"
            return AppleTalkServer(object: tuple.object, type: tuple.type, zone: tuple.zone, address: address)
        }
    }

    private static func buildNBPLookup(objectName: String, zone: String) -> Data {
        NBPBuilder.lookupPacket(object: objectName, type: "AFPServer", zone: zone, id: UInt8.random(in: 1...255))
    }

    private static func receiveNBPReplies(helper: EtherTalkHelperClient, timeoutSeconds: Double) async throws -> [NBPTuple] {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        var tuples: [NBPTuple] = []
        while Date() < deadline {
            if let datagram = try await helper.readDDP() {
                guard datagram.protocolType == DDPConstants.protocolNBP else {
                    continue
                }
                if let replyTuples = optionalNBPTuples(from: datagram.payload) {
                    tuples.append(contentsOf: replyTuples)
                }
            } else {
                try await Task.sleep(nanoseconds: 100_000_000)
            }
        }
        return tuples
    }

    private static func optionalNBPTuples(from data: Data) -> [NBPTuple]? {
        let tuples = NBPParser.parseLookupReply(data)
        return tuples.isEmpty ? nil : tuples
    }

    private static func acquireNodeID(helper: EtherTalkHelperClient, interface: String) async throws -> UInt8 {
        guard let macBytes = NetworkInterfaces.macAddress(for: interface) else {
            return 1
        }
        let sourceMac = MacAddress(macBytes)
        let candidates = Array(1...253).shuffled()
        for node in candidates.prefix(10) {
            if node == 0xFE || node == 0xFF {
                continue
            }
            let address: [UInt8] = [0, 0, 0, UInt8(node)]
            let probe = AARPBuilder.probe(sourceMac: sourceMac, protocolAddress: address)
            let frame = EtherTalkFraming.buildAARPFrame(
                destination: EtherTalkConstants.broadcastMac,
                source: sourceMac,
                payload: probe
            )
            try await helper.send(frame: frame)

            let conflict = try await waitForAARPConflict(helper: helper, protocolAddress: address, timeoutSeconds: 0.2)
            if !conflict {
                return UInt8(node)
            }
        }
        throw AppleTalkDiscoveryError.notAvailable("Unable to acquire AppleTalk node ID via AARP.")
    }

    private static func waitForAARPConflict(
        helper: EtherTalkHelperClient,
        protocolAddress: [UInt8],
        timeoutSeconds: Double
    ) async throws -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if let frame = try await helper.readOnce() {
                if let parsed = EtherTalkFraming.parseEtherTalkPayload(frame), !parsed.isAppleTalk,
                   let message = AARPParser.parse(parsed.payload) {
                    if message.targetProto == protocolAddress || message.sourceProto == protocolAddress {
                        return true
                    }
                }
            } else {
                try await Task.sleep(nanoseconds: 50_000_000)
            }
        }
        return false
    }
}
