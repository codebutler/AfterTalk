// RemoteSessionLifetimeTests.swift
// AfterTalkDaemonTests
//
// Remote management while services stop, restart or lose their connection.

#if !os(WASI)

import AFPServer
import AFPSession
import AppleTalkP2P
import Foundation
import NIOCore
import NIOPosix
import RetroProxy
import Shared
import TestSupport
import Testing
@testable import AfterTalkDaemon
@testable import AppleTalkCore

/// A daemon that a remote client manages over a real connection on this computer.
private struct ManagedDaemon {
    let supervisor: DaemonSupervisor
    let server: LocalAdminControlServer
    let client: RemoteAdminClient
    let folder: URL

    init(_ label: String) async throws {
        folder = try makeTempDir("managed-\(label)")
        let daemonIdentity = try NodeIdentity(), clientIdentity = try NodeIdentity()
        var config = DaemonConfig(hostName: "Test")
        config.remoteManagement.allowedBrowseRoots = [folder.path]
        supervisor = DaemonSupervisor(config: config)
        let dispatcher = RemoteAdminDispatcher(supervisor: supervisor, daemonIdentity: daemonIdentity, config: config)
        server = LocalAdminControlServer(
            dispatcher: dispatcher, daemonIdentity: daemonIdentity, bindHost: "127.0.0.1", port: 0,
            onOpenTunnelChannel: { [supervisor] channel, request, role in
                await DaemonProtocolTunnelHandler(supervisor: supervisor).accept(channel: channel, request: request, role: role)
            }
        )
        let port = try await server.start()
        let invite = try await dispatcher.createInvite(role: .admin, label: "Test")
        (client, _) = try await LocalAdminControlClientConnector.connectAndPair(
            host: "127.0.0.1", port: port, clientIdentity: clientIdentity, clientLabel: "Test",
            pairingKey: AdminPairingKey.parse(invite.adminKey)
        )
    }

    func remove() async {
        await client.close()
        await server.stop()
        await supervisor.shutdown()
        try? FileManager.default.removeItem(at: folder)
    }

    var fileServer: [String: DaemonValue] {
        [
            "enable_appletalk": .bool(false), "enable_tcp": .bool(true), "tcp_host": .string("127.0.0.1"),
            "tcp_port": .int(0), "enable_bonjour": .bool(false), "enable_slp": .bool(false), "allow_guest": .bool(true),
            "volumes": .array([.object(["local_path": .string(folder.path), "name": .string("V")])]),
        ]
    }
}

private func packet(_ id: UInt64) -> DecodedAppleTalkPacket {
    DecodedAppleTalkPacket(
        id: id, timestamp: Date(), interface: "x", protocolKind: .aep, sourceAddress: "1.1", destinationAddress: "1.2",
        sourceMAC: nil, destinationMAC: nil, length: 1, summary: "s", details: [], rawPayload: Data([1])
    )
}

/// Counts the bytes of a channel, and notes its end.
private actor ChannelLog {
    private(set) var bytes = 0
    private(set) var hasEnded = false
    func add(_ count: Int) { bytes += count }
    func end() { hasEnded = true }

    nonisolated func follow(_ channel: BinaryTunnelChannel) -> Task<Void, Never> {
        Task {
            for await data in channel.incoming { await add(data.count) }
            await end()
        }
    }
}

