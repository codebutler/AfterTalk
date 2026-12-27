// TransportOpener.swift
// AFPSession
//
// Unified AppleTalkDatagramIO opener and ServiceFactory implementations
// (standalone direct network access and macOS XPC AfterTalkHelper daemon),
// shared across AfterTalkCLI, AfterTalkGUI, and AfterTalkMCP.

#if !os(WASI)
import Foundation
public import AppleTalkCore
public import AFPProtocol
public import Shared
import Logging

private let transportOpenerLogger = Logger(label: "com.codebutler.aftertalk.transport")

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
    /// Resolves common CLI/GUI AppleTalk transport flags (`--interface`, `--ltoudp`,
    /// `--ltoudp-group`, `--aurp`, `--serial-device`, `--transport`) into a canonical
    /// ``NetworkTransport``.
    public static func resolveTransport(
        interface: String? = nil,
        ltoudp: Bool = false,
        ltoudpGroup: String? = nil,
        aurp: String? = nil,
        aurpLocalPort: UInt16 = AURPConstants.defaultPort,
        serialDevice: String? = nil,
        transport: String? = nil
    ) throws -> NetworkTransport {
        let lowerTx = transport?.lowercased()

        if let aurpSpec = aurp, let parsed = AURPConstants.parseSpec(aurpSpec) {
            return .aurp(peerHost: parsed.peerHost, peerPort: parsed.peerPort, localPort: aurpLocalPort)
        }
        if let iface = interface, iface.lowercased().hasPrefix(AURPConstants.interfacePrefix) {
            guard let parsed = AURPConstants.parseSpec(iface) else {
                throw ServiceFactoryError.transportCreationFailed(
                    "Invalid AURP peer specification '\(iface)'. Expected aurp://host[:port]."
                )
            }
            return .aurp(peerHost: parsed.peerHost, peerPort: parsed.peerPort, localPort: parsed.localPort)
        }
        if lowerTx == "aurp" {
            let rawSpec = interface ?? ""
            guard let parsed = AURPConstants.parseSpec(rawSpec) else {
                throw ServiceFactoryError.transportCreationFailed(
                    "Invalid AURP peer specification '\(rawSpec)'. Expected aurp://host[:port]."
                )
            }
            return .aurp(peerHost: parsed.peerHost, peerPort: parsed.peerPort, localPort: parsed.localPort)
        }
        if serialDevice != nil
            || lowerTx == "tashtalk"
            || (interface.map { TashTalkConstants.isTashTalkInterface($0) } ?? false) {
            let rawDev = serialDevice ?? interface ?? SerialPortDiscovery.availableDevices().first?.path ?? ""
            let devPath = TashTalkConstants.parseSpec(rawDev) ?? rawDev.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !devPath.isEmpty else {
                throw ServiceFactoryError.transportCreationFailed(
                    "A serial device path (e.g. /dev/cu.usbserial-...) is required for TashTalk."
                )
            }
            return .tashTalk(device: devPath)
        }
        if ltoudp
            || ltoudpGroup != nil
            || lowerTx == "ltoudp"
            || (interface.map {
                let lower = $0.lowercased()
                return lower == "ltoudp" || lower.hasPrefix(LToUDPConstants.interfacePrefix)
            } ?? false) {
            let rawSpec: String?
            if let explicit = ltoudpGroup {
                rawSpec = explicit
            } else if let iface = interface, iface.lowercased() != "ltoudp" {
                rawSpec = iface
            } else {
                rawSpec = nil
            }
            let parsed = rawSpec.flatMap { LToUDPConstants.parseSpec($0) }
            let group = parsed?.group ?? LToUDPConstants.defaultMulticastGroup
            let port = parsed?.port ?? LToUDPConstants.defaultPort
            return .ltoUDP(group: group, port: port)
        }

        let resolvedIface: String
        if let explicit = interface, !explicit.isEmpty {
            resolvedIface = explicit
        } else {
            resolvedIface = NetworkInterfaces.defaultEthernetInterface()
        }
        return .etherTalk(interface: resolvedIface)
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
        let interface: String
        let io: any AppleTalkDatagramIO
        var localEther: LocalAppleTalkService? = nil
        var isEtherTalk = false

        switch transport {
        case .tcp:
            throw ServiceFactoryError.discoveryNotSupported

        case .etherTalk(let iface):
            isEtherTalk = true
            interface = iface
            #if os(macOS)
            if mode == .xpc {
                io = XPCDDPDatagramIO(socket: replySocket)
            } else {
                let svc = LocalAppleTalkService()
                io = svc
                localEther = svc
            }
            #else
            if mode == .xpc {
                throw ServiceFactoryError.transportCreationFailed("--mode xpc is only supported on macOS")
            }
            let svc = LocalAppleTalkService()
            io = svc
            localEther = svc
            #endif

        case .ltoUDP(let group, let port):
            interface = LToUDPConstants.interfaceString(group: group, port: port)
            io = LToUDPService(group: group, port: port, isServerNode: isServerNode, preferredNode: preferredNode)

        case .aurp(let peerHost, let peerPort, let localPort):
            interface = AURPConstants.interfaceString(peerHost: peerHost, peerPort: peerPort, localPort: localPort)
            io = AURPTunnelService(peerHost: peerHost, peerPort: peerPort, localPort: localPort)

        case .tashTalk(let device):
            interface = TashTalkConstants.interfaceString(device: device)
            io = TashTalkService(devicePath: device, isServerNode: isServerNode, preferredNode: preferredNode)
        }

        let openSpec: String
        if isEtherTalk, let rx = receiveInterface, !rx.isEmpty {
            openSpec = "\(interface),\(rx)"
        } else {
            openSpec = interface
        }

        return ConstructedAppleTalkIO(
            io: io,
            interface: interface,
            openSpec: openSpec,
            localEtherTalk: localEther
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
}

/// Factory function to create the shared ``ServiceFactory`` implementation for `mode`.
public func makeServiceFactory(mode: RuntimeMode, receiveInterface: String? = nil) throws -> any ServiceFactory {
    switch mode {
    case .standalone:
        return StandaloneServiceFactory(receiveInterface: receiveInterface)
    case .xpc:
        #if os(macOS)
        return XPCServiceFactory()
        #else
        throw ServiceFactoryError.transportCreationFailed("--mode xpc is only supported on macOS")
        #endif
    }
}

// MARK: - StandaloneServiceFactory

/// ``ServiceFactory`` implementation for direct network access (BPF / `AF_PACKET` / UDP / serial / TCP).
public struct StandaloneServiceFactory: ServiceFactory, Sendable {
    private let receiveInterface: String?

    public init(receiveInterface: String? = nil) {
        self.receiveInterface = receiveInterface
    }

    public func discoverServers(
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
            mode: .standalone,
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

    public func watchServers(transport: NetworkTransport) -> AsyncThrowingStream<[AppleTalkServer], any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    guard transport.supportsDiscovery else {
                        continuation.finish(throwing: ServiceFactoryError.discoveryNotSupported)
                        return
                    }

                    let opened = try await AppleTalkDatagramOpener.open(
                        transport: transport,
                        mode: .standalone,
                        replySocket: 0x20,
                        receiveInterface: receiveInterface,
                        promiscuous: true
                    )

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
                    continuation.finish(throwing: error)
                }
            }

            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    public func createTransport(
        transport: NetworkTransport,
        serverAddress: AppleTalkAddress?,
        localNode: UInt8?
    ) -> any AFPTransport {
        switch transport {
        case .tcp(let host, let port):
            let frameTransport = NIODSIFrameTransport(host: host, port: port)
            return DSITransport(frameTransport: frameTransport)

        case .etherTalk(let interface):
            guard let serverAddress else {
                fatalError("AppleTalk transport requires serverAddress")
            }
            let interfaceSpec = receiveInterface.map { "\(interface),\($0)" } ?? interface
            return AppleTalkTransport(
                interface: interfaceSpec,
                serverSLS: serverAddress,
                localNode: localNode ?? 1,
                ioFactory: { LocalAppleTalkService() }
            )

        case .ltoUDP(let group, let port):
            guard let serverAddress else {
                fatalError("LToUDP transport requires serverAddress")
            }
            let spec = LToUDPConstants.interfaceString(group: group, port: port)
            let preferredNode = localNode
            return AppleTalkTransport(
                interface: spec,
                serverSLS: serverAddress,
                localNode: localNode ?? 1,
                ioFactory: { LToUDPService(group: group, port: port, preferredNode: preferredNode) }
            )

        case .aurp(let peerHost, let peerPort, let localPort):
            guard let serverAddress else {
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
            guard let serverAddress else {
                fatalError("TashTalk transport requires serverAddress")
            }
            let spec = TashTalkConstants.interfaceString(device: device)
            let preferredNode = localNode
            return AppleTalkTransport(
                interface: spec,
                serverSLS: serverAddress,
                localNode: localNode ?? 1,
                ioFactory: { TashTalkService(devicePath: device, preferredNode: preferredNode) }
            )
        }
    }
}

// MARK: - XPCServiceFactory (macOS)

#if os(macOS)
/// ``ServiceFactory`` implementation communicating via the macOS `AfterTalkHelper` XPC LaunchDaemon.
public struct XPCServiceFactory: ServiceFactory, Sendable {
    public init() {}

    public func discoverServers(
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
            mode: .xpc,
            replySocket: 0x20,
            promiscuous: true
        )
        transportOpenerLogger.debug("Discovering servers via XPC on \(opened.interface)")

        do {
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

    public func watchServers(transport: NetworkTransport) -> AsyncThrowingStream<[AppleTalkServer], any Error> {
        AsyncThrowingStream { continuation in
            continuation.finish(throwing: ServiceFactoryError.watchNotSupported)
        }
    }

    public func createTransport(
        transport: NetworkTransport,
        serverAddress: AppleTalkAddress?,
        localNode: UInt8?
    ) -> any AFPTransport {
        switch transport {
        case .tcp(let host, let port):
            let frameTransport = XPCDSIFrameTransport(host: host, port: port)
            return DSITransport(frameTransport: frameTransport)

        case .etherTalk(let interface):
            guard let serverAddress else {
                fatalError("AppleTalk transport requires serverAddress")
            }
            return AppleTalkTransport(
                interface: interface,
                serverSLS: serverAddress,
                localNode: localNode ?? 1,
                ioFactory: { XPCDDPDatagramIO(socket: 0x20) }
            )

        case .ltoUDP(let group, let port):
            guard let serverAddress else {
                fatalError("LToUDP transport requires serverAddress")
            }
            let spec = LToUDPConstants.interfaceString(group: group, port: port)
            let preferredNode = localNode
            return AppleTalkTransport(
                interface: spec,
                serverSLS: serverAddress,
                localNode: localNode ?? 1,
                ioFactory: { LToUDPService(group: group, port: port, preferredNode: preferredNode) }
            )

        case .aurp(let peerHost, let peerPort, let localPort):
            guard let serverAddress else {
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
            guard let serverAddress else {
                fatalError("TashTalk transport requires serverAddress")
            }
            let spec = TashTalkConstants.interfaceString(device: device)
            let preferredNode = localNode
            return AppleTalkTransport(
                interface: spec,
                serverSLS: serverAddress,
                localNode: localNode ?? 1,
                ioFactory: { TashTalkService(devicePath: device, preferredNode: preferredNode) }
            )
        }
    }
}
#endif
#endif
