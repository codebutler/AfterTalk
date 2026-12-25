// LPRServer.swift
// PAPProtocol
//
// SwiftNIO RFC 1179 LPR/LPD TCP print server (default port 515) for Classic Mac OS 8.1-9
// LaserWriter 8.5.1+ Desktop Printer Utility (LPR) and standard Unix/macOS `lpr` clients.

#if !os(WASI)

import Foundation
import NIOCore
import NIOPosix
import Logging

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

private let lprServerLogger = Logger(label: "com.codebutler.aftertalk.lpr.server")

// MARK: - Configuration & Errors

public struct LPRServerConfiguration: Sendable, Equatable {
    public var printerName: String
    public var bindHost: String
    public var port: UInt16
    public var maxControlFileBytes: Int
    public var maxDataFileBytes: Int

    public init(
        printerName: String = "AfterTalk LaserWriter",
        bindHost: String = "0.0.0.0",
        port: UInt16 = LPRConstants.defaultPort,
        maxControlFileBytes: Int = LPRConstants.defaultMaxControlFileBytes,
        maxDataFileBytes: Int = LPRConstants.defaultMaxDataFileBytes
    ) {
        self.printerName = printerName
        self.bindHost = bindHost
        self.port = port
        self.maxControlFileBytes = maxControlFileBytes
        self.maxDataFileBytes = maxDataFileBytes
    }
}

public enum LPRServerError: Error, LocalizedError, Sendable, Equatable {
    case privilegedPortDenied(port: UInt16)
    case addressInUse(port: UInt16)
    case bindFailed(String)

    public var errorDescription: String? {
        switch self {
        case .privilegedPortDenied(let port):
            return "Cannot bind LPR port \(port): ports below 1024 require elevated privileges. Run with sudo or choose an unprivileged port such as 1515."
        case .addressInUse(let port):
            return "Cannot bind LPR port \(port): address is already in use. Stop any existing LPD/CUPS LPR service or choose another port."
        case .bindFailed(let detail):
            return "Failed to bind LPR TCP listener: \(detail)"
        }
    }
}

// MARK: - Network Helper

public enum LPRNetworkHelper {
    /// Discover active, non-loopback IPv4 addresses on the host for display hints.
    public static func localIPv4Addresses() -> [String] {
        var addrs: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addrs) == 0, let first = addrs else { return [] }
        defer { freeifaddrs(addrs) }

        var results: [String] = []
        var seen = Set<String>()
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let current = ptr {
            defer { ptr = current.pointee.ifa_next }
            let flags = Int(current.pointee.ifa_flags)
            guard (flags & Int(IFF_UP)) != 0, (flags & Int(IFF_LOOPBACK)) == 0 else { continue }
            guard let sa = current.pointee.ifa_addr, sa.pointee.sa_family == sa_family_t(AF_INET) else {
                continue
            }
            var sin = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
            var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            if inet_ntop(AF_INET, &sin.sin_addr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil {
                let ip = String(cString: buf)
                if !ip.hasPrefix("169.254.") && seen.insert(ip).inserted {
                    results.append(ip)
                }
            }
        }
        return results
    }
}

// MARK: - LPR TCP Server Actor

