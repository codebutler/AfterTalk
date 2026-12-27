// ARAPTransport.swift
// ARAPServer
//
// Native macOS & Linux transports and high-level `ARAPServer` coordinator:
// - `SerialARAPListener`: reuses `POSIXSerialPort` from `AppleTalkCore` for
//   USB-to-serial null-modem cables and real Hayes/V.34 modems (`/dev/cu.*`, `/dev/ttyUSB*`).
// - `TCPARAPListener`: SwiftNIO TCP listener (e.g. port 2323) for WiModem232
//   and Classic Mac emulator serial-over-TCP bridges (SheepShaver, Basilisk II, Mini vMac).
// - `ARAPServer`: coordinates serial and/or TCP listeners, `ARAPRouterPort`,
//   optional attached or standalone `AppleTalkRouter`, and live snapshots.
//
// Excluded on WASI (`#if !os(WASI)`) so wire codecs, MNP4 framing, AT modem
// responder, `ARAPSession`, and `ARAPRouterPort` remain 100% WASI-compatible.

#if !os(WASI)

public import Foundation
import Logging
import NIOCore
import NIOPosix
public import AppleTalkCore
public import AppleTalkRouter

private let serverLogger = Logger(label: "com.codebutler.aftertalk.arap.server")

// MARK: - Server Configuration & Live Snapshot

/// Configuration for running `ARAPServer` over serial and/or TCP dial-in transports.
public struct ARAPServerConfiguration: Equatable, Sendable {
    /// Optional POSIX serial device path (e.g. `"/dev/cu.usbserial-FT1234"` or `"/dev/ttyUSB0"`).
    public var serialDevicePath: String?
    /// Serial baud rate (default `57600`).
    public var serialBaudRate: UInt32
    /// Enable RTS/CTS hardware flow control on the serial port (disable for 3-wire null-modem).
    public var serialHardwareFlowControl: Bool
    /// Optional TCP listener bind host (default `"0.0.0.0"`).
    public var tcpBindHost: String
    /// Optional TCP listener port (e.g. `2323` for WiModem232 / emulator serial-over-TCP; `nil` disables TCP).
    public var tcpPort: UInt16?
    /// AT modem responder mode (`nullModemEmulator`, `physicalModemAnswer`, or `directRawMNP4`).
    public var modemMode: ATModemMode
    /// Custom AT init string for `.physicalModemAnswer` mode (default `"ATZ\r"`).
    public var physicalModemInit: String
    /// Virtual AppleTalk network number seeded for dial-in Macs (default `500`).
    public var network: UInt16
    /// AppleTalk zone name advertised for the ARAP virtual network (default `"Dial-In"`).
    public var zone: String
    /// Server display name sent in `AUTH_CHALLENGE`.
    public var serverName: String
    /// Optional greeting banner sent in `AUTH_CHALLENGE`.
    public var banner: String
    /// Guest and registered user DES authentication policy.
    public var authPolicy: ARAPAuthPolicy
    /// Maximum allowed connection duration in seconds (`0` = unlimited).
    public var maxConnectTimeSeconds: UInt32

    public init(
        serialDevicePath: String? = nil,
        serialBaudRate: UInt32 = ARAPConstants.defaultBaudRate,
        serialHardwareFlowControl: Bool = true,
        tcpBindHost: String = "0.0.0.0",
        tcpPort: UInt16? = ARAPConstants.defaultTCPPort,
        modemMode: ATModemMode = .nullModemEmulator,
        physicalModemInit: String = "ATZ\r",
        network: UInt16 = ARAPConstants.defaultNetwork,
        zone: String = ARAPConstants.defaultZone,
        serverName: String = ARAPConstants.defaultServerName,
        banner: String = "",
        authPolicy: ARAPAuthPolicy = ARAPAuthPolicy(allowGuest: true, users: []),
        maxConnectTimeSeconds: UInt32 = 0
    ) {
        self.serialDevicePath = serialDevicePath
        self.serialBaudRate = serialBaudRate
        self.serialHardwareFlowControl = serialHardwareFlowControl
        self.tcpBindHost = tcpBindHost
        self.tcpPort = tcpPort
        self.modemMode = modemMode
        self.physicalModemInit = physicalModemInit
        self.network = network
        self.zone = zone
        self.serverName = serverName
        self.banner = banner
        self.authPolicy = authPolicy
        self.maxConnectTimeSeconds = maxConnectTimeSeconds
    }

