// SNTPServer.swift
// TimeServer
//
// Lightweight RFC 4330 §6 / RFC 5905 §8 stateless SNTPv3/v4 UDP responder
// (default UDP port 123, configurable) so stock Mac OS 8.5–9 Date & Time
// ("Use a Network Time Server") can sync directly against AfterTalk with zero
// extra client software.

#if !os(WASI)
public import Foundation
import Dispatch
import Logging
import Utilities
import NIOCore
import NIOPosix
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

private let sntpLogger = Logger(label: "com.codebutler.aftertalk.sntp")

// MARK: - Configuration, Errors, Records, Events & Snapshot

/// Runtime configuration for ``SNTPServer``.
///
/// Defaults to UDP port `123` (RFC 4330 §4), stratum `1`, and Reference Identifier `"LOCL"`
/// (`0x4C4F434C`) per RFC 4330 §4 & §6 recommendations for stateless local-clock SNTP servers.
public struct SNTPServerConfiguration: Sendable, Equatable {
    /// Local bind IP address (default `"0.0.0.0"` to listen on all IPv4 interfaces).
    public var host: String
    /// UDP port to bind (RFC 4330 §4 default `123`; `0` selects an OS ephemeral port).
    public var port: UInt16
    /// Stratum reported in server replies (default `1` paired with `"LOCL"` per RFC 4330 §4 & §6).
    public var stratum: UInt8
    /// 4-octet Reference Identifier (default `"LOCL"` = `0x4C4F434C`, RFC 4330 §4).
    public var referenceID: UInt32

    /// Create an SNTP server configuration.
    public init(
        host: String = "0.0.0.0",
        port: UInt16 = SNTPConstants.defaultPort,
        stratum: UInt8 = SNTPConstants.defaultStratum,
        referenceID: UInt32 = SNTPConstants.referenceIDLocal
    ) {
        self.host = host
        self.port = port
        self.stratum = stratum
        self.referenceID = referenceID
    }
}

/// Bind and startup errors thrown by ``SNTPServer/start()``.
public enum SNTPServerError: Error, LocalizedError, Sendable, Equatable {
    /// OS denied binding a privileged UDP port (< 1024, such as RFC 4330 §4 port 123).
    case permissionDenied(port: UInt16)
    /// Another time daemon (e.g. `timed`, `ntpd`, `chronyd`) is already bound to `port`.
    case addressInUse(port: UInt16)
    /// Generic UDP bind failure with underlying error description.
    case bindFailed(port: UInt16, underlying: String)

    /// Actionable human-readable error message.
    public var errorDescription: String? {
        switch self {
        case .permissionDenied(let port):
            return "UDP port \(port) requires administrator privileges (try a port ≥ 1024 such as 1123, or run with sudo)."
        case .addressInUse(let port):
            return "UDP port \(port) is already in use by another time service (choose another port such as 1123)."
        case .bindFailed(let port, let underlying):
            return "Failed to bind SNTP server on UDP port \(port): \(underlying)"
        }
    }
}

/// Audit record of a single SNTP client request answered by ``SNTPServer``.
public struct SNTPSyncRecord: Sendable, Equatable, Identifiable {
    /// Monotonically increasing record ID for UI tables.
    public let id: UInt64
    /// Server transmit timestamp (`T3`) when the reply was dispatched.
    public let timestamp: Date
    /// Client UDP socket address formatted as `"ip:port"`.
    public let clientAddress: String
    /// Client NTP/SNTP version echoed in the reply (e.g. `3` for Mac OS 8.5–9, `4` for SNTPv4).
    public let ntpVersion: UInt8
    /// True if a valid mode-4 reply was transmitted.
    public let succeeded: Bool

    /// Create an SNTP sync record.
    public init(
        id: UInt64,
        timestamp: Date,
        clientAddress: String,
        ntpVersion: UInt8,
        succeeded: Bool = true
    ) {
        self.id = id
        self.timestamp = timestamp
        self.clientAddress = clientAddress
        self.ntpVersion = ntpVersion
        self.succeeded = succeeded
    }
}

