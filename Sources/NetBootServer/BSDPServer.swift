// BSDPServer.swift
// NetBootServer
//
// SwiftNIO UDP responder for Apple BSDP (ProxyDHCP, `AAPLBSDPC`) and optional
// strictly-filtered Classic NetBoot 1.0 BOOTP (`macnc`) on UDP port 67 (configurable).
//
// Safety Architecture:
// - ProxyDHCP BSDP mode answers ONLY Apple `AAPLBSDPC` `DHCPINFORM` requests and ALWAYS
//   sets `yiaddr = 0.0.0.0`, so it coexists safely alongside any existing LAN DHCP server.
// - Classic NetBoot 1.0 BOOTP (`macnc`) is DISABLED by default and, even when enabled,
//   strictly ignores all non-Apple traffic and allocates ONLY from explicit MAC reservations
//   or a user-configured non-overlapping IPv4 pool.

#if !os(WASI)
public import Foundation
#else
import Foundation
#endif
import Logging

#if !os(WASI)
public import Utilities
import NIOCore
import NIOPosix
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

private let bsdpLogger = Logger(label: "com.codebutler.aftertalk.bsdp")

// MARK: - Configuration, Errors, Activity Records & Snapshot

/// Runtime configuration for ``BSDPServer``.
public struct BSDPServerConfiguration: Sendable, Equatable {
    /// Local UDP bind host (default `"0.0.0.0"` to receive broadcast `DHCPINFORM`/BOOTP frames).
    public var host: String
    /// Local UDP listening port (RFC 2131 default `67`; `0` selects an ephemeral port for tests).
    public var port: UInt16
    /// Server IPv4 advertised in `siaddr`, DHCP Option 54, BSDP Server Identifier, and AFP URLs.
    public var serverIP: NetBootIPv4
    /// AFP-over-TCP (DSI) port where `AFPServer` exports NetBoot images & client shadows (default `548`).
    public var afpPort: UInt16
    /// Server host name advertised in BOOTP `sname` and NetBoot 1.0 Server Info.
    public var serverName: String
    /// BSDP Server Priority (`0...65535`, higher preferred).
    public var serverPriority: UInt16
    /// Shared read-only AFP volume name (default `"NetBootImages"`).
    public var sharedVolumeName: String
    /// Read-write per-client shadow AFP volume name (default `"NetBootClients"`).
    public var shadowVolumeName: String
    /// Available NetBoot images advertised in BSDP `LIST` and served on `SELECT`.
    public var images: [NetBootAdvertisedImage]
    /// Optional Classic NetBoot 1.0 BOOTP configuration (disabled by default for LAN safety).
    public var netBoot1: NetBoot1Config

    /// Create a BSDP server configuration.
    public init(
        host: String = "0.0.0.0",
        port: UInt16 = BOOTPConstants.serverPort,
        serverIP: NetBootIPv4,
        afpPort: UInt16 = 548,
        serverName: String = "AfterTalk",
        serverPriority: UInt16 = BOOTPConstants.defaultServerPriority,
        sharedVolumeName: String = "NetBootImages",
        shadowVolumeName: String = "NetBootClients",
        images: [NetBootAdvertisedImage] = [],
        netBoot1: NetBoot1Config = NetBoot1Config()
    ) {
        self.host = host
        self.port = port
        self.serverIP = serverIP
        self.afpPort = afpPort
        self.serverName = serverName
        self.serverPriority = serverPriority
        self.sharedVolumeName = sharedVolumeName
        self.shadowVolumeName = shadowVolumeName
        self.images = images
        self.netBoot1 = netBoot1
    }
}

/// Bind and startup errors thrown by ``BSDPServer/start()``.
public enum BSDPServerError: Error, LocalizedError, Sendable, Equatable {
    /// OS denied binding privileged UDP port 67 (`EACCES` / `EPERM`).
    case permissionDenied(port: UInt16)
    /// Another DHCP/BOOTP/BSDP daemon is already bound to UDP port 67 (`EADDRINUSE`).
    case addressInUse(port: UInt16)
    /// Generic UDP bind failure.
    case bindFailed(port: UInt16, underlying: String)

