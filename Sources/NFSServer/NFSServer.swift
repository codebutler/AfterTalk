// NFSServer.swift
// NFSServer
//
// Main NFS server orchestrator

import Foundation
import NIOCore
import NIOPosix
import Logging

/// Configuration for the NFS server
public struct NFSServerConfig: Sendable {
    /// Port for the NFS server (default: 2049)
    public var nfsPort: UInt16 = 2049

    /// Port for the Mount server (default: 20048)
    public var mountPort: UInt16 = 20048

    /// Port for the Portmapper (default: 111, requires root)
    public var portmapPort: UInt16 = 111

    /// Whether to start the built-in portmapper
    public var enablePortmap: Bool = true

    public init() {}

    public init(
        nfsPort: UInt16 = 2049,
        mountPort: UInt16 = 20048,
        portmapPort: UInt16 = 111,
        enablePortmap: Bool = true
    ) {
        self.nfsPort = nfsPort
        self.mountPort = mountPort
        self.portmapPort = portmapPort
        self.enablePortmap = enablePortmap
    }
}

/// Main NFS server that coordinates all components
public actor NFSServer {
    private let logger = Logger(label: "com.classicshare.nfs")

    private let config: NFSServerConfig
    private let eventLoopGroup: MultiThreadedEventLoopGroup

    // Components
    private var portmapServer: PortmapServer?
    private var mountServer: MountServer?
    private var nfsChannel: Channel?

    // Volumes
    private var volumes: [UInt16: NFSBackendVolume] = [:]
    private var exportPaths: [String: UInt16] = [:]  // export path -> volume ID
    private let handleMap = NFSFileHandleMap()

    public init(config: NFSServerConfig = NFSServerConfig()) {
        self.config = config
        self.eventLoopGroup = MultiThreadedEventLoopGroup(numberOfThreads: System.coreCount)
    }

    /// Add a volume to export
    public func addVolume(_ volume: NFSBackendVolume) {
        volumes[volume.volumeID] = volume
        exportPaths[volume.exportPath] = volume.volumeID
        logger.info("Added volume: \(volume.exportPath) (ID: \(volume.volumeID))")
    }

    /// Start the NFS server
    public func start() async throws {
        logger.info("Starting NFS server...")

        // Start portmapper if enabled
        if config.enablePortmap {
            try await startPortmapper()
        }

        // Start mount server
        try await startMountServer()

        // Start NFS server
        try await startNFSServer()

        // Register services with portmapper
        if config.enablePortmap, let portmap = portmapServer {
            await portmap.register(
                program: RPCProgram.mount.rawValue,
                version: 3,
                proto: PortmapProtocol.tcp.rawValue,
                port: UInt32(config.mountPort)
            )
            await portmap.register(
                program: RPCProgram.nfs.rawValue,
                version: 3,
                proto: PortmapProtocol.tcp.rawValue,
                port: UInt32(config.nfsPort)
            )
        }

        logger.info("NFS server started")
        logger.info("  NFS port:   \(config.nfsPort)")
        logger.info("  Mount port: \(config.mountPort)")
        if config.enablePortmap {
            logger.info("  Portmap:    \(config.portmapPort)")
        }
    }

    /// Stop the NFS server
    public func stop() async throws {
        logger.info("Stopping NFS server...")

        try await nfsChannel?.close()
        nfsChannel = nil

        try await mountServer?.stop()
        mountServer = nil

        try await portmapServer?.stop()
        portmapServer = nil

        try await eventLoopGroup.shutdownGracefully()

        logger.info("NFS server stopped")
    }

    /// Run the server until interrupted
    public func run() async throws {
        try await start()

        // Wait for signal
        let signalSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        signal(SIGINT, SIG_IGN)

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            signalSource.setEventHandler {
                signalSource.cancel()
                continuation.resume()
            }
            signalSource.resume()
        }

        try await stop()
    }

    // MARK: - Private

    private func startPortmapper() async throws {
        let portmap = PortmapServer(port: config.portmapPort, eventLoopGroup: eventLoopGroup)
        try await portmap.start()
        portmapServer = portmap
    }

    private func startMountServer() async throws {
        let volumesCopy = volumes
        let exportPathsCopy = exportPaths
        let handleMapRef = handleMap

        let mount = MountServer(
            port: config.mountPort,
            eventLoopGroup: eventLoopGroup
        ) { [volumesCopy, exportPathsCopy, handleMapRef] exportPath in
            guard let volumeID = exportPathsCopy[exportPath],
                  volumesCopy[volumeID] != nil else {
                return nil
            }
            return await handleMapRef.createRootHandle(volumeID: volumeID)
        }

        // Add exports for each volume
        for (path, _) in exportPaths {
            await mount.addExport(MountExport(path: path))
        }

        try await mount.start()
        mountServer = mount
    }

    private func startNFSServer() async throws {
        let volumesCopy = volumes
        let handleMapRef = handleMap

        let handler = NFSProcedureHandler(
            volumes: { volumesCopy[$0] },
            handleMap: handleMapRef
        )

        let bootstrap = ServerBootstrap(group: eventLoopGroup)
            .serverChannelOption(ChannelOptions.backlog, value: 256)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                channel.pipeline.addHandler(ByteToMessageHandler(RPCRecordDecoder())).flatMap {
                    channel.pipeline.addHandler(MessageToByteHandler(RPCRecordEncoder()))
                }.flatMap {
                    channel.pipeline.addHandler(NFSHandler(handler: handler))
                }
            }

        nfsChannel = try await bootstrap.bind(host: "0.0.0.0", port: Int(config.nfsPort)).get()
        logger.info("NFS server listening on port \(config.nfsPort)")
    }
}

/// Channel handler for NFS requests
final class NFSHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    private let logger = Logger(label: "com.classicshare.nfs.handler")
    private let handler: NFSProcedureHandler

    init(handler: NFSProcedureHandler) {
        self.handler = handler
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var buffer = unwrapInboundIn(data)
        let bytes = Data(buffer.readableBytesView)
        buffer.moveReaderIndex(forwardBy: buffer.readableBytes)

        var reader = XDRReader(data: bytes)
        guard let call = try? RPCCallMessage(reader: &reader) else {
            return
        }

        // Verify it's for NFS program
        guard call.program == RPCProgram.nfs.rawValue else {
            let reply = RPCReplyBuilder.programUnavailable(xid: call.xid)
            writeReply(channel: context.channel, data: reply)
            return
        }

        // Check version
        guard call.programVersion == 3 else {
            let reply = RPCReplyBuilder.programMismatch(xid: call.xid, low: 3, high: 3)
            writeReply(channel: context.channel, data: reply)
            return
        }

        // Capture channel (Sendable) instead of context
        let channel = context.channel
        let handlerRef = self.handler

        Task {
            let reply = await handlerRef.handleCall(call)
            channel.eventLoop.execute {
                self.writeReply(channel: channel, data: reply)
            }
        }
    }

    private func writeReply(channel: Channel, data: Data) {
        var buffer = channel.allocator.buffer(capacity: data.count)
        buffer.writeBytes(data)
        channel.writeAndFlush(buffer, promise: nil)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        logger.error("NFS error: \(error)")
        context.close(promise: nil)
    }
}
