// RemoteAdminLimitTests.swift
// AfterTalkDaemonTests
//
// What one client may take up of the daemon, before and after it has signed in, and what its name may hold.

#if !os(WASI)

import AppleTalkP2P
import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOEmbedded
import NIOPosix
import Testing
@testable import AfterTalkDaemon

@Suite("Remote admin: limits for one client", .timeLimit(.minutes(2)))
struct RemoteAdminLimitTests {
    // MARK: The listener

    private func startServer() async throws -> (server: LANWebSocketServer, port: Int) {
        let config = DaemonConfig(hostName: "Limits")
        let identity = try NodeIdentity()
        let server = LANWebSocketServer(
            dispatcher: RemoteAdminDispatcher(supervisor: DaemonSupervisor(config: config), daemonIdentity: identity, config: config),
            daemonIdentity: identity,
            config: RemoteLANFallbackConfig(enabled: true, bindHost: "127.0.0.1", port: 0, tlsMode: .behindReverseProxy)
        )
        let info = try await server.start()
        return (server, try #require(URL(string: info.httpBaseURL)?.port))
    }

    private func connect(to port: Int) async throws -> any Channel {
        try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton).connect(host: "127.0.0.1", port: port).get()
    }

    private static func upgrade(connection: String) -> String {
        "GET /ws HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\n\(connection)Sec-WebSocket-Version: 13\r\n"
            + "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n"
    }

    /// RFC 6455 §5.2: the most significant bit of a 64-bit length must be 0. An upgrade without
    /// "Connection: Upgrade" (§4.2.1) is a plain request, whatever follows it.
    @Test("The daemon goes on after a broken frame or upgrade")
    func brokenUpgrades() async throws {
        let (server, port) = try await startServer()
        let client = try await connect(to: port)
        try await client.writeAndFlush(ByteBuffer(string: Self.upgrade(connection: "Connection: Upgrade\r\n")))
        try await Task.sleep(for: .milliseconds(200))
        try? await client.writeAndFlush(ByteBuffer(bytes: [0x82, 0xFF, 0xFF, 0, 0, 0, 0, 0, 0, 0]))
        try await client.closeFuture.get()

        for connection in ["", "Connection: keep-alive\r\n", "Connection: close\r\n"] {
            let client = try await connect(to: port)
            let request = Self.upgrade(connection: connection)
            try? await client.writeAndFlush(ByteBuffer(string: request + "GET /healthz HTTP/1.1\r\nHost: x\r\n\r\n" + request))
            try await Task.sleep(for: .milliseconds(200))
            try? await client.close()
        }
        try await connect(to: port).close()
        await server.stop()
    }

    @Test("A request whose headers do not end is refused")
    func endlessHeaders() async throws {
        let (server, port) = try await startServer()
        let client = try await connect(to: port)
        try await client.writeAndFlush(ByteBuffer(string: "GET /x HTTP/1.1\r\n"))
        let fields = ByteBuffer(string: String(repeating: "a:b\r\n", count: 20_000))
        // 20 MB without a limit.
        var sent = 0
        while sent < 200, client.isActive, (try? await client.writeAndFlush(fields)) != nil { sent += 1 }
        #expect(sent < 200)
        try? await client.close()
        await server.stop()
    }

    @Test("When all places are taken, the address that has most gives one up")
    func fullListener() throws {
        let tracker = AdminConnectionTracker()
        let closed = NIOLockedValueBox<[Int]>([])
        func open(_ number: Int, from address: String) throws -> EmbeddedChannel {
            let channel = EmbeddedChannel()
            channel.remoteAddress = try SocketAddress(ipAddress: address, port: 1_000)
            channel.closeFuture.whenComplete { _ in closed.withLockedValue { $0.append(number) } }
            tracker.add(channel)
            return channel
        }
        var channels: [EmbeddedChannel] = []
        for number in 0..<AdminConnectionTracker.maximumConnections {
            channels.append(try open(number, from: number < 2 ? "192.0.2.1" : "192.0.2.66"))
        }
        // The first of the greedy address has signed in.
        tracker.authenticated(channels[2])
        channels.append(try open(1_000, from: "192.0.2.2"))
        channels.append(try open(1_001, from: "192.0.2.66"))
        for channel in channels { channel.embeddedEventLoop.run() }
        #expect(closed.withLockedValue { $0.sorted() } == [3, 4])
        for channel in channels { _ = try? channel.finish() }
    }

