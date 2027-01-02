// TransportOpener.swift
// AFPSession
//
// Unified AppleTalkDatagramIO opener and ServiceFactory implementations
// (standalone direct network access and macOS XPC AfterTalkHelper daemon),
// shared across AfterTalkCLI, AfterTalkGUI, and AfterTalkMCP.

#if !os(WASI)
import Foundation
public import AppleTalkCore
import AFPProtocol
public import Shared
import Utilities

/// Result of opening an ``AppleTalkDatagramIO`` transport for discovery,
/// printing, diagnostics, or service hosting.
public struct OpenedAppleTalkIO: Sendable {
    /// Opened datagram I/O instance (caller owns closing via `await io.close()`).
    public let io: any AppleTalkDatagramIO
    /// Normalized interface identifier (e.g. `"vmenet0"`, `"ltoudp://239.192.76.84:1954"`).
    public let interface: String
    /// Raw interface specification passed to `io.open(...)` (includes optional receive interface).
    public let openSpec: String
    /// Underlying ``LocalAppleTalkService`` when opened in direct EtherTalk mode (for raw frame sniffing / AARP).
    public let localEtherTalk: LocalAppleTalkService?
}

/// Result of constructing (without yet opening) an ``AppleTalkDatagramIO``.
public struct ConstructedAppleTalkIO: Sendable {
    /// Unopened datagram I/O instance ready for `try await io.open(...)`.
    public let io: any AppleTalkDatagramIO
    /// Normalized interface identifier (e.g. `"vmenet0"`, `"ltoudp://239.192.76.84:1954"`).
    public let interface: String
    /// Raw interface specification to pass to `io.open(...)` (includes optional receive interface).
    public let openSpec: String
    /// Underlying ``LocalAppleTalkService`` when constructed in direct EtherTalk mode.
    public let localEtherTalk: LocalAppleTalkService?
}

/// Opens an ``AppleTalkDatagramIO`` for any ``AppleTalkLink``, honoring `standalone` vs macOS `xpc` mode.
public enum AppleTalkDatagramOpener {
    /// Resolves common CLI/GUI AppleTalk transport flags (`--interface`, `--ltoudp`,
    /// `--ltoudp-group`, `--aurp`, `--serial-device`, `--transport`) into a canonical
    /// ``NetworkTransport``. See ``AppleTalkLinkSettings`` for the options.
    /// - Throws: ``ServiceFactoryError`` when an option can't be read, or `interface` names another network
    ///   than the one asked for.
    public static func resolveTransport(
        interface: String? = nil,
        ltoudp: Bool = false,
        ltoudpGroup: String? = nil,
        ltoudpPort: UInt16? = nil,
        aurp: String? = nil,
        aurpLocalPort: UInt16? = nil,
        serialDevice: String? = nil,
        transport: String? = nil
    ) throws -> NetworkTransport {
        try resolveTransport(AppleTalkLinkSettings(
            interface: interface, transport: transport, ltoudp: ltoudp, ltoudpGroup: ltoudpGroup,
            ltoudpPort: ltoudpPort, aurp: aurp, aurpLocalPort: aurpLocalPort, serialDevice: serialDevice
        ))
    }

    /// The network that `settings` name.
    public static func resolveTransport(_ settings: AppleTalkLinkSettings) throws -> NetworkTransport {
        do {
            return .appleTalk(try AppleTalkLinks.link(options: settings))
        } catch let error as AppleTalkLinkError {
            throw ServiceFactoryError.transportCreationFailed(error.message)
        }
    }

    /// Constructs (without opening) an ``AppleTalkDatagramIO`` for `transport`.
    ///
    /// Use this when a caller (such as a GUI service or `AFPServerCore` factory)
    /// owns calling `io.open(...)` itself.
    public static func make(
        transport: NetworkTransport,
        mode: RuntimeMode = .standalone,
        replySocket: UInt8 = 0x20,
        receiveInterface: String? = nil,
        isServerNode: Bool = false,
        preferredNode: UInt8? = nil
    ) throws -> ConstructedAppleTalkIO {
        guard case .appleTalk(let link) = transport else {
            throw ServiceFactoryError.discoveryNotSupported
        }
        let usesHelper = mode == .xpc && link.canUseHelper
        let io: any AppleTalkDatagramIO
        if usesHelper {
            #if os(macOS)
            io = XPCDDPDatagramIO(socket: replySocket)
            #else
            throw ServiceFactoryError.transportCreationFailed("--mode xpc is only supported on macOS")
            #endif
        } else {
            io = try link.makeIO(socket: replySocket, isServerNode: isServerNode, preferredNode: preferredNode)
        }

        var openSpec = link.interface
        // The macOS helper chooses its own receive interface; only standalone EtherTalk uses `send,recv`.
        if link.canUseHelper, !usesHelper, let receiveInterface, !receiveInterface.isEmpty {
            openSpec += ",\(receiveInterface)"
        }
        return ConstructedAppleTalkIO(
            io: io,
            interface: link.interface,
            openSpec: openSpec,
            localEtherTalk: io as? LocalAppleTalkService
        )
    }