private func eventually(_ condition: () async -> Bool) async -> Bool {
    let end = ContinuousClock.now + .seconds(20)
    while ContinuousClock.now < end {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return await condition()
}

/// Whether `body` ends within 10 seconds. Does not wait for it otherwise.
private func ends(_ body: @escaping @Sendable () async -> Void) async -> Bool {
    let (results, continuation) = AsyncStream.makeStream(of: Bool.self)
    Task { await body(); continuation.yield(true) }
    let limit = Task { try await Task.sleep(for: .seconds(10)); continuation.yield(false) }
    defer { limit.cancel() }
    for await result in results { return result }
    return false
}

/// A TCP server that takes connections and never reads from them.
private struct DeafServer {
    private let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    private let listener: any Channel
    private let accepted: AsyncStream<any Channel>
    var port: UInt16 { UInt16(listener.localAddress!.port!) }

    init() async throws {
        let (accepted, continuation) = AsyncStream.makeStream(of: (any Channel).self)
        self.accepted = accepted
        listener = try await ServerBootstrap(group: group)
            .childChannelOption(.autoRead, value: false)
            .childChannelInitializer { channel in
                continuation.yield(channel)
                return channel.eventLoop.makeSucceededVoidFuture()
            }
            .bind(host: "127.0.0.1", port: 0).get()
    }

    /// Breaks off the next connection, as a program that crashes does.
    func crash(after delay: Duration) async throws {
        for await channel in accepted {
            try await Task.sleep(for: delay)
            try await (channel as? any SocketOptionProvider)?.setSoLinger(linger(l_onoff: 1, l_linger: 0)).get()
            try? await channel.close().get()
            return
        }
    }

    func stop() async { try? await group.shutdownGracefully() }
}

@Suite("Remote management: long operations and lost connections", .serialized, .timeLimit(.minutes(2)))
struct RemoteSessionLifetimeTests {
    @Test("A connection that owns its event loop can be closed by several callers, and again later", arguments: [false, true])
    func closesTwice(isWebSocket: Bool) async throws {
        let server = try await DeafServer()
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let channel = try await ClientBootstrap(group: group).connect(host: "127.0.0.1", port: Int(server.port)).get()
        let frames = AsyncStream<Data> { $0.finish() }
        let transport: any AdminFrameTransport = isWebSocket
            ? WebSocketAdminFrameTransport(channel: channel, incomingFrames: frames, maskOutboundFrames: true, ownedGroup: group)
            : NIOAdminFrameTransport(channel: channel, incomingFrames: frames, ownedGroup: group)
        #expect(await ends {
            async let first: Void = transport.close()
            async let second: Void = transport.close()
            _ = await (first, second)
        })
        #expect(await ends { await transport.close() })
        await server.stop()
    }

    @Test("A forwarded mount ends when the file server dies", arguments: [100, 20_000_000])
    func fileServerDies(bytesSent: Int) async throws {
        let daemon = try await ManagedDaemon("mount")
        let fileServer = try await DeafServer()
        let forwarder = RemoteAFPMountForwarder(
            mux: await daemon.client.makeBinaryTunnelMultiplexer(), remoteHost: "127.0.0.1", remotePort: fileServer.port
        )
        let port = try await forwarder.start()
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let mount = try await ClientBootstrap(group: group).connect(host: "127.0.0.1", port: Int(port)).get()
        mount.writeAndFlush(ByteBuffer(repeating: 1, count: bytesSent), promise: nil)
        // Long enough to use up the credit for the large copy.
        try await fileServer.crash(after: .seconds(1))
        #expect(await ends { try? await mount.closeFuture.get() })
        try? await group.shutdownGracefully()
        await forwarder.stop()
        await fileServer.stop()
        await daemon.remove()
    }

    @Test("A send that waits for the peer can be cancelled")
    func cancelledSend() async throws {
        let sent = ChannelLog()
        let channel = BinaryTunnelChannel(
            channelID: 1, kind: .afp, initialSendWindow: 32 * 1024,
            sendRawFrame: { await sent.add($0.count) }, onClosed: { _ in }
        )
        let send = Task { try await channel.send(Data(count: 100_000)) }
        #expect(await eventually { await sent.bytes > 32 * 1024 })
        send.cancel()
        #expect(await ends { _ = await send.result })
        await #expect(throws: CancellationError.self) { try await send.value }
        // The peer has half a message now, so nothing may follow it.
        #expect(await channel.lastError() != nil)
        await #expect(throws: DaemonError.self) { try await channel.send(Data([1])) }
    }

    @Test("Channels end when the connection to the daemon is lost")
    func lostConnection() async throws {
        let daemon = try await ManagedDaemon("lost")
        let mux = await daemon.client.makeBinaryTunnelMultiplexer()
        let (channel, ack) = try await mux.openChannel(kind: .packetMonitor)
        #expect(ack.ok)
        let log = ChannelLog()
        let task = log.follow(channel)
        await daemon.server.stop()
        #expect(await eventually { await log.hasEnded })
        task.cancel()
        await daemon.remove()
    }

    @Test("A shutdown countdown can be cancelled, and does not hold up other requests")
    func cancelCountdown() async throws {
        let daemon = try await ManagedDaemon("countdown")
        _ = try await daemon.supervisor.startService(kind: "afp_server", config: daemon.fileServer, serviceID: "afp1")
        let client = daemon.client
        async let stop = client.call(.stopService(serviceID: "afp1", graceSeconds: 60, message: "bye"), timeout: .seconds(90))
        // The countdown has begun once it can be cancelled.
        let supervisor = daemon.supervisor
        try await Task.sleep(for: .milliseconds(500))
        _ = try await client.call(.ping(nonce: 1), timeout: .seconds(10))
        #expect(await supervisor.listServices().objectValue?["count"]?.intValue == 1)
        _ = try await supervisor.serviceAction(serviceID: "afp1", action: "cancel_shutdown", params: [:])
        _ = try await stop
        #expect(await supervisor.listServices().objectValue?["count"]?.intValue == 1)
        await daemon.remove()
    }

    @Test("A stopped service stays in the list, and starts again with its stored settings")
    func startsStoredService() async throws {
        let daemon = try await ManagedDaemon("stored")
        let client = daemon.client
        var config = DaemonConfig(hostName: "Test")
        config.services = [
            DaemonServiceConfig(id: "files", kind: .afpServer, enabled: true, config: daemon.fileServer),
            DaemonServiceConfig(id: "broken", kind: .afpServer, enabled: false, config: ["volumes": .string("no list")]),
        ]
        _ = await daemon.supervisor.reloadConfig(config)
        func states() async throws -> [String: DaemonServiceState] {
            guard case .status(let status) = try await client.call(.getStatus) else { return [:] }
            return Dictionary(uniqueKeysWithValues: status.services.map { ($0.id, $0.state) })
        }
        #expect(try await states() == ["files": .running, "broken": .stopped])

        _ = try await client.call(.stopService(serviceID: "files", graceSeconds: nil, message: nil))
        #expect(try await states() == ["files": .stopped, "broken": .stopped])
        guard case .value(let started) = try await client.call(.startConfiguredService(serviceID: "files")) else {
            Issue.record("The service did not start")
            return
        }
        #expect(started["config"]?["allow_guest"]?.boolValue == true)
        #expect(try await states()["files"] == .running)

        // Neither a second start nor a service that is not in daemon.json changes anything.
        for id in ["files", "unknown"] {
            guard case .error = try await client.call(.startConfiguredService(serviceID: id)) else {
                Issue.record("Started '\(id)'")
                continue
            }
        }
        #expect(try await states()["files"] == .running)
        _ = try await client.call(.startConfiguredService(serviceID: "broken"))
        #expect(try await states()["broken"] == .failed)
        #expect(DaemonRequest.startConfiguredService(serviceID: "files").requiresAdminRole)
        await daemon.remove()
    }

    @Test("A printer service for LPR only stays that way after a restart")
    func restartedPrinter() async throws {
        let daemon = try await ManagedDaemon("lpr")
        let started = try await daemon.supervisor.startService(kind: "lpr", config: [
            "lpr": .object(["bind_host": .string("127.0.0.1"), "port": .int(0)]),
            "output_dir": .string(daemon.folder.path),
        ], serviceID: "printer")
        let restarted = try await daemon.supervisor.restartService(serviceID: "printer")
        for key in ["enable_pap", "enable_lpr"] {
            #expect(started.objectValue?[key] == restarted.objectValue?[key])
        }
        await daemon.remove()
    }

    @Test("The packet monitor goes on after the list was cleared")
    func clearedPacketList() async throws {
        let daemon = try await ManagedDaemon("monitor")
        let mux = await daemon.client.makeBinaryTunnelMultiplexer()
        let (channel, _) = try await mux.openChannel(kind: .packetMonitor)
        let log = ChannelLog()
        let task = log.follow(channel)
        for _ in 1...50 { await daemon.supervisor.appendBufferedPacket(packet(daemon.supervisor.packets.allocateID())) }
        #expect(await eventually { await log.bytes > 0 })
        try await Task.sleep(for: .milliseconds(700))
        let before = await log.bytes
        await daemon.supervisor.packets.clear()
        for _ in 1...50 { await daemon.supervisor.appendBufferedPacket(packet(daemon.supervisor.packets.allocateID())) }
        #expect(await eventually { await log.bytes > before })
        task.cancel()
        await mux.closeAll()
        await daemon.remove()
    }

    @Test("An upload cannot leave the allowed folders through a link")
    func linkOutOfTheAllowedFolders() async throws {
        let daemon = try await ManagedDaemon("links")
        let outside = try makeTempDir("outside")
        defer { try? FileManager.default.removeItem(at: outside) }
        try FileManager.default.createSymbolicLink(
            at: daemon.folder.appendingPathComponent("link"), withDestinationURL: outside
        )
        let file = outside.appendingPathComponent("source")
        try Data("text".utf8).write(to: file)
        let mux = await daemon.client.makeBinaryTunnelMultiplexer()
        for path in ["link/new", "link/folder/new", "link/folder/deeper/new"] {
            await #expect(throws: (any Error).self) {
                _ = try await ChunkedFileTransfer.uploadFile(
                    localURL: file, toRemotePath: daemon.folder.path + "/" + path, via: mux
                )
            }
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: outside.path) == ["source"])
        _ = try await ChunkedFileTransfer.uploadFile(
            localURL: file, toRemotePath: daemon.folder.path + "/folder/new", via: mux
        )
        #expect(FileManager.default.fileExists(atPath: daemon.folder.path + "/folder/new"))
        await mux.closeAll()
        await daemon.remove()
    }
}