/// Asynchronous lifecycle and packet events emitted by ``SNTPServer``.
public enum SNTPServerEvent: Sendable, Equatable {
    /// UDP listener bound and ready to serve RFC 4330 §6 replies.
    case started(host: String, port: UInt16)
    /// Server answered a valid client request (`Mode = 3`) with a server reply (`Mode = 4`).
    case timeServed(SNTPSyncRecord)
    /// Server silently ignored a truncated or unsupported UDP datagram (RFC 4330 §6).
    case invalidPacket(from: String, reason: String)
    /// UDP listener stopped and released.
    case stopped
}

/// Point-in-time status snapshot returned by ``SNTPServer/snapshot()`` for CLI/GUI views.
public struct SNTPServerSnapshot: Sendable, Equatable {
    /// Whether the UDP listener is currently running.
    public let isRunning: Bool
    /// Configured bind host string.
    public let boundHost: String
    /// Actual bound UDP port while running, or `nil` when stopped.
    public let boundPort: UInt16?
    /// Total valid client requests served.
    public let requestsServed: UInt64
    /// Total malformed or non-client datagrams ignored.
    public let invalidPackets: UInt64
    /// Most recent sync records (newest first, capped at 50 entries).
    public let recentSyncs: [SNTPSyncRecord]
    /// Timestamp when the server started, or `nil` when stopped.
    public let startedAt: Date?

    /// Create an SNTP server snapshot.
    public init(
        isRunning: Bool,
        boundHost: String,
        boundPort: UInt16?,
        requestsServed: UInt64,
        invalidPackets: UInt64,
        recentSyncs: [SNTPSyncRecord],
        startedAt: Date?
    ) {
        self.isRunning = isRunning
        self.boundHost = boundHost
        self.boundPort = boundPort
        self.requestsServed = requestsServed
        self.invalidPackets = invalidPackets
        self.recentSyncs = recentSyncs
        self.startedAt = startedAt
    }
}

// MARK: - NIO Datagram Handler

/// SwiftNIO stateless UDP handler executing the RFC 4330 §6 / RFC 5905 §8 server fast-path
/// directly on the NIO `EventLoop` to minimize jitter between `T2` (receive) and `T3` (transmit).
private final class SNTPDatagramHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = AddressedEnvelope<ByteBuffer>
    typealias OutboundOut = AddressedEnvelope<ByteBuffer>

    private let stratum: UInt8
    private let referenceID: UInt32
    private let clock: @Sendable () -> Date
    private let onHandled: @Sendable (String, UInt8?, Bool, String?, Date) -> Void

    init(
        stratum: UInt8,
        referenceID: UInt32,
        clock: @escaping @Sendable () -> Date,
        onHandled: @escaping @Sendable (String, UInt8?, Bool, String?, Date) -> Void
    ) {
        self.stratum = stratum
        self.referenceID = referenceID
        self.clock = clock
        self.onHandled = onHandled
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        // Capture Receive Timestamp (T2, RFC 4330 §6 / RFC 5905 §8) immediately on datagram arrival.
        let receiveTime = clock()
        let envelope = unwrapInboundIn(data)
        let remoteDesc = Self.formatAddress(envelope.remoteAddress)

        var buf = envelope.data
        guard let bytes = buf.readBytes(length: buf.readableBytes) else {
            onHandled(remoteDesc, nil, false, "Empty datagram", receiveTime)
            return
        }

        // RFC 4330 §4: discard packets shorter than the 48-byte base NTP/SNTP header.
        let rawData = Data(bytes)
        guard let request = SNTPPacket.parse(rawData) else {
            onHandled(remoteDesc, nil, false, "Packet shorter than 48 bytes (\(rawData.count)B)", receiveTime)
            return
        }

        // Capture Transmit Timestamp (T3) and synthesize RFC 4330 §6 stateless mode-4 reply.
        let transmitTime = clock()
        guard let reply = SNTPPacket.makeServerReply(
            to: request,
            receiveTime: receiveTime,
            transmitTime: transmitTime,
            stratum: stratum,
            referenceID: referenceID
        ) else {
            onHandled(
                remoteDesc,
                request.version,
                false,
                "Unsupported SNTP mode \(request.mode) or version \(request.version)",
                receiveTime
            )
            return
        }

        let encoded = reply.encode()
        var outBuffer = context.channel.allocator.buffer(capacity: encoded.count)
        outBuffer.writeBytes(encoded)
        let outEnvelope = AddressedEnvelope(remoteAddress: envelope.remoteAddress, data: outBuffer)
        context.writeAndFlush(wrapOutboundOut(outEnvelope), promise: nil)

        onHandled(remoteDesc, request.version, true, nil, transmitTime)
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        sntpLogger.debug("SNTP UDP channel error: \(error)")
    }

    private static func formatAddress(_ address: SocketAddress) -> String {
        if let ip = address.ipAddress, let port = address.port {
            return "\(ip):\(port)"
        }
        return address.description
    }
}

