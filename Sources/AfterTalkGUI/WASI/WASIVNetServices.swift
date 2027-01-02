// WASIVNetServices.swift
// AfterTalkGUI
//
// Browser/WASI protocol service implementations running over `WASIVNetBridge`
// (`VirtualTCPIPRouter` at `10.0.2.1/24` on `L2EthernetSwitch`):
// - `WASIVNetDSIFrameTransport` & `WASIVNetDSIServer`: AFP over TCP/IP (DSI :548)
// - `WASIMacIPUplink`: MacIP gateway's way to 10.0.2.x (raw IPv4)
// - `WASIRetroHTTPProxy`: Retro HTTP Proxy (`10.0.2.1:8080` + browser `fetch()` + Retro HTML simplification)
// - `WASISLPResponder`: SLPv1/SLPv2 Service Agent on virtual UDP :427

#if os(WASI)

import Foundation
import AFPProtocol
import AFPServer
import AppleTalkCore
import MacIPGateway
import RetroProxy
import Utilities

// MARK: - 1. Outbound AFP over TCP/IP (DSI Frame Transport)

/// Connects to file servers over TCP in the browser build.
///
/// `DSIFrameTransport` backed by `WASIVNetTCPConnection` so `DSISession` can
/// connect to AFP over TCP/IP servers on the virtual LAN (`10.0.2.x:548` or `10.0.2.1:548`)
/// per Apple Filing Protocol 2.2 / 3.x Data Stream Interface (DSI).
actor WASIVNetDSIFrameTransport: DSIFrameTransport {
    private let host: String
    private let port: UInt16
    private var connection: WASIVNetTCPConnection?
    private var framer = DSIFramer()
    private var bufferedFrames: [Data] = []

    init(host: String, port: UInt16 = 548) {
        self.host = host
        self.port = port
    }

    func connect() async throws {
        if connection != nil { return }
        try WASINetworkAddressGuard.validate(host)
        connection = try await WASIVNetTCPConnection.connect(host: host, port: port)
        framer.reset()
        bufferedFrames.removeAll()
    }

    func send(_ frame: Data) async throws {
        guard let connection else { throw DSIError.notConnected }
        try connection.write(frame)
    }

    func recv() async throws -> Data {
        if !bufferedFrames.isEmpty {
            return bufferedFrames.removeFirst()
        }
        guard let connection else { throw DSIError.notConnected }
        while true {
            guard let chunk = await connection.read() else {
                throw DSIError.connectionClosed
            }
            let packets = try framer.feed(chunk)
            if !packets.isEmpty {
                for pkt in packets {
                    var full = DSIPacketBuilder.header(
                        flags: pkt.header.flags,
                        command: pkt.header.command,
                        requestID: pkt.header.requestID,
                        errorOrOffset: pkt.header.errorCode,
                        payloadLength: pkt.header.totalLength
                    )
                    full.append(pkt.payload)
                    bufferedFrames.append(full)
                }
                return bufferedFrames.removeFirst()
            }
        }
    }

    func disconnect() async {
        connection?.close()
        connection = nil
        framer.reset()
        bufferedFrames.removeAll()
    }
}

// MARK: - 2. Inbound AFP over TCP/IP (Virtual DSI :548 Server)

