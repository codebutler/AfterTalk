// ARAPTransport.swift
// ARAPServer
//
// Native macOS & Linux transports and high-level `ARAPServer` dial-in coordinator
// supporting ARAP 1.0/2.0 (AppleTalk), PPP (RFC 1661/1662/1332 IPv4 + Userspace NAT),
// and Auto-Detect (`ARAP` vs `PPP`) over:
// - `POSIXSerialPort` from `AppleTalkCore` for USB-to-serial null-modem cables and
//   real Hayes/V.34 modems (`/dev/cu.*`, `/dev/ttyUSB*`).
// - SwiftNIO TCP listener (e.g. port 2323) for WiModem232 and Classic Mac emulator
//   serial-over-TCP bridges (QEMU, SheepShaver, Basilisk II, Mini vMac).
// - `ARAPRouterPort` + `AppleTalkRouter` for AppleTalk ARAP sessions.
// - `PPPNATBridge` + `MacIPGateway.UserspaceNATEngine` for PPP TCP/IP sessions.
//
// Excluded on WASI (`#if !os(WASI)`) so wire codecs, MNP4/PPP framing, AT modem
// responder, `ARAPSession`, `PPPSession`, `DialInAutoSession`, and `ARAPRouterPort`
// remain 100% WASI-compatible.

#if !os(WASI)

import Foundation
import Logging
import NIOCore
import NIOPosix
public import AppleTalkCore
public import AppleTalkRouter
import MacIPGateway
import Utilities

private let serverLogger = Logger(label: "com.codebutler.aftertalk.arap.server")

/// Active dial-in session handle wrapping ARAP, PPP, or Auto-Detect session actors.
public enum DialInSessionHandle: Sendable {
    case arap(ARAPSession)
    case ppp(PPPSession)
    case auto(DialInAutoSession)

    /// Suspend until the underlying dial-in session terminates.
    public func waitForCompletion() async {
        switch self {
        case .arap(let s): await s.waitForCompletion()
        case .ppp(let s): await s.waitForCompletion()
        case .auto(let s): await s.waitForCompletion()
        }
    }

    /// Current lifecycle phase of the underlying session.
    func phase() async -> ARAPSessionPhase {
        switch self {
        case .arap(let s): return await s.snapshot().phase
        case .ppp(let s): return await s.snapshot().phase
        case .auto(let s): return await s.snapshot().phase
        }
    }

    /// Cleanly stop the underlying dial-in session.
    public func stop(reason: ARAPResultCode = .serverDisconnect, message: String = "Disconnected by server.") async {
        switch self {
        case .arap(let s): await s.stop(reason: reason, message: message)
        case .ppp(let s): await s.stop(sendTerminate: true, reason: message)
        case .auto(let s): await s.stop(reason: reason, message: message)
        }
    }
}

// MARK: - SwiftNIO TCP -> SerialByteStream Adapter

/// Makes a TCP connection look like a serial port, for modems and emulators that call over TCP.
final class NIOChannelSerialStream: SerialByteStream, Sendable {
    let deviceDescription: String

    private let channel: any Channel
    /// Received bytes. Reading from the socket stops while the session is behind, so TCP flow
    /// control (RFC 9293 §3.8.6) holds the peer back and no byte of the stream is lost.
    private let incoming: DialInByteQueue
    /// How long one write may wait for a peer that does not read before the connection is closed.
    private static let writeTimeout = TimeAmount.seconds(60)

    init(channel: any Channel) {
        self.channel = channel
        if let remote = channel.remoteAddress {
            self.deviceDescription = "tcp://\(remote.ipAddress ?? "unknown"):\(remote.port ?? 0)"
        } else {
            self.deviceDescription = "tcp://dial-in"
        }
        self.incoming = DialInByteQueue {
            channel.setOption(ChannelOptions.autoRead, value: true).whenFailure { _ in }
        }
    }

    /// Queue bytes received on the channel. Called on its event loop.
    func yieldIncoming(_ data: Data) {
        if !incoming.offer(data) {
            channel.setOption(ChannelOptions.autoRead, value: false).whenFailure { _ in }
        }
    }

    func finishIncoming() {
        incoming.finish()
    }