/// SwiftNIO RFC 1179 LPR virtual print server actor.
public actor LPRServer {
    public let configuration: LPRServerConfiguration
    private let onJobReceived: (@Sendable (LPRReceivedJob) async -> Void)?

    /// Actual bound TCP port (useful when `configuration.port == 0` for ephemeral ports).
    public private(set) var boundPort: UInt16 = 0
    public private(set) var isRunning = false
    public private(set) var completedJobCount: Int = 0

    private var eventLoopGroup: MultiThreadedEventLoopGroup?
    private var serverChannel: (any Channel)?
    private var activeChannels: [ObjectIdentifier: any Channel] = [:]

    public init(
        configuration: LPRServerConfiguration = LPRServerConfiguration(),
        onJobReceived: (@Sendable (LPRReceivedJob) async -> Void)? = nil
    ) {
        self.configuration = configuration
        self.onJobReceived = onJobReceived
    }

    public var activeConnectionCount: Int {
        activeChannels.count
    }

    /// Start listening for RFC 1179 TCP connections. Returns the actual bound port.
    @discardableResult
    public func start() async throws -> UInt16 {
        guard !isRunning else { return boundPort }

        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let server = self
        let config = configuration

        let bootstrap = ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.backlog, value: 64)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    let handler = LPRConnectionHandler(server: server, configuration: config, channel: channel)
                    try channel.pipeline.syncOperations.addHandler(handler)
                }
            }
            .childChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelOption(ChannelOptions.tcpOption(.tcp_nodelay), value: 1)
            .childChannelOption(ChannelOptions.allowRemoteHalfClosure, value: true)
            .childChannelOption(ChannelOptions.maxMessagesPerRead, value: 16)

        do {
            let channel = try await bootstrap.bind(host: config.bindHost, port: Int(config.port)).get()
            self.eventLoopGroup = group
            self.serverChannel = channel
            self.boundPort = UInt16(channel.localAddress?.port ?? Int(config.port))
            self.isRunning = true
            lprServerLogger.info("LPRServer '\(config.printerName)' listening on \(config.bindHost):\(boundPort)")
            return boundPort
        } catch {
            try? await group.shutdownGracefully()
            throw Self.classifyBindError(error, host: config.bindHost, port: config.port)
        }
    }

    /// Stop listening, close active client connections, and shut down the NIO event loop group.
    public func stop() async {
        guard isRunning || serverChannel != nil || eventLoopGroup != nil else { return }
        isRunning = false

        let channels = Array(activeChannels.values)
        activeChannels.removeAll()
        for ch in channels {
            try? await ch.close()
        }

        if let ch = serverChannel {
            serverChannel = nil
            try? await ch.close()
        }
        if let group = eventLoopGroup {
            eventLoopGroup = nil
            try? await group.shutdownGracefully()
        }
        boundPort = 0
        lprServerLogger.info("LPRServer stopped")
    }

    // MARK: - Internal Connection Coordination

    func registerChannel(_ channel: any Channel) {
        activeChannels[ObjectIdentifier(channel)] = channel
    }

    func unregisterChannel(_ channel: any Channel) {
        activeChannels.removeValue(forKey: ObjectIdentifier(channel))
    }

    func formatQueueStatus(queue: String, long: Bool) -> String {
        // Subtract the status-query connection itself so an idle printer reports 0 active jobs.
        let activeJobs = max(0, activeChannels.count - 1)
        return LPRSessionStateMachine.formatQueueStatus(
            printerName: configuration.printerName,
            queue: queue,
            long: long,
            activeJobCount: activeJobs
        )
    }

    func deliverJob(_ raw: LPRCompletedRawJob, peerAddress: String) async {
        completedJobCount += 1
        let job = LPRReceivedJob(
            queue: raw.queue,
            dataFileName: raw.dataFileName,
            data: raw.data,
            controlFile: raw.controlFile,
            metadata: PostScriptMetadata.parse(raw.data),
            peerAddress: peerAddress,
            receivedAt: Date()
        )
        lprServerLogger.info(
            "LPR received job '\(job.title)' (\(job.data.count) bytes) on queue '\(job.effectiveQueue)' from \(job.userHostDisplay)"
        )
        if let handler = onJobReceived {
            await handler(job)
        }
    }

    private static func classifyBindError(_ error: Error, host: String, port: UInt16) -> LPRServerError {
        if let ioError = error as? IOError {
            if (ioError.errnoCode == EACCES || ioError.errnoCode == EPERM) && port > 0 && port < 1024 {
                return .privilegedPortDenied(port: port)
            }
            if ioError.errnoCode == EADDRINUSE {
                return .addressInUse(port: port)
            }
        }
        let desc = "\(error)".lowercased()
        if (desc.contains("permission denied") || desc.contains("eacces") || desc.contains("eperm")) && port > 0 && port < 1024 {
            return .privilegedPortDenied(port: port)
        }
        if desc.contains("address already in use") || desc.contains("eaddrinuse") {
            return .addressInUse(port: port)
        }
        return .bindFailed("\(host):\(port): \(error)")
    }
}