/// One inbound AFP-over-TCP/DSI client session running over `WASIVNetTCPConnection`
/// and conforming to `AFPServerSession` for `AFPServerCore` (AFP 2.2 / 3.x DSI).
actor WASIVNetDSISession: AFPServerSession {
    nonisolated let sessionID: UInt8
    nonisolated let clientDescription: String
    nonisolated var supportsAFP3: Bool { true }
    nonisolated var maxReplyQuantum: Int { 65_536 }

    private let connection: WASIVNetTCPConnection
    private var framer: DSIFramer
    private var pendingCommandQueue: [AFPIncomingCommand] = []
    private var pendingRequestIDs: [UInt16] = []
    private var pendingCommandKinds: [DSICommand] = []
    private var currentRequestID: UInt16?
    private var currentCommandKind: DSICommand = .command
    private var commandWaiter: CheckedContinuation<AFPIncomingCommand, any Error>?
    private var isClosed = false
    private var drainReplyCode: Int32?
    private var endReason: AFPServerSessionEndReason = .clientClosed
    private var readerTask: Task<Void, Never>?
    private var maintenanceTask: Task<Void, Never>?
    private var clock = DSISessionClock()
    private var nextTickleID: UInt16 = 1

    init(
        sessionID: UInt8,
        connection: WASIVNetTCPConnection,
        initialFramer: DSIFramer,
        initialPackets: [DSIFramer.Packet]
    ) {
        self.sessionID = sessionID
        self.clientDescription = "\(connection.remoteHost):\(connection.remotePort)"
        self.connection = connection
        self.framer = initialFramer
        for pkt in initialPackets {
            if pkt.header.command == .command || pkt.header.command == .write {
                if let cmd = Self.makeIncomingCommand(from: pkt) {
                    self.pendingCommandQueue.append(cmd)
                    self.pendingRequestIDs.append(pkt.header.requestID)
                    self.pendingCommandKinds.append(pkt.header.command)
                }
            }
        }
    }

    func startReading() {
        readerTask = Task { [weak self] in
            await self?.readLoop()
        }
        maintenanceTask = Task { [weak self] in
            let timing = ASPServerTiming.standard
            var last = ContinuousClock.now
            while (try? await Task.sleep(for: timing.tickleInterval)) != nil {
                let now = ContinuousClock.now
                // The browser stopped the whole page, a Mac in it too, so the client was not silent.
                let pageWasStopped = now - last > timing.tickleInterval * 2
                last = now
                await self?.maintain(timing: timing, pageWasStopped: pageWasStopped)
            }
        }
    }

    /// Sends a tickle, or ends the session of a client that is gone.
    private func maintain(timing: ASPServerTiming, pageWasStopped: Bool) {
        guard !isClosed else { return }
        if pageWasStopped { clock.noteActivity() }
        switch clock.nextAction(timing: timing) {
        case .wait:
            break
        case .sendTickle:
            try? connection.write(DSIPacketBuilder.ticklePacket(requestID: nextTickleID))
            nextTickleID &+= 1
        case .closeNeverLoggedIn, .closeSilent:
            finish(reason: .timedOut)
        }
    }

    func noteLogin(_ loggedIn: Bool) {
        clock.isLoggedIn = loggedIn
    }

    func setSleepMode(duration: Duration?) {
        clock.setSleep(duration)
    }

    private func readLoop() async {
        while !isClosed {
            guard let chunk = await connection.read() else {
                finish(reason: .clientClosed)
                return
            }
            let packets: [DSIFramer.Packet]
            do {
                packets = try framer.feed(chunk)
            } catch {
                finish(reason: .clientClosed)
                return
            }
            for pkt in packets {
                await handlePacket(pkt)
            }
        }
    }

    private func handlePacket(_ pkt: DSIFramer.Packet) async {
        switch pkt.header.command {
        case .tickle:
            // No reply (*Apple Filing Protocol Programming Guide*, "DSITickle").
            clock.noteActivity()

        case .closeSession:
            let reply = DSIPacketBuilder.closeSessionReplyPacket(requestID: pkt.header.requestID)
            try? connection.write(reply)
            finish(reason: .clientClosed)

        case .command, .write:
            clock.noteActivity(isCommand: true)
            if let drainCode = drainReplyCode {
                let reply = DSIPacketBuilder.replyHeader(
                    command: pkt.header.command,
                    requestID: pkt.header.requestID,
                    errorCode: UInt32(bitPattern: drainCode),
                    payloadLength: 0
                )
                try? connection.write(reply)
                return
            }
            guard let incoming = Self.makeIncomingCommand(from: pkt) else {
                let reply = DSIPacketBuilder.replyHeader(
                    command: pkt.header.command,
                    requestID: pkt.header.requestID,
                    errorCode: UInt32(bitPattern: AFPResultCode.paramErr.rawValue),
                    payloadLength: 0
                )
                try? connection.write(reply)
                return
            }
            if let waiter = commandWaiter {
                commandWaiter = nil
                currentRequestID = pkt.header.requestID
                currentCommandKind = pkt.header.command
                waiter.resume(returning: incoming)
            } else {
                pendingCommandQueue.append(incoming)
                pendingRequestIDs.append(pkt.header.requestID)
                pendingCommandKinds.append(pkt.header.command)
            }

        case .attention, .openSession, .getStatus:
            break
        }
    }

    private static func makeIncomingCommand(from pkt: DSIFramer.Packet) -> AFPIncomingCommand? {
        if pkt.header.command == .write {
            // The data offset is 32 bits from the network, more than `Int` holds in WebAssembly.
            guard let offset = Int(exactly: pkt.header.errorCode),
                  offset > 0 && offset <= pkt.payload.count else { return nil }
            let cmdBytes = pkt.payload.prefix(offset)
            let writeBytes = pkt.payload.dropFirst(offset)
            guard let code = cmdBytes.first else { return nil }
            return AFPIncomingCommand(commandCode: code, payload: Data(cmdBytes), writeData: Data(writeBytes))
        }
        guard let code = pkt.payload.first else { return nil }
        return AFPIncomingCommand(commandCode: code, payload: pkt.payload, writeData: nil)
    }

    func receiveCommand() async throws -> AFPIncomingCommand {
        if !pendingCommandQueue.isEmpty {
            let cmd = pendingCommandQueue.removeFirst()
            currentRequestID = pendingRequestIDs.removeFirst()
            currentCommandKind = pendingCommandKinds.removeFirst()
            return cmd
        }
        if isClosed || drainReplyCode != nil {
            throw DSIError.connectionClosed
        }
        return try await withCheckedThrowingContinuation { cont in
            if !pendingCommandQueue.isEmpty {
                let cmd = pendingCommandQueue.removeFirst()
                currentRequestID = pendingRequestIDs.removeFirst()
                currentCommandKind = pendingCommandKinds.removeFirst()
                cont.resume(returning: cmd)
            } else if isClosed || drainReplyCode != nil {
                cont.resume(throwing: DSIError.connectionClosed)
            } else {
                commandWaiter = cont
            }
        }
    }

    func sendResponse(_ response: AFPServerResponse) async throws {
        guard let reqID = currentRequestID else { return }
        currentRequestID = nil
        var frame = DSIPacketBuilder.replyHeader(
            command: currentCommandKind,
            requestID: reqID,
            errorCode: UInt32(bitPattern: response.errorCode),
            payloadLength: UInt32(response.payload.count)
        )
        frame.append(response.payload)
        try connection.write(frame)
    }

    func requestWriteData(bufferSize: Int) async throws -> Data {
        _ = bufferSize
        return Data()
    }

    func sendAttention(_ flags: UInt16) async throws {
        var payload = Data(capacity: 2)
        payload.append(UInt8((flags >> 8) & 0xFF))
        payload.append(UInt8(flags & 0xFF))
        let frame = DSIPacketBuilder.commandPacket(requestID: 0, command: .attention, payload: payload)
        try connection.write(frame)
    }

    func beginDrain(reply: Int32) async {
        drainReplyCode = reply
        while !pendingRequestIDs.isEmpty {
            let reqID = pendingRequestIDs.removeFirst()
            let kind = pendingCommandKinds.removeFirst()
            _ = pendingCommandQueue.removeFirst()
            let frame = DSIPacketBuilder.replyHeader(
                command: kind,
                requestID: reqID,
                errorCode: UInt32(bitPattern: reply),
                payloadLength: 0
            )
            try? connection.write(frame)
        }
        if let waiter = commandWaiter {
            commandWaiter = nil
            waiter.resume(throwing: DSIError.connectionClosed)
        }
    }

    func close() async {
        finish(reason: .serverStopped)
    }

    func closeReason() async -> AFPServerSessionEndReason {
        endReason
    }

    private func finish(reason: AFPServerSessionEndReason) {
        guard !isClosed else { return }
        isClosed = true
        endReason = reason
        readerTask?.cancel()
        readerTask = nil
        maintenanceTask?.cancel()
        maintenanceTask = nil
        connection.close()
        if let waiter = commandWaiter {
            commandWaiter = nil
            waiter.resume(throwing: DSIError.connectionClosed)
        }
    }
}