    func open() async throws {
        // NIO channel is already active on accept.
    }

    func write(_ data: Data) async throws {
        guard !data.isEmpty else { return }
        guard channel.isActive else { throw SerialPortError.notOpen }
        var buf = channel.allocator.buffer(capacity: data.count)
        buf.writeBytes(data)
        let channel = self.channel
        let written = channel.eventLoop.makePromise(of: Void.self)
        channel.writeAndFlush(buf, promise: written)
        let timeout = channel.eventLoop.scheduleTask(in: Self.writeTimeout) {
            channel.close(promise: nil)
        }
        written.futureResult.whenComplete { _ in timeout.cancel() }
        try await written.futureResult.get()
    }

    func incomingBytes() async -> AsyncStream<Data> {
        incoming.stream()
    }

    func close() async {
        incoming.finish()
        if channel.isActive {
            try? await channel.close()
        }
    }
}

/// NIO `ChannelInboundHandler` bridging raw TCP `ByteBuffer` reads into `NIOChannelSerialStream`.
final class ARAPTCPInboundHandler: ChannelInboundHandler, Sendable {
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

// MARK: - High-Level Dial-In Server Actor (ARAP + PPP)

/// Lets classic Macs dial in, over a serial port or TCP.
///
/// It speaks ARAP 1.0 and 2.0 for AppleTalk (`ARAPRouterPort`) and PPP for IP (RFC 1661, 1662, 1332;
/// `PPPNATBridge`), and finds out by itself which one a Mac uses.
public actor ARAPServer {
    public let configuration: ARAPServerConfiguration
    public let routerPort: ARAPRouterPort
    public let pppNATBridge: PPPNATBridge

    private weak var externalRouter: AppleTalkRouter?
    private var ownedRouter: AppleTalkRouter?
    private var routerProblem: String?
    /// Ports that a router of this server's own joins with `routerPort`.
    private let bridgePorts: [any RouterPort]
    private let onUpdate: (@Sendable (ARAPServerSnapshot) -> Void)?

    private var eventLoopGroup: MultiThreadedEventLoopGroup?
    private var tcpServerChannel: (any Channel)?
    private var tcpBoundAddress: String?
    private var tcpBoundPort: UInt16?

    private var serialLoopTask: Task<Void, Never>?
    private var serialActive = false
    /// Why the serial port is not open, while it is tried again.
    private var serialProblem: String?

    private var activeSessions: [String: DialInSessionHandle] = [:]
    /// Failed logins per caller, shared by all sessions: each one allows a single try.
    private let loginThrottle = LoginThrottle()
    private var clientSnapshots: [String: ARAPClientSnapshot] = [:]
    private var totalSessionsServed: UInt64 = 0
    /// Open sessions that someone has called. On a serial port a session waits from the start.
    private var calledSessions: Set<String> = []
    /// Accepted TCP sessions, which count against `configuration.maxSessions`.
    private var tcpSessionIDs: [String] = []
    /// One pre-login deadline per session that has left modem command mode.
    private var loginDeadlines: [String: Task<Void, Never>] = [:]
    private var isRunning = false
    private var startedAt: Date?

    /// Create a Dial-In `ARAPServer` supporting `Auto`, `ARAP`, or `PPP` modes.
    ///
    /// - Parameters:
    ///   - configuration: Serial, TCP, protocol mode, AppleTalk network/zone, PPP subnet/DNS, and auth settings.
    ///   - router: Optional running `AppleTalkRouter` to hot-plug `routerPort` into for ARAP sessions.
    ///     If `nil` and `protocolMode != .ppp`, starts an internal standalone `AppleTalkRouter`.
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
        self.pppNATBridge = PPPNATBridge(
            subnet: configuration.pppSubnet,
            gatewayIP: configuration.pppGatewayIP,
            poolRange: configuration.pppPoolRange,
            primaryDNS: configuration.pppPrimaryDNS,
            secondaryDNS: configuration.pppSecondaryDNS,
            mru: configuration.pppMRU,
            enableICMPProxy: configuration.pppEnableICMPProxy,
            hostServices: .standard(
                adding: configuration.pppAdditionalHostPorts, serviceTCPPorts: configuration.pppServiceTCPPorts
            )
        )
        self.externalRouter = router
        self.bridgePorts = bridgePorts
        self.onUpdate = onUpdate
        if router == nil && configuration.protocolMode != .ppp {
            self.ownedRouter = Self.makeOwnRouter(ports: [self.routerPort] + bridgePorts)
        }
    }