@Suite("Service settings that were read differently in two places")
struct ServiceSettingAgreementTests {
    @Test("A file server uses the network that its transport names, without a type too", arguments: [
        (["interface": "en1"], "en1"),
        (["type": "ethertalk", "interface": "en1"], "en1"),
        (["type": "ethertalk"], "en0"),
        ([:], "en0"),
        (["serial_device": "/dev/ttyUSB0"], TashTalkConstants.interfaceString(device: "/dev/ttyUSB0")),
        (["ltoudp_group": "127.0.0.1"], LToUDPConstants.interfaceString(group: "127.0.0.1", port: LToUDPConstants.defaultPort)),
    ])
    func fileServerNetwork(transport: [String: String], expected: String) throws {
        let parsed = try DaemonServiceConfigParser.parseAFPServer(
            [
                "enable_appletalk": .bool(true), "allow_guest": .bool(true),
                "transport": .object(transport.mapValues { .string($0) }),
            ],
            requireVolumes: false, secrets: .owner(credentialStore: nil)
        )
        let spec = try #require(parsed.transportSpec)
        let network = try spec.resolveNetworkTransport(defaultInterface: "en0").transport
        #expect(try network == AppleTalkDatagramOpener.resolveTransport(interface: expected))
    }

    @Test("The TLS bridge without rules listens on the chosen address only")
    func bridgeAddress() throws {
        let parsed = try DaemonServiceConfigParser.parseRetroProxy([
            "enable_tls_bridge": .bool(true), "tls_bind_host": .string("127.0.0.1"),
        ])
        #expect(!parsed.tlsRules.isEmpty)
        #expect(Set(parsed.tlsRules.map(\.localHost)) == ["127.0.0.1"])
    }