/// Virtual TCP/DSI server listening on `10.0.2.1:<port>` (default `548`) and handing
/// opened DSI sessions directly to AfterTalk's live `AFPServerCore`.
actor WASIVNetDSIServer {
    let port: UInt16
    private let core: AFPServerCore
    private var listener: WASIVNetTCPListener?
    private var acceptTask: Task<Void, Never>?
    private var nextSessionID: UInt8 = 1
    private(set) var isRunning = false

    init(core: AFPServerCore, port: UInt16 = 548) {
        self.core = core
        self.port = port
    }

    func start() throws {
        guard !isRunning else { return }
        let listener = try WASIVNetTCPListener.listen(port: port)
        self.listener = listener
        self.isRunning = true
        acceptTask = Task { [weak self] in
            for await conn in listener.incoming {
                await self?.handleConnection(conn)
            }
        }
    }

    func stop() {
        isRunning = false
        acceptTask?.cancel()
        acceptTask = nil
        listener?.close()
        listener = nil
    }

    private func handleConnection(_ conn: WASIVNetTCPConnection) {
        Task { [weak self] in
            guard let self else { conn.close(); return }
            // A connection that never opens a session is closed, as in the native server.
            let openLimit = Task {
                if (try? await Task.sleep(for: .seconds(60))) != nil { conn.close() }
            }
            defer { openLimit.cancel() }
            var framer = DSIFramer()
            while let chunk = await conn.read() {
                let packets: [DSIFramer.Packet]
                do {
                    packets = try framer.feed(chunk)
                } catch {
                    conn.close()
                    return
                }
                for (idx, pkt) in packets.enumerated() {
                    switch pkt.header.command {
                    case .getStatus:
                        let info = await self.core.dsiServerInfo(tcpPort: self.port)
                        var reply = DSIPacketBuilder.replyHeader(
                            command: .getStatus,
                            requestID: pkt.header.requestID,
                            errorCode: 0,
                            payloadLength: UInt32(info.count)
                        )
                        reply.append(info)
                        try? conn.write(reply)

                    case .openSession:
                        // Advertise Server Request Quantum (option 0x00, 4 bytes BE = 65536)
                        var opts = Data()
                        opts.append(0x00)
                        opts.append(0x04)
                        opts.append(contentsOf: UInt32(65_536).bigEndianBytes)
                        var reply = DSIPacketBuilder.replyHeader(
                            command: .openSession,
                            requestID: pkt.header.requestID,
                            errorCode: 0,
                            payloadLength: UInt32(opts.count)
                        )
                        reply.append(opts)
                        try? conn.write(reply)

                        let sid = await self.allocateSessionID()
                        let trailing = Array(packets.dropFirst(idx + 1))
                        let session = WASIVNetDSISession(
                            sessionID: sid,
                            connection: conn,
                            initialFramer: framer,
                            initialPackets: trailing
                        )
                        await session.startReading()
                        await self.core.acceptExternalSession(session)
                        return

                    case .closeSession:
                        let reply = DSIPacketBuilder.closeSessionReplyPacket(requestID: pkt.header.requestID)
                        try? conn.write(reply)
                        conn.close()
                        return

                    default:
                        break
                    }
                }
            }
            conn.close()
        }
    }

    private func allocateSessionID() -> UInt8 {
        let id = nextSessionID
        nextSessionID = nextSessionID == 255 ? 1 : nextSessionID + 1
        return id
    }
}