    public var errorDescription: String? {
        switch self {
        case .permissionDenied(let port):
            return "BSDP/BOOTP UDP port \(port) requires administrator privileges (run with sudo, or use an unprivileged port ≥ 1024 for local testing)."
        case .addressInUse(let port):
            return "BSDP/BOOTP UDP port \(port) is already in use by another DHCP/BOOTP service."
        case .bindFailed(let port, let underlying):
            return "Failed to bind BSDP server on UDP port \(port): \(underlying)"
        }
    }
}

/// Audit log entry recording a BSDP or Classic NetBoot 1.0 boot request handled by ``BSDPServer``.
public struct BSDPActivityRecord: Sendable, Equatable, Identifiable {
    /// Monotonically increasing record ID for UI tables.
    public let id: UInt64
    /// Timestamp when the request was handled.
    public let timestamp: Date
    /// Protocol phase label (`"BSDP LIST"`, `"BSDP SELECT"`, `"BSDP FAILED"`, `"NetBoot 1.0"`).
    public let kindLabel: String
    /// Client Ethernet MAC address (`"xx:xx:xx:xx:xx:xx"`).
    public let clientMAC: String
    /// Client IP (`ciaddr`, remote UDP IP, or assigned NetBoot 1.0 IP).
    public let clientIP: String
    /// Client hardware architecture/model reported in Option 60 (e.g. `"ppc/PowerMac3,1"`).
    public let hardwareLabel: String
    /// Selected or default image name and/or detail text.
    public let detail: String

    public init(
        id: UInt64,
        timestamp: Date,
        kindLabel: String,
        clientMAC: String,
        clientIP: String,
        hardwareLabel: String,
        detail: String
    ) {
        self.id = id
        self.timestamp = timestamp
        self.kindLabel = kindLabel
        self.clientMAC = clientMAC
        self.clientIP = clientIP
        self.hardwareLabel = hardwareLabel
        self.detail = detail
    }
}

/// Asynchronous lifecycle and boot events emitted by ``BSDPServer``.
public enum BSDPServerEvent: Sendable, Equatable {
    case started(host: String, port: UInt16)
    case replied(BSDPActivityRecord)
    case ignoredNonApplePacket(from: String)
    case stopped
}

/// Point-in-time status snapshot returned by ``BSDPServer/snapshot()``.
public struct BSDPServerSnapshot: Sendable, Equatable {
    public let isRunning: Bool
    public let boundHost: String
    public let boundPort: UInt16?
    public let serverIP: NetBootIPv4
    public let netBoot1Enabled: Bool
    public let bsdpListCount: UInt64
    public let bsdpSelectCount: UInt64
    public let netBoot1Count: UInt64
    public let ignoredPacketsCount: UInt64
    public let activeNetBoot1Leases: [String: String]
    public let recentActivity: [BSDPActivityRecord]

    public init(
        isRunning: Bool,
        boundHost: String,
        boundPort: UInt16?,
        serverIP: NetBootIPv4,
        netBoot1Enabled: Bool,
        bsdpListCount: UInt64,
        bsdpSelectCount: UInt64,
        netBoot1Count: UInt64,
        ignoredPacketsCount: UInt64,
        activeNetBoot1Leases: [String: String],
        recentActivity: [BSDPActivityRecord]
    ) {
        self.isRunning = isRunning
        self.boundHost = boundHost
        self.boundPort = boundPort
        self.serverIP = serverIP
        self.netBoot1Enabled = netBoot1Enabled
        self.bsdpListCount = bsdpListCount
        self.bsdpSelectCount = bsdpSelectCount
        self.netBoot1Count = netBoot1Count
        self.ignoredPacketsCount = ignoredPacketsCount
        self.activeNetBoot1Leases = activeNetBoot1Leases
        self.recentActivity = recentActivity
    }
}

// MARK: - NIO Datagram Handler

private final class BSDPDatagramHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = AddressedEnvelope<ByteBuffer>
    typealias OutboundOut = AddressedEnvelope<ByteBuffer>

    /// The sender, the bytes, and the index of the interface they came in on.
    typealias OnDatagram = @Sendable (SocketAddress, Data, Int?) -> Void
    private let onDatagram: OnDatagram

    init(onDatagram: @escaping OnDatagram) {
        self.onDatagram = onDatagram
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let env = unwrapInboundIn(data)
        var buf = env.data
        guard let bytes = buf.readBytes(length: buf.readableBytes) else { return }
        onDatagram(env.remoteAddress, Data(bytes), env.metadata?.packetInfo?.interfaceIndex)
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        bsdpLogger.debug("BSDP UDP channel error: \(error)")
    }
}