    private static func makeOwnRouter(ports: [any RouterPort]) -> AppleTalkRouter {
        AppleTalkRouter(config: AppleTalkRouterConfig(ports: ports.map(\.config)), ports: ports)
    }

    /// Adds the dial-in port to `router`, unless that has its network number already: replies to callers
    /// would then go to the other network.
    private func join(_ router: AppleTalkRouter) async throws {
        do {
            try await router.attachPort(routerPort, onlyIfFree: true)
        } catch RouterConfigError.overlappingRanges(_, let other) {
            throw ARAPServerError.networkInUse(configuration.network, port: other)
        } catch RouterConfigError.duplicatePortID(let other) {
            throw ARAPServerError.networkInUse(configuration.network, port: other)
        }
    }

    /// Moves the dial-in port of a running server to another router, or to a router of its own when
    /// `router` is `nil` or has another cable with the same network number. Connected callers stay connected and keep their node numbers.
    ///
    /// Call it before a router that is about to stop closes its ports, and not twice at once.
    public func attachRouter(_ router: AppleTalkRouter?) async {
        guard isRunning, configuration.protocolMode != .ppp else { return }
        if let router {
            guard router !== externalRouter else { return }
        } else {
            guard ownedRouter == nil else { return }
        }
        let gen = lifecycleGeneration

        let oldOwn = ownedRouter
        let oldExternal = externalRouter
        ownedRouter = nil
        externalRouter = nil
        routerProblem = nil
        defer { if lifecycleGeneration == gen { notifyUpdate() } }
        await oldOwn?.stop()
        await oldExternal?.detachPort(id: routerPort.id)

        // `stop()` finds the new router in these properties, and either call then gives up if the
        // server was stopped in the meantime.
        if let router, lifecycleGeneration == gen {
            externalRouter = router
            do {
                try await join(router)
                return
            } catch {
                guard lifecycleGeneration == gen else { return }
                externalRouter = nil
                routerProblem = (error as? ARAPServerError)?.errorDescription
                serverLogger.warning("Dial-in port could not join the router: \(error)")
            }
        }
        guard lifecycleGeneration == gen else { return }
        let own = Self.makeOwnRouter(ports: [routerPort] + bridgePorts)
        ownedRouter = own
        do {
            try await own.start()
        } catch {
            serverLogger.warning("Dial-in port could not start its own router: \(error)")
        }
    }

    /// Current live server snapshot.
    public func snapshot() -> ARAPServerSnapshot {
        let sortedClients = clientSnapshots.values.sorted { $0.connectedAt < $1.connectedAt }
        let includePPP = (configuration.protocolMode != .arap)
        return ARAPServerSnapshot(
            isRunning: isRunning,
            startedAt: startedAt,
            protocolMode: configuration.protocolMode,
            serialDevice: configuration.serialDevicePath,
            serialActive: serialActive,
            tcpBoundAddress: tcpBoundAddress,
            tcpBoundPort: tcpBoundPort,
            network: configuration.network,
            zone: configuration.zone,
            pppSubnet: includePPP ? configuration.pppSubnet : nil,
            pppGatewayIP: includePPP ? configuration.pppGatewayIP : nil,
            pppPrimaryDNS: includePPP ? configuration.pppPrimaryDNS : nil,
            pppSecondaryDNS: includePPP ? configuration.pppSecondaryDNS : nil,
            clients: sortedClients,
            totalSessionsServed: totalSessionsServed,
            routerProblem: routerProblem,
            serialProblem: serialProblem
        )
    }

    private var isStarting = false
    private var lifecycleGeneration: UInt64 = 0

