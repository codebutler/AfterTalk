// MCPHardeningTests.swift
// AfterTalkMCPTests
//
// Regression tests for untrusted MCP tool arguments, credential handling, client approval, local
// file limits, the HTTP and stdio transports, and safe replacement of AFP files.

#if !os(WASI)
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Glibc)
import Glibc
#endif
import Testing
import MCP
import AFPProtocol
import AFPServer
import ARAPServer
import AfterTalkDaemon
import MacIPGateway
import PPCToolbox
import Utilities
@testable import AfterTalkMCP

@Suite("MCP Hardening", .timeLimit(.minutes(2)))
struct MCPHardeningTests {
    private func makeTempDir() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("aft-mcp-hard-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Runs an AFP server on an ephemeral loopback TCP port for the duration of `body`.
    private func withAFPServer(
        volumes: [any AFPServerVolume],
        guestWrite: Bool = true,
        users: [AFPServerUser] = [],
        policy: AFPTransportUAMPolicy = .uniform,
        body: (TransportSpec) async throws -> Void
    ) async throws {
        var access: [UInt16: AFPVolumeAccess] = [:]
        for volume in volumes {
            access[volume.volumeID] = AFPVolumeAccess(guestReadOnly: !guestWrite)
        }
        let config = AFPServerConfig.build(
            serverName: "Hardening",
            enableAppleTalk: false,
            enableTCP: true,
            tcpHost: "127.0.0.1",
            tcpPort: 0,
            enableBonjour: false,
            enableSLP: false,
            transportUAMPolicy: policy,
            users: users,
            volumeAccess: access
        )
        let server = try await AFPServerCore(config: config, volumes: volumes)
        let task = Task { try? await server.start() }
        await server.waitUntilListening()
        let port = try #require(await server.boundTCPPort)
        do {
            try await body(TransportSpec(type: "tcp", host: "127.0.0.1", port: port))
        } catch {
            await server.stop()
            task.cancel()
            throw error
        }
        await server.stop()
        task.cancel()
    }

    private func connectGuest(_ backend: StandaloneMCPBackend, _ spec: TransportSpec) async throws -> String {
        let value = try await backend.connectAFP(
            savedServer: nil, transport: spec, credentials: nil, volume: nil,
            readOnly: false, openInGUI: false, uam: nil
        )
        return try #require(value.objectValue?["session_id"]?.stringValue)
    }

    // MARK: - Arguments

    @Test("Extreme numeric arguments are limited or rejected instead of trapping")
    func numericArguments() throws {
        #expect(MCPArgument.milliseconds(seconds: 1e300) == 86_400_000)
        #expect(MCPArgument.milliseconds(seconds: .infinity) == 86_400_000)
        #expect(MCPArgument.milliseconds(seconds: .nan) == 0)
        #expect(MCPArgument.milliseconds(seconds: -5) == 0)
        #expect(MCPArgument.duration(seconds: 0, minimumMilliseconds: 50) == .milliseconds(50))
        #expect(MCPArgument.window(of: Data([1, 2, 3]), offset: Int.max, length: Int.max).isEmpty)
        #expect(MCPArgument.window(of: Data([1, 2, 3]), offset: 1, length: Int.max) == Data([2, 3]))

        for port in [70_000, -1, Int.max] {
            #expect(throws: AfterTalkMCPError.self) {
                _ = try MCPServiceConfigParser.parseAFPServer(["tcp_port": .int(port)], requireVolumes: false)
            }
        }
    }

