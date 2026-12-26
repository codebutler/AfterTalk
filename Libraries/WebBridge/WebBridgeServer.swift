// WebBridgeServer.swift
// WebBridge
//
// Cross-platform (macOS & Linux) SwiftNIO HTTP/1.1 + RFC 6455 WebSocket relay
// server bridging browser-hosted `AfterTalkEmbed.wasm` stations to:
//   - A local zero-privilege Virtual Ethernet Hub (multi-tab & embedded AFP server),
//   - LocalTalk over UDP (`239.192.76.84:1954`, Mini vMac / Snow / TashRouter),
//   - RFC 1504 AURP exterior router peers (Apple Internet Router / jrouter / GlobalTalk),
//   - An optional built-in `AFPServerCore` sharing a local directory (`--serve <dir>`).
//
// Specifications cited:
// - RFC 6455 (The WebSocket Protocol):
//   - Section 4.2.2: Server-side opening handshake (`Upgrade: websocket`, `Sec-WebSocket-Accept`)
//   - Section 5.2: Base Framing Protocol (opcode 0x0 continuation, 0x2 binary, 0x8 close, 0x9 ping, 0xA pong)
//   - Section 5.4: Fragmentation reassembly for multi-frame binary messages
// - RFC 9110 (HTTP Semantics): GET / HEAD static file delivery & JSON status endpoint
// - Inside AppleTalk, Second Edition, Ch. 1–4 (LLAP, AARP, ELAP, DDP)

#if !os(WASI)

import Foundation
import AFPProtocol
import AFPServer
import AppleTalkCore
import Logging
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOWebSocket
import Utilities

private let bridgeLogger = Logger(label: "com.codebutler.aftertalk.webbridge")

// MARK: - Configuration & Status

/// Uplink mode attaching the `VirtualEthernetHub`'s default segment to an external
/// AppleTalk transport (or keeping it strictly local in memory).
public enum WebBridgeUplinkMode: Sendable {
    /// Local in-memory virtual Ethernet hub only (zero privileges, zero external sockets).
    case virtualHub
    /// Bridge the default virtual hub to LocalTalk over UDP multicast (`239.192.76.84:1954`).
    /// Pass `bus` to attach to an in-process `LToUDPPacketBus` for deterministic testing.
    case ltoUDP(
        group: String = LToUDPConstants.defaultMulticastGroup,
        port: UInt16 = LToUDPConstants.defaultPort,
        preferShortDDP: Bool = false,
        bus: LToUDPPacketBus? = nil
    )
    /// Bridge the default virtual hub to an RFC 1504 AURP exterior router peer (UDP port 387).
    case aurp(
        peerHost: String,
        peerPort: UInt16 = AURPConstants.defaultPort,
        localPort: UInt16 = AURPConstants.defaultPort
    )

    /// Short human-readable mode identifier reported by `GET /api/status`.
    public var modeName: String {
        switch self {
        case .virtualHub: return "hub"
        case .ltoUDP: return "ltoudp"
        case .aurp: return "aurp"
        }
    }
}

/// Optional embedded AFP server configuration (`--serve <dir>`) attached directly to
/// the bridge's default `VirtualEthernetHub` via a zero-privilege `QueuedFrameDevice`.
public struct WebBridgeServeConfig: Sendable {
    /// Local filesystem directory to share as an AFP volume.
    public let directoryURL: URL
    /// Advertised NBP / AFP server name (max 31 MacRoman bytes).
    public let serverName: String
    /// Advertised AFP volume name (max 27 MacRoman bytes).
    public let volumeName: String
    /// Whether the shared volume is mounted read-only.
    public let readOnly: Bool

    public init(
        directoryURL: URL,
        serverName: String = "AfterTalk Web Share",
        volumeName: String = "Shared",
        readOnly: Bool = false
    ) {
        self.directoryURL = directoryURL
        self.serverName = serverName
        self.volumeName = volumeName
        self.readOnly = readOnly
    }
}