    /// Start the ARAP router port (when enabled), PPP NAT bridge (when enabled),
    /// optional serial listener, and optional TCP listener.
    public func start() async throws {
        guard !isRunning, !isStarting else { return }

        let trimmedSerial = configuration.serialDevicePath?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasSerial = !(trimmedSerial?.isEmpty ?? true)
        let hasTCP = (configuration.tcpPort != nil)
        guard hasSerial || hasTCP else {
            throw ARAPServerError.noTransportsConfigured
        }
        guard configuration.network >= 1 && configuration.network <= 0xFEFF else {
            throw ARAPServerError.invalidNetwork(configuration.network)
        }
        try configuration.validateAuthentication()

        isStarting = true
        lifecycleGeneration &+= 1
        let gen = lifecycleGeneration
        defer {
            if lifecycleGeneration == gen {
                isStarting = false
            }
        }

        var attachedExternal = false
        var startedOwned = false
        var startedNAT = false

        let rollback: () async -> Void = {
            if startedNAT {
                await self.pppNATBridge.stop()
            }
            if attachedExternal, let externalRouter = self.externalRouter {
                await externalRouter.detachPort(id: self.routerPort.id)
            }
            if startedOwned, let ownedRouter = self.ownedRouter {
                await ownedRouter.stop()
            }
        }

        do {
            // Attach ARAPRouterPort when ARAP is enabled (.auto or .arap).
            if configuration.protocolMode != .ppp {
                routerProblem = nil
                if let router = externalRouter {
                    do {
                        try await join(router)
                        attachedExternal = true
                    } catch let error as ARAPServerError {
                        // PPP callers are not affected, and ARAP callers still reach each other.
                        externalRouter = nil
                        routerProblem = error.errorDescription
                        ownedRouter = Self.makeOwnRouter(ports: [routerPort] + bridgePorts)
                    }
                }
                if !attachedExternal, let ownedRouter {
                    try await ownedRouter.start()
                    startedOwned = true
                }
            }
            guard lifecycleGeneration == gen else {
                await rollback()
                throw CancellationError()
            }

            // Start PPP userspace NAT bridge when PPP is enabled (.auto or .ppp).
            if configuration.protocolMode != .arap {
                await pppNATBridge.start()
                startedNAT = true
            }
            guard lifecycleGeneration == gen else {
                await rollback()
                throw CancellationError()
            }

            isRunning = true
            startedAt = Date()

            if let port = configuration.tcpPort {
                try await startTCPListener(host: configuration.tcpBindHost, port: port)
            }
            guard lifecycleGeneration == gen else {
                await stop()
                throw CancellationError()
            }
            if let devPath = trimmedSerial, !devPath.isEmpty {
                startSerialLoop(devicePath: devPath)
            }
        } catch {
            if isRunning {
                await stop()
            } else {
                await rollback()
            }
            throw error
        }

        serverLogger.info(
            "Dial-In server started (mode=\(configuration.protocolMode.rawValue), net=\(configuration.network), zone='\(configuration.zone)', ppp=\(configuration.pppSubnet), serial=\(trimmedSerial ?? "off"), tcp=\(tcpBoundPort.map(String.init) ?? "off"))"
        )
        notifyUpdate()
    }

