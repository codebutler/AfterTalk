import Foundation
import AppleTalkCore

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
    static func listServers(
        interface: String?,
        objectName: String?,
        zone: String?,
        mode: AppleTalkMode,
        receiveInterface: String?,
        ioFactory: (@Sendable () throws -> AppleTalkDatagramIO)? = nil,
        modeLabel: String? = nil,
        waitForever: Bool = false,
        localNode: UInt8? = nil
    ) async throws -> [AppleTalkServer] {
        let interface = interface ?? NetworkInterfaces.defaultEthernetInterface()
        let label = modeLabel ?? mode.rawValue
        print("AppleTalk: mode=\(label), interface=\(interface)")
        let io: AppleTalkDatagramIO = try ioFactory?() ?? {
            switch mode {
            case .local:
                return LocalAppleTalkService()
            case .xpc:
                return try EtherTalkHelperClient()
            }
        }()
        print("AppleTalk: opening interface")
        let interfaceSpec = (ioFactory == nil && mode == .local && receiveInterface != nil)
            ? "\(interface),\(receiveInterface!)"
            : interface
        try await io.open(interface: interfaceSpec, promiscuous: true)

        defer { Task { await io.close() } }

        print("AppleTalk: acquiring node ID")
        var localAddress = try await AppleTalkAddressAcquirer.acquire(interface: interface, io: io)
        if localAddress.network == 0, io is AppleTalkUDPTunnelService {
            let node = localNode ?? 0xC8
            localAddress = AppleTalkAddress(network: 0, node: node, socket: 0)
        } else if let node = localNode, localAddress.network != 0 {
            localAddress = AppleTalkAddress(network: localAddress.network, node: node, socket: 0)
        }
        try await io.setLocalAddress(network: localAddress.network, node: localAddress.node)
        print("AppleTalk: using address \(localAddress.network).\(localAddress.node)")
        let nbpRequest = buildNBPLookup(
            objectName: objectName ?? "=",
            zone: zone ?? "*",
            address: AppleTalkAddress(network: localAddress.network, node: localAddress.node, socket: 0x20)
        )
        print("AppleTalk: sending NBP lookup")
        if waitForever {
            let tuples = try await receiveNBPReplies(
                helper: io,
                localAddress: localAddress,
                nbpRequest: nbpRequest,
                timeoutSeconds: nil
            )
            return tuples.map { tuple in
                let address = "\(tuple.network).\(tuple.node).\(tuple.socket)"
                return AppleTalkServer(object: tuple.object, type: tuple.type, zone: tuple.zone, address: address)
            }
        }

        for attempt in 1...3 {
            print("AppleTalk: sending NBP lookup attempt \(attempt)")
            try await sendNBPLookup(helper: io, localAddress: localAddress, payload: nbpRequest)
            try await Task.sleep(nanoseconds: 200_000_000)
        }

        print("AppleTalk: waiting for replies")
        let tuples = try await receiveNBPReplies(
            helper: io,
            localAddress: localAddress,
            nbpRequest: nbpRequest,
            timeoutSeconds: 3.0
        )
        return tuples.map { tuple in
            let address = "\(tuple.network).\(tuple.node).\(tuple.socket)"
            return AppleTalkServer(object: tuple.object, type: tuple.type, zone: tuple.zone, address: address)
        }
    }

    private static func buildNBPLookup(objectName: String, zone: String, address: AppleTalkAddress) -> Data {
        NBPBuilder.lookupPacket(
            object: objectName,
            type: "AFPServer",
            zone: zone,
            id: UInt8.random(in: 1...255),
            address: address
        )
    }

    private static func receiveNBPReplies(
        helper: AppleTalkDatagramIO,
        localAddress: AppleTalkAddress,
        nbpRequest: Data,
        timeoutSeconds: Double?
    ) async throws -> [NBPTuple] {
        let deadline = timeoutSeconds.map { Date().addingTimeInterval($0) }
        var tuples: [NBPTuple] = []
        var lastLookup = Date.distantPast
        while deadline.map({ Date() < $0 }) ?? true {
            if Date().timeIntervalSince(lastLookup) >= 2.0 {
                try await sendNBPLookup(helper: helper, localAddress: localAddress, payload: nbpRequest)
                lastLookup = Date()
            }
            if let datagram = try await helper.readDDP() {
                guard datagram.protocolType == DDPConstants.protocolNBP else {
                    if debugAppleTalkTraffic {
                        print("AppleTalk: ignoring DDP type \(datagram.protocolType) src=\(datagram.sourceNet).\(datagram.sourceNode):\(datagram.sourceSocket) dst=\(datagram.destinationNet).\(datagram.destinationNode):\(datagram.destinationSocket) payload=\(datagram.payload.count)b")
                    }
                    continue
                }
                if let replyTuples = optionalNBPTuples(from: datagram.payload) {
                    tuples.append(contentsOf: replyTuples)
                    if deadline == nil && !tuples.isEmpty {
                        return tuples
                    }
                } else if debugAppleTalkTraffic {
                    if let firstByte = datagram.payload.first {
                        let function = firstByte >> 4
                        let count = firstByte & 0x0F
                        let funcName: String
                        switch function {
                        case 1: funcName = "BrRq"
                        case 2: funcName = "LkUp"
                        case 3: funcName = "LkUp-Reply"
                        case 4: funcName = "FwdReq"
                        default: funcName = "Unknown(\(function))"
                        }
                        print("AppleTalk: ignoring NBP packet func=\(funcName) count=\(count) payload=\(datagram.payload.count)b")
                    } else {
                        print("AppleTalk: ignoring NBP packet (empty payload)")
                    }
                }
            } else {
                try await Task.sleep(nanoseconds: 100_000_000)
            }
        }
        return tuples
    }

    private static func sendNBPLookup(
        helper: AppleTalkDatagramIO,
        localAddress: AppleTalkAddress,
        payload: Data
    ) async throws {
        try await helper.sendDDP(
            destination: AppleTalkAddress(network: 0, node: 0xFF, socket: NBPConstants.nisSocket),
            sourceSocket: 0x20,
            protocolType: DDPConstants.protocolNBP,
            payload: payload
        )
        try await helper.sendDDP(
            destination: AppleTalkAddress(network: localAddress.network, node: 0xFF, socket: NBPConstants.nisSocket),
            sourceSocket: 0x20,
            protocolType: DDPConstants.protocolNBP,
            payload: payload
        )
    }

    private static func optionalNBPTuples(from data: Data) -> [NBPTuple]? {
        if debugAppleTalkTraffic, data.count >= 2 {
            let function = data[0] >> 4
            let count = data[0] & 0x0F
            let funcName: String
            switch function {
            case 1: funcName = "BrRq"
            case 2: funcName = "LkUp"
            case 3: funcName = "LkUp-Reply"
            default: funcName = "Unknown(\(function))"
            }
            print("        NBP: function=\(funcName) count=\(count)")
        }
        let tuples = NBPParser.parseLookupReply(data)
        return tuples.isEmpty ? nil : tuples
    }

    
}
