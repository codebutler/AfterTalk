// PAPMultiPrinterServer.swift
// PAPProtocol
//
// Simultaneous multi-printer AppleTalk PAP host enabling one node or standalone
// interface to advertise and serve multiple classic AppleTalk printers concurrently
// (e.g., LaserWriter + ImageWriter II + ImageWriter LQ + DeskWriter + StyleWriter)
// on distinct ATP/PAP Session Listening Sockets (SLS).
//
// Specification references:
// - Inside AppleTalk, Second Edition (1990), Chapter 10: Printer Access Protocol,
//   "PAP Services" (p. 10-4), "The Protocol" (pp. 10-5–10-6), `SLInit` / `SLClose`
//   (pp. 10-19–10-20): a single AppleTalk server node may host multiple independent
//   PAP servers by opening a distinct SLS socket and registering each server's NBP
//   entity name on its respective SLS.
// - Inside AppleTalk, Second Edition (1990), Chapter 7: Name Binding Protocol (NBP),
//   "NBP Packet Formats" (pp. 7-13–7-18): a single NIS (socket 2) may return multiple
//   matching `NBPTuple` records in `LkUp-Reply` packets (up to 15 tuples per DDP packet).

import Foundation
public import AppleTalkCore
import Logging

private let multiPAPLogger = Logger(label: "com.codebutler.aftertalk.pap.multi")

/// Bound endpoint descriptor returned by ``PAPMultiPrinterServer/start()``.
public struct PAPBoundPrinter: Sendable, Equatable {
    /// Printer emulation type.
    public let printerType: ClassicPrinterType
    /// NBP object name advertised on the network.
    public let printerName: String
    /// Canonical NBP entity type (e.g. `"LaserWriter"`, `"ImageWriter"`, `"LQ"`, `"DeskWriter"`, `"Color StyleWriter"`).
    public let nbpType: String
    /// Bound AppleTalk Session Listening Socket address (`net.node.slsSocket`).
    public let address: AppleTalkAddress

    public init(
        printerType: ClassicPrinterType,
        printerName: String,
        nbpType: String,
        address: AppleTalkAddress
    ) {
        self.printerType = printerType
        self.printerName = printerName
        self.nbpType = nbpType
        self.address = address
    }

    init(_ configuration: PAPServerConfiguration, address: AppleTalkAddress) {
        self.init(
            printerType: configuration.printerType, printerName: configuration.printerName,
            nbpType: configuration.nbpType, address: address
        )
    }
}

/// One kind of printer that ``PAPMultiPrinterServer`` runs: ``PAPServer`` or ``GrayShareServer``.
private protocol HostedPrinterServer: Actor {
    var listeningAddress: AppleTalkAddress? { get }
    func start() async throws -> AppleTalkAddress
    func stop() async
}

extension PAPServer: HostedPrinterServer {}
extension GrayShareServer: HostedPrinterServer {}

