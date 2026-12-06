// XPCServiceFactory.swift
// AfterTalkCLI
//
// ServiceFactory implementation for XPC mode (via AfterTalkHelper daemon)

#if os(macOS)
import Foundation
import AppleTalkCore
import AFPProtocol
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

        let lock = NSLock()
        return try await withCheckedThrowingContinuation { continuation in
            final class OnceFlag: @unchecked Sendable {
                private let lock = NSLock()
                private var done = false
                func claim() -> Bool {
                    lock.lock()
                    defer { lock.unlock() }
                    if done { return false }
                    done = true
                    return true
                }
            }
            let once = OnceFlag()
            _ = lock

            let proxyObj = conn.remoteObjectProxyWithErrorHandler { xpcError in
                if once.claim() {
                    continuation.resume(throwing: AppleTalkDiscoveryError.notAvailable(xpcError.localizedDescription))
                }
            }

            guard let proxy = proxyObj as? AfterTalkMonitorProtocol else {
                if once.claim() {
                    continuation.resume(throwing: AppleTalkDiscoveryError.notAvailable("AfterTalkHelper XPC service unavailable"))
                }
                return
            }

            proxy.discoverServers(transport: xpcTransport, timeout: timeout) { servers, error in
                guard once.claim() else { return }
                if let error = error {
                    continuation.resume(throwing: AppleTalkDiscoveryError.notAvailable(error))
                } else {
                    let result = servers.compactMap { info -> AppleTalkServer? in
                        if let nameFilter = objectName, nameFilter != "=",
                           info.name.caseInsensitiveCompare(nameFilter) != .orderedSame {
                            return nil
                        }
                        if let zoneFilter = zone, zoneFilter != "*",
                           info.nbpZone.caseInsensitiveCompare(zoneFilter) != .orderedSame {
                            return nil
                        }
                        return AppleTalkServer(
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
    ) throws -> AFPTransport {
        let xpcTransport = XPCNetworkTransport(transport)

        switch transport {
        case .tcp:
            return XPCTransport(xpcTransport: xpcTransport, serverNet: 0, serverNode: 0, serverSocket: 0)

        case .etherTalk, .udp:
            guard let serverAddress = serverAddress else {
                throw ServiceFactoryError.transportCreationFailed("AppleTalk transport requires serverAddress")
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
