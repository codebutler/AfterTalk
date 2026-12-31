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

/// Opens an ``AppleTalkDatagramIO`` for any AppleTalk-capable ``NetworkTransport``
/// (`etherTalk`, `ltoUDP`, `aurp`, `tashTalk`), honoring `standalone` vs macOS `xpc` mode.
public enum AppleTalkDatagramOpener {
    /// `setting` without surrounding white space. `nil` when nothing is left, as from an unset shell variable.
    public static func given(_ setting: String?) -> String? {
        let value = setting?.trimmingCharacters(in: .whitespacesAndNewlines)
        return value?.isEmpty == false ? value : nil
    }

    /// The network (``NetworkTransport/typeName``) that an interface name such as `ltoudp://…` can only mean.
    /// `nil` for a plain name such as `en0`.
    public static func network(ofInterface interface: String) -> String? {
        let name = interface.lowercased()
        if name.hasPrefix(AURPConstants.interfacePrefix) { return "aurp" }
        if name == "ltoudp" || name.hasPrefix(LToUDPConstants.interfacePrefix) { return "ltoudp" }
        if TashTalkConstants.isTashTalkInterface(interface) { return "tashtalk" }
        return UDPEthernetSpec.isUDPEthernetInterface(interface) ? "ethertalk" : nil
    }

    /// Resolves common CLI/GUI AppleTalk transport flags (`--interface`, `--ltoudp`,
    /// `--ltoudp-group`, `--aurp`, `--serial-device`, `--transport`) into a canonical
    /// ``NetworkTransport``.
    /// - Parameter ltoudpPort: The port for a group given without one. Selects LToUDP, as a group does.
    /// - Parameter aurpLocalPort: Replaces a local port in the AURP peer's own text.
    /// - Throws: When an option can't be read, or `interface` names another network than the one asked for.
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
        let interface = given(interface), serialDevice = given(serialDevice), ltoudpGroup = given(ltoudpGroup)
        let aurp = given(aurp)
        let lowerTx = given(transport)?.lowercased()
        let named = interface.flatMap(network(ofInterface:))

        let asked: String? = switch lowerTx {
        case "ethertalk", "appletalk": "ethertalk"
        case "ltoudp", "aurp", "tashtalk": lowerTx
        default: (ltoudp || ltoudpGroup != nil || ltoudpPort != nil) && aurp == nil && serialDevice == nil ? "ltoudp" : nil
        }
        if let interface, let named, let asked, named != asked {
            throw ServiceFactoryError.transportCreationFailed(
                "The interface '\(interface)' belongs to \(named), but \(asked) was asked for."
            )
        }

        if let peer = aurp ?? (named == "aurp" || lowerTx == "aurp" ? interface ?? "" : nil) {
            guard let parsed = AURPConstants.parseSpec(peer) else {
                throw ServiceFactoryError.transportCreationFailed(
                    "Invalid AURP peer specification '\(peer)'. Expected host[:port]."
                )
            }
            return .aurp(peerHost: parsed.peerHost, peerPort: parsed.peerPort, localPort: aurpLocalPort ?? parsed.localPort)
        }
        if serialDevice != nil
            || lowerTx == "tashtalk"
            || named == "tashtalk" {
            let rawDev = serialDevice ?? interface ?? TashTalkConstants.autoDeviceToken
            let devPath = TashTalkConstants.isAutoSpec(rawDev)
                ? TashTalkConstants.autoDeviceToken
                : (TashTalkConstants.parseSpec(rawDev) ?? rawDev)
            return .tashTalk(device: devPath)
        }
        if ltoudp
            || ltoudpGroup != nil
            || ltoudpPort != nil
            || lowerTx == "ltoudp"
            || named == "ltoudp" {
            // The interface may be a bare group too. An Ethernet interface such as "en0" names no group.
            let interfaceGroup = interface.flatMap { name in
                let address = String(name.prefix { $0 != ":" })
                return named == "ltoudp" || LToUDPConstants.parseSpec(address) != nil ? name : nil
            }
            guard ltoudpPort != 0 else {
                throw ServiceFactoryError.transportCreationFailed("The LToUDP port must be between 1 and 65535.")
            }
            guard let rawSpec = ltoudpGroup ?? interfaceGroup else {
                return .ltoUDP(port: ltoudpPort ?? LToUDPConstants.defaultPort)
            }
            guard let parsed = LToUDPConstants.parseSpec(rawSpec) else {
                throw ServiceFactoryError.transportCreationFailed(
                    "Invalid LToUDP group '\(rawSpec)'. Expected group[:port], for example \(LToUDPConstants.defaultMulticastGroup):\(LToUDPConstants.defaultPort)."
                )
            }
            guard let ltoudpPort else { return .ltoUDP(group: parsed.group, port: parsed.port) }
            let hasPrefix = rawSpec.lowercased().hasPrefix(LToUDPConstants.interfacePrefix)
            guard !rawSpec.dropFirst(hasPrefix ? LToUDPConstants.interfacePrefix.count : 0).contains(":") else {
                throw ServiceFactoryError.transportCreationFailed(
                    "The LToUDP port was given twice, in '\(rawSpec)' and as \(ltoudpPort)."
                )
            }
            return .ltoUDP(group: parsed.group, port: ltoudpPort)
        }