/// Hosts one or more virtual classic AppleTalk printers at the same time: on an ``AppleTalkNode``, on one
/// transport that they share through an ``AppleTalkSocketHost``, or on a transport for each (macOS
/// `XPCDDPDatagramIO`, which has a single socket).
///
/// Each configured virtual printer receives a distinct listening socket and independent
/// NBP registration(s):
/// - `.laserWriter`, `.imageWriterII`, `.imageWriterLQ`, and `.deskWriter` run over
///   ``PAPServer`` (ATP/DDP type 3; *Inside AppleTalk* Ch. 10).
/// - `.styleWriter` runs over ``GrayShareServer`` (ADSP/DDP type 7; `Printer Share` v1.1.3
///   `CODE 12`/`13`), advertising authentic spaceless NBP types `"ColorStyleWriter2400"`,
///   `"StyleWriter1200"`, and `"ColorStyleWriterPro"`.
///
/// All received print jobs are routed through the unified `onJobReceived` callback tagged
/// with the receiving printer's ``ClassicPrinterType``.
public actor PAPMultiPrinterServer {
    /// Where the printers get their sockets.
    private enum Link {
        /// From this node, on free sockets.
        case node(AppleTalkNode)
        /// From this host, on the configured sockets.
        case host(AppleTalkSocketHost)
        /// From this host, which runs without the printers too, on free sockets.
        case sharedHost(AppleTalkSocketHost)
        /// From a transport of their own.
        case perPrinter(interface: String, makeIO: @Sendable (UInt8) -> any AppleTalkDatagramIO)
    }

    /// Virtual printer configurations hosted by this server.
    public let configurations: [PAPServerConfiguration]
    private let link: Link
    private let onJobReceived: (@Sendable (PAPReceivedJob) async -> Void)?
    private var printers: [(configuration: PAPServerConfiguration, server: any HostedPrinterServer)] = []

    /// Host the printers on a shared ``AppleTalkNode``: each opens its own listening socket and registers
    /// its names on the node's NIS.
    public init(
        node: AppleTalkNode,
        configurations: [PAPServerConfiguration],
        onJobReceived: (@Sendable (PAPReceivedJob) async -> Void)? = nil
    ) {
        self.link = .node(node)
        self.configurations = Self.deduplicateSockets(configurations)
        self.onJobReceived = onJobReceived
    }

    /// Host the printers on a running host that other services use too. It goes on when the printers stop.
    public init(
        sharedHost: AppleTalkSocketHost,
        configurations: [PAPServerConfiguration],
        onJobReceived: (@Sendable (PAPReceivedJob) async -> Void)? = nil
    ) {
        self.link = .sharedHost(sharedHost)
        self.configurations = Self.deduplicateSockets(configurations)
        self.onJobReceived = onJobReceived
    }

    /// Offers the printers to connected peers whenever there is a node on the links to them in `slot`, until
    /// the task is cancelled. Which peers may use them is up to each peer's Printing permission
    /// (`docs/P2P_PROTOCOL.md` §7.2).
    public static func servePeers(
        through slot: AppleTalkHostSlot = PeerAppleTalkNode.slot,
        configurations: [PAPServerConfiguration],
        onJobReceived: @escaping @Sendable (PAPReceivedJob) async -> Void
    ) async {
        guard !configurations.isEmpty else { return }
        var running: PAPMultiPrinterServer?
        for await host in slot.hosts() {
            await running?.stop()
            running = nil
            guard let host else { continue }
            let server = PAPMultiPrinterServer(
                sharedHost: host, configurations: configurations, onJobReceived: onJobReceived
            )
            do {
                try await server.start()
                running = server
            } catch {
                multiPAPLogger.warning("The printers cannot be offered to peers: \(error)")
            }
        }
        await running?.stop()
    }

    /// Host the printers on one transport (`LocalAppleTalkService`, `LToUDPService`, `TashTalkService`,
    /// `AURPTunnelService`), as one AppleTalk node.
    /// - Parameters:
    ///   - localAddress: Use this address instead of acquiring one.
    ///   - ownsIO: Open and close `io` with the server. Otherwise it is open already.
    public init(
        io: any AppleTalkDatagramIO,
        interface: String,
        localAddress: AppleTalkAddress? = nil,
        ownsIO: Bool = true,
        configurations: [PAPServerConfiguration],
        onJobReceived: (@Sendable (PAPReceivedJob) async -> Void)? = nil
    ) {
        let configurations = Self.deduplicateSockets(configurations)
        var options = AppleTalkSocketHost.Options(ownsTransport: ownsIO, address: localAddress)
        options.probeSocket = configurations.first?.slsSocket ?? PAPConstants.defaultSLSSocket
        self.link = .host(AppleTalkSocketHost(io: io, interface: interface, options: options))
        self.configurations = configurations
        self.onJobReceived = onJobReceived
    }

    /// Host multiple virtual printers where each SLS requires its own ``AppleTalkDatagramIO``
    /// instance (e.g., macOS `XPCDDPDatagramIO(socket:)` via `AfterTalkHelper`).
    public init(
        interface: String,
        configurations: [PAPServerConfiguration],
        makeIO: @escaping @Sendable (UInt8) -> any AppleTalkDatagramIO,
        onJobReceived: (@Sendable (PAPReceivedJob) async -> Void)? = nil
    ) {
        self.link = .perPrinter(interface: interface, makeIO: makeIO)
        self.configurations = Self.deduplicateSockets(configurations)
        self.onJobReceived = onJobReceived
    }

    /// The printers that are running, with their addresses now. These change when the transport learns
    /// its network number.
    public var listeningPrinters: [PAPBoundPrinter] {
        get async {
            var bound: [PAPBoundPrinter] = []
            for (configuration, server) in printers {
                guard let address = await server.listeningAddress else { continue }
                bound.append(PAPBoundPrinter(configuration, address: address))
            }
            return bound
        }
    }

    private var isRunning = false
    private var isStarting = false
    private var lifecycleGeneration: UInt64 = 0

    /// Start all configured virtual AppleTalk printers (PAP + ADSP GrayShare) and return their bound addresses.
    /// If one of them cannot start, none does.
    @discardableResult
    public func start() async throws -> [PAPBoundPrinter] {
        guard !isRunning else { return await listeningPrinters }
        guard !isStarting else { throw PAPError.alreadyConnected }
        guard !configurations.isEmpty else { return [] }
        isStarting = true
        lifecycleGeneration &+= 1
        let gen = lifecycleGeneration
        defer {
            if lifecycleGeneration == gen {
                isStarting = false
            }
        }

        if case .host(let host) = link { try await host.start() }
        // After a `stop()` meanwhile, the host is stopped already and may be in use by a later start.
        guard lifecycleGeneration == gen else { throw CancellationError() }

        var started: [(configuration: PAPServerConfiguration, server: any HostedPrinterServer)] = []
        var bound: [PAPBoundPrinter] = []
        do {
            for configuration in configurations {
                let server = makeServer(configuration)
                bound.append(PAPBoundPrinter(configuration, address: try await server.start()))
                started.append((configuration, server))
                guard lifecycleGeneration == gen else { throw CancellationError() }
            }
        } catch {
            for (_, server) in started { await server.stop() }
            if lifecycleGeneration == gen, case .host(let host) = link { await host.stop() }
            throw error
        }

        printers = started
        isRunning = true
        multiPAPLogger.info("PAPMultiPrinterServer started \(bound.count) virtual printer(s)")
        return bound
    }

    private func makeServer(_ configuration: PAPServerConfiguration) -> any HostedPrinterServer {
        if configuration.printerType.transport == .adspGrayShare {
            let grayShare = GrayShareServerConfiguration(from: configuration)
            let onJob = onJobReceived.map { deliver in
                { @Sendable (job: GrayShareSpoolJob) async in await deliver(job.asReceivedPrintJob()) }
            }
            return switch link {
            case .node(let node):
                GrayShareServer(node: node, configuration: grayShare, onJobReceived: onJob)
            case .host(let host):
                GrayShareServer(
                    source: host, listeningSocket: configuration.slsSocket, configuration: grayShare, onJobReceived: onJob
                )
            case .sharedHost(let host):
                GrayShareServer(
                    source: host.printerSockets, listeningSocket: nil, configuration: grayShare, onJobReceived: onJob
                )
            case .perPrinter(let interface, let makeIO):
                GrayShareServer(
                    io: makeIO(configuration.slsSocket), interface: interface, configuration: grayShare, onJobReceived: onJob
                )
            }
        }
        return switch link {
        case .node(let node):
            PAPServer(node: node, configuration: configuration, onJobReceived: onJobReceived)
        case .host(let host):
            PAPServer(
                source: host, listeningSocket: configuration.slsSocket,
                configuration: configuration, onJobReceived: onJobReceived
            )
        case .sharedHost(let host):
            PAPServer(
                source: host.printerSockets, listeningSocket: nil,
                configuration: configuration, onJobReceived: onJobReceived
            )
        case .perPrinter(let interface, let makeIO):
            PAPServer(
                io: makeIO(configuration.slsSocket), interface: interface,
                configuration: configuration, onJobReceived: onJobReceived
            )
        }
    }

    /// Stop all hosted virtual printers and release what they used.
    public func stop() async {
        lifecycleGeneration &+= 1
        isStarting = false
        isRunning = false

        let current = printers
        printers.removeAll()
        // The host goes on until the servers have closed their connections over it.
        for (_, server) in current { await server.stop() }
        if case .host(let host) = link { await host.stop() }
    }

    /// Ensure every configuration in `configs` has a unique SLS socket number in `128...254`.
    private static func deduplicateSockets(_ configs: [PAPServerConfiguration]) -> [PAPServerConfiguration] {
        var used: Set<UInt8> = []
        var nextCandidate: UInt8 = 251
        return configs.map { cfg in
            var copy = cfg
            if used.contains(copy.slsSocket) || copy.slsSocket < 128 || copy.slsSocket == 255 {
                while used.contains(nextCandidate) || nextCandidate < 128 || nextCandidate == 255 {
                    nextCandidate = nextCandidate <= 128 ? 254 : (nextCandidate - 1)
                }
                copy.slsSocket = nextCandidate
            }
            used.insert(copy.slsSocket)
            return copy
        }
    }
}
