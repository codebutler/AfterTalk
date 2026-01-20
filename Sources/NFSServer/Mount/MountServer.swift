// MountServer.swift
// NFSServer
//
// NFS Mount protocol server (RFC 1813 Appendix I)

import Foundation
import NIOCore
import NIOPosix
import Logging

/// Mount protocol procedure codes
public enum MountProcedure: UInt32 {
    case null = 0
    case mnt = 1      // Mount a filesystem
    case dump = 2     // Return mount entries
    case umnt = 3     // Unmount a filesystem
    case umntall = 4  // Unmount all filesystems
    case export = 5   // Return export list
}

/// Mount status codes
public enum MountStatus: UInt32, Sendable {
    case ok = 0
    case perm = 1
    case noent = 2
    case io = 5
    case acces = 13
    case notdir = 20
    case inval = 22
    case nametoolong = 63
    case notsupp = 10004
    case serverfault = 10006
}

/// An exported filesystem
public struct MountExport: Sendable {
    public let path: String
    public let groups: [String]  // Allowed client groups (empty = all)

    public init(path: String, groups: [String] = []) {
        self.path = path
        self.groups = groups
    }
}

/// Mount server
public actor MountServer {
    private let logger = Logger(label: "com.classicshare.nfs.mount")

    private var exports: [String: MountExport] = [:]
    private var mountedClients: [(client: String, path: String)] = []
    private var channel: Channel?
    private let eventLoopGroup: EventLoopGroup
    private let port: UInt16

    // Callback to get root file handle for an export
    private let getRootHandle: @Sendable (String) async -> NFS3FileHandle?

    public init(
        port: UInt16 = 20048,
        eventLoopGroup: EventLoopGroup,
        getRootHandle: @escaping @Sendable (String) async -> NFS3FileHandle?
    ) {
        self.port = port
        self.eventLoopGroup = eventLoopGroup
        self.getRootHandle = getRootHandle
    }

    /// Add an export
    public func addExport(_ export: MountExport) {
        exports[export.path] = export
        logger.info("Added export: \(export.path)")
    }

    /// Get the TCP port we're listening on
    public func getPort() -> UInt16 {
        return port
    }

    /// Start the mount server
    public func start() async throws {
        let serverRef = self

        let bootstrap = ServerBootstrap(group: eventLoopGroup)
            .serverChannelOption(ChannelOptions.backlog, value: 256)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                channel.pipeline.addHandler(ByteToMessageHandler(RPCRecordDecoder())).flatMap {
                    channel.pipeline.addHandler(MessageToByteHandler(RPCRecordEncoder()))
                }.flatMap {
                    channel.pipeline.addHandler(MountHandler(server: serverRef))
                }
            }

        channel = try await bootstrap.bind(host: "0.0.0.0", port: Int(port)).get()
        logger.info("Mount server listening on port \(port)")
    }

    /// Stop the server
    public func stop() async throws {
        try await channel?.close()
        channel = nil
    }

    /// Mount an export (returns file handle)
    fileprivate func mount(path: String, client: String) async -> (MountStatus, NFS3FileHandle?) {
        guard exports[path] != nil else {
            return (.noent, nil)
        }

        guard let handle = await getRootHandle(path) else {
            return (.serverfault, nil)
        }

        mountedClients.append((client: client, path: path))
        logger.info("Client \(client) mounted \(path)")
        return (.ok, handle)
    }

    /// Unmount an export
    fileprivate func unmount(path: String, client: String) {
        mountedClients.removeAll { $0.client == client && $0.path == path }
        logger.info("Client \(client) unmounted \(path)")
    }

    /// Unmount all for a client
    fileprivate func unmountAll(client: String) {
        mountedClients.removeAll { $0.client == client }
        logger.info("Client \(client) unmounted all")
    }

    /// Get export list
    fileprivate func getExports() -> [MountExport] {
        return Array(exports.values)
    }

    /// Get mount list
    fileprivate func getMounts() -> [(client: String, path: String)] {
        return mountedClients
    }
}