// MARK: - Per-Connection NIO Handler

private final class LPRConnectionHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer

    private let server: LPRServer
    private let channel: any Channel
    private var stateMachine: LPRSessionStateMachine
    private let peerAddress: String

    init(server: LPRServer, configuration: LPRServerConfiguration, channel: any Channel) {
        self.server = server
        self.channel = channel
        self.stateMachine = LPRSessionStateMachine(
            maxControlFileBytes: configuration.maxControlFileBytes,
            maxDataFileBytes: configuration.maxDataFileBytes
        )
        if let remote = channel.remoteAddress {
            self.peerAddress = remote.ipAddress ?? remote.description
        } else {
            self.peerAddress = "TCP"
        }
    }

    func channelActive(context: ChannelHandlerContext) {
        let ch = channel
        let srv = server
        Task { await srv.registerChannel(ch) }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var buf = unwrapInboundIn(data)
        guard let bytes = buf.readBytes(length: buf.readableBytes), !bytes.isEmpty else { return }
        let actions = stateMachine.feed(Data(bytes))
        execute(actions, context: context)
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if let channelEvent = event as? ChannelEvent, case .inputClosed = channelEvent {
            let actions = stateMachine.finishEOF()
            execute(actions, context: context)
        } else {
            context.fireUserInboundEventTriggered(event)
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        let actions = stateMachine.finishEOF()
        execute(actions, context: context)
        let ch = channel
        let srv = server
        Task { await srv.unregisterChannel(ch) }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        lprServerLogger.debug("LPR connection error from \(peerAddress): \(error)")
        context.close(promise: nil)
    }

    private func execute(_ actions: [LPRSessionAction], context: ChannelHandlerContext) {
        var deferCloseForAsyncReply = false
        var shouldClose = false
        var pendingWriteFuture: EventLoopFuture<Void>?

        for action in actions {
            switch action {
            case .sendAck:
                if context.channel.isActive {
                    var buf = context.channel.allocator.buffer(capacity: 1)
                    buf.writeInteger(LPRConstants.ackByte)
                    pendingWriteFuture = context.writeAndFlush(NIOAny(buf))
                }

            case .sendNak:
                if context.channel.isActive {
                    var buf = context.channel.allocator.buffer(capacity: 1)
                    buf.writeInteger(LPRConstants.nakByte)
                    pendingWriteFuture = context.writeAndFlush(NIOAny(buf))
                }

            case .sendQueueStatus(let queue, let long, _):
                deferCloseForAsyncReply = true
                let ch = self.channel
                let srv = self.server
                Task {
                    let text = await srv.formatQueueStatus(queue: queue, long: long)
                    ch.eventLoop.execute {
                        guard ch.isActive else { return }
                        var buf = ch.allocator.buffer(capacity: text.utf8.count)
                        buf.writeString(text)
                        ch.writeAndFlush(buf).whenComplete { _ in
                            ch.close(promise: nil)
                        }
                    }
                }

            case .emitJob(let rawJob):
                let srv = self.server
                let peer = self.peerAddress
                Task {
                    await srv.deliverJob(rawJob, peerAddress: peer)
                }

            case .closeConnection:
                shouldClose = true
            }
        }

        if shouldClose && !deferCloseForAsyncReply && context.channel.isActive {
            let ch = context.channel
            if let writeFuture = pendingWriteFuture {
                writeFuture.whenComplete { _ in
                    ch.close(promise: nil)
                }
            } else {
                ch.close(promise: nil)
            }
        }
    }
}

#endif // !os(WASI)
