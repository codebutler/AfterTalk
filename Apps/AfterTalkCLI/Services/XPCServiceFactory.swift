// XPCServiceFactory.swift
// AfterTalkCLI
//
// ServiceFactory implementation for XPC mode (via AfterTalkHelper daemon)
// Uses the new low-level XPC protocols (AfterTalkDSIProtocol, AfterTalkDDPProtocol)
// instead of the old high-level AfterTalkHelperProtocol.

#if os(macOS)
import Foundation
import AppleTalkCore
import AFPProtocol
import AFPSession
import Shared
import Logging

private let logger = Logger(label: "com.codebutler.aftertalk.xpcfactory")

/// ServiceFactory implementation for XPC mode (communicates via AfterTalkHelper daemon)
struct XPCServiceFactory: ServiceFactory, Sendable {
    init() {}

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

        // For discovery, we use DDP transport via XPC to do NBP lookups
        let interface: String
        switch transport {
        case .tcp:
            throw ServiceFactoryError.discoveryNotSupported
        case .etherTalk(let iface):
            interface = iface
        case .udp(let bindAddress, let port):
            interface = "\(bindAddress):\(port)"
        }

        logger.debug("Discovering servers via XPC DDP on \(interface)")

        let io = XPCDDPDatagramIO()
        try await io.open(interface: interface, promiscuous: true)
        defer { Task { await io.close() } }

        // Build NBP lookup
        let localAddress = AppleTalkAddress(network: 0, node: 1, socket: 0x20)
        let nbpRequest = NBPBuilder.lookupPacket(
            object: objectName ?? "=",
            type: "AFPServer",
            zone: zone ?? "*",
            id: UInt8.random(in: 1...255),
            address: localAddress
        )

        // Collect NBP responses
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

        return tuples.map { tuple in
            AppleTalkServer(
                object: tuple.object,
                type: tuple.type,
                zone: tuple.zone,
                address: "\(tuple.network).\(tuple.node).\(tuple.socket)",
                tcpAddresses: []
            )
        }
    }

    func watchServers(transport: NetworkTransport) -> AsyncThrowingStream<[AppleTalkServer], Error> {
        // XPC mode doesn't support continuous watch yet
        AsyncThrowingStream { continuation in
            continuation.finish(throwing: ServiceFactoryError.watchNotSupported)
        }
    }

    func createTransport(
        transport: NetworkTransport,
        serverAddress: AppleTalkAddress?,
        localNode: UInt8?
    ) -> AFPTransport {
        switch transport {
        case .tcp(let host, let port):
            // TCP via XPC: use XPCDSIFrameTransport → DSISession → DSITransport
            let frameTransport = XPCDSIFrameTransport(host: host, port: port)
            return DSITransport(frameTransport: frameTransport)

        case .etherTalk(let interface):
            // AppleTalk via XPC: use XPCDDPDatagramIO → AppleTalkTransport
            guard let serverAddress = serverAddress else {
                fatalError("AppleTalk transport requires serverAddress")
            }
            return AppleTalkTransport(
                interface: interface,
                serverSLS: serverAddress,
                localNode: localNode ?? 1,
                ioFactory: { XPCDDPDatagramIO() }
            )

        case .udp(let bindAddress, let port):
            // UDP via XPC: same pattern as AppleTalk
            guard let serverAddress = serverAddress else {
                fatalError("UDP transport requires serverAddress")
            }
            let bindSpec = "\(bindAddress):\(port)"
            return AppleTalkTransport(
                interface: bindSpec,
                serverSLS: serverAddress,
                localNode: localNode ?? 1,
                ioFactory: { XPCDDPDatagramIO() }
            )
        }
    }
}
#endif
