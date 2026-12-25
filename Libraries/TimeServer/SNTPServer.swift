// SNTPServer.swift
// TimeServer
//
// Lightweight RFC 4330 SNTPv3/v4 UDP responder (default UDP port 123, configurable)
// so stock Mac OS 8.5–9 Date & Time ("Use a Network Time Server") can sync directly
// against AfterTalk with zero extra client software.

import Foundation
import Logging

#if !os(WASI)
import NIOCore
import NIOPosix
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

private let sntpLogger = Logger(label: "com.codebutler.aftertalk.sntp")

// MARK: - Configuration, Errors, Records, Events & Snapshot

public struct SNTPServerConfiguration: Sendable, Equatable {
    public var host: String
    /// UDP port to bind (`123` by default; `0` selects an ephemeral port).
    public var port: UInt16
    /// Stratum reported in server replies (default `1` with `"LOCL"` per RFC 4330 §4).
    public var stratum: UInt8
    /// 4-byte Reference Identifier (default `"LOCL"` = `0x4C4F434C`).
    public var referenceID: UInt32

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

public enum SNTPServerError: Error, LocalizedError, Sendable, Equatable {
    case permissionDenied(port: UInt16)
    case addressInUse(port: UInt16)
    case bindFailed(port: UInt16, underlying: String)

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

public struct SNTPSyncRecord: Sendable, Equatable, Identifiable {
    public let id: UInt64
    public let timestamp: Date
    public let clientAddress: String
    public let ntpVersion: UInt8
    public let succeeded: Bool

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

public enum SNTPServerEvent: Sendable, Equatable {
    case started(host: String, port: UInt16)
    case timeServed(SNTPSyncRecord)
    case invalidPacket(from: String, reason: String)
    case stopped
}

public struct SNTPServerSnapshot: Sendable, Equatable {
    public let isRunning: Bool
    public let boundHost: String
    public let boundPort: UInt16?
    public let requestsServed: UInt64
    public let invalidPackets: UInt64
    public let recentSyncs: [SNTPSyncRecord]
    public let startedAt: Date?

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
        let receiveTime = clock()
        let envelope = unwrapInboundIn(data)
        let remoteDesc = Self.formatAddress(envelope.remoteAddress)

        var buf = envelope.data
        guard let bytes = buf.readBytes(length: buf.readableBytes) else {
            onHandled(remoteDesc, nil, false, "Empty datagram", receiveTime)
            return
        }

        let rawData = Data(bytes)
        guard let request = SNTPPacket.parse(rawData) else {
            onHandled(remoteDesc, nil, false, "Packet shorter than 48 bytes (\(rawData.count)B)", receiveTime)
            return
        }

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

    func errorCaught(context: ChannelHandlerContext, error: Error) {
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

/// Lightweight RFC 4330 SNTPv3/v4 UDP responder for Mac OS 8.5–9 Date & Time.
public actor SNTPServer {
    private static let maxRecentSyncs = 50

    public let configuration: SNTPServerConfiguration
    private let clock: @Sendable () -> Date
    private let onEvent: (@Sendable (SNTPServerEvent) async -> Void)?

    private var eventLoopGroup: MultiThreadedEventLoopGroup?
    private var channel: Channel?
    private var boundPortValue: UInt16?
    private var isRunning = false
    private var startedAt: Date?

    private var nextSyncID: UInt64 = 1
    private var requestsServed: UInt64 = 0
    private var invalidPackets: UInt64 = 0
    private var recentSyncs: [SNTPSyncRecord] = []

    public init(
        configuration: SNTPServerConfiguration = SNTPServerConfiguration(),
        clock: (@Sendable () -> Date)? = nil,
        onEvent: (@Sendable (SNTPServerEvent) async -> Void)? = nil
    ) {
        self.configuration = configuration
        self.clock = clock ?? { Date() }
        self.onEvent = onEvent
    }

    public var boundPort: UInt16? { boundPortValue }

    /// Start listening on UDP `configuration.host:configuration.port` and return the actual bound port.
    @discardableResult
    public func start() async throws -> UInt16 {
        if isRunning, let port = boundPortValue {
            return port
        }

        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let stratum = configuration.stratum
        let refID = configuration.referenceID
        let clockFn = clock

        let handler = SNTPDatagramHandler(
            stratum: stratum,
            referenceID: refID,
            clock: clockFn
        ) { [weak self] remote, version, ok, reason, timestamp in
            Task { [weak self] in
                await self?.recordPacketOutcome(
                    remote: remote,
                    version: version,
                    succeeded: ok,
                    reason: reason,
                    timestamp: timestamp
                )
            }
        }

        let bootstrap = DatagramBootstrap(group: group)
            .channelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .channelInitializer { channel in
                channel.pipeline.addHandler(handler)
            }

        do {
            let boundChannel = try await bootstrap.bind(
                host: configuration.host,
                port: Int(configuration.port)
            ).get()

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
            throw Self.classifyBindError(error, port: configuration.port)
        }
    }

    /// Stop listening and release the UDP socket.
    public func stop() async {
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

    private static func classifyBindError(_ error: Error, port: UInt16) -> SNTPServerError {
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

public enum SNTPClientError: Error, LocalizedError, Sendable {
    case timeout
    case malformedReply

    public var errorDescription: String? {
        switch self {
        case .timeout:
            return "Timed out waiting for an SNTP/NTP reply."
        case .malformedReply:
            return "Received a malformed SNTP/NTP reply."
        }
    }
}

public struct SNTPQueryResult: Sendable, Equatable {
    public let request: SNTPPacket
    public let reply: SNTPPacket
    public let roundTripSeconds: TimeInterval

    public var serverDate: Date {
        reply.transmitTimestamp.date
    }
}

private final class SNTPClientReplyBox: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Data, Error>?

    init(_ continuation: CheckedContinuation<Data, Error>) {
        self.continuation = continuation
    }

    func finish(with result: Result<Data, Error>) {
        lock.lock()
        let cont = continuation
        continuation = nil
        lock.unlock()
        cont?.resume(with: result)
    }
}

private final class SNTPClientHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = AddressedEnvelope<ByteBuffer>
    private let box: SNTPClientReplyBox

    init(box: SNTPClientReplyBox) {
        self.box = box
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let env = unwrapInboundIn(data)
        var buf = env.data
        if let bytes = buf.readBytes(length: buf.readableBytes) {
            box.finish(with: .success(Data(bytes)))
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        box.finish(with: .failure(error))
    }
}

/// Minimal SNTP UDP client for `aft time query` and loopback tests.
public enum SNTPClient {
    public static func query(
        host: String,
        port: UInt16 = SNTPConstants.defaultPort,
        version: UInt8 = 4,
        timeout: Duration = .seconds(3)
    ) async throws -> SNTPQueryResult {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let targetAddress = try SocketAddress.makeAddressResolvingHost(host, port: Int(port))
        let request = SNTPPacket.makeClientRequest(version: version, transmitTime: Date())
        let reqData = request.encode()
        let start = Date()

        do {
            let replyData: Data = try await withCheckedThrowingContinuation { continuation in
                let box = SNTPClientReplyBox(continuation)
                let handler = SNTPClientHandler(box: box)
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
