// TransportFactory.swift
// AFPSession
//
// Factory for creating AFP transports based on configuration.

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif

#if !os(WASI)
public import AFPProtocol
public import AppleTalkCore
public import Shared
import Utilities
import Logging
/// Factory for creating AFP sessions and related services
/// (host transports: NIO DSI, raw Ethernet). A wasm embedder
/// builds `AppleTalkTransport` over an injected `LocalAppleTalkService`.
public struct TransportFactory {
    private static let logger = Logger(label: "com.codebutler.aftertalk.transportfactory")

    /// Create an AFP transport based on network configuration
    /// Note: EtherTalk transports require additional setup (address resolution)
    /// that must be done by the caller. Use createDSITransport for TCP connections.
    public static func createTransport(
        for config: NetworkTransport,
        serverAddress: AppleTalkAddress? = nil
    ) async throws -> any AFPTransport {
        switch config {
        case .tcp(let host, let port):
            return try await createDSITransport(host: host, port: port)

        case .etherTalk(let interface):
            guard let addr = serverAddress else {
                throw TransportFactoryError.serverAddressRequired
            }
            return try await createAppleTalkTransport(interface: interface, serverAddress: addr)

        case .ltoUDP(let group, let port):
            guard let addr = serverAddress else {
                throw TransportFactoryError.serverAddressRequired
            }
            return createLToUDPTransport(group: group, port: port, serverAddress: addr)

        case .aurp(let peerHost, let peerPort, let localPort):
            guard let addr = serverAddress else {
                throw TransportFactoryError.serverAddressRequired
            }
            return createAURPTransport(
                peerHost: peerHost,
                peerPort: peerPort,
                localPort: localPort,
                serverAddress: addr
            )

        case .tashTalk(let device):
            guard let addr = serverAddress else {
                throw TransportFactoryError.serverAddressRequired
            }
            return createTashTalkTransport(device: device, serverAddress: addr)
        }
    }

    /// Create a DSI (TCP) transport - the simplest option
    public static func createDSITransport(
        host: String,
        port: UInt16 = 548
    ) async throws -> any AFPTransport {
        logger.debug("Creating DSI transport to \(host):\(port)")
        return DSITransport(host: host, port: port)
    }

    /// Create an AppleTalk transport
    /// Requires caller to provide server address (from NBP lookup)
    public static func createAppleTalkTransport(
        interface: String,
        serverAddress: AppleTalkAddress
    ) async throws -> any AFPTransport {
        logger.debug("Creating AppleTalk transport to \(serverAddress.network).\(serverAddress.node) on \(interface)")

        return AppleTalkTransport(
            interface: interface,
            serverSLS: serverAddress,
            sourceSocket: 244,
            localNode: 1,
            ioFactory: { AppleTalkIOAdapter() }
        )
    }

    /// Create a zero-privilege LocalTalk over UDP (LToUDP) transport.
    public static func createLToUDPTransport(
        group: String = LToUDPConstants.defaultMulticastGroup,
        port: UInt16 = LToUDPConstants.defaultPort,
        serverAddress: AppleTalkAddress
    ) -> any AFPTransport {
        logger.debug("Creating LToUDP transport to \(serverAddress.network).\(serverAddress.node) on \(group):\(port)")
        let spec = LToUDPConstants.interfaceString(group: group, port: port)
        return AppleTalkTransport(
            interface: spec,
            serverSLS: serverAddress,
            sourceSocket: 244,
            localNode: 1,
            ioFactory: { LToUDPService(group: group, port: port) }
        )
    }

    /// Create an RFC 1504 AURP over UDP (port 387) transport.
    public static func createAURPTransport(
        peerHost: String,
        peerPort: UInt16 = AURPConstants.defaultPort,
        localPort: UInt16 = AURPConstants.defaultPort,
        serverAddress: AppleTalkAddress
    ) -> any AFPTransport {
        logger.debug("Creating AURP transport to \(serverAddress.network).\(serverAddress.node) via \(peerHost):\(peerPort)")
        let spec = AURPConstants.interfaceString(peerHost: peerHost, peerPort: peerPort, localPort: localPort)
        return AppleTalkTransport(
            interface: spec,
            serverSLS: serverAddress,
            sourceSocket: 244,
            localNode: 1,
            ioFactory: { AURPTunnelService(peerHost: peerHost, peerPort: peerPort, localPort: localPort) }
        )
    }

    /// Create a native TashTalk USB LocalTalk serial transport.
    public static func createTashTalkTransport(
        device: String,
        serverAddress: AppleTalkAddress
    ) -> any AFPTransport {
        logger.debug("Creating TashTalk transport to \(serverAddress.network).\(serverAddress.node) on \(device)")
        let spec = TashTalkConstants.interfaceString(device: device)
        return AppleTalkTransport(
            interface: spec,
            serverSLS: serverAddress,
            sourceSocket: 244,
            localNode: 1,
            ioFactory: { TashTalkService(devicePath: device) }
        )
    }

    /// Create an AFP session with DSI transport
    public static func createTCPSession(
        host: String,
        port: UInt16 = 548,
        username: String? = nil,
        password: String? = nil,
        initialVolume: String? = nil
    ) async throws -> AFPSession {
        let config = AFPSessionConfig(
            transport: .tcp(host: host, port: port),
            username: username,
            password: password,
            initialVolume: initialVolume
        )
        let transport = try await createDSITransport(host: host, port: port)
        return AFPSession(config: config, transport: transport)
    }
}

#endif // !os(WASI)

/// Errors from transport factory operations
public enum TransportFactoryError: Error, LocalizedError {
    case serverAddressRequired
    case addressAcquisitionFailed
    case lookupFailed(String)

    public var errorDescription: String? {
        switch self {
        case .serverAddressRequired:
            return "Server AppleTalk address required for AppleTalk transports"
        case .addressAcquisitionFailed:
            return "Failed to acquire local AppleTalk address"
        case .lookupFailed(let name):
            return "NBP lookup failed for: \(name)"
        }
    }
}