    @Test("The relays are used only while someone may manage this computer", .timeLimit(.minutes(2)))
    func relaysOnlyWhenNeeded() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aft-relays-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let configURL = dir.appendingPathComponent("daemon.json")
        let identity = try NodeIdentity()
        let config = DaemonConfig(hostName: "New Pi")
        try DaemonConfigStore.save(config, to: configURL)
        let dispatcher = RemoteAdminDispatcher(
            supervisor: DaemonSupervisor(config: config), daemonIdentity: identity, config: config,
            configURL: configURL
        )
        // Nothing answers on this port.
        let listener = P2PAdminListener(
            dispatcher: dispatcher, daemonIdentity: identity, relayURLs: ["ws://127.0.0.1:1"],
            checkInterval: .milliseconds(20)
        )
        func becomes(_ expected: Bool) async throws {
            while await listener.isListening != expected { try await Task.sleep(for: .milliseconds(10)) }
        }

        await listener.start()
        #expect(await !listener.isListening)

        // As `aft daemon invite` does in another process.
        let (_, invite, _) = try AdminPairingAuthority.generateInvite(daemonIdentity: identity, hostName: "New Pi")
        _ = try await DaemonConfigStore.update(at: configURL) {
            $0.remoteManagement.enabled = true
            $0.remoteManagement.pendingInvites = [invite]
        }
        try await becomes(true)

        _ = try await DaemonConfigStore.update(at: configURL) { $0.remoteManagement.allowP2P = false }
        try await becomes(false)
        _ = try await DaemonConfigStore.update(at: configURL) { $0.remoteManagement.allowP2P = true }
        try await becomes(true)

        _ = try await DaemonConfigStore.update(at: configURL) { $0.remoteManagement.pendingInvites = [] }
        try await becomes(false)
        await listener.stop()
    }
}
#endif