// MARK: - 3. Virtual SLPv1 / SLPv2 Responder (UDP :427)

/// Answers Macs that look for file servers with SLP, in the browser build.
///
/// Pure-Swift SLPv1 (RFC 2165 `224.0.1.22:427`) and SLPv2 (RFC 2608 `239.255.255.253:427`)
/// Service Agent running on `WASIVNetUDPSocket` so Classic Mac OS 8.5–9 Network Browser
/// and `SLPAFPBrowser` discover AfterTalk's virtual TCP/DSI AFP server (`10.0.2.1:548`).
actor WASISLPResponder {
    private var socket: WASIVNetUDPSocket?
    private var readTask: Task<Void, Never>?
    private var registrations: [SLPServiceRegistration] = []
    private let localAddresses: Set<String>

    init(serverName: String, host: String = "10.0.2.1", afpPort: UInt16 = 548) {
        self.localAddresses = [host]
        self.registrations = [
            SLPServiceRegistration.afpOverTCP(name: serverName, host: host, port: afpPort)
        ]
    }

    func start() throws {
        guard socket == nil else { return }
        let sock = try WASIVNetUDPSocket.open(
            port: SLPConstants.port,
            multicastGroups: [SLPConstants.v1MulticastAddress, SLPConstants.v2MulticastAddress]
        )
        self.socket = sock
        readTask = Task { [weak self] in
            for await dg in sock.incoming {
                await self?.handleDatagram(dg)
            }
        }
    }

    func stop() {
        readTask?.cancel()
        readTask = nil
        socket?.close()
        socket = nil
    }

    private func handleDatagram(_ dg: WASIVNetUDPDatagram) {
        guard let packet = try? SLPCodec.decode(dg.data) else { return }
        guard let reply = SLPServiceResponder.handleRequest(
            packet,
            registrations: registrations,
            localAddresses: localAddresses,
            receivedViaMulticast: true
        ) else { return }
        if let encoded = try? SLPCodec.encodeForUDP(reply) {
            socket?.send(to: dg.sourceHost, port: dg.sourcePort, data: encoded)
        }
    }
}

// MARK: - 4. MacIP uplink to VirtualTCPIPRouter

