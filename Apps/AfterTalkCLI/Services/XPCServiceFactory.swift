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

        let interface: String
        let io: AppleTalkDatagramIO
        switch transport {
        case .tcp:
            throw ServiceFactoryError.discoveryNotSupported
        case .etherTalk(let iface):
            interface = iface
            io = XPCDDPDatagramIO(socket: 0x20)
        case .ltoUDP(let group, let port):
            // LToUDP uses standard userspace UDP multicast (no Helper/XPC needed)
            interface = LToUDPConstants.interfaceString(group: group, port: port)
            io = LToUDPService(group: group, port: port)
        case .aurp(let peerHost, let peerPort, let localPort):
            interface = AURPConstants.interfaceString(peerHost: peerHost, peerPort: peerPort, localPort: localPort)
            io = AURPTunnelService(peerHost: peerHost, peerPort: peerPort, localPort: localPort)
        case .tashTalk(let device):
            // TashTalk uses direct USB serial port I/O (no Helper/XPC needed)
            interface = TashTalkConstants.interfaceString(device: device)
            io = TashTalkService(devicePath: device)
        }

        logger.debug("Discovering servers on \(interface)")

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
#endif