/// Configuration for `WebBridgeServer`.
public struct WebBridgeConfig: Sendable {
    /// Bind host address (default `"127.0.0.1"`).
    public let host: String
    /// TCP listening port (`0` selects an ephemeral OS port, ideal for unit tests).
    public let port: Int
    /// Root directory containing the static Classic Platinum Web UI (`Web/`).
    public let webRootURL: URL
    /// Optional explicit path to `AfterTalkEmbed.wasm` served at `/AfterTalkEmbed.wasm`.
    public let wasmFileURL: URL?
    /// External AppleTalk uplink mode (default `.virtualHub`).
    public let uplink: WebBridgeUplinkMode
    /// Optional embedded `AFPServerCore` serving a local directory onto the virtual hub.
    public let serve: WebBridgeServeConfig?

    public init(
        host: String = "127.0.0.1",
        port: Int = 8080,
        webRootURL: URL,
        wasmFileURL: URL? = nil,
        uplink: WebBridgeUplinkMode = .virtualHub,
        serve: WebBridgeServeConfig? = nil
    ) {
        self.host = host
        self.port = port
        self.webRootURL = webRootURL
        self.wasmFileURL = wasmFileURL
        self.uplink = uplink
        self.serve = serve
    }
}

/// JSON-serializable status snapshot served at `GET /api/status`.
public struct WebBridgeStatusResponse: Codable, Equatable, Sendable {
    public let mode: String
    public let wasmAvailable: Bool
    public let wsPath: String
    public let activeConnections: Int
    public let totalFramesReceived: UInt64
    public let totalFramesDelivered: UInt64
    public let embeddedServerName: String?
    public let embeddedVolumeName: String?
}

// MARK: - WebBridgeServer