/// Uplink of the `MacIPGateway` in the browser: raw IPv4 packets go to and come from
/// `VirtualTCPIPRouter` (`10.0.2.1/24`), which has the services and the other Macs of the page.
final class WASIMacIPUplink: MacIPUplink, @unchecked Sendable { // The browser module has one thread.
    private let send: @Sendable (Data) async -> Void
    private let hosts: WASIMacIPHosts

    init(hosts: WASIMacIPHosts, send: @escaping @Sendable (Data) async -> Void) {
        self.hosts = hosts
        self.send = send
    }

    func start() async {
        WASIVNetRegistry.shared.setMacIPReceiveHandler { [send] packet in
            Task { await send(packet) }
        }
    }

    func stop() async {
        WASIVNetRegistry.shared.setMacIPReceiveHandler(nil)
        hosts.removeAll()
    }

    func handleInboundPacket(_ packet: IPv4Packet) async {
        hosts.insert(packet.source)
        WASIVNetRegistry.shared.sendMacIPPacket(packet.serialize())
    }

    func snapshot() async -> NATStatsSnapshot { NATStatsSnapshot() }
}

/// The addresses that `VirtualTCPIPRouter` sends to the MacIP gateway.
final class WASIMacIPHosts: @unchecked Sendable { // The browser module has one thread.
    private var known: Set<IPv4Address> = []

    func insert(_ address: IPv4Address) {
        if known.insert(address).inserted { WASIVNetRegistry.shared.registerMacIPHost(address.description) }
    }

    func remove(_ address: IPv4Address) {
        if known.remove(address) != nil { WASIVNetRegistry.shared.unregisterMacIPHost(address.description) }
    }

    func removeAll() {
        for address in known { remove(address) }
    }

    /// A Mac can be reached as soon as it has an address, before it sends its first packet.
    func update(for event: MacIPGatewayEvent) {
        switch event {
        case .leaseAssigned(let lease), .leaseStaticConfirmed(let lease): insert(lease.ipAddress)
        case .leaseReleased(let ip, _): remove(ip)
        case .started, .hostnameResolved, .stopped: break
        }
    }
}

// MARK: - 5. Virtual Retro HTTP Proxy (`10.0.2.1:8080`)

