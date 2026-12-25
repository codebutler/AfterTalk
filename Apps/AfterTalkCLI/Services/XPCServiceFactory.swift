// XPCServiceFactory.swift
// AfterTalkCLI
//
// ServiceFactory implementation for XPC mode (via AfterTalkHelper daemon)
// Uses low-level XPC protocols (AfterTalkDSIProtocol, AfterTalkDDPProtocol).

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

        let io = XPCDDPDatagramIO(socket: 0x20)
        try await io.open(interface: interface, promiscuous: true)
        do {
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
