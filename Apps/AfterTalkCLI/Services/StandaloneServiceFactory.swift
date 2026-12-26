// StandaloneServiceFactory.swift
// AfterTalkCLI
//
// ServiceFactory implementation for standalone mode (direct BPF/raw socket access)

import Foundation
import AppleTalkCore
import AFPProtocol
import AFPSession
import Shared

/// ServiceFactory implementation for standalone (direct network) mode
struct StandaloneServiceFactory: ServiceFactory, Sendable {
    /// Optional separate interface for receive path (e.g., pktap)
    private let receiveInterface: String?

    init(receiveInterface: String? = nil) {
        self.receiveInterface = receiveInterface
    }

    func discoverServers(
        transport: NetworkTransport,
        objectName: String?,
        zone: String?,
        timeout: Double
    ) async throws -> [AppleTalkServer] {
        // Validate transport supports discovery
        guard transport.supportsDiscovery else {
            throw ServiceFactoryError.discoveryNotSupported
        }

        let interface: String
        let io: AppleTalkDatagramIO

        switch transport {
        case .tcp:
            throw ServiceFactoryError.discoveryNotSupported
        case .etherTalk(let iface):
            interface = iface
            io = LocalAppleTalkService()
        case .ltoUDP(let group, let port):
            interface = LToUDPConstants.interfaceString(group: group, port: port)
            io = LToUDPService(group: group, port: port)
        case .aurp(let peerHost, let peerPort, let localPort):
            interface = AURPConstants.interfaceString(peerHost: peerHost, peerPort: peerPort, localPort: localPort)
            io = AURPTunnelService(peerHost: peerHost, peerPort: peerPort, localPort: localPort)
        case .tashTalk(let device):
            interface = TashTalkConstants.interfaceString(device: device)
            io = TashTalkService(devicePath: device)
        }

        // Build interface spec with optional receive interface (EtherTalk only)
        let interfaceSpec: String
        if case .etherTalk = transport, let rx = receiveInterface {
            interfaceSpec = "\(interface),\(rx)"
        } else {
            interfaceSpec = interface
        }

        try await io.open(interface: interfaceSpec, promiscuous: true)

        do {
            // Phase 2 startup: acquire provisional address, probe for A-ROUTER, and re-acquire in THIS-NET-RANGE.
            let (localAddress, discovery) = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
                interface: interface,
                io: io,
                replySocket: 0x20,
                fetchZoneList: false,
                probeTimeout: .milliseconds(350)
            )

            let tuples = try await AppleTalkZoneDiscovery.nbpLookup(
                io: io,
                localAddress: localAddress,
                replySocket: 0x20,
                router: discovery.router,
                object: objectName ?? "=",
                type: "AFPServer",
                zone: zone ?? "*",
                timeout: .milliseconds(max(200, Int((timeout * 1000.0).rounded()))),
                retryInterval: .seconds(1)
            )

            await io.close()

            // Convert to AppleTalkServer
            return tuples.map { tuple in
                AppleTalkServer(
                    object: tuple.object,
                    type: tuple.type,
                    zone: tuple.zone,
                    address: "\(tuple.network).\(tuple.node).\(tuple.socket)",
                    tcpAddresses: [],
                    interface: interface
                )
            }
        } catch {
            await io.close()
            throw error
        }
    }

    func watchServers(transport: NetworkTransport) -> AsyncThrowingStream<[AppleTalkServer], Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    // Validate transport supports discovery
                    guard transport.supportsDiscovery else {
                        continuation.finish(throwing: ServiceFactoryError.discoveryNotSupported)
                        return
                    }

                    let interface: String
                    let io: AppleTalkDatagramIO

                    switch transport {
                    case .tcp:
                        continuation.finish(throwing: ServiceFactoryError.discoveryNotSupported)
                        return
                    case .etherTalk(let iface):
                        interface = iface
                        io = LocalAppleTalkService()
                    case .ltoUDP(let group, let port):
                        interface = LToUDPConstants.interfaceString(group: group, port: port)
                        io = LToUDPService(group: group, port: port)
                    case .aurp(let peerHost, let peerPort, let localPort):
                        interface = AURPConstants.interfaceString(peerHost: peerHost, peerPort: peerPort, localPort: localPort)
                        io = AURPTunnelService(peerHost: peerHost, peerPort: peerPort, localPort: localPort)
                    case .tashTalk(let device):
                        interface = TashTalkConstants.interfaceString(device: device)
                        io = TashTalkService(devicePath: device)
                    }

                    // Build interface spec with optional receive interface (EtherTalk only)
                    let interfaceSpec: String
                    if case .etherTalk = transport, let rx = receiveInterface {
                        interfaceSpec = "\(interface),\(rx)"
                    } else {
                        interfaceSpec = interface
                    }

                    try await io.open(interface: interfaceSpec, promiscuous: true)
                    do {
                        // Phase 2 startup: acquire address & probe for A-ROUTER
                        let (localAddress, discovery) = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
                            interface: interface,
                            io: io,
                            replySocket: 0x20,
                            fetchZoneList: false,
                            probeTimeout: .milliseconds(350)
                        )
                        var activeRouter = discovery.router
                        let replyAddr = AppleTalkAddress(network: localAddress.network, node: localAddress.node, socket: 0x20)

                        var servers: [String: (tuple: NBPTuple, lastSeen: Date)] = [:]
                        var lastLookup = Date.distantPast

                        // Continuous watch loop
                        while !Task.isCancelled {
                            // Send NBP lookup every 2 seconds (BrRq if routed, LkUp if zoneless)
                            if Date().timeIntervalSince(lastLookup) >= 2.0 {
                                if let router = activeRouter {
                                    let effectiveZone = router.effectiveNBPZone(for: "*")
                                    let brRq = NBPBuilder.broadcastRequestPacket(
                                        object: "=",
                                        type: "AFPServer",
                                        zone: effectiveZone,
                                        id: UInt8.random(in: 1...255),
                                        address: replyAddr
                                    )
                                    let routerNIS = AppleTalkAddress(
                                        network: router.address.network,
                                        node: router.address.node,
                                        socket: NBPConstants.nisSocket
                                    )
                                    try await io.sendDDP(
                                        destination: routerNIS,
                                        sourceSocket: 0x20,
                                        protocolType: DDPConstants.protocolNBP,
                                        payload: brRq
                                    )
                                } else {
                                    let nbpRequest = NBPBuilder.lookupPacket(
                                        object: "=",
                                        type: "AFPServer",
                                        zone: "*",
                                        id: UInt8.random(in: 1...255),
                                        address: replyAddr
                                    )
                                    try await io.sendDDP(
                                        destination: AppleTalkAddress(network: 0, node: 0xFF, socket: NBPConstants.nisSocket),
                                        sourceSocket: 0x20,
                                        protocolType: DDPConstants.protocolNBP,
                                        payload: nbpRequest
                                    )
                                    try await io.sendDDP(
                                        destination: AppleTalkAddress(network: localAddress.network, node: 0xFF, socket: NBPConstants.nisSocket),
                                        sourceSocket: 0x20,
                                        protocolType: DDPConstants.protocolNBP,
                                        payload: nbpRequest
                                    )
                                }
                                lastLookup = Date()
                            }

                            // Read incoming packets
                            if let datagram = try await io.readDDP() {
                                if datagram.protocolType == DDPConstants.protocolNBP {
                                    let tuples = NBPParser.parseLookupReply(datagram.payload)
                                    var changed = false
                                    for tuple in tuples {
                                        let key = "\(tuple.object):\(tuple.type):\(tuple.zone)@\(tuple.network).\(tuple.node).\(tuple.socket)"
                                        if servers[key] == nil {
                                            changed = true
                                        }
                                        servers[key] = (tuple: tuple, lastSeen: Date())
                                    }

                                    // Expire old servers (not seen in 10 seconds)
                                    let now = Date()
                                    let expiredKeys = servers.filter { now.timeIntervalSince($0.value.lastSeen) > 10.0 }.keys
                                    for key in expiredKeys {
                                        servers.removeValue(forKey: key)
                                        changed = true
                                    }

                                    // Yield updated list if changed
                                    if changed {
                                        let serverList = servers.values.map { info in
                                            AppleTalkServer(
                                                object: info.tuple.object,
                                                type: info.tuple.type,
                                                zone: info.tuple.zone,
                                                address: "\(info.tuple.network).\(info.tuple.node).\(info.tuple.socket)",
                                                tcpAddresses: [],
                                                interface: interface
                                            )
                                        }
                                        continuation.yield(serverList)
                                    }
                                } else if datagram.protocolType == RTMPConstants.dataProtocolType,
                                          activeRouter == nil,
                                          let rtmp = RTMPParser.parseData(datagram.payload) {
                                    let detected = AppleTalkRouterInfo(
                                        address: rtmp.routerAddress,
                                        networkRange: rtmp.networkRange,
                                        isExtended: rtmp.isExtended
                                    )
                                    if let routerConfigurable = io as? any AppleTalkRouterConfigurable {
                                        await routerConfigurable.setRouter(detected)
                                    }
                                    let fetched = await AppleTalkZoneDiscovery.fetchZones(
                                        from: detected,
                                        io: io,
                                        replySocket: 0x20,
                                        timeout: .milliseconds(800)
                                    )
                                    activeRouter = fetched.router ?? detected
                                    if let activeRouter, let routerConfigurable = io as? any AppleTalkRouterConfigurable {
                                        await routerConfigurable.setRouter(activeRouter)
                                    }
                                    lastLookup = Date.distantPast
                                }
                            }
                        }

                        await io.close()
                        continuation.finish()
                    } catch {
                        await io.close()
                        continuation.finish(throwing: error)
                    }
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    func createTransport(
        transport: NetworkTransport,
        serverAddress: AppleTalkAddress?,
        localNode: UInt8?
    ) -> AFPTransport {
        switch transport {
        case .tcp(let host, let port):
            // TCP uses DSITransport directly
            return DSITransport(host: host, port: port)

        case .etherTalk(let interface):
            guard let serverAddress = serverAddress, let localNode = localNode else {
                fatalError("EtherTalk transport requires serverAddress and localNode")
            }
            // Build interface spec with optional receive interface
            let interfaceSpec = receiveInterface != nil
                ? "\(interface),\(receiveInterface!)"
                : interface

            return AppleTalkTransport(
                interface: interfaceSpec,
                serverSLS: serverAddress,
                localNode: localNode,
                ioFactory: { LocalAppleTalkService() }
            )

        case .ltoUDP(let group, let port):
            guard let serverAddress = serverAddress else {
                fatalError("LToUDP transport requires serverAddress")
            }
            let spec = LToUDPConstants.interfaceString(group: group, port: port)
            let preferred = localNode
            return AppleTalkTransport(
                interface: spec,
                serverSLS: serverAddress,
                localNode: localNode ?? 1,
                ioFactory: { LToUDPService(group: group, port: port, preferredNode: preferred) }
            )

        case .aurp(let peerHost, let peerPort, let localPort):
            guard let serverAddress = serverAddress else {
                fatalError("AURP transport requires serverAddress")
            }
            let spec = AURPConstants.interfaceString(peerHost: peerHost, peerPort: peerPort, localPort: localPort)
            return AppleTalkTransport(
                interface: spec,
                serverSLS: serverAddress,
                localNode: localNode ?? 1,
                ioFactory: { AURPTunnelService(peerHost: peerHost, peerPort: peerPort, localPort: localPort) }
            )

        case .tashTalk(let device):
            guard let serverAddress = serverAddress else {
                fatalError("TashTalk transport requires serverAddress")
            }
            let spec = TashTalkConstants.interfaceString(device: device)
            let preferred = localNode
            return AppleTalkTransport(
                interface: spec,
                serverSLS: serverAddress,
                localNode: localNode ?? 1,
                ioFactory: { TashTalkService(devicePath: device, preferredNode: preferred) }
            )
        }
    }
}
