// TFTPServer.swift
// NetBootServer
//
// SwiftNIO read-only RFC 1350 + RFC 2347/2348/2349 TFTP UDP server (default port 69)
// serving Classic Mac Open Firmware `Mac OS ROM` and NetBoot bootloaders from a
// configured boot root with strict canonical path-traversal enforcement and per-transfer
// ephemeral TID sockets.
//
// Authoritative Specifications:
// - RFC 1350: The TFTP Protocol (Revision 2), July 1992 (§4 TID transfer sockets, §5, §6)
// - RFC 1123 §4.2.3.1: Sorcerer's Apprentice duplicate-ACK suppression
// - RFC 2347 / RFC 2348 / RFC 2349: Option Extension (`OACK`, `blksize`, `tsize`, `timeout`)

#if !os(WASI)
public import Foundation
#else
import Foundation
#endif
import Logging
import Utilities

#if !os(WASI)
import Dispatch
import NIOCore
import NIOPosix
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

private let tftpLogger = Logger(label: "com.codebutler.aftertalk.tftp")

// MARK: - Configuration, Errors, Records, Events & Snapshot

/// Runtime configuration for ``TFTPServer``.
public struct TFTPServerConfiguration: Sendable, Equatable {
    /// Local bind IP address (default `"0.0.0.0"`).
    public var host: String
    /// Initial request UDP port (RFC 1350 §4 default `69`; `0` selects an ephemeral port).
    public var port: UInt16
    /// Canonical root directory from which files are served read-only.
    public var rootDirectory: URL
    /// Upper bound for negotiated RFC 2348 `blksize` (default `1468` bytes to avoid IPv4 fragmentation).
    public var maxBlockSize: Int
    /// Default retransmission interval in seconds when the client does not negotiate `timeout`.
    public var defaultTimeoutSeconds: Int
    /// Maximum retransmission attempts per unacknowledged packet before aborting a transfer.
    public var maxRetries: Int
    /// Directories below `rootDirectory` that are not served.
    public var excludedDirectories: [URL]

    /// Create a TFTP server configuration.
    public init(
        host: String = "0.0.0.0",
        port: UInt16 = TFTPConstants.defaultPort,
        rootDirectory: URL,
        maxBlockSize: Int = TFTPConstants.defaultMaxBlockSize,
        defaultTimeoutSeconds: Int = TFTPConstants.defaultTimeoutSeconds,
        maxRetries: Int = TFTPConstants.defaultMaxRetries,
        excludedDirectories: [URL] = []
    ) {
        self.excludedDirectories = excludedDirectories
        self.host = host
        self.port = port
        self.rootDirectory = rootDirectory
        self.maxBlockSize = maxBlockSize
        self.defaultTimeoutSeconds = defaultTimeoutSeconds
        self.maxRetries = maxRetries
    }
}

/// Bind and startup errors thrown by ``TFTPServer/start()``.
public enum TFTPServerError: Error, LocalizedError, Sendable, Equatable {
    /// OS denied binding a privileged UDP port (< 1024, such as RFC 1350 §4 port 69).
    case permissionDenied(port: UInt16)
    /// Another TFTP daemon is already bound to `port`.
    case addressInUse(port: UInt16)
    /// Configured `rootDirectory` does not exist or is not a directory.
    case invalidRootDirectory(String)
    /// Generic UDP bind failure.
    case bindFailed(port: UInt16, underlying: String)

    public var errorDescription: String? {
        switch self {
        case .permissionDenied(let port):
            return "TFTP UDP port \(port) requires administrator privileges (run with sudo or choose a port ≥ 1024 for testing)."
        case .addressInUse(let port):
            return "TFTP UDP port \(port) is already in use by another service (disable macOS tftpd or choose another port)."
        case .invalidRootDirectory(let path):
            return "TFTP root directory does not exist or is not a folder: \(path)"
        case .bindFailed(let port, let underlying):
            return "Failed to bind TFTP server on UDP port \(port): \(underlying)"
        }
    }
}

