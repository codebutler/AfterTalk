import Foundation
import AppleTalkCore
import AFPProtocol
import Shared
import Logging

private let logger = Logger(label: "com.classicshare.discovery")

struct AppleTalkServer {
    let object: String
    let type: String
    let zone: String
    let address: String?
    let tcpAddresses: [String]

    init(object: String, type: String, zone: String, address: String?, tcpAddresses: [String] = []) {
        self.object = object
        self.type = type
        self.zone = zone
        self.address = address
        self.tcpAddresses = tcpAddresses
    }

    var displayName: String {
        let nbpName = [object, type, zone].joined(separator: ":")

        var result = nbpName

        // AppleTalk address (DDP)
        if let address {
            result += " \(address)"
        }

        // TCP/IP addresses
        if !tcpAddresses.isEmpty {
            result += " " + tcpAddresses.joined(separator: " ")
        }

        return result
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
        logger.debug("mode=\(label), interface=\(interface)")

        #if os(macOS)
        // Use ClassicShareHelper's high-level discovery for XPC mode
        if mode == .xpc && ioFactory == nil {
            return try await listServersViaXPC(interface: interface, timeout: waitForever ? 30.0 : 3.0)
        }
        #endif

        // Local mode or custom ioFactory: use low-level DDP discovery
        let io: AppleTalkDatagramIO = try ioFactory?() ?? LocalAppleTalkService()
        logger.debug("opening interface")
        let interfaceSpec = (ioFactory == nil && mode == .local && receiveInterface != nil)
            ? "\(interface),\(receiveInterface!)"
            : interface
        try await io.open(interface: interfaceSpec, promiscuous: true)

        defer { Task { await io.close() } }

        logger.debug("acquiring node ID")
        var localAddress = try await AppleTalkAddressAcquirer.acquire(interface: interface, io: io)
        if localAddress.network == 0, io is AppleTalkUDPTunnelService {
            let node = localNode ?? 0xC8
            localAddress = AppleTalkAddress(network: 0, node: node, socket: 0)
        } else if let node = localNode, localAddress.network != 0 {
            localAddress = AppleTalkAddress(network: localAddress.network, node: node, socket: 0)
        }
        try await io.setLocalAddress(network: localAddress.network, node: localAddress.node)
        logger.debug("using address \(localAddress.network).\(localAddress.node)")
        let nbpRequest = buildNBPLookup(
            objectName: objectName ?? "=",
            zone: zone ?? "*",
            address: AppleTalkAddress(network: localAddress.network, node: localAddress.node, socket: 0x20)
        )
        logger.debug("sending NBP lookup")
        let tuples: [NBPTuple]
        if waitForever {
            tuples = try await receiveNBPReplies(
                helper: io,
                localAddress: localAddress,
                nbpRequest: nbpRequest,
                timeoutSeconds: nil
            )
        } else {
            tuples = try await receiveNBPReplies(
                helper: io,
                localAddress: localAddress,
                nbpRequest: nbpRequest,
                timeoutSeconds: 3.0
            )
        }

        // Phase 2: Query GetStatus for each server to get TCP addresses
        var servers: [AppleTalkServer] = []
        for tuple in tuples {
            let atAddress = "\(tuple.network).\(tuple.node).\(tuple.socket)"
            var tcpAddresses: [String] = []

            let serverAddr = AppleTalkAddress(network: tuple.network, node: tuple.node, socket: tuple.socket)
            do {
                let statusData = try await fetchServerStatus(
                    io: io,
                    serverAddress: serverAddr,
                    localNode: localAddress.node,
                    sourceSocket: 0x21  // Use different socket than NBP (0x20)
                )
                let info = try AFPServerInfo(data: statusData)
                tcpAddresses = info.networkAddresses.compactMap { addr -> String? in
                    switch addr {
                    case .ip(let ip, let port):
                        if let port, port != 548 {
                            return "\(ip):\(port)"
                        }
                        return ip
                    case .dns(let name):
                        return name
                    case .ipv6, .unknown:
                        return nil
                    }
                }
            } catch {
                logger.trace("GetStatus failed for \(tuple.object): \(error)")
            }

            servers.append(AppleTalkServer(
                object: tuple.object,
                type: tuple.type,
                zone: tuple.zone,
                address: atAddress,
                tcpAddresses: tcpAddresses
            ))
        }
        return servers
    }