/// Cross-platform HTTP + RFC 6455 WebSocket relay server for `AfterTalkEmbed.wasm`.
///
/// Serves the static Classic Mac OS 8/9 Platinum browser UI over HTTP/1.1 and upgrades
/// `GET /ws` (with optional `?hub=<name>` segment isolation) to RFC 6455 binary WebSocket
/// streams carrying raw IEEE 802.3 + LLC/SNAP Ethernet frames.
public actor WebBridgeServer {
    public let config: WebBridgeConfig
    public let hubRegistry: VirtualHubRegistry
    public let staticResolver: StaticFileResolver

    private let eventLoopGroup: MultiThreadedEventLoopGroup
    private var serverChannel: Channel?
    private var actualPort: Int = 0

    // Optional LToUDP uplink state
    private var ltoUDPTranslator: LToUDPEtherTalkTranslator?
    private var ltoUDPHubPort: VirtualEthernetHub.PortID?
    private var ltoUDPSocket: LToUDPMulticastSocket?
    private var ltoUDPBus: LToUDPPacketBus?
    private var ltoUDPBusSubID: UUID?
    private var ltoUDPRxTask: Task<Void, Never>?
    private var ltoUDPStreamCont: AsyncStream<Data>.Continuation?

    // Optional AURP uplink state
    private var aurpTranslator: AURPEtherTalkTranslator?
    private var aurpHubPort: VirtualEthernetHub.PortID?
    private var aurpService: AURPTunnelService?
    private var aurpRxTask: Task<Void, Never>?

    // Optional embedded AFP server (`--serve <dir>`)
    private var embeddedHubPort: VirtualEthernetHub.PortID?
    private var embeddedDevice: QueuedFrameDevice?
    private var embeddedNode: AppleTalkNode?
    private var embeddedSocket: AppleTalkSocket?
    private var embeddedAFPServer: AFPServerCore?
    private var embeddedAFPTask: Task<Void, any Error>?

    /// Create a WebSocket + HTTP bridge server with the supplied configuration.
    public init(config: WebBridgeConfig) {
        self.config = config
        self.hubRegistry = VirtualHubRegistry()
        self.staticResolver = StaticFileResolver(
            rootDirectory: config.webRootURL,
            wasmFileURL: config.wasmFileURL
        )
        self.eventLoopGroup = MultiThreadedEventLoopGroup(numberOfThreads: 2)
    }

    /// TCP port the server is bound to after `start()` succeeds (especially useful when `config.port == 0`).
    public var boundPort: Int { actualPort }

    /// Start the HTTP/WebSocket server, any configured LToUDP/AURP uplink, and any
    /// configured embedded `--serve` AFP server.
    public func start() async throws {
        guard serverChannel == nil else { return }

        // 1. Start configured external uplink (LToUDP or AURP) on the default virtual hub.
        try await startUplink()

        // 2. Start optional embedded AFP server attached to the default virtual hub.
        if let serveConfig = config.serve {
            try await startEmbeddedAFPServer(serveConfig)
        }

        // 3. Bind SwiftNIO HTTP/1.1 + RFC 6455 WebSocket ServerBootstrap.
        let registry = self.hubRegistry
        let resolver = self.staticResolver
        let serverSelf = self

        let bootstrap = ServerBootstrap(group: eventLoopGroup)
            .serverChannelOption(ChannelOptions.backlog, value: 256)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                // RFC 6455 Section 4.2.2: upgrade GET /ws (optionally with ?hub=<name>) to WebSocket.
                let upgrader = NIOWebSocketServerUpgrader(
                    maxFrameSize: WebBridgeFrameConstants.maxEthernetFrameSize * 2,
                    shouldUpgrade: { channel, head in
                        let parsed = ParsedHTTPTarget.parse(head.uri)
                        guard head.method == .GET, parsed.rawPath == "/ws" else {
                            return channel.eventLoop.makeSucceededFuture(nil)
                        }
                        return channel.eventLoop.makeSucceededFuture(HTTPHeaders())
                    },
                    upgradePipelineHandler: { channel, head in
                        let parsed = ParsedHTTPTarget.parse(head.uri)
                        let hubName = VirtualHubRegistry.sanitizeHubName(parsed.queryValue(for: "hub"))
                        let handler = WebSocketHubChannelHandler(
                            hubRegistry: registry,
                            hubName: hubName
                        )
                        return channel.pipeline.addHandler(handler)
                    }
                )

                let httpHandler = BridgeHTTPHandler(
                    resolver: resolver,
                    statusProvider: { await serverSelf.statusSnapshot() }
                )

                let upgradeConfig: NIOHTTPServerUpgradeConfiguration = (
                    upgraders: [upgrader],
                    completionHandler: { ctx in
                        // Remove the HTTP handler once the RFC 6455 upgrade completes.
                        ctx.pipeline.removeHandler(httpHandler, promise: nil)
                    }
                )

                return channel.pipeline.configureHTTPServerPipeline(withServerUpgrade: upgradeConfig).flatMap {
                    channel.pipeline.addHandler(httpHandler)
                }
            }
            .childChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelOption(ChannelOptions.maxMessagesPerRead, value: 16)

        do {
            let channel = try await bootstrap.bind(host: config.host, port: config.port).get()
            self.serverChannel = channel
            self.actualPort = channel.localAddress?.port ?? config.port
            bridgeLogger.info("WebBridgeServer listening on http://\(config.host):\(self.actualPort) (mode=\(config.uplink.modeName))")
        } catch {
            await stop()
            throw error
        }
    }

    /// Gracefully stop the HTTP/WebSocket server, external uplinks, and embedded AFP server.
    public func stop() async {
        // Stop embedded AFP server first so open sessions receive CloseSess cleanly.
        if let afp = embeddedAFPServer {
            await afp.stop()
            embeddedAFPServer = nil
        }
        embeddedAFPTask?.cancel()
        embeddedAFPTask = nil
        embeddedSocket?.closeNow()
        embeddedSocket = nil
        embeddedNode?.close()
        embeddedNode = nil
        embeddedDevice?.close()
        embeddedDevice = nil
        if let portID = embeddedHubPort {
            let hub = await hubRegistry.hub(named: "default")
            await hub.detach(portID)
            embeddedHubPort = nil
        }

        // Stop LToUDP uplink.
        ltoUDPRxTask?.cancel()
        ltoUDPRxTask = nil
        if let subID = ltoUDPBusSubID, let bus = ltoUDPBus {
            await bus.unsubscribe(subID)
        }
        ltoUDPBusSubID = nil
        ltoUDPBus = nil
        ltoUDPStreamCont?.finish()
        ltoUDPStreamCont = nil
        ltoUDPSocket?.close()
        ltoUDPSocket = nil
        if let portID = ltoUDPHubPort {
            let hub = await hubRegistry.hub(named: "default")
            await hub.detach(portID)
            ltoUDPHubPort = nil
        }
        ltoUDPTranslator = nil

        // Stop AURP uplink.
        aurpRxTask?.cancel()
        aurpRxTask = nil
        if let aurp = aurpService {
            await aurp.close()
            aurpService = nil
        }
        if let portID = aurpHubPort {
            let hub = await hubRegistry.hub(named: "default")
            await hub.detach(portID)
            aurpHubPort = nil
        }
        aurpTranslator = nil

        // Close listening TCP channel and shut down EventLoopGroup.
        if let channel = serverChannel {
            serverChannel = nil
            try? await channel.close().get()
        }
        try? await eventLoopGroup.shutdownGracefully()
    }

    /// Collect live bridge status for `GET /api/status`.
    public func statusSnapshot() async -> WebBridgeStatusResponse {
        let all = await hubRegistry.allStats()
        let totalPorts = all.reduce(0) { $0 + $1.portCount }
        let totalRx = all.reduce(UInt64(0)) { $0 &+ $1.framesReceived }
        let totalTx = all.reduce(UInt64(0)) { $0 &+ $1.framesDelivered }
        return WebBridgeStatusResponse(
            mode: config.uplink.modeName,
            wasmAvailable: staticResolver.isWasmAvailable(),
            wsPath: "/ws",
            activeConnections: totalPorts,
            totalFramesReceived: totalRx,
            totalFramesDelivered: totalTx,
            embeddedServerName: config.serve?.serverName,
            embeddedVolumeName: config.serve?.volumeName
        )
    }

    // MARK: - Uplink Wiring

    private func startUplink() async throws {
        switch config.uplink {
        case .virtualHub:
            return

        case .ltoUDP(let group, let port, let preferShortDDP, let bus):
            let translator = LToUDPEtherTalkTranslator(preferShortDDP: preferShortDDP)
            self.ltoUDPTranslator = translator

            let stream: AsyncStream<Data>
            let sendRaw: @Sendable (Data) async -> Void
            if let bus {
                self.ltoUDPBus = bus
                let sub = await bus.subscribe()
                self.ltoUDPBusSubID = sub.id
                stream = sub.stream
                sendRaw = { data in await bus.broadcast(data) }
            } else {
                let (s, cont) = AsyncStream.makeStream(of: Data.self)
                self.ltoUDPStreamCont = cont
                let sock = LToUDPMulticastSocket()
                try sock.open(group: group, port: port) { data in
                    cont.yield(data)
                }
                self.ltoUDPSocket = sock
                stream = s
                sendRaw = { data in try? sock.send(data) }
            }

            let hub = await hubRegistry.hub(named: "default")
            let portBox = HubPortBox()
            let hubPortID = await hub.attach(label: "ltoudp") { frame in
                Task {
                    let out = await translator.translateFromEtherTalk(frame)
                    for dgram in out.ltoUDPDatagrams {
                        await sendRaw(dgram)
                    }
                    // Deliver any synthesized AARP proxy responses back onto the hub.
                    if let pid = portBox.get() {
                        for reply in out.localEthernetReplies {
                            await hub.forward(reply, from: pid)
                        }
                    }
                }
            }
            portBox.set(hubPortID)
            self.ltoUDPHubPort = hubPortID

            self.ltoUDPRxTask = Task { [weak self] in
                for await raw in stream {
                    guard self != nil else { break }
                    let translated = await translator.translateFromLToUDP(raw)
                    if let reply = translated.ltoUDPReply {
                        await sendRaw(reply)
                    }
                    if let ethFrame = translated.ethernetFrame {
                        await hub.forward(ethFrame, from: hubPortID)
                    }
                }
            }

        case .aurp(let peerHost, let peerPort, let localPort):
            let translator = AURPEtherTalkTranslator()
            self.aurpTranslator = translator
            let service = AURPTunnelService(peerHost: peerHost, peerPort: peerPort, localPort: localPort)
            try await service.open(interface: AURPConstants.interfaceString(peerHost: peerHost, peerPort: peerPort, localPort: localPort), promiscuous: false)
            self.aurpService = service

            let hub = await hubRegistry.hub(named: "default")
            let portBox = HubPortBox()
            let hubPortID = await hub.attach(label: "aurp") { frame in
                Task {
                    let result = await translator.translateFromEtherTalk(frame)
                    if let ddp = result.ddpToSend {
                        try? await service.sendDDP(
                            destination: ddp.destination,
                            sourceSocket: ddp.source.socket,
                            protocolType: ddp.protocolType,
                            payload: ddp.payload
                        )
                    }
                    if let reply = result.localEthernetReply, let pid = portBox.get() {
                        await hub.forward(reply, from: pid)
                    }
                }
            }
            portBox.set(hubPortID)
            self.aurpHubPort = hubPortID

            self.aurpRxTask = Task {
                while !Task.isCancelled {
                    do {
                        if let datagram = try await service.readDDP() {
                            let ethFrame = await translator.translateFromAURP(datagram)
                            await hub.forward(ethFrame, from: hubPortID)
                        }
                    } catch {
                        break
                    }
                }
            }
        }
    }

    // MARK: - Embedded Local AFP Server (`--serve <dir>`)

    private func startEmbeddedAFPServer(_ serveConfig: WebBridgeServeConfig) async throws {
        let hub = await hubRegistry.hub(named: "default")
        let (portID, device) = await hub.makeQueuedFrameDevice(label: "afp-server")
        self.embeddedHubPort = portID
        self.embeddedDevice = device

        // Locally administered unicast MAC for the embedded AFP server station.
        let mac: [UInt8] = [0x02, 0x41, 0x46, 0x50, 0x00, 0x01]
        let node = AppleTalkNode(device: device, mac: mac)
        self.embeddedNode = node

        let address = try await node.start()
        let socket = try await node.openSocket(250, capacity: 256)
        self.embeddedSocket = socket

        let volume = LocalFilesystemVolume(
            name: serveConfig.volumeName,
            volumeID: 1,
            rootPath: serveConfig.directoryURL,
            readOnly: serveConfig.readOnly
        )
        let afpConfig = AFPServerConfig(
            serverName: serveConfig.serverName,
            interface: "webbridge",
            localNode: address.node,
            network: address.network,
            supportedUAMs: AFPServerUAM.allNames,
            allowGuest: true,
            users: []
        )
        let core = try await AFPServerCore(config: afpConfig, volumes: [volume], ioFactory: { socket })
        self.embeddedAFPServer = core
        try socket.registerNBPName(object: serveConfig.serverName, type: "AFPServer", zone: "*")
        self.embeddedAFPTask = Task {
            try await core.start()
        }
        bridgeLogger.info("Embedded AFP server '\(serveConfig.serverName)' sharing '\(serveConfig.volumeName)' (\(serveConfig.directoryURL.path)) at \(address.network).\(address.node).250")
    }
}