/// Audit record for a single TFTP transfer handled by ``TFTPServer``.
public struct TFTPTransferRecord: Sendable, Equatable, Identifiable {
    /// Monotonically increasing record ID.
    public let id: UInt64
    /// Timestamp when the transfer began or completed.
    public let timestamp: Date
    /// Client UDP socket address (`"ip:port"`).
    public let clientAddress: String
    /// Requested filename from the client `RRQ`.
    public let filename: String
    /// Negotiated block size in bytes (`512` default, or RFC 2348 negotiated value).
    public let blockSize: Int
    /// Total bytes transferred to the client.
    public let bytesSent: UInt64
    /// Whether the transfer completed cleanly.
    public let succeeded: Bool
    /// Human-readable status or error detail.
    public let detail: String

    public init(
        id: UInt64,
        timestamp: Date,
        clientAddress: String,
        filename: String,
        blockSize: Int,
        bytesSent: UInt64,
        succeeded: Bool,
        detail: String
    ) {
        self.id = id
        self.timestamp = timestamp
        self.clientAddress = clientAddress
        self.filename = filename
        self.blockSize = blockSize
        self.bytesSent = bytesSent
        self.succeeded = succeeded
        self.detail = detail
    }
}

/// Asynchronous lifecycle and transfer events emitted by ``TFTPServer``.
public enum TFTPServerEvent: Sendable, Equatable {
    case started(host: String, port: UInt16)
    case transferCompleted(TFTPTransferRecord)
    case requestRejected(clientAddress: String, filename: String, code: TFTPErrorCode, reason: String)
    case stopped
}

/// Point-in-time snapshot returned by ``TFTPServer/snapshot()``.
public struct TFTPServerSnapshot: Sendable, Equatable {
    public let isRunning: Bool
    public let boundHost: String
    public let boundPort: UInt16?
    public let activeTransfers: Int
    public let transfersCompleted: UInt64
    public let requestsRejected: UInt64
    public let totalBytesSent: UInt64
    public let recentTransfers: [TFTPTransferRecord]

    public init(
        isRunning: Bool,
        boundHost: String,
        boundPort: UInt16?,
        activeTransfers: Int,
        transfersCompleted: UInt64,
        requestsRejected: UInt64,
        totalBytesSent: UInt64,
        recentTransfers: [TFTPTransferRecord]
    ) {
        self.isRunning = isRunning
        self.boundHost = boundHost
        self.boundPort = boundPort
        self.activeTransfers = activeTransfers
        self.transfersCompleted = transfersCompleted
        self.requestsRejected = requestsRejected
        self.totalBytesSent = totalBytesSent
        self.recentTransfers = recentTransfers
    }
}

// MARK: - Per-Transfer Ephemeral TID Handler (RFC 1350 §4)

