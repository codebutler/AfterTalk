// RemoteSessionLifetimeTests.swift
// AfterTalkDaemonTests
//
// Remote management while services stop, restart or lose their connection.

#if !os(WASI)

import AFPServer
import AFPSession
import AppleTalkP2P
import Foundation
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

@Suite("Remote management: long operations and lost connections", .serialized, .timeLimit(.minutes(2)))
struct RemoteSessionLifetimeTests {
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
}
#endif