    // MARK: Sessions

    @Test("One key cannot take all places, and read-only keys leave some to administrators")
    func sessionLimits() {
        func admits(_ peer: String, _ role: AdminRole, _ open: [(peerID: String, role: AdminRole)]) -> Bool {
            AdminSessionLimit.admits(peerID: peer, role: role, open: open, maximum: 32)
        }
        let reader = Array(repeating: (peerID: "reader", role: AdminRole.readOnly), count: 8)
        #expect(admits("reader", .readOnly, Array(reader.dropLast())))
        #expect(!admits("reader", .readOnly, reader))
        #expect(admits("other", .readOnly, reader))
        let readers = (0..<24).map { (peerID: "reader \($0)", role: AdminRole.readOnly) }
        #expect(!admits("another", .readOnly, readers))
        #expect(admits("admin", .admin, readers))
        let admins = (0..<32).map { (peerID: "admin \($0)", role: AdminRole.admin) }
        #expect(!admits("admin", .admin, admins))
    }

    @Test("A read-only key that opens many sessions does not keep an administrator out")
    func manySessions() async throws {
        let admin = try NodeIdentity(), reader = try NodeIdentity(), daemon = try NodeIdentity()
        var config = DaemonConfig(hostName: "Limits")
        config.remoteManagement.authorizedAdmins = [
            try RemoteAdminHandshakeTests.authorizedKey(for: admin, role: .admin),
            try RemoteAdminHandshakeTests.authorizedKey(for: reader, role: .readOnly),
        ]
        let dispatcher = RemoteAdminDispatcher(
            supervisor: DaemonSupervisor(config: config), daemonIdentity: daemon, config: config
        )
        let server = LocalAdminControlServer(dispatcher: dispatcher, daemonIdentity: daemon)
        let port = try await server.start()
        func connect(as client: NodeIdentity) async throws -> RemoteAdminClient {
            try await LocalAdminControlClientConnector.connectAuthenticated(
                host: "127.0.0.1", port: port, clientIdentity: client, daemonPeerID: daemon.peerID
            ).client
        }
        var held: [RemoteAdminClient] = []
        while held.count < 64, let client = try? await connect(as: reader) { held.append(client) }
        #expect(held.count == 16)
        let client = try await connect(as: admin)
        guard case .status = try await client.call(.getStatus) else {
            Issue.record("No status")
            return
        }
        await client.close()
        for client in held { await client.close() }
        await server.stop()
    }

    @Test("A client that finds no place keeps its invite")
    func pairingWithoutPlace() async throws {
        let daemon = try NodeIdentity()
        let readers = try (0..<3).map { _ in try NodeIdentity() }
        var config = DaemonConfig(hostName: "Limits")
        config.remoteManagement.authorizedAdmins = try readers.map {
            try RemoteAdminHandshakeTests.authorizedKey(for: $0, role: .readOnly)
        }
        // With a file, saving the configuration lets others in between.
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let configURL = folder.appendingPathComponent("daemon.json")
        try DaemonConfigStore.save(config, to: configURL)
        let dispatcher = RemoteAdminDispatcher(
            supervisor: DaemonSupervisor(config: config), daemonIdentity: daemon, config: config, configURL: configURL
        )
        let server = LocalAdminControlServer(dispatcher: dispatcher, daemonIdentity: daemon)
        let port = try await server.start()
        defer { try? FileManager.default.removeItem(at: folder) }
        func pair(_ invite: String) async throws -> RemoteAdminClient {
            try await LocalAdminControlClientConnector.connectAndPair(
                host: "127.0.0.1", port: port, clientIdentity: try NodeIdentity(), clientLabel: "New",
                pairingKey: try AdminPairingKey.parse(invite)
            ).client
        }
        // All places that keys without the administrator role may have.
        var held: [RemoteAdminClient] = []
        for reader in readers {
            for _ in 0..<16 {
                held.append(try await LocalAdminControlClientConnector.connectAuthenticated(
                    host: "127.0.0.1", port: port, clientIdentity: reader, daemonPeerID: daemon.peerID
                ).client)
            }
        }
        let invite = try await dispatcher.createInvite(role: .readOnly, label: "Reader").adminKey
        await #expect(throws: (any Error).self) { try await pair(invite) }
        let after = await dispatcher.currentConfig().remoteManagement
        #expect(after.pendingInvites.count == 1)
        #expect(after.authorizedAdmins.count == 3)

        held.append(try await pair(try await dispatcher.createInvite(role: .admin, label: "Owner").adminKey))
        await held.removeFirst().close()
        var paired: RemoteAdminClient?
        // The daemon takes a moment to see that the session has ended.
        for _ in 0..<50 where paired == nil {
            paired = try? await pair(invite)
            if paired == nil { try await Task.sleep(for: .milliseconds(100)) }
        }
        #expect(paired != nil)

        // Two that pair at once do not both get the last place.
        await held.removeFirst().close()
        try await Task.sleep(for: .milliseconds(500))
        let invites = [
            try await dispatcher.createInvite(role: .readOnly, label: "A").adminKey,
            try await dispatcher.createInvite(role: .readOnly, label: "B").adminKey,
        ]
        async let first = try? pair(invites[0])
        async let second = try? pair(invites[1])
        let both = await [first, second]
        #expect(both.count(where: { $0 != nil }) == 1)
        for client in both { await client?.close() }
        await paired?.close()
        for client in held { await client.close() }
        await server.stop()
    }

