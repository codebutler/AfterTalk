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
}

/// Hosts one or more virtual classic AppleTalk printers simultaneously over a single
/// ``AppleTalkNode``, a single shared standalone ``AppleTalkDatagramIO``, or a
/// per-socket ``AppleTalkDatagramIO`` factory (for macOS `XPCDDPDatagramIO`).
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
    private enum Mode {
        case node(AppleTalkNode)
        case sharedIO(io: any AppleTalkDatagramIO, interface: String, preferredAddress: AppleTalkAddress?, ownsIO: Bool)
        case perSocketFactory(interface: String, makeIO: @Sendable (UInt8) -> any AppleTalkDatagramIO)
    }

    /// Virtual printer configurations hosted by this server.
    public let configurations: [PAPServerConfiguration]
    private let mode: Mode
    private let onJobReceived: (@Sendable (PAPReceivedJob) async -> Void)?

    private var servers: [PAPServer] = []
    private var grayShareServers: [GrayShareServer] = []
    private var boundPrinters: [PAPBoundPrinter] = []

    // Shared-IO multiplexing state
    private var sharedMux: PAPSocketMux?
    private var sharedNodeAddress: AppleTalkAddress?
    private var learnedLocalZone: String?
    private var readerTask: Task<Void, Never>?
    private var isRunning = false

    /// Host multiple virtual printers on a shared ``AppleTalkNode`` (each printer opens its
    /// own SLS socket and registers its NBP name(s) on the node's NIS).
    public init(
        node: AppleTalkNode,
        configurations: [PAPServerConfiguration],
        onJobReceived: (@Sendable (PAPReceivedJob) async -> Void)? = nil
    ) {
        self.mode = .node(node)
        self.configurations = Self.deduplicateSockets(configurations)
        self.onJobReceived = onJobReceived
    }

    /// Host multiple virtual printers over a single standalone ``AppleTalkDatagramIO``
    /// (`LocalAppleTalkService`, `LToUDPService`, `TashTalkService`, `AURPTunnelService`).
    ///
    /// Acquires one AppleTalk `(network, node)` address once, handles NBP lookups across all
    /// configured printers, and demultiplexes DDP packets by destination socket to each printer's
    /// SLS and per-connection `Rs` sockets.
    public init(
        io: any AppleTalkDatagramIO,
        interface: String,
        localAddress: AppleTalkAddress? = nil,
        ownsIO: Bool = true,
        configurations: [PAPServerConfiguration],
        onJobReceived: (@Sendable (PAPReceivedJob) async -> Void)? = nil
    ) {
        self.mode = .sharedIO(io: io, interface: interface, preferredAddress: localAddress, ownsIO: ownsIO)
        self.configurations = Self.deduplicateSockets(configurations)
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
        self.mode = .perSocketFactory(interface: interface, makeIO: makeIO)
        self.configurations = Self.deduplicateSockets(configurations)
        self.onJobReceived = onJobReceived
    }

    /// Bound printer endpoints once started.
    public var listeningPrinters: [PAPBoundPrinter] { boundPrinters }

    private var isStarting = false
    private var lifecycleGeneration: UInt64 = 0

    /// Start all configured virtual AppleTalk printers (PAP + ADSP GrayShare) and return their bound addresses.
    @discardableResult
    public func start() async throws -> [PAPBoundPrinter] {
        guard !isRunning else { return boundPrinters }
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

        var startedServers: [PAPServer] = []
        var startedGrayShare: [GrayShareServer] = []
        var startedBounds: [PAPBoundPrinter] = []
        let grayShareCallback: (@Sendable (GrayShareSpoolJob) async -> Void)?
        if let cb = self.onJobReceived {
            grayShareCallback = { spoolJob in
                await cb(spoolJob.asReceivedPrintJob())
            }
        } else {
            grayShareCallback = nil
        }

        do {
            switch mode {
            case .node(let node):
                for config in configurations {
                    if config.printerType.transport == .adspGrayShare {
                        let gsConfig = GrayShareServerConfiguration(from: config)
                        let gs = GrayShareServer(
                            node: node,
                            configuration: gsConfig,
                            onJobReceived: grayShareCallback
                        )
                        let addr = try await gs.start()
                        startedGrayShare.append(gs)
                        startedBounds.append(PAPBoundPrinter(
                            printerType: config.printerType,
                            printerName: config.printerName,
                            nbpType: config.nbpType,
                            address: addr
                        ))
                    } else {
                        let srv = PAPServer(node: node, configuration: config, onJobReceived: onJobReceived)
                        let addr = try await srv.start()
                        startedServers.append(srv)
                        startedBounds.append(PAPBoundPrinter(
                            printerType: config.printerType,
                            printerName: config.printerName,
                            nbpType: config.nbpType,
                            address: addr
                        ))
                    }
                }

            case .perSocketFactory(let interface, let makeIO):
                for config in configurations {
                    let io = makeIO(config.slsSocket)
                    if config.printerType.transport == .adspGrayShare {
                        let gsConfig = GrayShareServerConfiguration(from: config)
                        let gs = GrayShareServer(
                            io: io,
                            interface: interface,
                            ownsIO: true,
                            configuration: gsConfig,
                            onJobReceived: grayShareCallback
                        )
                        let addr = try await gs.start()
                        startedGrayShare.append(gs)
                        startedBounds.append(PAPBoundPrinter(
                            printerType: config.printerType,
                            printerName: config.printerName,
                            nbpType: config.nbpType,
                            address: addr
                        ))
                    } else {
                        let srv = PAPServer(
                            io: io,
                            interface: interface,
                            ownsIO: true,
                            configuration: config,
                            onJobReceived: onJobReceived
                        )
                        let addr = try await srv.start()
                        startedServers.append(srv)
                        startedBounds.append(PAPBoundPrinter(
                            printerType: config.printerType,
                            printerName: config.printerName,
                            nbpType: config.nbpType,
                            address: addr
                        ))
                    }
                }

            case .sharedIO(let io, let interface, let preferredAddress, let ownsIO):
                if ownsIO {
                    try await io.open(interface: interface, promiscuous: true)
                }
                let acquired: AppleTalkAddress
                if let preferred = preferredAddress {
                    try await io.setLocalAddress(network: preferred.network, node: preferred.node)
                    acquired = preferred
                } else {
                    let probeSocket = configurations.first?.slsSocket ?? PAPConstants.defaultSLSSocket
                    let (addr, discovery) = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
                        interface: interface,
                        io: io,
                        replySocket: probeSocket,
                        fetchZoneList: false,
                        probeTimeout: .milliseconds(350)
                    )
                    acquired = addr
                    self.learnedLocalZone = discovery.myZone
                }

                let mux = PAPSocketMux(io: io)
                self.sharedMux = mux
                self.sharedNodeAddress = acquired

                // Bind every printer's listening socket in the shared multiplexer before starting the reader loop.
                for config in configurations {
                    let listenAddr = AppleTalkAddress(
                        network: acquired.network,
                        node: acquired.node,
                        socket: config.slsSocket
                    )
                    let socketIO = mux.bindFixedSocket(config.slsSocket)
                    if config.printerType.transport == .adspGrayShare {
                        let gsConfig = GrayShareServerConfiguration(from: config)
                        let gs = GrayShareServer(
                            multiplexedListenerIO: socketIO,
                            listenerAddress: listenAddr,
                            configuration: gsConfig,
                            onJobReceived: grayShareCallback
                        )
                        let boundAddr = try await gs.start()
                        startedGrayShare.append(gs)
                        startedBounds.append(PAPBoundPrinter(
                            printerType: config.printerType,
                            printerName: config.printerName,
                            nbpType: config.nbpType,
                            address: boundAddr
                        ))
                    } else {
                        let srv = PAPServer(
                            multiplexedSLSIO: socketIO,
                            slsAddress: listenAddr,
                            sharedMux: mux,
                            configuration: config,
                            onJobReceived: onJobReceived
                        )
                        let boundAddr = try await srv.start()
                        startedServers.append(srv)
                        startedBounds.append(PAPBoundPrinter(
                            printerType: config.printerType,
                            printerName: config.printerName,
                            nbpType: config.nbpType,
                            address: boundAddr
                        ))
                    }
                }

                guard lifecycleGeneration == gen else {
                    throw CancellationError()
                }
                isRunning = true
                self.servers = startedServers
                self.grayShareServers = startedGrayShare
                self.boundPrinters = startedBounds

                readerTask = Task { [weak self] in
                    guard let self else { return }
                    await self.runSharedReaderLoop(io: io, nodeAddr: acquired, mux: mux)
                }
                multiPAPLogger.info("PAPMultiPrinterServer started \(startedBounds.count) virtual printer(s) on \(acquired.network).\(acquired.node)")
                return startedBounds
            }
        } catch {
            for srv in startedServers {
                await srv.stop()
            }
            for gs in startedGrayShare {
                await gs.stop()
            }
            sharedMux?.closeAll()
            sharedMux = nil
            if case .sharedIO(let io, _, _, let ownsIO) = mode, ownsIO {
                await io.close()
            }
            throw error
        }

        guard lifecycleGeneration == gen else {
            for srv in startedServers { await srv.stop() }
            for gs in startedGrayShare { await gs.stop() }
            throw CancellationError()
        }
        self.servers = startedServers
        self.grayShareServers = startedGrayShare
        self.boundPrinters = startedBounds
        isRunning = true
        multiPAPLogger.info("PAPMultiPrinterServer started \(startedBounds.count) virtual printer(s)")
        return startedBounds
    }

    /// Stop all hosted virtual printers and release shared I/O resources.
    public func stop() async {
        lifecycleGeneration &+= 1
        isStarting = false
        guard isRunning || !servers.isEmpty || !grayShareServers.isEmpty || sharedMux != nil else { return }
        isRunning = false

        readerTask?.cancel()
        readerTask = nil

        let currentServers = servers
        let currentGrayShare = grayShareServers
        servers.removeAll()
        grayShareServers.removeAll()
        boundPrinters.removeAll()
        for srv in currentServers {
            await srv.stop()
        }
        for gs in currentGrayShare {
            await gs.stop()
        }

        sharedMux?.closeAll()
        sharedMux = nil
        sharedNodeAddress = nil

        if case .sharedIO(let io, _, _, let ownsIO) = mode, ownsIO {
            await io.close()
        }
    }

    // MARK: - Shared-IO Reader & Multi-Printer NBP Responder

    private func runSharedReaderLoop(
        io: any AppleTalkDatagramIO,
        nodeAddr: AppleTalkAddress,
        mux: PAPSocketMux
    ) async {
        while !Task.isCancelled && isRunning {
            do {
                if let datagram = try await io.readDDP() {
                    await handleSharedDatagram(datagram, io: io, nodeAddr: nodeAddr, mux: mux)
                } else {
                    try await Task.sleep(for: .milliseconds(5))
                }
            } catch is CancellationError {
                break
            } catch AppleTalkIOError.deviceClosed {
                break
            } catch {
                if isRunning {
                    multiPAPLogger.debug("PAPMultiPrinterServer read error: \(error)")
                    try? await Task.sleep(for: .milliseconds(10))
                }
            }
        }
    }

    private func handleSharedDatagram(
        _ datagram: AppleTalkDatagram,
        io: any AppleTalkDatagramIO,
        nodeAddr: AppleTalkAddress,
        mux: PAPSocketMux
    ) async {
        let isNBPLookupForLocalNet = datagram.destinationNode == 0x00
            && (datagram.destinationNet == nodeAddr.network || datagram.destinationNet == 0)
            && datagram.protocolType == DDPConstants.protocolNBP
            && datagram.destinationSocket == NBPConstants.nisSocket
        let isForUs = datagram.destinationNode == nodeAddr.node
            || datagram.destinationNode == 0xFF
            || isNBPLookupForLocalNet
        guard isForUs else { return }

        let isOwnEcho = datagram.sourceNode == nodeAddr.node
            && (datagram.sourceNet == nodeAddr.network || datagram.sourceNet == 0)
        if isOwnEcho { return }

        if datagram.protocolType == DDPConstants.protocolNBP,
           datagram.destinationSocket == NBPConstants.nisSocket {
            await io.answerNBPLookup(
                datagram, at: nodeAddr, localZone: learnedLocalZone,
                names: configurations.flatMap { $0.nbpNames(socket: $0.slsSocket) }
            )
            return
        }

        _ = mux.route(datagram)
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