    /// Validates that promiscuous EtherTalk packet capture is not requested in `--mode xpc`.
    ///
    /// macOS `AfterTalkHelper`'s `DDPHandler` isolates each client to its own AppleTalk node and
    /// single bound socket (only forwarding unicast packets addressed to that node+socket plus cable
    /// broadcasts), so it cannot act as a promiscuous EtherTalk packet sniffer.
    ///
    /// Non-EtherTalk transports (LToUDP, TashTalk, AURP), peer-to-peer nodes, and standalone EtherTalk
    /// are unaffected.
    ///
    /// - Throws: ``ServiceFactoryError/transportCreationFailed(_:)`` when `transport` is a direct
    ///   EtherTalk interface and `mode == .xpc`.
    public static func validatePromiscuousCapture(
        transport: NetworkTransport,
        mode: RuntimeMode
    ) throws {
        guard mode == .xpc, transport.link?.canUseHelper == true else { return }
        throw ServiceFactoryError.transportCreationFailed(
            "Promiscuous EtherTalk packet capture is not supported in --mode xpc (the privileged helper isolates each client to its own AppleTalk node and socket). Run without --mode xpc (with sudo/BPF access) to sniff all EtherTalk traffic."
        )
    }

    /// Creates and opens an ``AppleTalkDatagramIO`` for `transport`.
    ///
    /// - Parameters:
    ///   - transport: Target AppleTalk network transport (throws ``ServiceFactoryError/discoveryNotSupported`` for `.tcp`).
    ///   - mode: `.standalone` (direct BPF/`AF_PACKET`/UDP/serial) or `.xpc` (macOS AfterTalkHelper daemon).
    ///   - replySocket: DDP socket bound on XPC helper (defaults to `0x20`).
    ///   - receiveInterface: Optional separate receive interface for standalone EtherTalk (e.g. `pktap`).
    ///   - isServerNode: Whether to request server-range node IDs (`128...254`) on LocalTalk/LToUDP.
    ///   - preferredNode: Optional preferred AppleTalk node ID on LToUDP/TashTalk.
    ///   - promiscuous: Whether to open in promiscuous mode (default `true`).
    public static func open(
        transport: NetworkTransport,
        mode: RuntimeMode = .standalone,
        replySocket: UInt8 = 0x20,
        receiveInterface: String? = nil,
        isServerNode: Bool = false,
        preferredNode: UInt8? = nil,
        promiscuous: Bool = true
    ) async throws -> OpenedAppleTalkIO {
        let built = try make(
            transport: transport,
            mode: mode,
            replySocket: replySocket,
            receiveInterface: receiveInterface,
            isServerNode: isServerNode,
            preferredNode: preferredNode
        )
        try await built.io.open(interface: built.openSpec, promiscuous: promiscuous)
        return OpenedAppleTalkIO(
            io: built.io,
            interface: built.interface,
            openSpec: built.openSpec,
            localEtherTalk: built.localEtherTalk
        )
    }

    /// Opens `transport` with an address that no other node uses, and finds the router.
    ///
    /// The caller closes the connection. ``withAppleTalkClient(transport:mode:replySocket:receiveInterface:preferredNode:setup:isolation:_:)``
    /// does that itself.
    public static func openClient(
        transport: NetworkTransport,
        mode: RuntimeMode = .standalone,
        replySocket: UInt8,
        receiveInterface: String? = nil,
        preferredNode: UInt8? = nil,
        setup: AppleTalkClientSetup = AppleTalkClientSetup()
    ) async throws -> AppleTalkClient {
        let built = try make(
            transport: transport,
            mode: mode,
            replySocket: replySocket,
            receiveInterface: receiveInterface,
            preferredNode: preferredNode
        )
        return try await AppleTalkClient.open(
            built.io,
            interface: built.interface,
            openSpec: built.openSpec,
            replySocket: replySocket,
            setup: setup
        )
    }
}