    // MARK: Messages and names

    @Test("A message of very many tiny items is refused, and a long listing is not")
    func itemLimit() throws {
        func array(_ count: Int) -> Data {
            Data([0x9A] + withUnsafeBytes(of: UInt32(count).bigEndian, Array.init)) + Data(repeating: 0xF6, count: count)
        }
        #expect(throws: CBORError.tooManyItems) { try CBORWire.decode(array(CBORWire.maxItemCount)) }
        #expect(throws: Never.self) { try CBORWire.decode(array(CBORWire.maxItemCount - 1)) }
        // The items inside maps and tags count too.
        let maps = Data([0x9A] + withUnsafeBytes(of: UInt32(100_000).bigEndian, Array.init))
            + Data((0..<100_000).flatMap { _ in [0xA1, 0x60, 0xF6] as [UInt8] })
        #expect(throws: CBORError.tooManyItems) { try CBORWire.decode(maps) }
    }

    @Test("A request that is too large is refused before it is sent")
    func requestSize() async throws {
        let client = RemoteAdminClient(transport: SilentTransport())
        await #expect(throws: DaemonError.self) {
            try await client.call(.browseHostPath(path: String(repeating: "x", count: 2 << 20)))
        }
        await client.close()
    }

    private struct SilentTransport: AdminFrameTransport {
        let incomingFrames = AsyncStream<Data> { _ in }
        func sendFrame(_ data: Data) async throws {}
        func close() async {}
    }

    @Test("The name that a client gives itself cannot hide or forge a line of the key list")
    func clientLabel() async throws {
        let daemon = try NodeIdentity(), config = DaemonConfig(hostName: "Limits")
        let dispatcher = RemoteAdminDispatcher(
            supervisor: DaemonSupervisor(config: config), daemonIdentity: daemon, config: config
        )
        let server = LocalAdminControlServer(dispatcher: dispatcher, daemonIdentity: daemon)
        let port = try await server.start()
        let invite = try await dispatcher.createInvite(role: .readOnly, label: "Kitchen")
        let (client, _) = try await LocalAdminControlClientConnector.connectAndPair(
            host: "127.0.0.1", port: port, clientIdentity: try NodeIdentity(),
            clientLabel: " Pi\u{1B}[1A\u{1B}[2K\r\n\u{202E}" + String(repeating: "x", count: 500),
            pairingKey: try AdminPairingKey.parse(invite.adminKey)
        )
        let label = try #require(await dispatcher.currentConfig().remoteManagement.authorizedAdmins.first?.label)
        #expect(label.hasPrefix("Pi^[[1A^[[2K^M^J?xxx"))
        #expect(label.unicodeScalars.count == 64)
        await client.close()
        await server.stop()
    }
}

#endif