/// Pure-Swift RFC 9112 HTTP/1.0 & HTTP/1.1 Retro HTTP Proxy listening on
/// `VirtualTCPIPRouter` (`10.0.2.1:<port>`).
///
/// - Serves built-in Classic Mac HTML 3.2/4.01 demo pages for `http://aftertalk.internal/`,
///   `http://10.0.2.1/`, and `http://gateway.internal/`
/// - Loads other addresses over the Wisp relay, or through the browser's `fetch()`
///   (`WASIVNetHTTPFetcher`); see `fetchUpstream`
/// - Simplifies pages for old browsers with `BrowserProxyExchange` and `RetroPageSimplifier`
actor WASIRetroHTTPProxy {
    struct Stats: Sendable {
        let activeConnections: Int
        let totalRequests: UInt64
        let totalBytes: UInt64
    }

    private var config: RetroHTTPProxyConfiguration
    private let logBuffer: RetroProxyLogBuffer
    private let onUpdate: @Sendable (Stats) -> Void

    private var listener: WASIVNetTCPListener?
    private var acceptTask: Task<Void, Never>?
    private var activeConnections = 0
    private var totalRequests: UInt64 = 0
    private var totalBytes: UInt64 = 0
    /// Hosts (`BrowserProxyExchange.authority`) that are known to use HTTPS. The old browser asks for
    /// them with `http://`, but its cookies, passwords and forms never go to them in the clear.
    private var secureAuthorities: Set<String> = []

    init(
        configuration: RetroHTTPProxyConfiguration,
        logBuffer: RetroProxyLogBuffer,
        onUpdate: @escaping @Sendable (Stats) -> Void
    ) {
        self.config = configuration
        self.logBuffer = logBuffer
        self.onUpdate = onUpdate
    }

    func updateConfiguration(_ newConfig: RetroHTTPProxyConfiguration) {
        self.config = newConfig
    }

    func start() throws -> UInt16 {
        let port = config.port
        let listener = try WASIVNetTCPListener.listen(port: port)
        self.listener = listener
        acceptTask = Task { [weak self] in
            for await conn in listener.incoming {
                await self?.spawnConnection(conn)
            }
        }
        return port
    }

    func stop() {
        acceptTask?.cancel()
        acceptTask = nil
        listener?.close()
        listener = nil
    }

    private func spawnConnection(_ conn: WASIVNetTCPConnection) {
        activeConnections += 1
        emitStats()
        Task { [weak self] in
            await self?.handleConnection(conn)
        }
    }

    private func handleConnection(_ conn: WASIVNetTCPConnection) async {
        defer {
            conn.close()
            activeConnections = max(0, activeConnections - 1)
            emitStats()
        }

        var reader = HTTPRequestReader(maxBodyBytes: Self.maxRequestBodyBytes)
        var received: HTTPRequest?
        let clientAddress = conn.remoteHost.isEmpty ? "10.0.2.x" : conn.remoteHost
        do {
            while received == nil, let chunk = await conn.read() {
                received = try reader.feed(chunk)
            }
        } catch {
            let page = Self.noticePage(status: 400, title: "Bad Request", detail: error.localizedDescription)
            respond(page, to: HTTPRequest(method: "GET", target: "-", version: "HTTP/1.0"), on: conn, clientAddress: clientAddress)
            return
        }
        guard let request = received else { return }
        let response = await response(to: request)
        respond(response, to: request, on: conn, clientAddress: clientAddress)
    }

    private func respond(
        _ response: HTTPResponse, to request: HTTPRequest, on conn: WASIVNetTCPConnection, clientAddress: String
    ) {
        let wireResponse = response.serializeForClassicClient(
            clientHTTPVersion: request.version, omitBody: request.method == "HEAD"
        )
        try? conn.write(wireResponse)

        totalRequests &+= 1
        totalBytes &+= UInt64(wireResponse.count)
        _ = logBuffer.append(
            kind: .httpProxy,
            clientAddress: clientAddress,
            summary: "\(request.method) \(request.target)",
            status: "\(response.statusCode) \(response.reasonPhrase)",
            bytesTransferred: UInt64(wireResponse.count),
            isError: response.statusCode >= 400
        )
        emitStats()
    }

    private func response(to request: HTTPRequest) async -> HTTPResponse {
        guard request.method != "CONNECT" else {
            return Self.noticePage(
                status: 501, title: "Not Implemented", detail: "The web demo cannot open encrypted tunnels."
            )
        }
        // Without a Host header (HTTP/1.0) a request for a path is meant for this server itself.
        guard let endpoint = try? request.resolvedEndpoint(), !Self.isBuiltInHost(endpoint.host) else {
            let url = (try? request.resolvedEndpoint())?.absoluteURLString ?? "http://aftertalk.internal\(request.target)"
            return Self.htmlPage(Self.renderBuiltInPage(url: url, mode: config.transformMode, port: config.port))
        }
        guard BrowserProxyExchange.isValid(endpoint) else {
            return Self.noticePage(status: 400, title: "Bad Request", detail: "\(request.target) is not a valid address.")
        }
        if let message = WASINetworkAddressGuard.rejectionMessage(for: endpoint.host) {
            return Self.noticePage(status: 403, title: "Forbidden", detail: message)
        }
        do {
            let upstream = try await fetchUpstream(request, endpoint: endpoint)
            return try BrowserProxyExchange.clientResponse(
                upstream, mode: config.transformMode, method: request.method
            )
        } catch let error as UpstreamError {
            return Self.htmlPage(
                Self.renderFallbackPage(requestedURL: endpoint.absoluteURLString, error: error.message), status: 502
            )
        } catch {
            return Self.htmlPage(
                Self.renderFallbackPage(requestedURL: endpoint.absoluteURLString, error: error.localizedDescription),
                status: 502
            )
        }
    }

    private func emitStats() {
        onUpdate(Stats(
            activeConnections: activeConnections,
            totalRequests: totalRequests,
            totalBytes: totalBytes
        ))
    }

    private static func isBuiltInHost(_ host: String) -> Bool {
        [
            "aftertalk.internal", "gateway.internal", "proxy.internal", "aftertalk.local",
            "10.0.2.1", "127.0.0.1", "localhost",
        ].contains(host.lowercased())
    }

    // MARK: - Upstream Requests

    /// Largest form or upload from an old browser.
    private static let maxRequestBodyBytes = 4 * 1024 * 1024
    /// Longest wait for more data from a web server.
    private static let idleTimeout = Duration.seconds(20)

    private struct UpstreamError: Error {
        let message: String
    }

    /// Loads `endpoint`, over the Wisp relay where possible and else with the browser's `fetch()`.
    ///
    /// Most sites forbid other pages to read them with `fetch()` (CORS), so `http://` goes over the
    /// relay first, also when "Upgrade HTTP to HTTPS" is on. Sites that want `https://` say so with a
    /// redirect, which is followed here.
    private func fetchUpstream(_ request: HTTPRequest, endpoint: HTTPTargetEndpoint) async throws -> HTTPResponse {
        let config = self.config
        if config.transformMode == .wayback {
            guard let archived = WaybackURLRewriter.archiveEndpoint(
                for: endpoint, datePin: config.waybackDate, waybackBaseURL: config.waybackBaseURL
            ) else { throw UpstreamError(message: "The Wayback Machine date is not valid.") }
            // No cookies or forms for the archive, which is not the site they are meant for.
            return try await Self.fetchWithBrowser(HTTPRequest(method: request.method, target: request.target), url: archived)
        }

        let canRepeat = request.method == "GET" || request.method == "HEAD"
        let authority = BrowserProxyExchange.authority(of: endpoint)
        var request = request
        if endpoint.scheme == "http", secureAuthorities.contains(authority) {
            do {
                return try await Self.fetchWithBrowser(request, url: BrowserProxyExchange.secureEquivalent(of: endpoint))
            } catch {
                // The server may have this page on `http://` only. Ask there, but without private data.
                guard let plain = BrowserProxyExchange.withoutPrivateData(request) else { throw error }
                request = plain
            }
        }
        if endpoint.scheme == "http" {
            do {
                if let response = try await Self.exchangeOverTCP(request, endpoint: endpoint) {
                    // Every `https://` address the old browser gets becomes `http://`, so remember it.
                    if let target = BrowserProxyExchange.secureRedirectAuthority(of: response) {
                        secureAuthorities.insert(target)
                    }
                    guard canRepeat, let secure = BrowserProxyExchange.secureAddress(
                        redirectedToBy: response, from: endpoint
                    ) else { return response }
                    return try await Self.fetchWithBrowser(request, url: secure)
                }
            } catch let error as UpstreamError {
                throw error
            } catch {
                // The server may already have acted on a form, so only a plain page is tried again.
                guard canRepeat else { throw error }
            }
        }

        // 10.0.2.x and *.internal are other machines in this page, which have no TLS.
        let isPublic = !HTTPTargetEndpoint.isLocalOrPrivateHost(endpoint.host)
            && !endpoint.host.lowercased().hasSuffix(".internal")
        let upgrade = config.upgradeHTTPToHTTPS && isPublic && endpoint.scheme == "http" && endpoint.port == 80
        let response = try await Self.fetchWithBrowser(request, url: upgrade ? endpoint.withScheme("https") : endpoint)
        if upgrade { secureAuthorities.insert(authority) }
        return response
    }

    private static func fetchWithBrowser(_ request: HTTPRequest, url: HTTPTargetEndpoint) async throws -> HTTPResponse {
        let fetched = await WASIVNetHTTPFetcher.fetch(
            method: request.method, url: url.absoluteURLString,
            requestContentType: request.headerValue(named: "Content-Type") ?? "", requestBody: request.body
        )
        if let error = fetched.error, fetched.body.isEmpty { throw UpstreamError(message: error) }
        return HTTPResponse(
            statusCode: fetched.status > 0 ? fetched.status : 200,
            headers: [("Content-Type", fetched.contentType)], body: fetched.body
        )
    }

    /// One HTTP/1.1 exchange over `WASIVNetTCPConnection`, which goes through the Wisp relay, or to
    /// another machine on the virtual LAN. `nil` when no connection could be made, for example
    /// because the relay is off.
    private static func exchangeOverTCP(
        _ request: HTTPRequest, endpoint: HTTPTargetEndpoint
    ) async throws -> HTTPResponse? {
        guard let upstream = try? await WASIVNetTCPConnection.connect(
            host: endpoint.host, port: endpoint.port, timeout: .seconds(4)
        ) else { return nil }
        defer { upstream.close() }

        try upstream.write(request.serializeUpstreamRequest(endpoint: endpoint))
        var parser = IncrementalHTTPResponseParser(
            isHeadResponse: request.method == "HEAD", maxBodyBytes: BrowserProxyExchange.maxBodyBytes
        )
        while true {
            // Closing the connection ends the read below.
            let timeout = Task {
                guard (try? await Task.sleep(for: idleTimeout)) != nil else { return false }
                upstream.close()
                return true
            }
            let chunk = await upstream.read()
            timeout.cancel()
            guard let chunk else {
                if await timeout.value { throw UpstreamError(message: "The server stopped answering.") }
                guard let response = try parser.finishEOF() else { throw HTTPParseError.incomplete }
                return response
            }
            if let response = try parser.feed(chunk) { return response }
        }
    }

    // MARK: - Pages

    private static func htmlPage(_ html: String, status: Int = 200, title: String? = nil) -> HTTPResponse {
        HTTPResponse(
            statusCode: status, reasonPhrase: title,
            headers: [("Content-Type", "text/html; charset=iso-8859-1")], body: Data(html.utf8)
        )
    }

    private static func noticePage(status: Int, title: String, detail: String) -> HTTPResponse {
        htmlPage("""
        <!DOCTYPE HTML PUBLIC "-//W3C//DTD HTML 3.2 Final//EN">
        <html><head><title>\(status) \(title)</title></head>
        <body bgcolor="#FFFFFF" text="#000000"><h2>\(status) \(title)</h2>
        <p>\(BrowserProxyExchange.escape(detail))</p></body></html>
        """, status: status, title: title)
    }

    private static func renderBuiltInPage(url: String, mode: RetroTransformMode, port: UInt16) -> String {
        """
        <!DOCTYPE HTML PUBLIC "-//W3C//DTD HTML 3.2 Final//EN">
        <html>
        <head><title>AfterTalk Virtual LAN Gateway (10.0.2.1)</title></head>
        <body bgcolor="#DDDDDD" text="#000000" link="#0000CC" vlink="#551A8B">
        <center>
        <table width="560" border="1" cellpadding="10" cellspacing="0" bgcolor="#FFFFFF">
        <tr><td bgcolor="#CCCCEE">
        <font face="Charcoal, Geneva, Helvetica, sans-serif" size="+1"><b>AfterTalk In-Browser Virtual TCP/IP Gateway</b></font>
        </td></tr>
        <tr><td>
        <font face="Geneva, Helvetica, sans-serif" size="-1">
        <p>Welcome! Your Classic Macintosh reached <b>aftertalk.internal</b> (<code>10.0.2.1:\(port)</code>) live over AfterTalk's in-browser userspace TCP/IP stack and Retro HTTP Proxy (<b>\(mode.displayLabel)</b>).</p>
        <p><b>Requested URL:</b> <code>\(BrowserProxyExchange.escape(url))</code></p>
        <hr>
        <p><b>Active Virtual LAN Services on 10.0.2.1:</b></p>
        <ul>
          <li><b>DHCPv4 Server:</b> <code>10.0.2.100 &ndash; 10.0.2.199</code> (subnet <code>10.0.2.0/24</code>)</li>
          <li><b>Local DNS:</b> <code>aftertalk.internal</code> &rarr; <code>10.0.2.1</code></li>
          <li><b>AFP over TCP/IP (DSI):</b> <code>afp://10.0.2.1:548/</code></li>
          <li><b>Retro HTTP Proxy:</b> <code>http://10.0.2.1:\(port)/</code></li>
          <li><b>MacIP Gateway:</b> AppleTalk DDP type 22 &harr; <code>10.0.2.0/24</code></li>
          <li><b>SLP / Bonjour Discovery:</b> UDP <code>224.0.1.22:427</code> / <code>239.255.255.253:427</code></li>
        </ul>
        <p><b>Try Classic Web Links:</b>
          <a href="http://aftertalk.internal/status">Gateway Status</a> &middot;
          <a href="http://info.cern.ch/">info.cern.ch (First Website)</a>
        </p>
        </font>
        </td></tr>
        </table>
        </center>
        </body>
        </html>
        """
    }

    private static func renderFallbackPage(requestedURL: String, error: String) -> String {
        """
        <!DOCTYPE HTML PUBLIC "-//W3C//DTD HTML 3.2 Final//EN">
        <html>
        <head><title>AfterTalk Retro Proxy: Upstream Notice</title></head>
        <body bgcolor="#DDDDDD" text="#000000">
        <table width="540" border="1" cellpadding="10" cellspacing="0" bgcolor="#FFFFFF" align="center">
        <tr><td bgcolor="#EEEEEE"><b>AfterTalk Browser Retro HTTP Proxy</b></td></tr>
        <tr><td>
        <p>The browser sandbox could not directly fetch <code>\(BrowserProxyExchange.escape(requestedURL))</code> (CORS or offline restriction).</p>
        <p><b>Detail:</b> <code>\(BrowserProxyExchange.escape(error))</code></p>
        <p><a href="http://aftertalk.internal/">Return to AfterTalk Virtual Gateway Home</a></p>
        </td></tr>
        </table>
        </body>
        </html>
        """
    }
}

#endif