// MARK: - BSDP Server Actor

/// SwiftNIO UDP server implementing Apple BSDP ProxyDHCP (`AAPLBSDPC`) and optional
/// strictly-filtered Classic NetBoot 1.0 BOOTP (`macnc`).
public actor BSDPServer {
    private static let maxRecentActivity = 100

    public let configuration: BSDPServerConfiguration
    private var responder: NetBootProtocolResponder
    private let shadowProvisioner: @Sendable (_ mac: NetBootMACAddress, _ image: NetBootAdvertisedImage) async -> NetBootShadowReplyInfo?
    private let onEvent: (@Sendable (BSDPServerEvent) async -> Void)?

    private var eventLoopGroup: MultiThreadedEventLoopGroup?
    private var channel: (any Channel)?
    private var boundPortValue: UInt16?
    private var isRunning = false

    private var nextRecordID: UInt64 = 1
    private var bsdpListCount: UInt64 = 0
    private var bsdpSelectCount: UInt64 = 0
    private var netBoot1Count: UInt64 = 0
    private var ignoredPacketsCount: UInt64 = 0
    private var recentActivity: [BSDPActivityRecord] = []

    /// Create a BSDP/BOOTP UDP responder actor.
    ///
    /// - Parameters:
    ///   - configuration: Server IP, port, advertised images, and optional NetBoot 1.0 settings.
    ///   - shadowProvisioner: Async callback invoked on BSDP `SELECT` or NetBoot 1.0 boot to
    ///     provision a per-client writable shadow `.img` file on the `NetBootClients` AFP volume.
    ///     `nil` means there is no shadow image; the client then gets no reply, because
    ///     `.LANDisk` cannot boot without one.
    ///   - onEvent: Optional asynchronous event observer for CLI/GUI logging.
    public init(
        configuration: BSDPServerConfiguration,
        shadowProvisioner: (@Sendable (_ mac: NetBootMACAddress, _ image: NetBootAdvertisedImage) async -> NetBootShadowReplyInfo?)? = nil,
        onEvent: (@Sendable (BSDPServerEvent) async -> Void)? = nil
    ) {
        self.configuration = configuration
        self.responder = NetBootProtocolResponder(
            serverIP: configuration.serverIP,
            afpPort: configuration.afpPort,
            serverName: configuration.serverName,
            serverPriority: configuration.serverPriority,
            sharedVolumeName: configuration.sharedVolumeName,
            shadowVolumeName: configuration.shadowVolumeName,
            images: configuration.images,
            netBoot1: configuration.netBoot1
        )
        let sharedVol = configuration.sharedVolumeName
        let shadowVol = configuration.shadowVolumeName
        self.shadowProvisioner = shadowProvisioner ?? { mac, _ in
            NetBootShadowReplyInfo(
                sharedVolumeName: sharedVol,
                shadowVolumeName: shadowVol,
                shadowFileRelativePath: "client-\(mac.compactHex)/shadow.img",
                machineName: "NetBoot-\(mac.shortSuffix)"
            )
        }
        self.onEvent = onEvent
    }

    /// Actual bound UDP listening port while running, or `nil` when stopped.
    public var boundPort: UInt16? { boundPortValue }

    /// Refresh the live advertised image list without restarting the UDP socket.
    public func updateImages(_ images: [NetBootAdvertisedImage]) {
        responder.images = images
    }

    private var isStarting = false
    private var lifecycleGeneration: UInt64 = 0

    /// Start listening on UDP `configuration.host:configuration.port` and return the actual bound port.
    @discardableResult
    public func start() async throws -> UInt16 {
        if isRunning, let port = boundPortValue {
            return port
        }
        guard !isStarting else {
            throw BSDPServerError.bindFailed(port: configuration.port, underlying: "BSDPServer start already in progress")
        }
        isStarting = true
        lifecycleGeneration &+= 1
        let gen = lifecycleGeneration
        defer {
            if lifecycleGeneration == gen {
                isStarting = false
            }
        }

        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let pending = ConnectionLimiter(limit: NetBootServerDefaults.maxPendingDatagrams)
        let handler = BSDPDatagramHandler { [weak self] remoteAddress, payload, interface in
            // Datagrams can come faster than they are handled. BOOTP clients ask again (RFC 951 section 7.2).
            guard pending.acquire() else { return }
            Task { [weak self] in
                await self?.handleIncomingDatagram(from: remoteAddress, data: payload, interface: interface)
                pending.release()
            }
        }

        // Enable SO_BROADCAST so broadcast DHCPINFORM/BOOTP replies work cleanly, and enable
        // SO_REUSEADDR only for explicit non-zero ports (e.g. UDP 67) so ephemeral `port == 0`
        // test sockets remain exclusively owned on Linux (`udp_lib_get_port()`).
        var bootstrap = DatagramBootstrap(group: group)
            .channelOption(ChannelOptions.socketOption(.so_broadcast), value: 1)
            .channelOption(ChannelOptions.receivePacketInfo, value: true)
            .channelInitializer { channel in
                channel.pipeline.addHandler(handler)
            }
        if configuration.port != 0 {
            bootstrap = bootstrap.channelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
        }

        do {
            let bound = try await bootstrap.bind(
                host: configuration.host,
                port: Int(configuration.port)
            ).get()
            guard lifecycleGeneration == gen else {
                try? await bound.close().get()
                try? await group.shutdownGracefully()
                throw CancellationError()
            }
            let actualPort = UInt16(bound.localAddress?.port ?? Int(configuration.port))
            self.eventLoopGroup = group
            self.channel = bound
            self.boundPortValue = actualPort
            self.isRunning = true

            bsdpLogger.info(
                "BSDPServer listening on udp://\(configuration.host):\(actualPort) serverIP=\(configuration.serverIP) netBoot1=\(configuration.netBoot1.isEnabled)"
            )
            await onEvent?(.started(host: configuration.host, port: actualPort))
            return actualPort
        } catch is CancellationError {
            try? await group.shutdownGracefully()
            throw CancellationError()
        } catch {
            try? await group.shutdownGracefully()
            throw Self.classifyBindError(error, port: configuration.port)
        }
    }

    /// Stop listening and gracefully shut down the NIO event loop group.
    public func stop() async {
        lifecycleGeneration &+= 1
        isStarting = false
        guard isRunning || channel != nil || eventLoopGroup != nil else { return }
        isRunning = false

        if let ch = channel {
            channel = nil
            try? await ch.close().get()
        }
        if let group = eventLoopGroup {
            eventLoopGroup = nil
            try? await group.shutdownGracefully()
        }
        boundPortValue = nil
        await onEvent?(.stopped)
    }

    /// Return a live snapshot for CLI status output and Platinum GUI tables.
    public func snapshot() -> BSDPServerSnapshot {
        var leaseMap: [String: String] = [:]
        for (mac, ip) in responder.netBoot1.reservations {
            leaseMap[mac.description] = "\(ip) (reserved)"
        }
        for (mac, ip) in responder.netBoot1Allocations where responder.isNetBoot1LeaseActive(for: mac) {
            leaseMap[mac.description] = "\(ip) (pool)"
        }
        return BSDPServerSnapshot(
            isRunning: isRunning,
            boundHost: configuration.host,
            boundPort: boundPortValue,
            serverIP: configuration.serverIP,
            netBoot1Enabled: responder.netBoot1.isEnabled,
            bsdpListCount: bsdpListCount,
            bsdpSelectCount: bsdpSelectCount,
            netBoot1Count: netBoot1Count,
            ignoredPacketsCount: ignoredPacketsCount,
            activeNetBoot1Leases: leaseMap,
            recentActivity: recentActivity
        )
    }

    // MARK: - Datagram Processing

    /// Decode an incoming UDP datagram, pre-provision any required shadow image asynchronously,
    /// run ``NetBootProtocolResponder``, and transmit the reply only for valid Apple NetBoot clients.
    private func handleIncomingDatagram(from remote: SocketAddress, data: Data, interface: Int?) async {
        guard isRunning else { return }
        let remoteDesc = remote.ipAddress ?? remote.description

        guard let request = try? BOOTPPacket.parse(data),
              request.op == .bootRequest,
              let mac = request.clientMAC else {
            ignoredPacketsCount += 1
            return
        }

        // Pre-provision the per-client shadow image asynchronously before entering the synchronous responder
        // when this is a BSDP SELECT or eligible NetBoot 1.0 request.
        let gen = lifecycleGeneration
        var precomputedShadow: NetBootShadowReplyInfo? = nil
        if let targetImage = resolveImageForPreProvision(request: request) {
            precomputedShadow = await shadowProvisioner(mac, targetImage)
            guard precomputedShadow != nil else {
                ignoredPacketsCount += 1
                bsdpLogger.warning("BSDP ignoring \(mac): no shadow image available")
                return
            }
        }
        guard isRunning, lifecycleGeneration == gen, let activeChannel = self.channel else { return }

        let fallbackShared = configuration.sharedVolumeName
        let fallbackShadow = configuration.shadowVolumeName
        guard let reply = responder.handleRequest(request, shadowProvider: { macAddr, _ in
            precomputedShadow ?? NetBootShadowReplyInfo(
                sharedVolumeName: fallbackShared,
                shadowVolumeName: fallbackShadow,
                shadowFileRelativePath: "client-\(macAddr.compactHex)/shadow.img",
                machineName: "NetBoot-\(macAddr.shortSuffix)"
            )
        }) else {
            // Non-Apple DHCP/BOOTP packet or SELECT for a different BSDP server -> strictly silent!
            ignoredPacketsCount += 1
            await onEvent?(.ignoredNonApplePacket(from: remoteDesc))
            return
        }

        // Resolve destination SocketAddress per RFC 2131 §4.1 and Apple BSDP sub-option 5 (Reply Port):
        // - If remote IP is loopback (127.0.0.1), reply to 127.0.0.1:destPort for local testing.
        // - If client requested an explicit BSDP non-68 Reply Port with non-zero ciaddr, unicast directly
        //   to ciaddr:destPort (Apple BSDP spec: Startup Disk / Open Firmware unicast reply port).
        // - Else if `request.giaddr != 0.0.0.0` (BOOTP/DHCP relay agent), RFC 2131 §4.1 mandates sending
        //   all return messages to the relay agent at `giaddr` on DHCP server port 67.
        // - Else if `!reply.shouldBroadcast && request.ciaddr != 0.0.0.0`, unicast to ciaddr:destPort.
        // - Else if a non-68 BSDP replyPort was requested from a known IP, reply to remote IP:destPort.
        // - Otherwise broadcast to 255.255.255.255:destPort (zero-IP NetBoot 1.0 BOOTP / broadcast DHCPINFORM).
        let destHost: String
        let destPort: UInt16
        if remote.ipAddress == "127.0.0.1" {
            destHost = "127.0.0.1"
            destPort = reply.destinationPort
        } else if !reply.shouldBroadcast && reply.destinationPort != BOOTPConstants.clientPort && request.ciaddr != .zero {
            destHost = request.ciaddr.description
            destPort = reply.destinationPort
        } else if request.giaddr != .zero {
            destHost = request.giaddr.description
            destPort = BOOTPConstants.serverPort
        } else if !reply.shouldBroadcast && request.ciaddr != .zero {
            destHost = request.ciaddr.description
            destPort = reply.destinationPort
        } else if reply.destinationPort != BOOTPConstants.clientPort, let ip = remote.ipAddress, ip != "0.0.0.0" {
            destHost = ip
            destPort = reply.destinationPort
        } else {
            destHost = NetBootIPv4.broadcast.description
            destPort = reply.destinationPort
        }

        guard let destAddress = try? SocketAddress(ipAddress: destHost, port: Int(destPort)) else {
            return
        }

        let wireBytes = reply.packet.encode()
        do {
            var outBuf = activeChannel.allocator.buffer(capacity: wireBytes.count)
            outBuf.writeBytes(wireBytes)
            let envelope = AddressedEnvelope(remoteAddress: destAddress, data: outBuf)
            if destHost == NetBootIPv4.broadcast.description, let interface {
                try await Self.broadcast(envelope, onInterface: interface, through: activeChannel).get()
            } else {
                try await activeChannel.writeAndFlush(envelope)
            }
        } catch {
            bsdpLogger.warning("Reply to \(mac) was not sent: \(error)")
            return
        }

        switch reply.kind {
        case .bsdpList: bsdpListCount += 1
        case .bsdpSelect: bsdpSelectCount += 1
        case .bsdpFailed: break
        case .netBoot1BOOTP: netBoot1Count += 1
        }

        let displayIP: String
        if let assigned = reply.assignedIP {
            displayIP = "\(assigned) (assigned)"
        } else if request.ciaddr != .zero {
            displayIP = request.ciaddr.description
        } else {
            displayIP = remoteDesc
        }

        let detailText: String
        switch reply.kind {
        case .bsdpList:
            detailText = "Advertised \(responder.images.count) image(s)"
        case .bsdpSelect:
            detailText = "Booting \(reply.imageName ?? "image") (ProxyDHCP)"
        case .bsdpFailed:
            detailText = "Requested image not found"
        case .netBoot1BOOTP:
            detailText = "Booting \(reply.imageName ?? "image") via macnc"
        }

        let record = BSDPActivityRecord(
            id: nextRecordID,
            timestamp: Date(),
            kindLabel: reply.kind.rawValue,
            clientMAC: reply.clientMAC,
            clientIP: displayIP,
            hardwareLabel: reply.clientHardware ?? "Apple",
            detail: detailText
        )
        nextRecordID += 1
        recentActivity.insert(record, at: 0)
        if recentActivity.count > Self.maxRecentActivity {
            recentActivity.removeLast(recentActivity.count - Self.maxRecentActivity)
        }

        bsdpLogger.debug("BSDP \(reply.kind.rawValue) -> \(reply.clientMAC) (\(displayIP)) \(detailText)")
        await onEvent?(.replied(record))
    }

    /// Determine whether an incoming packet will need a per-client shadow image provisioned.
    /// Sends a broadcast on the interface that the request came in on. The kernel would send it on the network
    /// of the default route, which need not be the one the Mac is on.
    private static func broadcast(
        _ envelope: AddressedEnvelope<ByteBuffer>, onInterface index: Int, through channel: any Channel
    ) -> EventLoopFuture<Void> {
        #if canImport(Darwin)
        let name = IP_BOUND_IF
        let value = CInt(index)
        #else
        let name = CInt(50) // IP_UNICAST_IF, ip(7): the index is in network byte order.
        let value = CInt(index).bigEndian
        #endif
        let option = NIOBSDSocket.Option(rawValue: name)
        // The option also filters what a socket receives on macOS. Nothing is received before it is reset,
        // because all of this is one step of the event loop.
        return channel.eventLoop.flatSubmit {
            guard let options = channel as? any SocketOptionProvider else { return channel.writeAndFlush(envelope) }
            return options.unsafeSetSocketOption(level: .ip, name: option, value: value).flatMap {
                let sent = channel.writeAndFlush(envelope)
                return options.unsafeSetSocketOption(level: .ip, name: option, value: CInt(0)).flatMap { sent }
            }
        }
    }

    private func resolveImageForPreProvision(request: BOOTPPacket) -> NetBootAdvertisedImage? {
        if request.dhcpMessageType == .inform,
           let vc = request.vendorClassIdentifier,
           let client = BSDPVendorClass.parse(vc),
           let opt43 = request.optionValue(.vendorSpecificInformation),
           let bsdp = try? BSDPOptions.parse(opt43),
           bsdp.messageType == .select {
            if let targetServer = bsdp.serverIdentifier, targetServer != responder.serverIP {
                return nil
            }
            if let requestedID = bsdp.selectedBootImageID {
                return responder.images.first(where: { $0.id == requestedID })
            }
            return responder.images.defaultImage(for: client.architecture)
        }

        if responder.netBoot1.isEnabled {
            let vc = request.vendorClassIdentifier
            let isMacNC = vc.map {
                $0.lowercased() == BOOTPConstants.macNCVendorClass
                    || $0.hasPrefix(BOOTPConstants.bsdpVendorClassPrefix)
            } ?? false
            // Top-level DHCP option 230 (`DHCP_TAG_SERVER_VERS`) per `Mac OS ROM` `FUN_0020c980`.
            let hasMacNCTag230 = request.optionValue(.serverVersion) != nil
            if isMacNC || hasMacNCTag230 {
                return responder.images.defaultImage(for: "ppc")
            }
        }
        return nil
    }

    private static func classifyBindError(_ error: any Error, port: UInt16) -> BSDPServerError {
        if let ioErr = error as? IOError {
            if ioErr.errnoCode == EACCES || ioErr.errnoCode == EPERM {
                return .permissionDenied(port: port)
            }
            if ioErr.errnoCode == EADDRINUSE {
                return .addressInUse(port: port)
            }
        }
        return .bindFailed(port: port, underlying: error.localizedDescription)
    }
}
#endif
