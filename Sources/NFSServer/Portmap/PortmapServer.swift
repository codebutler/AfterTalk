// PortmapServer.swift
// NFSServer
//
// Portmapper (rpcbind) service for NFS
// RFC 1833 - Binding Protocols for ONC RPC Version 2

import Foundation
import NIOCore
import NIOPosix
import Logging

/// Portmap procedure codes
public enum PortmapProcedure: UInt32 {
    case null = 0
    case set = 1
    case unset = 2
    case getport = 3
    case dump = 4
    case callit = 5
}

/// Protocol types
public enum PortmapProtocol: UInt32 {
    case tcp = 6
    case udp = 17
}

/// A registered RPC service
public struct PortmapMapping: Sendable {
    public let program: UInt32
    public let version: UInt32
    public let proto: UInt32  // IPPROTO_TCP=6 or IPPROTO_UDP=17
    public let port: UInt32

    public init(program: UInt32, version: UInt32, proto: UInt32, port: UInt32) {
        self.program = program
        self.version = version
        self.proto = proto
        self.port = port
    }
}

/// Portmapper server on port 111
public actor PortmapServer {
    private let logger = Logger(label: "com.classicshare.nfs.portmap")

    private var mappings: [PortmapMapping] = []
    private var channel: Channel?
    private let eventLoopGroup: EventLoopGroup
    private let port: UInt16

    public init(port: UInt16 = 111, eventLoopGroup: EventLoopGroup) {
        self.port = port
        self.eventLoopGroup = eventLoopGroup
    }

    /// Register a service mapping
    public func register(program: UInt32, version: UInt32, proto: UInt32, port: UInt32) {
        // Remove any existing mapping for this program/version/proto
        mappings.removeAll { $0.program == program && $0.version == version && $0.proto == proto }

        let mapping = PortmapMapping(program: program, version: version, proto: proto, port: port)
        mappings.append(mapping)
        logger.info("Registered: prog=\(program) vers=\(version) proto=\(proto) port=\(port)")
    }

    /// Start the portmapper server
    public func start() async throws {
        let mappingsRef = self

        let bootstrap = ServerBootstrap(group: eventLoopGroup)
            .serverChannelOption(ChannelOptions.backlog, value: 256)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                channel.pipeline.addHandler(ByteToMessageHandler(RPCRecordDecoder())).flatMap {
                    channel.pipeline.addHandler(MessageToByteHandler(RPCRecordEncoder()))
                }.flatMap {
                    channel.pipeline.addHandler(PortmapHandler(server: mappingsRef))
                }
            }

        channel = try await bootstrap.bind(host: "0.0.0.0", port: Int(port)).get()
        logger.info("Portmapper listening on port \(port)")
    }

    /// Stop the server
    public func stop() async throws {
        try await channel?.close()
        channel = nil
    }

    /// Find a mapping
    fileprivate func getPort(program: UInt32, version: UInt32, proto: UInt32) -> UInt32 {
        for m in mappings {
            if m.program == program && m.version == version && m.proto == proto {
                return m.port
            }
        }
        return 0
    }

    /// Get all mappings
    fileprivate func getAllMappings() -> [PortmapMapping] {
        return mappings
    }
}

/// Channel handler for portmap requests
final class PortmapHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    private let logger = Logger(label: "com.classicshare.nfs.portmap.handler")
    private let server: PortmapServer

    init(server: PortmapServer) {
        self.server = server
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var buffer = unwrapInboundIn(data)
        let bytes = Data(buffer.readableBytesView)
        buffer.moveReaderIndex(forwardBy: buffer.readableBytes)

        logger.info("Portmap: received \(bytes.count) bytes")

        var reader = XDRReader(data: bytes)
        guard let call = try? RPCCallMessage(reader: &reader) else {
            logger.warning("Portmap: failed to parse RPC call")
            return
        }

        logger.info("Portmap: RPC call prog=\(call.program) vers=\(call.programVersion) proc=\(call.procedure)")

        // Verify it's for portmap program
        guard call.program == RPCProgram.portmap.rawValue else {
            logger.warning("Portmap: wrong program \(call.program)")
            let reply = RPCReplyBuilder.programUnavailable(xid: call.xid)
            writeReply(channel: context.channel, data: reply)
            return
        }

        // Capture channel (Sendable) instead of context
        let channel = context.channel

        Task {
            let reply = await self.handleProcedure(call)
            channel.eventLoop.execute {
                self.writeReply(channel: channel, data: reply)
            }
        }
    }

    private func handleProcedure(_ call: RPCCallMessage) async -> Data {
        guard let procedure = PortmapProcedure(rawValue: call.procedure) else {
            return RPCReplyBuilder.procedureUnavailable(xid: call.xid)
        }

        switch procedure {
        case .null:
            return handleNull(call)

        case .getport:
            return await handleGetPort(call)

        case .dump:
            return await handleDump(call)

        case .set, .unset, .callit:
            // Not implemented
            return RPCReplyBuilder.procedureUnavailable(xid: call.xid)
        }
    }

    private func handleNull(_ call: RPCCallMessage) -> Data {
        // NULL procedure - just return empty success
        return RPCReplyBuilder.success(xid: call.xid, body: Data())
    }

    private func handleGetPort(_ call: RPCCallMessage) async -> Data {
        var reader = XDRReader(data: call.body)

        guard let program = try? reader.readUInt32(),
              let version = try? reader.readUInt32(),
              let proto = try? reader.readUInt32() else {
            return RPCReplyBuilder.garbageArgs(xid: call.xid)
        }

        // Port field is sent but we don't need it
        _ = try? reader.readUInt32()

        let port = await server.getPort(program: program, version: version, proto: proto)

        logger.debug("GETPORT: prog=\(program) vers=\(version) proto=\(proto) -> port=\(port)")

        var writer = XDRWriter()
        writer.writeUInt32(port)
        return RPCReplyBuilder.success(xid: call.xid, body: writer.bytes)
    }

    private func handleDump(_ call: RPCCallMessage) async -> Data {
        let mappings = await server.getAllMappings()

        var writer = XDRWriter()

        for m in mappings {
            writer.writeUInt32(1)  // More entries follow
            writer.writeUInt32(m.program)
            writer.writeUInt32(m.version)
            writer.writeUInt32(m.proto)
            writer.writeUInt32(m.port)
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
        logger.error("Portmap error: \(error)")
        context.close(promise: nil)
    }
}
