// StandaloneServiceFactory.swift
// AfterTalkCLI
//
// ServiceFactory implementation for standalone mode (direct BPF/raw socket access)

import Foundation
import AppleTalkCore
import AFPProtocol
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
        case .udp(let bindAddress, let port):
            interface = "\(bindAddress):\(port)"
            io = AppleTalkUDPTunnelService(defaultPort: port)
        }

        // Build interface spec with optional receive interface
        let interfaceSpec = receiveInterface != nil
            ? "\(interface),\(receiveInterface!)"
            : interface

        try await io.open(interface: interfaceSpec, promiscuous: true)

        do {
            // Acquire local address
            let localAddress = try await AppleTalkAddressAcquirer.acquire(interface: interface, io: io)
            try await io.setLocalAddress(network: localAddress.network, node: localAddress.node)

            // Build NBP lookup
            let nbpRequest = NBPBuilder.lookupPacket(
                object: objectName ?? "=",
                type: "AFPServer",
                zone: zone ?? "*",
                id: UInt8.random(in: 1...255),
                address: AppleTalkAddress(network: localAddress.network, node: localAddress.node, socket: 0x20)
            )

            // Collect NBP responses
            let tuples = try await receiveNBPReplies(
                io: io,
                localAddress: localAddress,
                nbpRequest: nbpRequest,
                timeout: timeout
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
                    case .udp(let bindAddress, let port):
                        interface = "\(bindAddress):\(port)"
                        io = AppleTalkUDPTunnelService(defaultPort: port)
                    }

                    // Build interface spec with optional receive interface
                    let interfaceSpec = receiveInterface != nil
                        ? "\(interface),\(receiveInterface!)"
                        : interface

                    try await io.open(interface: interfaceSpec, promiscuous: true)
                    do {
                        // Acquire local address
                        let localAddress = try await AppleTalkAddressAcquirer.acquire(interface: interface, io: io)
                        try await io.setLocalAddress(network: localAddress.network, node: localAddress.node)

                        // Build NBP lookup
                        let nbpRequest = NBPBuilder.lookupPacket(
                            object: "=",
                            type: "AFPServer",
                            zone: "*",
                            id: UInt8.random(in: 1...255),
                            address: AppleTalkAddress(network: localAddress.network, node: localAddress.node, socket: 0x20)
                        )

                        var servers: [String: (tuple: NBPTuple, lastSeen: Date)] = [:]
                        var lastLookup = Date.distantPast

                        // Continuous watch loop
                        while !Task.isCancelled {
                            // Send NBP lookup every 2 seconds
                            if Date().timeIntervalSince(lastLookup) >= 2.0 {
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
    ) throws -> AFPTransport {
        switch transport {
        case .tcp(let host, let port):
            // TCP uses DSITransport directly
            return DSITransport(host: host, port: port)

        case .etherTalk(let interface):
            guard let serverAddress = serverAddress, let localNode = localNode else {
                throw ServiceFactoryError.transportCreationFailed("EtherTalk transport requires serverAddress and localNode")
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

        case .udp(let bindAddress, let port):
            guard let serverAddress = serverAddress, let localNode = localNode else {
                throw ServiceFactoryError.transportCreationFailed("UDP transport requires serverAddress and localNode")
            }
            let bindSpec = "\(bindAddress):\(port)"
            return AppleTalkTransport(
                interface: bindSpec,
                serverSLS: serverAddress,
                localNode: localNode,
                ioFactory: { AppleTalkUDPTunnelService(defaultPort: port) }
            )
        }
    }

    // MARK: - Private Helpers

    private func receiveNBPReplies(
        io: AppleTalkDatagramIO,
        localAddress: AppleTalkAddress,
        nbpRequest: Data,
        timeout: Double
    ) async throws -> [NBPTuple] {
        let deadline = Date().addingTimeInterval(timeout)
        var tuples: [NBPTuple] = []
        var seen: Set<String> = []
        var lastLookup = Date.distantPast

        while Date() < deadline {
            if Date().timeIntervalSince(lastLookup) >= 2.0 {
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
                lastLookup = Date()
            }

            if let datagram = try await io.readDDP() {
                guard datagram.protocolType == DDPConstants.protocolNBP else { continue }
                let replyTuples = NBPParser.parseLookupReply(datagram.payload)
                for tuple in replyTuples {
                    let key = "\(tuple.object):\(tuple.type):\(tuple.zone)@\(tuple.network).\(tuple.node).\(tuple.socket)"
                    if !seen.contains(key) {
                        seen.insert(key)
                        tuples.append(tuple)
                    }
                }
            }
        }
        return tuples
    }
}