/// Dedicated SwiftNIO UDP handler bound to an ephemeral local port (server TID) for one
/// RFC 1350 §4 / RFC 2347 read transfer session.
///
/// Using a dedicated ephemeral UDP port per transfer matches RFC 1350 §4 ("both hosts choose
/// a Transfer Identifier (TID) ... used as the source and destination ports") and allows
/// multiple Classic Macs to boot concurrently off port 69 without packet interleaving.
private final class TFTPTransferSessionHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = AddressedEnvelope<ByteBuffer>
    typealias OutboundOut = AddressedEnvelope<ByteBuffer>

    private let clientAddress: SocketAddress
    private let filename: String
    private let fileHandle: FileHandle
    private var transfer: TFTPReadTransfer
    private var retryTimer: Scheduled<Void>?
    private var finished = false
    /// Whether the client has acknowledged anything, which shows that its address is genuine.
    private var hasClientReplied = false
    /// Retransmissions before the first acknowledgement. An RRQ with a forged source address
    /// must not make the server send many packets to someone else. A real client that lost
    /// all of them repeats its RRQ.
    private static let maxUnverifiedRetries = 2
    private let onComplete: @Sendable (Bool, UInt64, Int, String) -> Void

    init(
        clientAddress: SocketAddress,
        filename: String,
        fileHandle: FileHandle,
        transfer: TFTPReadTransfer,
        onComplete: @escaping @Sendable (Bool, UInt64, Int, String) -> Void
    ) {
        self.clientAddress = clientAddress
        self.filename = filename
        self.fileHandle = fileHandle
        self.transfer = transfer
        self.onComplete = onComplete
    }

    /// Transmit the initial `OACK` or `DATA(1)` packet once the ephemeral TID channel becomes active.
    func startTransfer(on channel: any Channel, initialPacket: TFTPPacket) {
        sendPacket(initialPacket, on: channel)
        guard transfer.phase != .failed else {
            finish(succeeded: false, detail: "File read failed", channel: channel)
            return
        }
        scheduleTimeout(on: channel)
    }

    /// End the transfer if the client has stopped answering it, so that a client that restarted
    /// on the same port can begin again. Called on the channel's event loop.
    func endIfStalled(on channel: any Channel) -> Bool {
        guard !finished else { return true }
        guard hasClientReplied, transfer.retryCount > 0 else { return false }
        finish(succeeded: false, detail: "Client restarted the transfer", channel: channel)
        return true
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard !finished else { return }
        let envelope = unwrapInboundIn(data)

        // RFC 1350 §4: Any datagram arriving from an unexpected client TID receives ERROR(5)
        // without aborting the active transfer with the legitimate client.
        if envelope.remoteAddress != clientAddress {
            // Only an ACK can come from a client. An ERROR in particular is never answered (RFC 1350 §2).
            guard envelope.data.getInteger(at: envelope.data.readerIndex, as: UInt16.self) == TFTPOpcode.ack.rawValue else {
                return
            }
            let errData = TFTPPacket.error(code: .unknownTransferID, message: "Unknown transfer ID").encode()
            var buf = context.channel.allocator.buffer(capacity: errData.count)
            buf.writeBytes(errData)
            context.writeAndFlush(wrapOutboundOut(AddressedEnvelope(remoteAddress: envelope.remoteAddress, data: buf)), promise: nil)
            return
        }

        var buf = envelope.data
        guard let bytes = buf.readBytes(length: buf.readableBytes),
              let packet = try? TFTPPacket.parse(Data(bytes)) else {
            return
        }

        switch packet {
        case .ack(let blockNumber):
            hasClientReplied = true
            let action = transfer.handleAck(blockNumber: blockNumber) { offset, length in
                Self.readSlice(from: fileHandle, offset: offset, length: length)
            }
            switch action {
            case .send(let nextPacket):
                retryTimer?.cancel()
                sendPacket(nextPacket, on: context.channel)
                scheduleTimeout(on: context.channel)

            case .completed:
                finish(
                    succeeded: true,
                    detail: "Sent \(transfer.bytesAcknowledged) bytes (blksize \(transfer.negotiated.blockSize))",
                    channel: context.channel
                )

            case .ignore:
                // RFC 1123 §4.2.3.1: ignore duplicate ACK without retransmitting.
                break

            case .sendError(let code, let message):
                sendPacket(.error(code: code, message: message), on: context.channel)
                finish(succeeded: false, detail: message, channel: context.channel)

            case .aborted:
                finish(succeeded: false, detail: "Transfer aborted", channel: context.channel)
            }

        case .error(let code, let msg):
            finish(succeeded: false, detail: "Client error \(code.rawValue): \(msg)", channel: context.channel)

        default:
            sendPacket(.error(code: .illegalOperation, message: "Unexpected TFTP opcode during read transfer"), on: context.channel)
            finish(succeeded: false, detail: "Illegal TFTP operation", channel: context.channel)
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        finish(succeeded: false, detail: error.localizedDescription, channel: context.channel)
    }

    func channelInactive(context: ChannelHandlerContext) {
        if !finished {
            finish(succeeded: false, detail: "Channel closed", channel: context.channel)
        }
    }

    /// Arm the RFC 1350 §6 / RFC 2349 §2 retransmission timer on this channel's NIO EventLoop.
    private func scheduleTimeout(on channel: any Channel) {
        retryTimer?.cancel()
        let timeoutSec = Int64(max(1, transfer.negotiated.timeoutSeconds))
        retryTimer = channel.eventLoop.scheduleTask(in: .seconds(timeoutSec)) { [weak self, weak channel] in
            guard let self, let channel, !self.finished else { return }
            if !self.hasClientReplied, self.transfer.retryCount >= Self.maxUnverifiedRetries {
                self.finish(succeeded: false, detail: "No reply from client", channel: channel)
                return
            }
            switch self.transfer.handleTimeout() {
            case .send(let resend):
                self.sendPacket(resend, on: channel)
                self.scheduleTimeout(on: channel)
            case .aborted:
                self.finish(succeeded: false, detail: "Timed out after \(self.transfer.maxRetries) retries", channel: channel)
            default:
                break
            }
        }
    }

    private func sendPacket(_ packet: TFTPPacket, on channel: any Channel) {
        let encoded = packet.encode()
        var buf = channel.allocator.buffer(capacity: encoded.count)
        buf.writeBytes(encoded)
        let env = AddressedEnvelope(remoteAddress: clientAddress, data: buf)
        channel.writeAndFlush(env, promise: nil)
    }

    private func finish(succeeded: Bool, detail: String, channel: any Channel) {
        guard !finished else { return }
        finished = true
        retryTimer?.cancel()
        retryTimer = nil
        try? fileHandle.close()
        channel.close(promise: nil)
        onComplete(succeeded, transfer.bytesAcknowledged, transfer.negotiated.blockSize, detail)
    }

    /// Read up to `length` bytes at `offset` from an open `FileHandle`.
    static func readSlice(from handle: FileHandle, offset: UInt64, length: Int) -> Data {
        guard length > 0 else { return Data() }
        do {
            try handle.seek(toOffset: offset)
            return (try handle.read(upToCount: length)) ?? Data()
        } catch {
            return Data()
        }
    }
}