// MARK: - SNTP Server Actor

/// Lightweight RFC 4330 §6 / RFC 5905 §8 stateless SNTPv3/v4 UDP responder for
/// Mac OS 8.5–9 Date & Time ("Use a Network Time Server") and standard NTP/SNTP clients.
///
/// Runs packet timestamping (`T2`/`T3`) and reply transmission directly on its NIO event loop
/// without actor-hop latency, then records metrics and emits ``SNTPServerEvent`` notifications
/// asynchronously on this actor.
public actor SNTPServer {
    private static let maxRecentSyncs = 50

    /// Immutable server configuration provided at initialization.
    public let configuration: SNTPServerConfiguration
    private let clock: @Sendable () -> Date
    private let onEvent: (@Sendable (SNTPServerEvent) async -> Void)?

    private var eventLoopGroup: MultiThreadedEventLoopGroup?
    private var channel: (any Channel)?
    private var boundPortValue: UInt16?
    private var isRunning = false
    private var startedAt: Date?

    private var nextSyncID: UInt64 = 1
    private var requestsServed: UInt64 = 0
    private var invalidPackets: UInt64 = 0
    private var recentSyncs: [SNTPSyncRecord] = []

    /// Create an SNTP server actor with an optional injectable `clock` (for deterministic tests)
    /// and asynchronous `onEvent` observer.
    public init(
        configuration: SNTPServerConfiguration = SNTPServerConfiguration(),
        clock: (@Sendable () -> Date)? = nil,
        onEvent: (@Sendable (SNTPServerEvent) async -> Void)? = nil
    ) {
        self.configuration = configuration
        self.clock = clock ?? { Date() }
        self.onEvent = onEvent
    }

    /// Actual bound UDP port while running, or `nil` when stopped.
    public var boundPort: UInt16? { boundPortValue }

    private var isStarting = false
    private var lifecycleGeneration: UInt64 = 0

    /// Start listening on UDP `configuration.host:configuration.port` and return the actual bound port.
    ///
    /// Idempotent when already running. Translates POSIX `EACCES`/`EPERM` and `EADDRINUSE`
    /// bind failures into ``SNTPServerError``.
    @discardableResult
    public func start() async throws -> UInt16 {
        if isRunning, let port = boundPortValue {
            return port
        }
        guard !isStarting else {
            throw SNTPServerError.bindFailed(port: configuration.port, underlying: "SNTPServer start already in progress")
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
        let stratum = configuration.stratum
        let refID = configuration.referenceID
        let clockFn = clock

        let pending = ConnectionLimiter(limit: 256)
        let handler = SNTPDatagramHandler(
            stratum: stratum,
            referenceID: refID,
            clock: clockFn
        ) { [weak self] remote, version, ok, reason, timestamp in
            // The answer is sent already. With too many requests, some are missing in the statistics.
            guard pending.acquire() else { return }
            Task { [weak self] in
                defer { pending.release() }
                await self?.recordPacketOutcome(
                    remote: remote,
                    version: version,
                    succeeded: ok,
                    reason: reason,
                    timestamp: timestamp
                )
            }
        }

        // Enable SO_REUSEADDR only for explicit non-zero ports (e.g. UDP 123); leave it disabled
        // for ephemeral `port == 0` so Linux `udp_lib_get_port()` never collides concurrent sockets.
        var bootstrap = DatagramBootstrap(group: group)
            .channelInitializer { channel in
                channel.pipeline.addHandler(handler)
            }
        if configuration.port != 0 {
            bootstrap = bootstrap.channelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
        }

        do {
            let boundChannel = try await bootstrap.bind(
                host: configuration.host,
                port: Int(configuration.port)
            ).get()
            guard lifecycleGeneration == gen else {
                try? await boundChannel.close().get()
                try? await group.shutdownGracefully()
                throw CancellationError()
            }

            let actualPort = UInt16(boundChannel.localAddress?.port ?? Int(configuration.port))
            self.eventLoopGroup = group
            self.channel = boundChannel
            self.boundPortValue = actualPort
            self.isRunning = true
            self.startedAt = clock()

            sntpLogger.info("SNTPServer listening on udp://\(configuration.host):\(actualPort)")
            await onEvent?(.started(host: configuration.host, port: actualPort))
            return actualPort
        } catch {
            try? await group.shutdownGracefully()
            if error is CancellationError { throw error }
            throw Self.classifyBindError(error, port: configuration.port)
        }
    }

    /// Stop listening, close the UDP channel, and gracefully shut down the NIO event loop group.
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
        startedAt = nil

        await onEvent?(.stopped)
    }

    /// Return an actor-safe live status snapshot for CLI output and Platinum GUI panels.
    public func snapshot() -> SNTPServerSnapshot {
        SNTPServerSnapshot(
            isRunning: isRunning,
            boundHost: configuration.host,
            boundPort: boundPortValue,
            requestsServed: requestsServed,
            invalidPackets: invalidPackets,
            recentSyncs: recentSyncs,
            startedAt: startedAt
        )
    }

    /// Update counters, maintain the 50-entry recent sync log, and emit `onEvent`.
    private func recordPacketOutcome(
        remote: String,
        version: UInt8?,
        succeeded: Bool,
        reason: String?,
        timestamp: Date
    ) async {
        if succeeded {
            requestsServed += 1
            let record = SNTPSyncRecord(
                id: nextSyncID,
                timestamp: timestamp,
                clientAddress: remote,
                ntpVersion: version ?? 4,
                succeeded: true
            )
            nextSyncID += 1
            recentSyncs.insert(record, at: 0)
            if recentSyncs.count > Self.maxRecentSyncs {
                recentSyncs.removeLast(recentSyncs.count - Self.maxRecentSyncs)
            }
            sntpLogger.debug("SNTP v\(record.ntpVersion) request from \(remote)")
            await onEvent?(.timeServed(record))
        } else {
            invalidPackets += 1
            let why = reason ?? "Invalid SNTP packet"
            sntpLogger.debug("SNTP ignored packet from \(remote): \(why)")
            await onEvent?(.invalidPacket(from: remote, reason: why))
        }
    }

    /// Classify POSIX `IOError` bind failures into structured ``SNTPServerError`` cases.
    private static func classifyBindError(_ error: any Error, port: UInt16) -> SNTPServerError {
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

// MARK: - SNTP Client Helper

/// Errors thrown by ``SNTPClient/query(host:port:version:timeout:)``.
public enum SNTPClientError: Error, LocalizedError, Sendable {
    /// No UDP reply arrived before `timeout`.
    case timeout
    /// Server reply was shorter than the 48-byte RFC 4330 §4 header.
    case malformedReply

    /// Human-readable error message.
    public var errorDescription: String? {
        switch self {
        case .timeout:
            return "Timed out waiting for an SNTP/NTP reply."
        case .malformedReply:
            return "Received a malformed SNTP/NTP reply."
        }
    }
}

/// Result of a single RFC 4330 §5 SNTP client query exchange.
public struct SNTPQueryResult: Sendable, Equatable {
    /// Client request packet (`Mode = 3`) transmitted to the server.
    public let request: SNTPPacket
    /// Server reply packet (`Mode = 4`) returned by the server.
    public let reply: SNTPPacket
    /// Measured client-side round-trip duration in seconds (`T4 - T1`).
    public let roundTripSeconds: TimeInterval

    /// Server clock date decoded from `reply.transmitTimestamp` (`T3`, RFC 4330 §3 & §5).
    public var serverDate: Date {
        reply.transmitTimestamp.date
    }
}

/// Thread-safe one-shot bridge resuming a Swift `CheckedContinuation` from the NIO event loop.
private final class SNTPClientReplyBox: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Data, any Error>?

    init(_ continuation: CheckedContinuation<Data, any Error>) {
        self.continuation = continuation
    }

    func finish(with result: Result<Data, any Error>) {
        lock.lock()
        let cont = continuation
        continuation = nil
        lock.unlock()
        cont?.resume(with: result)
    }
}

/// NIO inbound handler capturing the first UDP datagram that answers our request for ``SNTPClient``.
private final class SNTPClientHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = AddressedEnvelope<ByteBuffer>
    private let box: SNTPClientReplyBox
    private let transmitTimestamp: NTPTimestamp

    init(box: SNTPClientReplyBox, transmitTimestamp: NTPTimestamp) {
        self.box = box
        self.transmitTimestamp = transmitTimestamp
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let env = unwrapInboundIn(data)
        var buf = env.data
        guard let bytes = buf.readBytes(length: buf.readableBytes) else { return }
        // The answer repeats the time stamp of our request. Another one is late or forged (RFC 4330 §5, check 3).
        if let reply = SNTPPacket.parse(Data(bytes)), reply.originateTimestamp != transmitTimestamp { return }
        box.finish(with: .success(Data(bytes)))
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        box.finish(with: .failure(error))
    }
}