        return .etherTalk(interface: interface ?? NetworkInterfaces.defaultEthernetInterface())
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
        guard let interface = transport.appleTalkInterface else {
            throw ServiceFactoryError.discoveryNotSupported
        }
        let io: any AppleTalkDatagramIO
        switch transport {
        case .tcp:
            throw ServiceFactoryError.discoveryNotSupported

        case .etherTalk where PeerAppleTalkNode.isPeerInterface(interface):
            io = try PeerAppleTalkNode.openSocket(preferring: replySocket, interface: interface)

        case .etherTalk:
            if mode == .xpc {
                #if os(macOS)
                io = XPCDDPDatagramIO(socket: replySocket)
                #else
                throw ServiceFactoryError.transportCreationFailed("--mode xpc is only supported on macOS")
                #endif
            } else {
                io = LocalAppleTalkService()
            }

        case .ltoUDP(let group, let port):
            io = LToUDPService(group: group, port: port, isServerNode: isServerNode, preferredNode: preferredNode)

        case .aurp(let peerHost, let peerPort, let localPort):
            io = AURPTunnelService(peerHost: peerHost, peerPort: peerPort, localPort: localPort)

        case .tashTalk(let device):
            io = TashTalkService(devicePath: device, isServerNode: isServerNode, preferredNode: preferredNode)
        }

        var openSpec = interface
        if case .etherTalk = transport, let receiveInterface, !receiveInterface.isEmpty {
            openSpec += ",\(receiveInterface)"
        }
        return ConstructedAppleTalkIO(
            io: io,
            interface: interface,
            openSpec: openSpec,
            localEtherTalk: io as? LocalAppleTalkService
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

    /// Opens `transport` and makes sure that this computer has an address on it.
    ///
    /// LToUDP, TashTalk and AURP find an address while opening. On EtherTalk this takes a random
    /// node in the startup network range (*Inside AppleTalk, 2nd Ed.* Ch. 4, "AppleTalk Node ID
    /// Assignment").
    /// - Returns: The open transport, which the caller closes, and the address with the socket for replies.
    public static func openNode(
        transport: NetworkTransport,
        mode: RuntimeMode = .standalone,
        replySocket: UInt8,
        receiveInterface: String? = nil
    ) async throws -> (opened: OpenedAppleTalkIO, address: AppleTalkAddress) {
        let opened = try await open(
            transport: transport,
            mode: mode,
            replySocket: replySocket,
            receiveInterface: receiveInterface
        )
        if let addressing = opened.io as? any AppleTalkSelfAddressingIO,
           let own = await addressing.acquiredLocalAddress() {
            // The macOS helper can bind another socket than the one asked for. The others report 0.
            let socket = own.socket == 0 ? replySocket : own.socket
            return (opened, AppleTalkAddress(network: own.network, node: own.node, socket: socket))
        }
        let address = AppleTalkAddress(network: 65280, node: UInt8.random(in: 1...253), socket: replySocket)
        do {
            try await opened.io.setLocalAddress(network: address.network, node: address.node)
        } catch {
            await opened.io.close()
            throw error
        }
        return (opened, address)
    }
}

extension NetworkTransport {
    /// The interface name that services, settings and logs use for this transport, such as `"en0"`
    /// or `"ltoudp://239.192.76.84:1954"`. `nil` for TCP.
    public var appleTalkInterface: String? {
        switch self {
        case .tcp: nil
        case .etherTalk(let interface): interface
        case .ltoUDP(let group, let port): LToUDPConstants.interfaceString(group: group, port: port)
        case .aurp(let host, let port, let localPort):
            AURPConstants.interfaceString(peerHost: host, peerPort: port, localPort: localPort)
        case .tashTalk(let device): TashTalkConstants.interfaceString(device: device)
        }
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
        guard transport.supportsDiscovery else {
            throw ServiceFactoryError.discoveryNotSupported
        }

        let opened = try await AppleTalkDatagramOpener.open(
            transport: transport,
            mode: mode,
            replySocket: 0x20,
            receiveInterface: receiveInterface,
            promiscuous: true
        )

        do {
            // Phase 2 startup: acquire provisional address, probe for A-ROUTER, and re-acquire in THIS-NET-RANGE.
            let (localAddress, discovery) = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
                interface: opened.interface,
                io: opened.io,
                replySocket: 0x20,
                fetchZoneList: false,
                probeTimeout: .milliseconds(350)
            )

            let tuples = try await AppleTalkZoneDiscovery.nbpLookup(
                io: opened.io,
                localAddress: localAddress,
                replySocket: 0x20,
                router: discovery.router,
                object: objectName ?? "=",
                type: "AFPServer",
                zone: zone ?? "*",
                timeout: .milliseconds(max(200, Int((timeout * 1000.0).rounded()))),
                retryInterval: .seconds(1)
            )

            await opened.io.close()
            return tuples.map { tuple in
                AppleTalkServer(
                    object: tuple.object,
                    type: tuple.type,
                    zone: tuple.zone,
                    address: "\(tuple.network).\(tuple.node).\(tuple.socket)",
                    tcpAddresses: [],
                    interface: opened.interface
                )
            }
        } catch {
            await opened.io.close()
            throw error
        }
    }