// MARK: - Main Port 69 Listener Handler

/// SwiftNIO UDP handler bound to port 69 (or configured TFTP port) accepting initial `RRQ` datagrams.
private final class TFTPListenerHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = AddressedEnvelope<ByteBuffer>
    typealias OutboundOut = AddressedEnvelope<ByteBuffer>

    private let onDatagram: @Sendable (SocketAddress, Data) -> Void

    init(onDatagram: @escaping @Sendable (SocketAddress, Data) -> Void) {
        self.onDatagram = onDatagram
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let env = unwrapInboundIn(data)
        var buf = env.data
        guard let bytes = buf.readBytes(length: buf.readableBytes) else { return }
        onDatagram(env.remoteAddress, Data(bytes))
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        tftpLogger.debug("TFTP listener channel error: \(error)")
    }
}

// MARK: - TFTP Server Actor

/// Lightweight read-only RFC 1350 + RFC 2347/2348/2349 TFTP UDP server for Classic Mac NetBoot.
///
/// Serves `Mac OS ROM` and bootloader files from `configuration.rootDirectory`, strictly
/// validating every `RRQ` path with ``TFTPPathValidator/resolveSafePath(requested:rootDirectory:)``
/// before opening files and spawning a dedicated ephemeral UDP TID socket per transfer.
public actor TFTPServer {
    private static let maxRecentTransfers = 50
    /// Most simultaneous transfers. Each holds a socket and an open file.
    private static let maxTransfers = 64
    /// Most simultaneous transfers for one IP address.
    private static let maxTransfersPerHost = 8

    /// Identifies a transfer by client TID and file, so a repeated RRQ is recognized.
    private struct TransferKey: Hashable {
        let clientAddress: String
        let filename: String
    }

    /// A transfer in progress.
    private struct ActiveTransfer {
        let id: UInt64
        let host: String
        let handler: TFTPTransferSessionHandler
        /// `nil` until the transfer socket is bound.
        var channel: (any Channel)?
    }

    /// Immutable configuration provided at initialization.
    public let configuration: TFTPServerConfiguration
    private let onEvent: (@Sendable (TFTPServerEvent) async -> Void)?

    private var eventLoopGroup: MultiThreadedEventLoopGroup?
    private var listenerChannel: (any Channel)?
    private var boundPortValue: UInt16?
    private var isRunning = false

    private var activeTransfers: [TransferKey: ActiveTransfer] = [:]
    private var nextTransferID: UInt64 = 1
    private var nextRecordID: UInt64 = 1
    private var transfersCompleted: UInt64 = 0
    private var requestsRejected: UInt64 = 0
    private var totalBytesSent: UInt64 = 0
    private var recentTransfers: [TFTPTransferRecord] = []

    /// Create a read-only TFTP server actor.
    public init(
        configuration: TFTPServerConfiguration,
        onEvent: (@Sendable (TFTPServerEvent) async -> Void)? = nil
    ) {
        self.configuration = configuration
        self.onEvent = onEvent
    }

    /// Actual bound UDP listening port while running, or `nil` when stopped.
    public var boundPort: UInt16? { boundPortValue }

    private var isStarting = false
    private var lifecycleGeneration: UInt64 = 0

    /// Start listening on UDP `configuration.host:configuration.port` and return the actual bound port.
    @discardableResult
    public func start() async throws -> UInt16 {
        if isRunning, let port = boundPortValue {
            return port
        }
        guard !isStarting else {
            throw TFTPServerError.bindFailed(port: configuration.port, underlying: "TFTPServer start already in progress")
        }

        // Verify root directory exists and is a directory before binding UDP port 69.
        var isDir: ObjCBool = false
        guard unsafe FileManager.default.fileExists(atPath: configuration.rootDirectory.path, isDirectory: &isDir),
              isDir.boolValue else {
            throw TFTPServerError.invalidRootDirectory(configuration.rootDirectory.path)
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
        let handler = TFTPListenerHandler { [weak self] remoteAddress, payload in
            // Datagrams can come faster than they are handled. TFTP clients ask again (RFC 1350 section 2).
            guard pending.acquire() else { return }
            Task { [weak self] in
                await self?.handleIncomingDatagram(from: remoteAddress, data: payload)
                pending.release()
            }
        }

        // Enable SO_REUSEADDR only for explicit non-zero ports (e.g. UDP 69); leave it disabled
        // for ephemeral `port == 0` so Linux `udp_lib_get_port()` never collides concurrent sockets.
        var bootstrap = DatagramBootstrap(group: group)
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
            self.listenerChannel = bound
            self.boundPortValue = actualPort
            self.isRunning = true

            tftpLogger.info("TFTPServer listening on udp://\(configuration.host):\(actualPort) root=\(configuration.rootDirectory.path)")
            await onEvent?(.started(host: configuration.host, port: actualPort))
            return actualPort
        } catch {
            try? await group.shutdownGracefully()
            if error is CancellationError { throw error }
            throw Self.classifyBindError(error, port: configuration.port)
        }
    }

    /// Stop listening and gracefully shut down the NIO event loop group (closing all active TIDs).
    public func stop() async {
        lifecycleGeneration &+= 1
        isStarting = false
        guard isRunning || listenerChannel != nil || eventLoopGroup != nil else { return }
        isRunning = false

        if let ch = listenerChannel {
            listenerChannel = nil
            try? await ch.close().get()
        }
        if let group = eventLoopGroup {
            eventLoopGroup = nil
            try? await group.shutdownGracefully()
        }

        boundPortValue = nil
        activeTransfers.removeAll()
        await onEvent?(.stopped)
    }

    /// Return a live status snapshot for CLI output and Platinum GUI tables.
    public func snapshot() -> TFTPServerSnapshot {
        TFTPServerSnapshot(
            isRunning: isRunning,
            boundHost: configuration.host,
            boundPort: boundPortValue,
            activeTransfers: activeTransfers.count,
            transfersCompleted: transfersCompleted,
            requestsRejected: requestsRejected,
            totalBytesSent: totalBytesSent,
            recentTransfers: recentTransfers
        )
    }

    // MARK: - Request Dispatch

    /// Process a datagram received on the main TFTP listening port (port 69).
    private func handleIncomingDatagram(from remote: SocketAddress, data: Data) async {
        guard isRunning, let listenerChannel, let group = eventLoopGroup else { return }
        let clientDesc = Self.formatAddress(remote)

        // Only requests belong on this port (RFC 1350 §4), and an ERROR is never answered (RFC 1350 §2).
        guard let opcode = data.first.flatMap({ high in data.dropFirst().first.map { UInt16(high) << 8 | UInt16($0) } }),
              opcode == TFTPOpcode.rrq.rawValue || opcode == TFTPOpcode.wrq.rawValue else {
            tftpLogger.debug("TFTP ignored a packet that is no request from \(clientDesc)")
            return
        }

        let packet: TFTPPacket
        do {
            packet = try TFTPPacket.parse(data)
        } catch {
            await rejectRequest(
                on: listenerChannel,
                to: remote,
                clientDesc: clientDesc,
                filename: "<malformed>",
                code: .illegalOperation,
                reason: "Malformed TFTP request"
            )
            return
        }

        switch packet {
        case .rrq(let filename, let mode, let options):
            // RFC 1350 §5: Classic NetBoot Open Firmware uses binary `octet` mode; also allow `netascii` read.
            guard mode == .octet || mode == .netascii else {
                await rejectRequest(
                    on: listenerChannel,
                    to: remote,
                    clientDesc: clientDesc,
                    filename: filename,
                    code: .illegalOperation,
                    reason: "Unsupported TFTP mode '\(mode.rawValue)'"
                )
                return
            }

            // Strictly validate path safety and symlink containment before touching the filesystem.
            guard let safeURL = TFTPPathValidator.resolveSafePath(
                requested: filename,
                rootDirectory: configuration.rootDirectory
            ), !isExcluded(safeURL) else {
                await rejectRequest(
                    on: listenerChannel,
                    to: remote,
                    clientDesc: clientDesc,
                    filename: filename,
                    code: .accessViolation,
                    reason: "Access violation (unsafe path)"
                )
                return
            }

            var isDir: ObjCBool = false
            guard unsafe FileManager.default.fileExists(atPath: safeURL.path, isDirectory: &isDir),
                  !isDir.boolValue else {
                await rejectRequest(
                    on: listenerChannel,
                    to: remote,
                    clientDesc: clientDesc,
                    filename: filename,
                    code: .fileNotFound,
                    reason: "File not found"
                )
                return
            }

            let key = TransferKey(clientAddress: clientDesc, filename: filename)
            let host = remote.ipAddress ?? clientDesc
            guard await admitTransfer(key, host: host), isRunning else { return }

            let fileSize: UInt64
            let fileHandle: FileHandle
            do {
                let attrs = try FileManager.default.attributesOfItem(atPath: safeURL.path)
                fileSize = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
                fileHandle = try FileHandle(forReadingFrom: safeURL)
            } catch {
                await rejectRequest(
                    on: listenerChannel,
                    to: remote,
                    clientDesc: clientDesc,
                    filename: filename,
                    code: .accessViolation,
                    reason: "Unable to open file"
                )
                return
            }

            // Initialize RFC 1350 / RFC 2347 transfer state machine and obtain initial OACK or DATA(1).
            let (transfer, initialPacket) = TFTPReadTransfer.start(
                requestedOptions: options,
                fileSize: fileSize,
                maxBlockSize: configuration.maxBlockSize,
                defaultTimeoutSeconds: configuration.defaultTimeoutSeconds,
                maxRetries: configuration.maxRetries
            ) { offset, length in
                TFTPTransferSessionHandler.readSlice(from: fileHandle, offset: offset, length: length)
            }

            let transferID = nextTransferID
            nextTransferID += 1
            let sessionHandler = TFTPTransferSessionHandler(
                clientAddress: remote,
                filename: filename,
                fileHandle: fileHandle,
                transfer: transfer
            ) { [weak self] succeeded, bytesSent, blksize, detail in
                Task { [weak self] in
                    await self?.recordTransferFinished(
                        key: key,
                        transferID: transferID,
                        clientDesc: clientDesc,
                        filename: filename,
                        blockSize: blksize,
                        bytesSent: bytesSent,
                        succeeded: succeeded,
                        detail: detail
                    )
                }
            }

            activeTransfers[key] = ActiveTransfer(id: transferID, host: host, handler: sessionHandler, channel: nil)

            // RFC 1350 §4: Bind a fresh ephemeral UDP socket (server TID) matching client IP family.
            let bindHost = remote.protocol == .inet6 ? "::" : configuration.host
            let tidBootstrap = DatagramBootstrap(group: group)
                .channelInitializer { channel in
                    channel.pipeline.addHandler(sessionHandler)
                }

            do {
                let tidChannel = try await tidBootstrap.bind(host: bindHost, port: 0).get()
                if activeTransfers[key]?.id == transferID {
                    activeTransfers[key]?.channel = tidChannel
                }
                tidChannel.eventLoop.execute {
                    sessionHandler.startTransfer(on: tidChannel, initialPacket: initialPacket)
                }
            } catch {
                try? fileHandle.close()
                removeTransfer(key, id: transferID)
                await rejectRequest(
                    on: listenerChannel,
                    to: remote,
                    clientDesc: clientDesc,
                    filename: filename,
                    code: .notDefined,
                    reason: "Failed to allocate transfer socket"
                )
            }

        case .wrq(let filename, _, _):
            // Security invariant: NetBoot TFTP server is strictly read-only.
            await rejectRequest(
                on: listenerChannel,
                to: remote,
                clientDesc: clientDesc,
                filename: filename,
                code: .accessViolation,
                reason: "Read-only TFTP server (WRQ disabled)"
            )

        case .data, .ack, .error, .oack:
            break // Dropped above.
        }
    }

    /// Whether `file` lies in one of the excluded directories. The comparison ignores case
    /// because the file system may.
    private func isExcluded(_ file: URL) -> Bool {
        let root = configuration.rootDirectory.resolvingSymlinksInPath().standardizedFileURL.path
        let path = file.path.lowercased()
        return configuration.excludedDirectories.contains { directory in
            let excluded = directory.resolvingSymlinksInPath().standardizedFileURL.path
            // Excluding the root itself, or a parent, would disable the server.
            guard excluded.hasPrefix(root + "/") else { return false }
            return path == excluded.lowercased() || path.hasPrefix(excluded.lowercased() + "/")
        }
    }

    /// Decide whether an RRQ starts a new transfer.
    ///
    /// A repeated RRQ is ignored: the transfer it started retransmits its own first packet
    /// (RFC 1123 §4.2.3.1). Over the limits, the RRQ is dropped without an ERROR so that the
    /// client asks again instead of giving up.
    private func admitTransfer(_ key: TransferKey, host: String) async -> Bool {
        if let existing = activeTransfers[key] {
            guard let channel = existing.channel else { return false }
            let handler = existing.handler
            let ended = (try? await channel.eventLoop.submit { handler.endIfStalled(on: channel) }.get()) ?? true
            guard ended else { return false }
            removeTransfer(key, id: existing.id)
        }
        // Checked after the suspension above, and without another one before registration.
        guard activeTransfers[key] == nil,
              activeTransfers.count < Self.maxTransfers,
              activeTransfers.values.count(where: { $0.host == host }) < Self.maxTransfersPerHost else {
            requestsRejected += 1
            tftpLogger.debug("TFTP ignored \(key.filename) from \(key.clientAddress): too many transfers")
            return false
        }
        return true
    }

    /// Forget a transfer, unless a newer one took over its key.
    private func removeTransfer(_ key: TransferKey, id: UInt64) {
        if activeTransfers[key]?.id == id {
            activeTransfers.removeValue(forKey: key)
        }
    }

    private func rejectRequest(
        on channel: any Channel,
        to remote: SocketAddress,
        clientDesc: String,
        filename: String,
        code: TFTPErrorCode,
        reason: String
    ) async {
        requestsRejected += 1
        let encoded = TFTPPacket.error(code: code, message: reason).encode()
        var buf = channel.allocator.buffer(capacity: encoded.count)
        buf.writeBytes(encoded)
        let env = AddressedEnvelope(remoteAddress: remote, data: buf)
        channel.writeAndFlush(env, promise: nil)

        let record = TFTPTransferRecord(
            id: nextRecordID,
            timestamp: Date(),
            clientAddress: clientDesc,
            filename: filename,
            blockSize: TFTPConstants.defaultBlockSize,
            bytesSent: 0,
            succeeded: false,
            detail: "Rejected (\(code.rawValue)): \(reason)"
        )
        nextRecordID += 1
        appendRecord(record)

        tftpLogger.debug("TFTP rejected \(filename) from \(clientDesc): \(reason)")
        await onEvent?(.requestRejected(clientAddress: clientDesc, filename: filename, code: code, reason: reason))
    }

    private func recordTransferFinished(
        key: TransferKey,
        transferID: UInt64,
        clientDesc: String,
        filename: String,
        blockSize: Int,
        bytesSent: UInt64,
        succeeded: Bool,
        detail: String
    ) async {
        removeTransfer(key, id: transferID)
        if succeeded {
            transfersCompleted += 1
            totalBytesSent += bytesSent
        }
        let record = TFTPTransferRecord(
            id: nextRecordID,
            timestamp: Date(),
            clientAddress: clientDesc,
            filename: filename,
            blockSize: blockSize,
            bytesSent: bytesSent,
            succeeded: succeeded,
            detail: detail
        )
        nextRecordID += 1
        appendRecord(record)
        await onEvent?(.transferCompleted(record))
    }

    private func appendRecord(_ record: TFTPTransferRecord) {
        recentTransfers.insert(record, at: 0)
        if recentTransfers.count > Self.maxRecentTransfers {
            recentTransfers.removeLast(recentTransfers.count - Self.maxRecentTransfers)
        }
    }

    private static func formatAddress(_ address: SocketAddress) -> String {
        if let ip = address.ipAddress, let port = address.port {
            return "\(ip):\(port)"
        }
        return address.description
    }

    private static func classifyBindError(_ error: any Error, port: UInt16) -> TFTPServerError {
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