    /// Canonical single-source-of-truth defaults shared across `AfterTalkCLI`, `AfterTalkGUI`, and `AfterTalkMCP`.
    public enum Defaults {
        public static let serialBaudRate: UInt32 = ARAPConstants.defaultBaudRate
        public static let serialHardwareFlowControl = true
        public static let tcpBindHost = "0.0.0.0"
        public static let tcpPort: UInt16 = ARAPConstants.defaultTCPPort
        public static let modemMode: ATModemMode = .nullModemEmulator
        public static let physicalModemInit = "ATZ\r"
        public static let network: UInt16 = ARAPConstants.defaultNetwork
        public static let zone = ARAPConstants.defaultZone
        public static let serverName = ARAPConstants.defaultServerName
        public static let banner = ""
        public static let allowGuest = true
        public static let maxConnectTimeSeconds: UInt32 = 0
    }

    /// Build a validated ``ARAPServerConfiguration`` from normalized frontend options.
    ///
    /// Automatically appends a trailing `"\r"` to `physicalModemInit` when omitted, validates
    /// the AppleTalk network range (`1...65279`), ensures at least one transport (serial or TCP)
    /// is enabled, and derives ``ARAPAuthPolicy`` consistently across CLI, GUI, and MCP.
    public static func build(
        serialDevicePath: String? = nil,
        serialBaudRate: UInt32 = Defaults.serialBaudRate,
        serialHardwareFlowControl: Bool = Defaults.serialHardwareFlowControl,
        tcpBindHost: String? = nil,
        enableTCP: Bool = true,
        tcpPort: UInt16? = nil,
        modemMode: ATModemMode = Defaults.modemMode,
        physicalModemInit: String? = nil,
        network: UInt16 = Defaults.network,
        zone: String? = nil,
        serverName: String? = nil,
        banner: String? = nil,
        allowGuest: Bool = Defaults.allowGuest,
        users: [ARAPUserAccount] = [],
        maxConnectTimeSeconds: UInt32 = Defaults.maxConnectTimeSeconds
    ) throws -> ARAPServerConfiguration {
        let trimmedSerial = serialDevicePath?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveSerial: String? = (trimmedSerial?.isEmpty ?? true) ? nil : trimmedSerial
        let effectiveTCPPort: UInt16? = enableTCP ? (tcpPort ?? Defaults.tcpPort) : nil
        guard effectiveSerial != nil || effectiveTCPPort != nil else {
            throw ARAPServerError.noTransportsConfigured
        }
        guard network >= 1 && network <= 0xFEFF else {
            throw ARAPServerError.invalidNetwork(network)
        }

        let trimmedHost = (tcpBindHost ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveHost = trimmedHost.isEmpty ? Defaults.tcpBindHost : trimmedHost

        let rawInit = (physicalModemInit ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveInit: String
        if rawInit.isEmpty {
            effectiveInit = Defaults.physicalModemInit
        } else {
            effectiveInit = rawInit.hasSuffix("\r") ? rawInit : (rawInit + "\r")
        }

        let trimmedZone = (zone ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveZone = trimmedZone.isEmpty ? Defaults.zone : trimmedZone

        let trimmedName = (serverName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveName = trimmedName.isEmpty ? Defaults.serverName : trimmedName

        return ARAPServerConfiguration(
            serialDevicePath: effectiveSerial,
            serialBaudRate: serialBaudRate,
            serialHardwareFlowControl: serialHardwareFlowControl,
            tcpBindHost: effectiveHost,
            tcpPort: effectiveTCPPort,
            modemMode: modemMode,
            physicalModemInit: effectiveInit,
            network: network,
            zone: effectiveZone,
            serverName: effectiveName,
            banner: banner ?? Defaults.banner,
            authPolicy: ARAPAuthPolicy(allowGuest: allowGuest, users: users),
            maxConnectTimeSeconds: maxConnectTimeSeconds
        )
    }

    /// Build the per-session configuration derived from this server configuration.
    public func makeSessionConfiguration(forTCP: Bool) -> ARAPSessionConfiguration {
        // TCP listeners always use null-modem/auto-detect MNP4 (never physical-modem RING/ATA).
        let effectiveModemMode: ATModemMode = forTCP
            ? (modemMode == .directRawMNP4 ? .directRawMNP4 : .nullModemEmulator)
            : modemMode
        return ARAPSessionConfiguration(
            serverName: serverName,
            banner: banner,
            authPolicy: authPolicy,
            modemMode: effectiveModemMode,
            baudRate: serialBaudRate,
            physicalModemInit: physicalModemInit,
            maxConnectTimeSeconds: maxConnectTimeSeconds
        )
    }
}

/// Errors thrown while starting `ARAPServer`.
public enum ARAPServerError: Error, LocalizedError, Equatable, Sendable {
    case noTransportsConfigured
    case invalidNetwork(UInt16)

    public var errorDescription: String? {
        switch self {
        case .noTransportsConfigured:
            return "Configure at least one transport (serial device path or TCP listener port) for ARAP."
        case .invalidNetwork(let net):
            return "Invalid ARAP AppleTalk network number \(net). Expected 1...65279."
        }
    }
}

/// Immutable live status snapshot of `ARAPServer` for CLI monitoring and `AfterTalkGUI`.
public struct ARAPServerSnapshot: Equatable, Sendable {
    public let isRunning: Bool
    public let startedAt: Date?
    public let serialDevice: String?
    public let serialActive: Bool
    public let tcpBoundAddress: String?
    public let tcpBoundPort: UInt16?
    public let network: UInt16
    public let zone: String
    public let clients: [ARAPClientSnapshot]
    public let totalSessionsServed: UInt64

    public static let stopped = ARAPServerSnapshot(
        isRunning: false,
        startedAt: nil,
        serialDevice: nil,
        serialActive: false,
        tcpBoundAddress: nil,
        tcpBoundPort: nil,
        network: ARAPConstants.defaultNetwork,
        zone: ARAPConstants.defaultZone,
        clients: [],
        totalSessionsServed: 0
    )

    public init(
        isRunning: Bool,
        startedAt: Date?,
        serialDevice: String?,
        serialActive: Bool,
        tcpBoundAddress: String?,
        tcpBoundPort: UInt16?,
        network: UInt16,
        zone: String,
        clients: [ARAPClientSnapshot],
        totalSessionsServed: UInt64
    ) {
        self.isRunning = isRunning
        self.startedAt = startedAt
        self.serialDevice = serialDevice
        self.serialActive = serialActive
        self.tcpBoundAddress = tcpBoundAddress
        self.tcpBoundPort = tcpBoundPort
        self.network = network
        self.zone = zone
        self.clients = clients
        self.totalSessionsServed = totalSessionsServed
    }
}

// MARK: - SwiftNIO TCP -> SerialByteStream Adapter

/// Wraps an accepted SwiftNIO TCP `Channel` as a `SerialByteStream` so `ARAPSession`
/// runs identically over TCP (WiModem232 / emulator serial-over-TCP) and POSIX serial ports.
final class NIOChannelSerialStream: SerialByteStream, @unchecked Sendable {
    let deviceDescription: String

    private let channel: any Channel
    private let incoming: AsyncStream<Data>
    private let continuation: AsyncStream<Data>.Continuation

    init(channel: any Channel) {
        self.channel = channel
        if let remote = channel.remoteAddress {
            self.deviceDescription = "tcp://\(remote.ipAddress ?? "unknown"):\(remote.port ?? 0)"
        } else {
            self.deviceDescription = "tcp://dial-in"
        }
        var cont: AsyncStream<Data>.Continuation!
        self.incoming = AsyncStream<Data>(bufferingPolicy: .bufferingNewest(512)) { c in
            cont = c
        }
        self.continuation = cont
    }

    func yieldIncoming(_ data: Data) {
        continuation.yield(data)
    }

    func finishIncoming() {
        continuation.finish()
    }

    func open() async throws {
        // NIO channel is already active on accept.
    }

    func write(_ data: Data) async throws {
        guard !data.isEmpty else { return }
        guard channel.isActive else { throw SerialPortError.notOpen }
        var buf = channel.allocator.buffer(capacity: data.count)
        buf.writeBytes(data)
        try await channel.writeAndFlush(buf)
    }

    func incomingBytes() async -> AsyncStream<Data> {
        incoming
    }

    func close() async {
        continuation.finish()
        if channel.isActive {
            try? await channel.close()
        }
    }
}

/// NIO `ChannelInboundHandler` bridging raw TCP `ByteBuffer` reads into `NIOChannelSerialStream`.
private final class ARAPTCPInboundHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    private let stream: NIOChannelSerialStream

    init(stream: NIOChannelSerialStream) {
        self.stream = stream
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var buffer = unwrapInboundIn(data)
        if let bytes = buffer.readBytes(length: buffer.readableBytes), !bytes.isEmpty {
            stream.yieldIncoming(Data(bytes))
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        stream.finishIncoming()
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        stream.finishIncoming()
        context.close(promise: nil)
    }
}

// MARK: - High-Level ARAP Server Actor

/// Full ARAP 1.0/2.0 dial-in server coordinating POSIX serial ports, SwiftNIO TCP
/// listeners, `ARAPRouterPort`, and live `ARAPSession` management.
public actor ARAPServer {
    public let configuration: ARAPServerConfiguration
    public let routerPort: ARAPRouterPort

    private weak var externalRouter: AppleTalkRouter?
    private var ownedRouter: AppleTalkRouter?
    private let onUpdate: (@Sendable (ARAPServerSnapshot) -> Void)?

    private var eventLoopGroup: MultiThreadedEventLoopGroup?
    private var tcpServerChannel: (any Channel)?
    private var tcpBoundAddress: String?
    private var tcpBoundPort: UInt16?

    private var serialLoopTask: Task<Void, Never>?
    private var serialActive = false

    private var activeSessions: [String: ARAPSession] = [:]
    private var clientSnapshots: [String: ARAPClientSnapshot] = [:]
    private var totalSessionsServed: UInt64 = 0
    private var isRunning = false
    private var startedAt: Date?

    /// Create an `ARAPServer`.
    ///
    /// - Parameters:
    ///   - configuration: Serial, TCP, AppleTalk network/zone, and auth settings.
    ///   - router: Optional running `AppleTalkRouter` to hot-plug `routerPort` into.
    ///     If `nil`, `ARAPServer` starts an internal standalone `AppleTalkRouter` with
    ///     `routerPort` (plus any `bridgePorts`) so dial-in Macs always receive RTMP/ZIP/AEP responses.
    ///   - bridgePorts: Additional router ports (e.g., EtherTalk or LToUDP) to bridge with
    ///     `routerPort` when `router == nil`.
    ///   - onUpdate: Optional snapshot callback invoked whenever clients connect, update, or disconnect.
    public init(
        configuration: ARAPServerConfiguration,
        router: AppleTalkRouter? = nil,
        bridgePorts: [any RouterPort] = [],
        onUpdate: (@Sendable (ARAPServerSnapshot) -> Void)? = nil
    ) {
        self.configuration = configuration
        self.routerPort = ARAPRouterPort(
            id: "arap:\(configuration.network)",
            network: configuration.network,
            zone: configuration.zone
        )
        self.externalRouter = router
        self.onUpdate = onUpdate
        if router == nil {
            let allPorts: [any RouterPort] = [self.routerPort] + bridgePorts
            let routerConfig = AppleTalkRouterConfig(ports: allPorts.map(\.config))
            self.ownedRouter = AppleTalkRouter(config: routerConfig, ports: allPorts)
        }
    }

    /// Current live server snapshot.
    public func snapshot() -> ARAPServerSnapshot {
        let sortedClients = clientSnapshots.values.sorted { $0.connectedAt < $1.connectedAt }
        return ARAPServerSnapshot(
            isRunning: isRunning,
            startedAt: startedAt,
            serialDevice: configuration.serialDevicePath,
            serialActive: serialActive,
            tcpBoundAddress: tcpBoundAddress,
            tcpBoundPort: tcpBoundPort,
            network: configuration.network,
            zone: configuration.zone,
            clients: sortedClients,
            totalSessionsServed: totalSessionsServed
        )
    }

    /// Start the ARAP router port, optional serial listener, and optional TCP listener.
    public func start() async throws {
        guard !isRunning else { return }

        let trimmedSerial = configuration.serialDevicePath?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasSerial = !(trimmedSerial?.isEmpty ?? true)
        let hasTCP = (configuration.tcpPort != nil)
        guard hasSerial || hasTCP else {
            throw ARAPServerError.noTransportsConfigured
        }
        guard configuration.network >= 1 && configuration.network <= 0xFEFF else {
            throw ARAPServerError.invalidNetwork(configuration.network)
        }

        // Attach ARAPRouterPort to the external AppleTalkRouter or start our owned router.
        if let externalRouter {
            try await externalRouter.attachPort(routerPort)
        } else if let ownedRouter {
            try await ownedRouter.start()
        }

        isRunning = true
        startedAt = Date()

        do {
            if let port = configuration.tcpPort {
                try await startTCPListener(host: configuration.tcpBindHost, port: port)
            }
            if let devPath = trimmedSerial, !devPath.isEmpty {
                startSerialLoop(devicePath: devPath)
            }
        } catch {
            await stop()
            throw error
        }

        serverLogger.info("ARAP server started (net \(configuration.network), zone '\(configuration.zone)', serial=\(trimmedSerial ?? "off"), tcp=\(tcpBoundPort.map(String.init) ?? "off"))")
        notifyUpdate()
    }

    /// Stop all listeners, disconnect active dial-in sessions, and detach from `AppleTalkRouter`.
    public func stop() async {
        guard isRunning || tcpServerChannel != nil || serialLoopTask != nil else { return }
        isRunning = false
        startedAt = nil
        serialActive = false

        serialLoopTask?.cancel()
        serialLoopTask = nil

        let sessions = Array(activeSessions.values)
        activeSessions.removeAll()
        clientSnapshots.removeAll()
        for session in sessions {
            await session.stop(reason: .serverDisconnect, message: "ARAP server stopped.")
        }

        if let ch = tcpServerChannel {
            tcpServerChannel = nil
            try? await ch.close()
        }
        tcpBoundAddress = nil
        tcpBoundPort = nil

        if let group = eventLoopGroup {
            eventLoopGroup = nil
            try? await group.shutdownGracefully()
        }

        if let externalRouter {
            await externalRouter.detachPort(id: routerPort.id)
        } else if let ownedRouter {
            await ownedRouter.stop()
        }

        notifyUpdate()
        serverLogger.info("ARAP server stopped")
    }

    /// Disconnect a single active dial-in client session by its snapshot/session ID.
    ///
    /// Sends an authentic ARAP `DISCONNECT` (`0x0013`) frame with `reason: .serverDisconnect`
    /// and tears down the session cleanly. Returns `true` if a matching session was found.
    @discardableResult
    public func disconnectClient(
        id: String,
        message: String = "Disconnected by administrator."
    ) async -> Bool {
        guard let session = activeSessions.removeValue(forKey: id) else {
            return false
        }
        clientSnapshots.removeValue(forKey: id)
        await session.stop(reason: .serverDisconnect, message: message)
        notifyUpdate()
        return true
    }

    /// Attach an already-open `SerialByteStream` (e.g., from a test or custom transport)
    /// as a live dial-in session managed by this `ARAPServer`.
    @discardableResult
    public func acceptStream(_ stream: any SerialByteStream, isTCP: Bool = false) async throws -> ARAPSession {
        let sessionID = UUID().uuidString
        let sessionCfg = configuration.makeSessionConfiguration(forTCP: isTCP)
        let session = ARAPSession(
            id: sessionID,
            stream: stream,
            configuration: sessionCfg,
            routerBridge: routerPort,
            onUpdate: { [weak self] clientSnap in
                Task { await self?.recordClientUpdate(clientSnap) }
            },
            onEnded: { [weak self] endedID in
                Task { await self?.recordClientEnded(endedID) }
            }
        )
        activeSessions[sessionID] = session
        totalSessionsServed &+= 1
        try await session.start()
        notifyUpdate()
        return session
    }

    // MARK: - Serial Port Listener Loop

    private func startSerialLoop(devicePath: String) {
        let serialCfg = SerialPortConfiguration.arap(
            baudRate: configuration.serialBaudRate,
            hardwareFlowControl: configuration.serialHardwareFlowControl
        )
        serialActive = true

        serialLoopTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, await self.isRunning else { break }
                let port = POSIXSerialPort(path: devicePath, configuration: serialCfg)
                do {
                    let session = try await self.acceptStream(port, isTCP: false)
                    await session.waitForCompletion()
                } catch {
                    serverLogger.warning("ARAP serial port '\(devicePath)' open/run failed: \(error.localizedDescription)")
                    await port.close()
                    // Brief backoff before retrying serial port open.
                    try? await Task.sleep(for: .seconds(2))
                }
                // Brief pause before re-arming the serial line for the next dial-in call.
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    // MARK: - SwiftNIO TCP Listener (WiModem232 / Emulator Serial-over-TCP)

    private func startTCPListener(host: String, port: UInt16) async throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        self.eventLoopGroup = group

        let bootstrap = ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.backlog, value: 32)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { [weak self] channel in
                let stream = NIOChannelSerialStream(channel: channel)
                let handler = ARAPTCPInboundHandler(stream: stream)
                let server = self
                return channel.pipeline.addHandler(handler).map { [weak server] in
                    let transport = server
                    Task {
                        guard let transport else {
                            await stream.close()
                            return
                        }
                        do {
                            _ = try await transport.acceptStream(stream, isTCP: true)
                        } catch {
                            await stream.close()
                        }
                    }
                }
            }
            .childChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelOption(ChannelOptions.socketOption(.tcp_nodelay), value: 1)

        let channel = try await bootstrap.bind(host: host, port: Int(port)).get()
        self.tcpServerChannel = channel
        if let local = channel.localAddress {
            self.tcpBoundAddress = "\(local.ipAddress ?? host):\(local.port ?? Int(port))"
            self.tcpBoundPort = UInt16(local.port ?? Int(port))
        } else {
            self.tcpBoundAddress = "\(host):\(port)"
            self.tcpBoundPort = port
        }
    }

    // MARK: - Session Tracking

    private func recordClientUpdate(_ clientSnap: ARAPClientSnapshot) {
        if clientSnap.phase == .disconnected {
            clientSnapshots.removeValue(forKey: clientSnap.id)
        } else {
            clientSnapshots[clientSnap.id] = clientSnap
        }
        notifyUpdate()
    }

    private func recordClientEnded(_ sessionID: String) {
        activeSessions.removeValue(forKey: sessionID)
        clientSnapshots.removeValue(forKey: sessionID)
        notifyUpdate()
    }

    private func notifyUpdate() {
        onUpdate?(snapshot())
    }
}

#endif // !os(WASI)