    @Test("A malformed eppc:// target is an error, and a repeated reply keyword keeps the first value")
    func programLinkingArguments() throws {
        #expect(throws: (any Error).self) {
            _ = try StandaloneMCPBackend.parseEPPCTarget("eppc://", transport: nil)
        }
        let keyword = try #require(AEFourCC(macRoman: "test"))
        let reply = PPCToolbox.AppleEvent(
            eventClass: try #require(AEFourCC(macRoman: "aevt")),
            eventID: try #require(AEFourCC(macRoman: "ansr")),
            parameters: [
                AERecordField(keyword: keyword, value: .int32(1)),
                AERecordField(keyword: keyword, value: .int32(2)),
            ]
        )
        let value = StandaloneMCPBackend.encodeAppleEventReply(eventClass: "core", eventID: "getd", reply: reply)
        let text = "\(value)"
        #expect(text.contains("test"))
    }

    @Test("A malformed object argument is an error; an omitted or null one is not")
    func malformedObjects() throws {
        #expect(try MCPToolRegistrar.decodeOpt(CredentialRef.self, nil) == nil)
        #expect(try MCPToolRegistrar.decodeOpt(CredentialRef.self, .null) == nil)
        #expect(throws: AfterTalkMCPError.self) {
            _ = try MCPToolRegistrar.decodeOpt(CredentialRef.self, .object(["username": .int(5)]))
        }
        #expect(throws: AfterTalkMCPError.self) {
            _ = try MCPToolRegistrar.decodeOpt(TransportSpec.self, .object(["host": .string("a"), "port": .int(99_999)]))
        }
        #expect(throws: AfterTalkMCPError.self) {
            _ = try MCPServiceConfigParser.parseAFPServer(
                ["transport": .object(["port": .string("x")])],
                requireVolumes: false
            )
        }
    }

    // MARK: - Credentials

    @Test("Only AFTERTALK_ environment variables can be named as credentials")
    func credentialEnvironment() throws {
        // PATH is set in every test environment, so only the name rule can refuse it.
        #expect(CredentialRef(username: "u", passwordEnv: "PATH").resolve().password == "")
        #expect(throws: AfterTalkMCPError.self) {
            _ = try MCPToolRegistrar.decodeOpt(
                CredentialRef.self,
                .object(["username": .string("u"), "password_env": .string("PATH")])
            )
        }
        #expect(throws: AfterTalkMCPError.self) {
            _ = try MCPServiceConfigParser.parseBackupJob([
                "host": .string("h"), "destination": .string("/tmp/x"), "password_env": .string("PATH"),
            ])
        }

        let name = "AFTERTALK_TEST_\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
        #expect(throws: AfterTalkMCPError.self) {
            _ = try MCPCredentialEnvironment.value(named: name, argument: "password_env")
        }
        setenv(name, "s3cret", 1)
        defer { unsetenv(name) }
        #expect(try MCPCredentialEnvironment.value(named: name, argument: "password_env") == "s3cret")
        #expect(CredentialRef(username: "u", passwordEnv: name).resolve().password == "s3cret")
    }

    @Test("afp_server and arap refuse accounts without a password")
    func emptyServerPasswords() throws {
        #expect(throws: AfterTalkMCPError.self) {
            _ = try MCPServiceConfigParser.parseAFPServer(["auth_user": .string("eric")], requireVolumes: false)
        }
        #expect(throws: AfterTalkMCPError.self) {
            _ = try MCPServiceConfigParser.parseAFPServer(
                ["users": .array([.object(["username": .string("eric"), "password": .string("")])])],
                requireVolumes: false
            )
        }
        let parsed = try MCPServiceConfigParser.parseAFPServer(
            ["auth_user": .string("eric"), "auth_pass": .string("pw")],
            requireVolumes: false
        )
        #expect(parsed.config.users.count == 1)
    }

    @Test("Guest writing and cleartext passwords are off unless requested")
    func guestWriteAndCleartextOptions() throws {
        func parse(_ extra: [String: Value]) throws -> MCPServiceConfigParser.ParsedAFPServerConfig {
            var config: [String: Value] = [
                "volumes": .array([
                    .object(["local_path": .string("/tmp"), "name": .string("A")]),
                    .object(["local_path": .string("/tmp"), "name": .string("B"), "read_only": .bool(true)]),
                    .object(["local_path": .string("/tmp"), "name": .string("C"), "guest_write": .bool(false)]),
                ]),
                "proxy_volumes": .array([
                    .object([
                        "host": .string("h"), "volume": .string("V"),
                        "allow_cleartext_password": .bool(true),
                    ]),
                    .string("afp://h/W"),
                ]),
            ]
            config.merge(extra) { _, new in new }
            return try MCPServiceConfigParser.parseAFPServer(config)
        }
        #expect(try parse([:]).volumes.map(\.guestReadOnly) == [true, true, true, true, true])
        let open = try parse(["guest_write": .bool(true), "uam_policy": .string("all")])
        #expect(open.volumes.map(\.guestReadOnly) == [false, true, true, false, false])
        #expect(open.volumes[3].remoteAFPConfig?.allowCleartextPassword == true)
        #expect(open.volumes[4].remoteAFPConfig?.allowCleartextPassword != true)
        #expect(open.config.transportUAMPolicy.tcpUAMs?.contains("Cleartxt Passwrd") == true)
    }

    @Test("An ARAP account turns guests off unless allow_guest says otherwise")
    func arapGuestDefault() throws {
        let account: [String: Value] = ["auth_user": .string("eric"), "auth_pass": .string("classic9")]
        func parse(_ config: [String: Value]) throws -> ARAPServerConfiguration {
            try MCPServiceConfigParser.parseARAP(config).config
        }
        #expect(try parse([:]).authPolicy.allowGuest)
        #expect(try !parse(account).authPolicy.allowGuest)
        #expect(try parse(account.merging(["allow_guest": .bool(true)]) { $1 }).authPolicy.allowGuest)
        #expect(try parse([:]).tcpBindHost == "127.0.0.1")
    }

    @Test("additional_host_ports reaches the MacIP gateway and dial-in server, and bad ports are refused")
    func additionalHostPorts() throws {
        #expect(try MCPServiceConfigParser.parseMacIP([:]).config.hostServices == .standard)
        #expect(try MCPServiceConfigParser.parseARAP([:]).config.pppAdditionalHostPorts.isEmpty)
        let good: [String: Value] = ["additional_host_ports": .array([.int(8080), .int(5548)])]
        #expect(try MCPServiceConfigParser.parseMacIP(good).config.hostServices == .standard(adding: [8080, 5548]))
        #expect(try MCPServiceConfigParser.parseARAP(good).config.pppAdditionalHostPorts == [8080, 5548])
        for bad: Value in [.int(8080), .array([.int(0)]), .array([.int(65_536)]), .array([.string("http")])] {
            #expect(throws: AfterTalkMCPError.self) {
                try MCPServiceConfigParser.parseMacIP(["additional_host_ports": bad])
            }
            #expect(throws: AfterTalkMCPError.self) {
                try MCPServiceConfigParser.parseARAP(["additional_host_ports": bad])
            }
        }
    }

    @Test("Guests cannot change a share started without guest_write", arguments: [false, true])
    func guestWriteOnLiveServer(guestWrite: Bool) async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let backend = StandaloneMCPBackend(configuration: MCPConfiguration(mode: .standalone))
        var config: [String: Value] = [
            "volumes": .array([.object(["local_path": .string(root.path), "name": .string("V")])]),
            "enable_appletalk": .bool(false),
            "tcp_host": .string("127.0.0.1"),
            "tcp_port": .int(0),
            "enable_bonjour": .bool(false),
            "enable_slp": .bool(false),
        ]
        if guestWrite { config["guest_write"] = .bool(true) }
        let started = try await backend.startService(kind: "afp_server", config: config, serviceID: "guest_write_test")
        let port = try #require(started.objectValue?["config"]?.objectValue?["tcp_port"]?.intValue)
        let session = try await connectGuest(
            backend,
            TransportSpec(type: "tcp", host: "127.0.0.1", port: UInt16(port))
        )
        let wrote: Bool
        do {
            _ = try await backend.writeFile(
                sessionID: session, volume: "V", path: "/New", content: "x", encoding: "utf8",
                fileType: nil, creator: nil, overwrite: true, createParents: false
            )
            wrote = true
        } catch {
            wrote = false
        }
        #expect(wrote == guestWrite)
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("New").path) == guestWrite)
        _ = try await backend.stopService(serviceID: "guest_write_test", graceSeconds: nil)
        await backend.shutdown()
    }

    @Test("A server that only accepts cleartext passwords gets one only when the caller asks")
    func cleartextLoginNeedsOptIn() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let policy = AFPTransportUAMPolicy(tcpUAMs: ["Cleartxt Passwrd"])
        try await withAFPServer(
            volumes: [LocalFilesystemVolume(name: "V", volumeID: 1, rootPath: root)],
            users: [AFPServerUser(username: "eric", password: "classic9")],
            policy: policy
        ) { spec in
            let backend = StandaloneMCPBackend(configuration: MCPConfiguration(mode: .standalone))
            func connect(uam: String?, allow: Bool?) async throws {
                _ = try await backend.connectAFP(
                    savedServer: nil, transport: spec,
                    credentials: CredentialRef(username: "eric", password: "classic9", allowCleartextPassword: allow),
                    volume: nil, readOnly: false, openInGUI: false, uam: uam
                )
            }
            do {
                try await connect(uam: nil, allow: nil)
                Issue.record("The password was sent unencrypted without permission")
            } catch let error as AfterTalkMCPError {
                #expect(error.localizedDescription.contains("cleartext"))
            }
            try await connect(uam: "cleartext", allow: nil)
            try await connect(uam: nil, allow: true)
            await backend.shutdown()
        }
    }

    // MARK: - Local files

    @Test("allowedLocalRoots confines local paths, including through symbolic links")
    func localPathRoots() async throws {
        let base = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("shared")
        let outside = base.appendingPathComponent("shared-private")
        let manager = FileManager.default
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        try manager.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data("ok".utf8).write(to: root.appendingPathComponent("a.txt"))
        try Data("no".utf8).write(to: outside.appendingPathComponent("b.txt"))
        try manager.createSymbolicLink(at: root.appendingPathComponent("link"), withDestinationURL: outside)
        try manager.createSymbolicLink(
            at: root.appendingPathComponent("dangling"),
            withDestinationURL: outside.appendingPathComponent("not-yet")
        )

        let backend = StandaloneMCPBackend(
            configuration: MCPConfiguration(mode: .standalone, allowedLocalRoots: [root.path])
        )
        func read(_ path: String) async throws {
            _ = try await backend.readFile(
                target: .local(path: path), fork: "data", encoding: "utf8", offset: nil, length: nil
            )
        }
        try await read(root.appendingPathComponent("a.txt").path)
        for path in ["shared-private/b.txt", "shared/../shared-private/b.txt", "shared/link/b.txt"] {
            await #expect(throws: AfterTalkMCPError.self) { try await read(base.path + "/" + path) }
        }
        #expect(throws: AfterTalkMCPError.self) {
            _ = try MCPLocalPathGuard.resolve(root.path + "/dangling", allowedRoots: [root.path])
        }
        #expect(throws: AfterTalkMCPError.self) {
            _ = try MCPLocalPathGuard.resolve(root.path + "/dangling/child", allowedRoots: [root.path])
        }
        #expect(throws: Never.self) {
            _ = try MCPLocalPathGuard.resolve(root.path + "/new/file.txt", allowedRoots: [root.path])
        }
        #expect(throws: AfterTalkMCPError.self) {
            _ = try MCPLocalPathGuard.resolve(root.path, allowedRoots: [])
        }
        await backend.shutdown()
    }

    // MARK: - Approval

    @Test("An approval file with a repeated client does not trap")
    func duplicateApprovalRecords() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("approved.json")
        await MCPApprovalStore(storageURL: url).preApprove(name: "Agent")
        let records = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [Any])
        try JSONSerialization.data(withJSONObject: records + records).write(to: url)
        #expect(await MCPApprovalStore(storageURL: url).snapshot().approvedClients.count == 1)
    }

    @Test("Revoking a client makes it read-only and ends its session", .timeLimit(.minutes(1)))
    func revokeEndsSession() async throws {
        let store = MCPApprovalStore(storageURL: nil)
        await store.preApprove(name: "Agent")
        #expect(await store.isClientReadOnly("Agent") == false)

        let backend = StandaloneMCPBackend(configuration: MCPConfiguration(mode: .standalone))
        let (server, events) = await MCPServerFactory.makeServer(backend: backend, approvalStore: store)
        let (clientSide, serverSide) = InMemoryTransport.makePair()
        try await server.start(transport: serverSide)
        let client = Client(name: "Agent", version: "1")
        _ = try await client.connect(transport: clientSide)
        #expect(await store.snapshot().connectedClients.count == 1)

        await store.revoke(clientID: MCPApprovalStore.normalizeClientID("Agent"))
        #expect(await store.isClientReadOnly("Agent"))
        #expect(await store.snapshot().connectedClients.isEmpty)
        try await server.waitUntilFinished()
        events.cancel()
        await client.disconnect()
        await backend.shutdown()
    }

    // MARK: - AFP files

    @Test("A failed overwrite keeps the original file and leaves no temporary file")
    func failedOverwriteKeepsOriginal() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let volume = LocalFilesystemVolume(name: "V", volumeID: 1, rootPath: root, quotaMegabytes: 1)
        try await withAFPServer(volumes: [volume]) { spec in
            let backend = StandaloneMCPBackend(configuration: MCPConfiguration(mode: .standalone))
            let session = try await connectGuest(backend, spec)
            func write(_ content: String) async throws {
                _ = try await backend.writeFile(
                    sessionID: session, volume: "V", path: "/Doc", content: content, encoding: "utf8",
                    fileType: nil, creator: nil, overwrite: true, createParents: false
                )
            }
            try await write("original")
            await #expect(throws: (any Error).self) { try await write(String(repeating: "x", count: 3_000_000)) }
            #expect(try String(contentsOf: root.appendingPathComponent("Doc"), encoding: .utf8) == "original")
            try await write("replaced")
            #expect(try String(contentsOf: root.appendingPathComponent("Doc"), encoding: .utf8) == "replaced")
            let names = try FileManager.default.contentsOfDirectory(atPath: root.path)
            #expect(!names.contains { $0.contains("AfterTalk new") || $0.contains("AfterTalk old") })
            await backend.shutdown()
        }
    }

    @Test("Concurrent calls for two volumes on one session each use their own volume")
    func concurrentVolumes() async throws {
        let roots = [try makeTempDir(), try makeTempDir()]
        defer { roots.forEach { try? FileManager.default.removeItem(at: $0) } }
        for (index, root) in roots.enumerated() {
            try Data("volume \(index)".utf8).write(to: root.appendingPathComponent("Same"))
        }
        let volumes = roots.enumerated().map {
            LocalFilesystemVolume(name: "V\($0.offset)", volumeID: UInt16($0.offset + 1), rootPath: $0.element)
        }
        try await withAFPServer(volumes: volumes) { spec in
            let backend = StandaloneMCPBackend(configuration: MCPConfiguration(mode: .standalone))
            let session = try await connectGuest(backend, spec)
            try await withThrowingTaskGroup(of: (Int, String?).self) { group in
                for round in 0..<30 {
                    group.addTask {
                        let index = round % 2
                        let value = try await backend.readFile(
                            target: .afp(sessionID: session, volume: "V\(index)", path: "/Same"),
                            fork: "data", encoding: "utf8", offset: nil, length: nil
                        )
                        return (index, value.objectValue?["text"]?.stringValue)
                    }
                }
                for try await (index, text) in group {
                    #expect(text == "volume \(index)")
                }
            }
            await backend.shutdown()
        }
    }

    // MARK: - Transports

    private func post(_ port: Int, _ body: Data, session: String? = nil) async throws -> HTTPURLResponse {
        var request = URLRequest(url: try #require(URL(string: "http://127.0.0.1:\(port)/mcp")))
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        if let session { request.setValue(session, forHTTPHeaderField: "Mcp-Session-Id") }
        let (_, response) = try await URLSession.shared.data(for: request)
        return try #require(response as? HTTPURLResponse)
    }

    private static let initialize = Data("""
        {"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26",\
        "capabilities":{},"clientInfo":{"name":"t","version":"1"}}}
        """.utf8)
    private static let ping = Data(#"{"jsonrpc":"2.0","id":2,"method":"ping"}"#.utf8)

    @Test("HTTP sessions are replaced when full, expire when idle, and oversized bodies get 413")
    func httpLimits() async throws {
        let backend = StandaloneMCPBackend(configuration: MCPConfiguration(mode: .standalone))
        let server = LocalMCPHTTPServer(
            bindHost: "127.0.0.1", port: 0, bearerToken: nil,
            maxSessions: 1, idleTimeout: .seconds(2)
        ) { _ in await MCPServerFactory.makeServer(backend: backend).0 }
        try await server.start()
        let port = await server.boundPort

        let first = try await post(port, Self.initialize)
        let firstID = try #require(first.value(forHTTPHeaderField: "Mcp-Session-Id"))
        let second = try await post(port, Self.initialize)
        #expect(second.statusCode == 200)
        let secondID = try #require(second.value(forHTTPHeaderField: "Mcp-Session-Id"))
        #expect(try await post(port, Self.ping, session: firstID).statusCode == 404)
        #expect(try await post(port, Self.ping, session: secondID).statusCode == 200)

        #expect(try await post(port, Data(repeating: 0x20, count: 5 * 1024 * 1024)).statusCode == 413)

        try await Task.sleep(for: .seconds(4))
        #expect(try await post(port, Self.ping, session: secondID).statusCode == 404)
        await server.stop()
        await backend.shutdown()
    }

    @Test("The stdio proxy delivers replies that arrive after the client closes its input")
    func proxyDrainsReplies() async throws {
        let path = "/tmp/aft-mcp-\(UUID().uuidString.prefix(8)).sock"
        let backend = StandaloneMCPBackend(configuration: MCPConfiguration(mode: .standalone))
        let listener = UnixSocketListener(socketPath: path)
        try await listener.start { transport, _ in
            let (server, events) = await MCPServerFactory.makeServer(backend: backend)
            // Answer only after the proxy has seen end of input.
            try? await Task.sleep(for: .milliseconds(400))
            try? await server.start(transport: transport)
            try? await server.waitUntilFinished()
            events.cancel()
        }
        let input = Pipe(), output = Pipe()
        input.fileHandleForWriting.write(Self.initialize + Data([0x0A]))
        try input.fileHandleForWriting.close()
        let ran = try await UnixSocketStdioProxy.runIfAvailable(
            socketPath: path,
            input: input.fileHandleForReading.fileDescriptor,
            output: output.fileHandleForWriting.fileDescriptor
        )
        #expect(ran)
        try output.fileHandleForWriting.close()
        let reply = await withCheckedContinuation { (done: CheckedContinuation<Data, Never>) in
            DispatchQueue.global().async { done.resume(returning: output.fileHandleForReading.readDataToEndOfFile()) }
        }
        #expect(String(decoding: reply, as: UTF8.self).contains("serverInfo"))
        await listener.stop()
        await backend.shutdown()
    }
}
#endif