    /// Stop all listeners, disconnect active dial-in sessions, stop PPP NAT, and detach from `AppleTalkRouter`.
    public func stop() async {
        lifecycleGeneration &+= 1
        isStarting = false
        guard isRunning || tcpServerChannel != nil || serialLoopTask != nil else { return }
        isRunning = false
        startedAt = nil
        serialActive = false
        serialProblem = nil

        serialLoopTask?.cancel()
        serialLoopTask = nil

        let sessions = Array(activeSessions.values)
        activeSessions.removeAll()
        clientSnapshots.removeAll()
        calledSessions.removeAll()
        tcpSessionIDs.removeAll()
        for deadline in loginDeadlines.values {
            deadline.cancel()
        }
        loginDeadlines.removeAll()
        await withTaskGroup(of: Void.self) { group in
            for session in sessions {
                group.addTask {
                    await session.stop(reason: .serverDisconnect, message: "Dial-In server stopped.")
                }
            }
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

        if configuration.protocolMode != .arap {
            await pppNATBridge.stop()
        }

        if configuration.protocolMode != .ppp {
            if let externalRouter {
                await externalRouter.detachPort(id: routerPort.id)
            } else if let ownedRouter {
                await ownedRouter.stop()
            }
        }

        notifyUpdate()
        serverLogger.info("Dial-In server stopped")
    }

    /// Disconnect a single active ARAP or PPP dial-in client session by its snapshot/session ID.
    @discardableResult
    public func disconnectClient(
        id: String,
        message: String = "Disconnected by administrator."
    ) async -> Bool {
        guard let session = activeSessions.removeValue(forKey: id) else {
            return false
        }
        forgetSession(id)
        await session.stop(reason: .serverDisconnect, message: message)
        notifyUpdate()
        return true
    }

    /// Attach an already-open `SerialByteStream` (e.g., from a test or custom transport)
    /// as a live dial-in session managed by this `ARAPServer` according to `configuration.protocolMode`.
    @discardableResult
    public func acceptStream(_ stream: any SerialByteStream, isTCP: Bool = false) async throws -> DialInSessionHandle {
        let sessionID = UUID().uuidString
        let arapCfg = configuration.makeSessionConfiguration(forTCP: isTCP)
        let pppCfg = configuration.makePPPSessionConfiguration(forTCP: isTCP)
        let onClientUpdate: @Sendable (ARAPClientSnapshot) -> Void = { [weak self] clientSnap in
            Task { await self?.recordClientUpdate(clientSnap) }
        }
        let onClientEnded: @Sendable (String) -> Void = { [weak self] endedID in
            Task { await self?.recordClientEnded(endedID) }
        }

        if isTCP {
            guard await makeRoomForTCPSession() else {
                serverLogger.warning("Dial-In refusing \(stream.deviceDescription): \(configuration.maxSessions) sessions already open")
                throw ARAPServerError.tooManySessions
            }
            // A connection accepted just before stop() must not outlive the server.
            guard isRunning || isStarting else { throw CancellationError() }
            tcpSessionIDs.append(sessionID)
        }

        let handle: DialInSessionHandle
        switch configuration.protocolMode {
        case .arap:
            let session = ARAPSession(
                id: sessionID,
                stream: stream,
                configuration: arapCfg,
                routerBridge: routerPort,
                loginThrottle: loginThrottle,
                onUpdate: onClientUpdate,
                onEnded: onClientEnded
            )
            handle = .arap(session)

        case .ppp:
            let session = PPPSession(
                id: sessionID,
                stream: stream,
                configuration: pppCfg,
                networkBridge: pppNATBridge,
                loginThrottle: loginThrottle,
                onUpdate: onClientUpdate,
                onEnded: onClientEnded
            )
            handle = .ppp(session)

        case .auto:
            let session = DialInAutoSession(
                id: sessionID,
                stream: stream,
                arapConfig: arapCfg,
                pppConfig: pppCfg,
                routerBridge: routerPort,
                pppBridge: pppNATBridge,
                loginThrottle: loginThrottle,
                onUpdate: onClientUpdate,
                onEnded: onClientEnded
            )
            handle = .auto(session)
        }

        activeSessions[sessionID] = handle
        do {
            switch handle {
            case .arap(let session): try await session.start()
            case .ppp(let session): try await session.start()
            case .auto(let session): try await session.start()
            }
        } catch {
            // The device did not open, so the session never ran and reports no end.
            forgetSession(sessionID)
            throw error
        }

        notifyUpdate()
        return handle
    }

    /// Reserve a TCP session slot. When all are taken, the oldest session that is still in
    /// modem command mode gives up its place: an emulator holds such a connection open while
    /// its Mac is not dialed in, so these sessions have no deadline of their own.
    private func makeRoomForTCPSession() async -> Bool {
        guard tcpSessionIDs.count >= configuration.maxSessions else { return true }
        for id in tcpSessionIDs {
            guard let session = activeSessions[id], await session.phase() == .awaitingCarrier else { continue }
            // Another accept may have taken the session while this one was suspended.
            guard activeSessions[id] != nil else { continue }
            forgetSession(id)
            await session.stop(reason: .serverDisconnect, message: "Too many connections.")
            return tcpSessionIDs.count < configuration.maxSessions
        }
        return false
    }

    /// Disconnect a session that does not complete login in time. The deadline covers protocol
    /// detection, the MNP4 and ARAP greeting, and every PPP phase up to IPCP.
    private func startLoginDeadline(for id: String) {
        guard loginDeadlines[id] == nil, activeSessions[id] != nil else { return }
        let seconds = configuration.loginTimeoutSeconds
        loginDeadlines[id] = Task { [weak self] in
            guard (try? await Task.sleep(for: .seconds(Int64(seconds)))) != nil else { return }
            await self?.expireLogin(for: id)
        }
    }

    private func expireLogin(for id: String) async {
        loginDeadlines.removeValue(forKey: id)
        guard let session = activeSessions[id] else { return }
        let phase = await session.phase()
        guard phase != .active, phase != .awaitingCarrier else { return }
        await disconnectClient(id: id, message: "Login timed out.")
    }

    /// Drop all bookkeeping for a session.
    private func forgetSession(_ id: String) {
        activeSessions.removeValue(forKey: id)
        clientSnapshots.removeValue(forKey: id)
        calledSessions.remove(id)
        tcpSessionIDs.removeAll { $0 == id }
        loginDeadlines.removeValue(forKey: id)?.cancel()
    }

    // MARK: - Serial Port Listener Loop

    private func startSerialLoop(devicePath: String) {
        let serialCfg = SerialPortConfiguration.arap(
            baudRate: configuration.serialBaudRate,
            hardwareFlowControl: configuration.serialHardwareFlowControl
        )
        serialLoopTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, await self.isRunning else { break }
                let port = POSIXSerialPort(path: devicePath, configuration: serialCfg)
                do {
                    let session = try await self.acceptStream(port, isTCP: false)
                    await self.noteSerialPort(problem: nil)
                    await session.waitForCompletion()
                } catch {
                    serverLogger.warning("Dial-In serial port '\(devicePath)' open/run failed: \(error.localizedDescription)")
                    await port.close()
                    await self.noteSerialPort(problem: error.localizedDescription)
                    // Brief backoff before retrying serial port open.
                    try? await Task.sleep(for: .seconds(2))
                }
                // Brief pause before re-arming the serial line for the next dial-in call.
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    /// Remembers whether the serial port could be opened, and reports it if that changed.
    private func noteSerialPort(problem: String?) {
        guard isRunning, serialActive != (problem == nil) || serialProblem != problem else { return }
        serialActive = problem == nil
        serialProblem = problem
        notifyUpdate()
    }

    // MARK: - SwiftNIO TCP Listener (WiModem232 / Emulator Serial-over-TCP)

    private func startTCPListener(host: String, port: UInt16) async throws {
        // Belongs to this start until the port is open: SwiftNIO never finishes a bind whose event
        // loop is shut down in the meantime, so `stop()` must not see it before.
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let gen = lifecycleGeneration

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
            .childChannelOption(ChannelOptions.tcpOption(.tcp_nodelay), value: 1)
            // Detects peers that vanished, also in modem command mode, where nothing is sent.
            .childChannelOption(ChannelOptions.socketOption(.so_keepalive), value: 1)

        let channel: any Channel
        do {
            channel = try await bootstrap.bind(host: host, port: Int(port)).get()
            guard lifecycleGeneration == gen else { throw CancellationError() }
        } catch {
            try? await group.shutdownGracefully()
            throw error
        }
        self.eventLoopGroup = group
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
        // Sessions report from tasks of their own, so an update can arrive after the end of its session.
        guard activeSessions[clientSnap.id] != nil else { return }
        if clientSnap.phase == .disconnected {
            clientSnapshots.removeValue(forKey: clientSnap.id)
        } else {
            clientSnapshots[clientSnap.id] = clientSnap
            if clientSnap.phase != .awaitingCarrier, calledSessions.insert(clientSnap.id).inserted {
                totalSessionsServed &+= 1
            }
            if clientSnap.phase == .active {
                loginDeadlines.removeValue(forKey: clientSnap.id)?.cancel()
            } else if clientSnap.phase != .awaitingCarrier {
                startLoginDeadline(for: clientSnap.id)
            }
        }
        notifyUpdate()
    }

    private func recordClientEnded(_ sessionID: String) {
        forgetSession(sessionID)
        notifyUpdate()
    }

    private func notifyUpdate() {
        onUpdate?(snapshot())
    }
}

#endif // !os(WASI)
