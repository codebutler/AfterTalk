// XPCServiceFactory.swift
// AfterTalkCLI
//
// ServiceFactory implementation for XPC mode (via AfterTalkHelper daemon)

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

        let xpcTransport = XPCNetworkTransport(transport)
        logger.debug("Discovering servers via XPC with transport \(transport.description)")

        let conn = NSXPCConnection(machServiceName: AfterTalkHelperServiceName, options: .privileged)
        conn.remoteObjectInterface = NSXPCInterface(with: AfterTalkMonitorProtocol.self)

        // Register types for the reply
        let monitorInterface = conn.remoteObjectInterface!
        monitorInterface.setClasses(
            NSSet(array: [NSArray.self, XPCServerInfo.self]) as! Set<AnyHashable>,
            for: #selector(AfterTalkMonitorProtocol.discoverServers(transport:timeout:reply:)),
            argumentIndex: 0,
            ofReply: true
        )
        monitorInterface.setClasses(
            NSSet(array: [XPCNetworkTransport.self]) as! Set<AnyHashable>,
            for: #selector(AfterTalkMonitorProtocol.discoverServers(transport:timeout:reply:)),
            argumentIndex: 0,
            ofReply: false
        )

        conn.resume()
        defer { conn.invalidate() }

        guard let proxy = conn.remoteObjectProxy as? AfterTalkMonitorProtocol else {
            throw AppleTalkDiscoveryError.notAvailable("AfterTalkHelper XPC service unavailable")
        }

        return try await withCheckedThrowingContinuation { continuation in
            proxy.discoverServers(transport: xpcTransport, timeout: timeout) { servers, error in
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

    func watchServers(transport: NetworkTransport) -> AsyncThrowingStream<[AppleTalkServer], Error> {
        // XPC mode doesn't support continuous watch - would require bidirectional streaming
        AsyncThrowingStream { continuation in
            continuation.finish(throwing: ServiceFactoryError.watchNotSupported)
        }
    }

    func createTransport(
        transport: NetworkTransport,
        serverAddress: AppleTalkAddress?,
        localNode: UInt8?
    ) -> AFPTransport {
        let xpcTransport = XPCNetworkTransport(transport)

        switch transport {
        case .tcp:
            // TCP via XPC - no server address needed
            return XPCTransport(xpcTransport: xpcTransport, serverNet: 0, serverNode: 0, serverSocket: 0)

        case .etherTalk, .udp:
            guard let serverAddress = serverAddress else {
                fatalError("AppleTalk transport requires serverAddress")
            }
            return XPCTransport(
                xpcTransport: xpcTransport,
                serverNet: serverAddress.network,
                serverNode: serverAddress.node,
                serverSocket: serverAddress.socket
            )
        }
    }
}
#endif