/// Minimal RFC 4330 §5 SNTP UDP client for `aft time query` and loopback verification tests.
public enum SNTPClient {
    /// Send a single 48-byte SNTP client request (`Mode = 3`, RFC 4330 §5) to `host:port`
    /// and wait up to `timeout` for the server's reply (`Mode = 4`, RFC 4330 §6).
    public static func query(
        host: String,
        port: UInt16 = SNTPConstants.defaultPort,
        version: UInt8 = 4,
        timeout: Duration = .seconds(3)
    ) async throws -> SNTPQueryResult {
        // Resolve hostname off Swift's cooperative pool BEFORE allocating the EventLoopGroup
        // so blocking `getaddrinfo(3)` never starves cooperative threads and DNS errors never leak `group`.
        let targetAddress: SocketAddress = try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    cont.resume(returning: try SocketAddress.makeAddressResolvingHost(host, port: Int(port)))
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let request = SNTPPacket.makeClientRequest(version: version, transmitTime: Date())
        let reqData = request.encode()
        let start = Date()

        do {
            let replyData: Data = try await withCheckedThrowingContinuation { continuation in
                let box = SNTPClientReplyBox(continuation)
                let handler = SNTPClientHandler(box: box, transmitTimestamp: request.transmitTimestamp)
                // Match local ephemeral socket address family to the resolved server address (IPv4 vs IPv6).
                let bindHost = targetAddress.protocol == .inet6 ? "::" : "0.0.0.0"

                let bootstrap = DatagramBootstrap(group: group)
                    .channelInitializer { channel in
                        channel.pipeline.addHandler(handler)
                    }

                bootstrap.bind(host: bindHost, port: 0).whenComplete { bindResult in
                    switch bindResult {
                    case .failure(let err):
                        box.finish(with: .failure(err))
                    case .success(let channel):
                        var buf = channel.allocator.buffer(capacity: reqData.count)
                        buf.writeBytes(reqData)
                        let env = AddressedEnvelope(remoteAddress: targetAddress, data: buf)
                        channel.writeAndFlush(env, promise: nil)

                        let timeoutNanos = Int64(timeout.components.seconds) * 1_000_000_000
                            + timeout.components.attoseconds / 1_000_000_000
                        channel.eventLoop.scheduleTask(in: .nanoseconds(timeoutNanos)) {
                            box.finish(with: .failure(SNTPClientError.timeout))
                            channel.close(promise: nil)
                        }
                    }
                }
            }

            try? await group.shutdownGracefully()
            let rtt = Date().timeIntervalSince(start)
            guard let reply = SNTPPacket.parse(replyData) else {
                throw SNTPClientError.malformedReply
            }
            return SNTPQueryResult(request: request, reply: reply, roundTripSeconds: rtt)
        } catch {
            try? await group.shutdownGracefully()
            throw error
        }
    }
}
#endif