/// Opens `transport` for a client, runs `body`, and has closed it when it returns or throws.
///
/// A connection that stays open, such as a Network Assistant session, uses
/// ``AppleTalkDatagramOpener/openClient(transport:mode:replySocket:receiveInterface:preferredNode:setup:)``.
public func withAppleTalkClient<Result>(
    transport: NetworkTransport,
    mode: RuntimeMode = .standalone,
    replySocket: UInt8,
    receiveInterface: String? = nil,
    preferredNode: UInt8? = nil,
    setup: AppleTalkClientSetup = AppleTalkClientSetup(),
    isolation: isolated (any Actor)? = #isolation,
    _ body: (AppleTalkClient) async throws -> Result
) async throws -> Result {
    let client = try await AppleTalkDatagramOpener.openClient(
        transport: transport,
        mode: mode,
        replySocket: replySocket,
        receiveInterface: receiveInterface,
        preferredNode: preferredNode,
        setup: setup
    )
    return try await withCleanup({ await client.io.close() }) {
        try await body(client)
    }
}

/// Creates the ``ServiceFactory`` for `mode`.
public func makeServiceFactory(mode: RuntimeMode, receiveInterface: String? = nil) throws -> any ServiceFactory {
    #if !os(macOS)
    if mode == .xpc {
        throw ServiceFactoryError.transportCreationFailed("--mode xpc is only supported on macOS")
    }
    #endif
    // The macOS helper chooses its own receive interface.
    return NetworkServiceFactory(mode: mode, receiveInterface: mode == .xpc ? nil : receiveInterface)
}

/// ``ServiceFactory`` for direct network access (BPF / `AF_PACKET` / UDP / serial / TCP), or for
/// EtherTalk and TCP through the macOS `AfterTalkHelper` daemon.
private struct NetworkServiceFactory: ServiceFactory {
    let mode: RuntimeMode
    let receiveInterface: String?

    func discoverServers(
        transport: NetworkTransport,
        objectName: String?,
        zone: String?,
        timeout: Double
    ) async throws -> [AppleTalkServer] {
        guard transport.link != nil else {
            throw ServiceFactoryError.discoveryNotSupported
        }

        return try await withAppleTalkClient(
            transport: transport,
            mode: mode,
            replySocket: 0x20,
            receiveInterface: receiveInterface
        ) { client in
            try await client.lookUp(
                object: objectName ?? "=",
                type: "AFPServer",
                zone: zone ?? "*",
                timeout: .milliseconds(max(200, Int((timeout * 1000.0).rounded())))
            ).map { tuple in
                AppleTalkServer(
                    object: tuple.object,
                    type: tuple.type,
                    zone: tuple.zone,
                    address: "\(tuple.network).\(tuple.node).\(tuple.socket)",
                    tcpAddresses: [],
                    interface: client.interface
                )
            }
        }
    }