/// Thread-safe box holding an assigned `VirtualEthernetHub.PortID`.
private final class HubPortBox: @unchecked Sendable {
    private let lock = NSLock()
    private var id: VirtualEthernetHub.PortID?
    func set(_ newID: VirtualEthernetHub.PortID) { lock.withLock { id = newID } }
    func get() -> VirtualEthernetHub.PortID? { lock.withLock { id } }
}

// MARK: - RFC 6455 WebSocket Channel Handler

/// SwiftNIO channel handler for an upgraded RFC 6455 WebSocket station on `/ws`.
///
/// - Reassembles fragmented binary messages (`opcode 0x02` + `0x00` continuation, RFC 6455 §5.4)
///   up to `WebBridgeFrameConstants.maxEthernetFrameSize`.
/// - Answers RFC 6455 §5.5.2 Ping frames (`0x09`) with unmasked server Pong frames (`0x0A`).
/// - Handles RFC 6455 §5.5.1 Close frames (`0x08`) cleanly and detaches from the `VirtualEthernetHub`.
private final class WebSocketHubChannelHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = WebSocketFrame
    typealias OutboundOut = WebSocketFrame

    private let hubRegistry: VirtualHubRegistry
    private let hubName: String

    private var hub: VirtualEthernetHub?
    private var portID: VirtualEthernetHub.PortID?
    private var isInBinaryMessage = false
    private var fragmentedBuffer = ByteBuffer()
    private var awaitingClose = false

    init(hubRegistry: VirtualHubRegistry, hubName: String) {
        self.hubRegistry = hubRegistry
        self.hubName = hubName
    }

    func handlerAdded(context: ChannelHandlerContext) {
        let channel = context.channel
        let registry = self.hubRegistry
        let name = self.hubName

        // Attach this WebSocket channel to the target VirtualEthernetHub.
        Task {
            let targetHub = await registry.hub(named: name)
            let assigned = await targetHub.attach(label: "ws-\(channel.remoteAddress?.description ?? "client")") { frameBytes in
                // Server-to-client WebSocket frames MUST NOT be masked (RFC 6455 Section 5.1).
                channel.eventLoop.execute {
                    guard channel.isActive else { return }
                    var buf = channel.allocator.buffer(capacity: frameBytes.count)
                    buf.writeBytes(frameBytes)
                    let wsFrame = WebSocketFrame(fin: true, opcode: .binary, data: buf)
                    channel.writeAndFlush(wsFrame, promise: nil)
                }
            }
            channel.eventLoop.execute { [weak self] in
                guard let self else {
                    Task { await targetHub.detach(assigned) }
                    return
                }
                if channel.isActive {
                    self.hub = targetHub
                    self.portID = assigned
                } else {
                    Task { await targetHub.detach(assigned) }
                }
            }
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        detachFromHub()
        context.fireChannelInactive()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let frame = unwrapInboundIn(data)

        switch frame.opcode {
        case .binary:
            // RFC 6455 Section 5.2 / 5.4: start of a new binary Ethernet frame.
            fragmentedBuffer.clear()
            var payload = frame.unmaskedData
            if payload.readableBytes <= WebBridgeFrameConstants.maxEthernetFrameSize {
                fragmentedBuffer.writeBuffer(&payload)
                if frame.fin {
                    isInBinaryMessage = false
                    dispatchCompletedBinaryFrame()
                } else {
                    isInBinaryMessage = true
                }
            } else {
                isInBinaryMessage = false
                fragmentedBuffer.clear()
            }

        case .continuation:
            // RFC 6455 Section 5.4: append continuation fragment to active binary frame.
            guard isInBinaryMessage else { return }
            var payload = frame.unmaskedData
            if fragmentedBuffer.readableBytes + payload.readableBytes <= WebBridgeFrameConstants.maxEthernetFrameSize {
                fragmentedBuffer.writeBuffer(&payload)
                if frame.fin {
                    isInBinaryMessage = false
                    dispatchCompletedBinaryFrame()
                }
            } else {
                isInBinaryMessage = false
                fragmentedBuffer.clear()
            }

        case .ping:
            // RFC 6455 Section 5.5.3: echo Ping application data in an unmasked Pong frame.
            let pong = WebSocketFrame(fin: true, opcode: .pong, data: frame.unmaskedData)
            context.writeAndFlush(wrapOutboundOut(pong), promise: nil)

        case .connectionClose:
            // RFC 6455 Section 5.5.1: mirror close status code and close TCP transport.
            if !awaitingClose {
                awaitingClose = true
                var closeData = frame.unmaskedData
                let replyData: ByteBuffer
                if closeData.readableBytes >= 2, let code = closeData.readSlice(length: 2) {
                    replyData = code
                } else {
                    replyData = context.channel.allocator.buffer(capacity: 0)
                }
                let closeFrame = WebSocketFrame(fin: true, opcode: .connectionClose, data: replyData)
                context.writeAndFlush(wrapOutboundOut(closeFrame)).whenComplete { _ in
                    context.close(promise: nil)
                }
            } else {
                context.close(promise: nil)
            }

        case .pong, .text:
            // Text frames are ignored on the binary Ethernet relay.
            break

        default:
            break
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        bridgeLogger.debug("WebSocket channel error: \(error)")
        detachFromHub()
        context.close(promise: nil)
    }

    private func dispatchCompletedBinaryFrame() {
        guard let bytes = fragmentedBuffer.readBytes(length: fragmentedBuffer.readableBytes) else {
            return
        }
        fragmentedBuffer.clear()
        let frameData = Data(bytes)
        guard let targetHub = hub, let pid = portID else { return }
        Task {
            await targetHub.forward(frameData, from: pid)
        }
    }

    private func detachFromHub() {
        guard let targetHub = hub, let pid = portID else { return }
        hub = nil
        portID = nil
        Task {
            await targetHub.detach(pid)
        }
    }
}

// MARK: - HTTP/1.1 Static File & Status Handler

/// SwiftNIO HTTP/1.1 handler serving static browser UI assets, `/AfterTalkEmbed.wasm`,
/// and `GET /api/status` (RFC 9110).
private final class BridgeHTTPHandler: ChannelInboundHandler, RemovableChannelHandler, @unchecked Sendable {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    private let resolver: StaticFileResolver
    private let statusProvider: @Sendable () async -> WebBridgeStatusResponse
    private var pendingHead: HTTPRequestHead?

    init(
        resolver: StaticFileResolver,
        statusProvider: @escaping @Sendable () async -> WebBridgeStatusResponse
    ) {
        self.resolver = resolver
        self.statusProvider = statusProvider
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let part = unwrapInboundIn(data)
        switch part {
        case .head(let head):
            pendingHead = head
        case .body:
            break
        case .end:
            guard let head = pendingHead else { return }
            pendingHead = nil
            handleRequest(head, context: context)
        }
    }

    private func handleRequest(_ head: HTTPRequestHead, context: ChannelHandlerContext) {
        guard head.method == .GET || head.method == .HEAD else {
            sendTextResponse(
                status: .methodNotAllowed,
                body: "Method Not Allowed",
                contentType: "text/plain; charset=utf-8",
                isHead: false,
                context: context
            )
            return
        }

        let isHead = (head.method == .HEAD)
        let parsed = ParsedHTTPTarget.parse(head.uri)

        // JSON status endpoint: GET /api/status
        if parsed.rawPath == "/api/status" {
            let channel = context.channel
            let provider = self.statusProvider
            Task {
                let snapshot = await provider()
                let encoded = (try? JSONEncoder().encode(snapshot)) ?? Data("{}".utf8)
                channel.eventLoop.execute {
                    guard channel.isActive else { return }
                    Self.writeResponse(
                        status: .ok,
                        body: encoded,
                        contentType: "application/json; charset=utf-8",
                        isHead: isHead,
                        channel: channel
                    )
                }
            }
            return
        }

        switch resolver.resolve(uri: head.uri) {
        case .file(let fileURL, let contentType):
            do {
                let data = try Data(contentsOf: fileURL)
                Self.writeResponse(
                    status: .ok,
                    body: data,
                    contentType: contentType,
                    isHead: isHead,
                    channel: context.channel
                )
            } catch {
                sendTextResponse(
                    status: .internalServerError,
                    body: "Failed to read asset",
                    contentType: "text/plain; charset=utf-8",
                    isHead: isHead,
                    context: context
                )
            }

        case .forbidden(let reason):
            sendTextResponse(
                status: .forbidden,
                body: "Forbidden: \(reason)",
                contentType: "text/plain; charset=utf-8",
                isHead: isHead,
                context: context
            )

        case .notFound:
            sendTextResponse(
                status: .notFound,
                body: "Not Found",
                contentType: "text/plain; charset=utf-8",
                isHead: isHead,
                context: context
            )
        }
    }

    private func sendTextResponse(
        status: HTTPResponseStatus,
        body: String,
        contentType: String,
        isHead: Bool,
        context: ChannelHandlerContext
    ) {
        Self.writeResponse(
            status: status,
            body: Data(body.utf8),
            contentType: contentType,
            isHead: isHead,
            channel: context.channel
        )
    }

    private static func writeResponse(
        status: HTTPResponseStatus,
        body: Data,
        contentType: String,
        isHead: Bool,
        channel: Channel
    ) {
        var headers = HTTPHeaders()
        headers.add(name: "Content-Type", value: contentType)
        headers.add(name: "Content-Length", value: "\(body.count)")
        headers.add(name: "X-Content-Type-Options", value: "nosniff")
        headers.add(name: "Cache-Control", value: "no-cache")
        headers.add(name: "Connection", value: "close")

        let head = HTTPResponseHead(version: .http1_1, status: status, headers: headers)
        channel.write(HTTPServerResponsePart.head(head), promise: nil)
        if !isHead && !body.isEmpty {
            var buf = channel.allocator.buffer(capacity: body.count)
            buf.writeBytes(body)
            channel.write(HTTPServerResponsePart.body(.byteBuffer(buf)), promise: nil)
        }
        channel.writeAndFlush(HTTPServerResponsePart.end(nil)).whenComplete { _ in
            channel.close(promise: nil)
        }
    }
}

#endif