    func watchServers(transport: NetworkTransport) -> AsyncThrowingStream<[AppleTalkServer], any Error> {
        AsyncThrowingStream { continuation in
            guard mode == .standalone else {
                continuation.finish(throwing: ServiceFactoryError.watchNotSupported)
                return
            }
            let task = Task {
                var openIO: (any AppleTalkDatagramIO)?
                do {
                    guard transport.supportsDiscovery else {
                        continuation.finish(throwing: ServiceFactoryError.discoveryNotSupported)
                        return
                    }

                    let opened = try await AppleTalkDatagramOpener.open(
                        transport: transport,
                        mode: mode,
                        replySocket: 0x20,
                        receiveInterface: receiveInterface,
                        promiscuous: true
                    )
                    openIO = opened.io

                    let (localAddress, discovery) = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
                        interface: opened.interface,
                        io: opened.io,
                        replySocket: 0x20,
                        fetchZoneList: false,
                        probeTimeout: .milliseconds(350)
                    )

                    let expirationSeconds: TimeInterval = 15.0
                    let queryIntervalSeconds: TimeInterval = 5.0
                    var discoveredServers: [String: (server: AppleTalkServer, lastSeen: Date)] = [:]
                    var transactionID: UInt8 = 1

                    let replyAddr = AppleTalkAddress(network: localAddress.network, node: localAddress.node, socket: 0x20)
                    let sendQuery: () async throws -> Void = {
                        let id = transactionID
                        transactionID = transactionID &+ 1
                        let packet: Data
                        let destinations: [AppleTalkAddress]
                        if let router = discovery.router {
                            packet = NBPBuilder.broadcastRequestPacket(
                                object: "=",
                                type: "AFPServer",
                                zone: router.effectiveNBPZone(for: "*"),
                                id: id,
                                address: replyAddr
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
                                address: replyAddr
                            )
                            destinations = [
                                AppleTalkAddress(network: 0, node: 0xFF, socket: NBPConstants.nisSocket),
                                AppleTalkAddress(network: localAddress.network, node: 0xFF, socket: NBPConstants.nisSocket),
                            ]
                        }
                        for dest in destinations {
                            try await opened.io.sendDDP(
                                destination: dest,
                                sourceSocket: 0x20,
                                protocolType: DDPConstants.protocolNBP,
                                payload: packet
                            )
                        }
                    }

                    try await sendQuery()
                    var lastQueryTime = Date()

                    while !Task.isCancelled {
                        var listChanged = false

                        if let datagram = try await opened.io.readDDP() {
                            if datagram.protocolType == DDPConstants.protocolNBP,
                               datagram.destinationSocket == 0x20 {
                                let tuples = NBPParser.parseLookupReply(datagram.payload)
                                for tuple in tuples {
                                    let server = AppleTalkServer(
                                        object: tuple.object,
                                        type: tuple.type,
                                        zone: tuple.zone,
                                        address: "\(tuple.network).\(tuple.node).\(tuple.socket)",
                                        tcpAddresses: [],
                                        interface: opened.interface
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

                    await opened.io.close()
                    continuation.finish()
                } catch {
                    await openIO?.close()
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
        if let interface = transport.appleTalkInterface, PeerAppleTalkNode.isPeerInterface(interface) {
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