    func watchServers(transport: NetworkTransport) -> AsyncThrowingStream<[AppleTalkServer], any Error> {
        AsyncThrowingStream { continuation in
            guard mode == .standalone else {
                continuation.finish(throwing: ServiceFactoryError.watchNotSupported)
                return
            }
            guard transport.link != nil else {
                continuation.finish(throwing: ServiceFactoryError.discoveryNotSupported)
                return
            }
            let task = Task {
                do {
                    try await withAppleTalkClient(
                        transport: transport,
                        mode: mode,
                        replySocket: 0x20,
                        receiveInterface: receiveInterface
                    ) { client in
                        try await watchServers(with: client, continuation: continuation)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }

            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    /// Asks for servers again and again, and reports the list each time it changes, until the task is cancelled.
    private func watchServers(
        with client: AppleTalkClient,
        continuation: AsyncThrowingStream<[AppleTalkServer], any Error>.Continuation
    ) async throws {
        let expirationSeconds: TimeInterval = 15.0
        let queryIntervalSeconds: TimeInterval = 5.0
        var discoveredServers: [String: (server: AppleTalkServer, lastSeen: Date)] = [:]
        var transactionID: UInt8 = 1

        let sendQuery: () async throws -> Void = {
            let id = transactionID
            transactionID = transactionID &+ 1
            let packet: Data
            let destinations: [AppleTalkAddress]
            if let router = client.router {
                packet = NBPBuilder.broadcastRequestPacket(
                    object: "=",
                    type: "AFPServer",
                    zone: router.effectiveNBPZone(for: "*"),
                    id: id,
                    address: client.address
                )
                destinations = [
                    AppleTalkAddress(network: router.address.network, node: router.address.node, socket: NBPConstants.nisSocket)
                ]
            } else {
                packet = NBPBuilder.lookupPacket(
                    object: "=",
                    type: "AFPServer",
                    zone: "*",
                    id: id,
                    address: client.address
                )
                destinations = [
                    AppleTalkAddress(network: 0, node: 0xFF, socket: NBPConstants.nisSocket),
                    AppleTalkAddress(network: client.address.network, node: 0xFF, socket: NBPConstants.nisSocket),
                ]
            }
            for dest in destinations {
                try await client.io.sendDDP(
                    destination: dest,
                    sourceSocket: client.socket,
                    protocolType: DDPConstants.protocolNBP,
                    payload: packet
                )
            }
        }

        try await sendQuery()
        var lastQueryTime = Date()

        while !Task.isCancelled {
            var listChanged = false

            if let datagram = try await client.io.readDDP() {
                if datagram.protocolType == DDPConstants.protocolNBP,
                   datagram.destinationSocket == client.socket {
                    let tuples = NBPParser.parseLookupReply(datagram.payload)
                    for tuple in tuples {
                        let server = AppleTalkServer(
                            object: tuple.object,
                            type: tuple.type,
                            zone: tuple.zone,
                            address: "\(tuple.network).\(tuple.node).\(tuple.socket)",
                            tcpAddresses: [],
                            interface: client.interface
                        )
                        let key = "\(tuple.network).\(tuple.node).\(tuple.socket)"
                        let isNew = discoveredServers[key] == nil
                        discoveredServers[key] = (server: server, lastSeen: Date())
                        if isNew { listChanged = true }
                    }
                }
            } else {
                try await Task.sleep(for: .milliseconds(50))
            }

            let now = Date()
            let expiredKeys = discoveredServers.filter { now.timeIntervalSince($0.value.lastSeen) > expirationSeconds }.map { $0.key }
            for key in expiredKeys {
                discoveredServers.removeValue(forKey: key)
                listChanged = true
            }

            if now.timeIntervalSince(lastQueryTime) >= queryIntervalSeconds {
                try? await sendQuery()
                lastQueryTime = now
            }

            if listChanged {
                continuation.yield(discoveredServers.values.map { $0.server })
            }
        }
    }

    func createTransport(
        transport: NetworkTransport,
        serverAddress: AppleTalkAddress?,
        localNode: UInt8?
    ) throws -> any AFPTransport {
        if case .tcp(let host, let port) = transport {
            #if os(macOS)
            if mode == .xpc {
                return DSITransport(frameTransport: XPCDSIFrameTransport(host: host, port: port))
            }
            #endif
            return DSITransport(frameTransport: NIODSIFrameTransport(host: host, port: port))
        }
        guard let serverAddress else {
            throw ServiceFactoryError.transportCreationFailed(
                "An AppleTalk server needs an address of the form net.node.socket."
            )
        }
        if let interface = (transport.link as? PeersLink)?.interface {
            return AppleTalkTransport(
                interface: PeerAppleTalkNode.interface, serverSLS: serverAddress, sharesLink: true,
                ioFactory: { try PeerAppleTalkNode.openSocket(interface: interface) }
            )
        }
        // The macOS helper delivers only what arrives at this socket, so the session has to use it too.
        let sourceSocket: UInt8 = 244
        let makeIO: @Sendable () throws -> ConstructedAppleTalkIO = { [mode, receiveInterface] in
            try AppleTalkDatagramOpener.make(
                transport: transport,
                mode: mode,
                replySocket: sourceSocket,
                receiveInterface: receiveInterface,
                preferredNode: localNode
            )
        }
        return AppleTalkTransport(
            interface: try makeIO().openSpec,
            serverSLS: serverAddress,
            sourceSocket: sourceSocket,
            localNode: localNode ?? 1,
            ioFactory: { try makeIO().io }
        )
    }
}
#endif