/// Channel handler for mount requests
final class MountHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    private let logger = Logger(label: "com.classicshare.nfs.mount.handler")
    private let server: MountServer

    init(server: MountServer) {
        self.server = server
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var buffer = unwrapInboundIn(data)
        let bytes = Data(buffer.readableBytesView)
        buffer.moveReaderIndex(forwardBy: buffer.readableBytes)

        logger.info("Mount: received \(bytes.count) bytes")

        var reader = XDRReader(data: bytes)
        guard let call = try? RPCCallMessage(reader: &reader) else {
            logger.warning("Mount: failed to parse RPC call")
            return
        }

        logger.info("Mount: RPC call prog=\(call.program) vers=\(call.programVersion) proc=\(call.procedure)")

        // Verify it's for mount program
        guard call.program == RPCProgram.mount.rawValue else {
            logger.warning("Mount: wrong program \(call.program), expected \(RPCProgram.mount.rawValue)")
            let reply = RPCReplyBuilder.programUnavailable(xid: call.xid)
            writeReply(channel: context.channel, data: reply)
            return
        }

        // Check version (we support v1 and v3)
        guard call.programVersion == 1 || call.programVersion == 3 else {
            logger.warning("Mount: unsupported version \(call.programVersion)")
            let reply = RPCReplyBuilder.programMismatch(xid: call.xid, low: 1, high: 3)
            writeReply(channel: context.channel, data: reply)
            return
        }

        // Get client address
        let clientAddr = context.remoteAddress?.description ?? "unknown"

        // Capture channel (Sendable) instead of context
        let channel = context.channel

        Task {
            let reply = await self.handleProcedure(call, clientAddr: clientAddr)
            channel.eventLoop.execute {
                self.writeReply(channel: channel, data: reply)
            }
        }
    }

    private func handleProcedure(_ call: RPCCallMessage, clientAddr: String) async -> Data {
        guard let procedure = MountProcedure(rawValue: call.procedure) else {
            return RPCReplyBuilder.procedureUnavailable(xid: call.xid)
        }

        logger.debug("Mount procedure: \(procedure) from \(clientAddr)")

        switch procedure {
        case .null:
            return handleNull(call)

        case .mnt:
            return await handleMount(call, clientAddr: clientAddr)

        case .dump:
            return await handleDump(call)

        case .umnt:
            return await handleUnmount(call, clientAddr: clientAddr)

        case .umntall:
            return await handleUnmountAll(call, clientAddr: clientAddr)

        case .export:
            return await handleExport(call)
        }
    }

    private func handleNull(_ call: RPCCallMessage) -> Data {
        return RPCReplyBuilder.success(xid: call.xid, body: Data())
    }

    private func handleMount(_ call: RPCCallMessage, clientAddr: String) async -> Data {
        var reader = XDRReader(data: call.body)

        guard let path = try? reader.readString() else {
            return RPCReplyBuilder.garbageArgs(xid: call.xid)
        }

        logger.info("MNT request for '\(path)' from \(clientAddr)")

        let (status, handle) = await server.mount(path: path, client: clientAddr)

        var writer = XDRWriter()
        writer.writeUInt32(status.rawValue)

        if status == .ok, let handle = handle {
            // Write file handle
            writer.writeOpaque(handle.data)

            // Write auth flavors (we support AUTH_SYS)
            writer.writeUInt32(1)  // Count of flavors
            writer.writeUInt32(RPCAuthFlavor.sys.rawValue)
        }

        return RPCReplyBuilder.success(xid: call.xid, body: writer.bytes)
    }

    private func handleUnmount(_ call: RPCCallMessage, clientAddr: String) async -> Data {
        var reader = XDRReader(data: call.body)

        guard let path = try? reader.readString() else {
            return RPCReplyBuilder.garbageArgs(xid: call.xid)
        }

        await server.unmount(path: path, client: clientAddr)
        return RPCReplyBuilder.success(xid: call.xid, body: Data())
    }

    private func handleUnmountAll(_ call: RPCCallMessage, clientAddr: String) async -> Data {
        await server.unmountAll(client: clientAddr)
        return RPCReplyBuilder.success(xid: call.xid, body: Data())
    }

    private func handleDump(_ call: RPCCallMessage) async -> Data {
        let mounts = await server.getMounts()

        var writer = XDRWriter()
        for (client, path) in mounts {
            writer.writeUInt32(1)  // More entries
            writer.writeString(client)
            writer.writeString(path)
        }
        writer.writeUInt32(0)  // End of list

        return RPCReplyBuilder.success(xid: call.xid, body: writer.bytes)
    }

    private func handleExport(_ call: RPCCallMessage) async -> Data {
        let exports = await server.getExports()

        var writer = XDRWriter()
        for export in exports {
            writer.writeUInt32(1)  // More entries
            writer.writeString(export.path)

            // Write groups (allowed hosts)
            for group in export.groups {
                writer.writeUInt32(1)  // More groups
                writer.writeString(group)
            }
            writer.writeUInt32(0)  // End of groups
        }
        writer.writeUInt32(0)  // End of list

        return RPCReplyBuilder.success(xid: call.xid, body: writer.bytes)
    }

    private func writeReply(channel: Channel, data: Data) {
        var buffer = channel.allocator.buffer(capacity: data.count)
        buffer.writeBytes(data)
        channel.writeAndFlush(buffer, promise: nil)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        logger.error("Mount error: \(error)")
        context.close(promise: nil)
    }
}