    private static func fetchServerStatus(
        io: AppleTalkDatagramIO,
        serverAddress: AppleTalkAddress,
        localNode: UInt8,
        sourceSocket: UInt8
    ) async throws -> Data {
        // Create temporary dispatcher for GetStatus query
        let dispatcher = AppleTalkPacketDispatcher(io: io, sourceSocket: sourceSocket)
        await dispatcher.setLocalNode(localNode)
        await dispatcher.setServerNode(serverAddress.node)
        await dispatcher.start()
        defer { Task { await dispatcher.stop() } }

        // Create ASP client and query GetStatus (no session needed)
        let aspClient = ASPClient(dispatcher: dispatcher, serverSLS: serverAddress, sourceSocket: sourceSocket)
        return try await aspClient.getStatus()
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
        var seen: Set<String> = []  // Deduplicate by "object:type:zone@net.node.socket"
        var lastLookup = Date.distantPast
        while deadline.map({ Date() < $0 }) ?? true {
            if Date().timeIntervalSince(lastLookup) >= 2.0 {
                try await sendNBPLookup(helper: helper, localAddress: localAddress, payload: nbpRequest)
                lastLookup = Date()
            }
            if let datagram = try await helper.readDDP() {
                guard datagram.protocolType == DDPConstants.protocolNBP else {
                    logger.trace("ignoring DDP type \(datagram.protocolType) src=\(datagram.sourceNet).\(datagram.sourceNode):\(datagram.sourceSocket) dst=\(datagram.destinationNet).\(datagram.destinationNode):\(datagram.destinationSocket) payload=\(datagram.payload.count)b")
                    continue
                }
                if let replyTuples = optionalNBPTuples(from: datagram.payload) {
                    for tuple in replyTuples {
                        let key = "\(tuple.object):\(tuple.type):\(tuple.zone)@\(tuple.network).\(tuple.node).\(tuple.socket)"
                        if !seen.contains(key) {
                            seen.insert(key)
                            tuples.append(tuple)
                        }
                    }
                    if deadline == nil && !tuples.isEmpty {
                        return tuples
                    }
                } else {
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
                        logger.trace("ignoring NBP packet func=\(funcName) count=\(count) payload=\(datagram.payload.count)b")
                    } else {
                        logger.trace("ignoring NBP packet (empty payload)")
                    }
                }
            }
            // No sleep needed when no packet - BPF 1ms timeout provides natural pacing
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
        if data.count >= 2 {
            let function = data[0] >> 4
            let count = data[0] & 0x0F
            let funcName: String
            switch function {
            case 1: funcName = "BrRq"
            case 2: funcName = "LkUp"
            case 3: funcName = "LkUp-Reply"
            default: funcName = "Unknown(\(function))"
            }
            logger.trace("NBP: function=\(funcName) count=\(count)")
        }
        let tuples = NBPParser.parseLookupReply(data)
        if tuples.isEmpty && data.count > 2 {
            let hex = data.map { String(format: "%02x", $0) }.joined(separator: " ")
            logger.debug("NBP parse failed, raw bytes: \(hex)")
        }
        return tuples.isEmpty ? nil : tuples
    }

    #if os(macOS)
    /// Discover servers via ClassicShareHelper's XPC interface
    private static func listServersViaXPC(interface: String, timeout: Double) async throws -> [AppleTalkServer] {
        logger.debug("Using ClassicShareHelper XPC for discovery")

        let conn = NSXPCConnection(machServiceName: ClassicShareHelperServiceName, options: .privileged)
        conn.remoteObjectInterface = NSXPCInterface(with: ClassicShareMonitorProtocol.self)

        // Register XPCServerInfo for the reply
        let monitorInterface = conn.remoteObjectInterface!
        monitorInterface.setClasses(
            NSSet(array: [NSArray.self, XPCServerInfo.self]) as! Set<AnyHashable>,
            for: #selector(ClassicShareMonitorProtocol.discoverAppleTalkServers(interface:timeout:reply:)),
            argumentIndex: 0,
            ofReply: true
        )

        conn.resume()
        defer { conn.invalidate() }

        guard let proxy = conn.remoteObjectProxy as? ClassicShareMonitorProtocol else {
            throw AppleTalkDiscoveryError.notAvailable("ClassicShareHelper XPC service unavailable")
        }

        return try await withCheckedThrowingContinuation { continuation in
            proxy.discoverAppleTalkServers(interface: interface, timeout: timeout) { servers, error in
                if let error = error {
                    continuation.resume(throwing: AppleTalkDiscoveryError.notAvailable(error))
                } else {
                    let result = servers.map { info in
                        AppleTalkServer(
                            object: info.name,
                            type: info.type,
                            zone: info.nbpZone,
                            address: info.appleTalkAddress,
                            tcpAddresses: info.tcpAddresses
                        )
                    }
                    continuation.resume(returning: result)
                }
            }
        }
    }
    #endif
}
