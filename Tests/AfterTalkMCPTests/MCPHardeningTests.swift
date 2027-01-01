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
import TestSupport
import MCP
import AFPProtocol
import AFPServer
import ARAPServer
import AfterTalkClient
import AfterTalkDaemon
import MacIPGateway
import NetBootServer
import NIOCore
import NIOPosix
import PPCToolbox
import Utilities
@testable import AfterTalkMCP

/// A volume whose every folder holds a file, "Note", and then a folder, "Dir". Its ID is `step` above that of the folder around it,
/// so that with 0 it is the same folder.
private actor EndlessVolume: AFPServerVolume {
    nonisolated let name = "V"
    nonisolated let volumeID: UInt16 = 1
    nonisolated let isReadOnly = false
    private let step: UInt32
    private(set) var listings = 0
    private(set) var deletions = 0

    init(step: UInt32) { self.step = step }

    func getVolumeInfo() async -> VolumeInfo { VolumeInfo() }
    func enumerate(directoryID: UInt32, path: String) async throws -> [ServerFileInfo] {
        listings += 1
        var note = ServerFileInfo()
        note.name = "Note"
        note.nodeID = 90
        note.parentDirectoryID = directoryID
        return [note, try await getFileDirParams(directoryID: directoryID, path: "Dir")]
    }
    func getFileDirParams(directoryID: UInt32, path: String) async throws -> ServerFileInfo {
        var info = ServerFileInfo()
        info.isDirectory = true
        info.name = path.isEmpty ? (directoryID == 2 ? name : "Dir") : path
        info.nodeID = path.isEmpty ? directoryID : max(directoryID, 99) + step
        info.parentDirectoryID = path.isEmpty ? (directoryID == 2 ? 1 : 2) : directoryID
        return info
    }
    func createFile(directoryID: UInt32, name: String) async throws {}
    func createDirectory(directoryID: UInt32, name: String) async throws -> UInt32 { 50 }
    func delete(directoryID: UInt32, path: String) async throws { deletions += 1 }
    func rename(directoryID: UInt32, oldPath: String, newName: String) async throws {}
    func openFork(directoryID: UInt32, path: String, resourceFork: Bool, accessMode: UInt16) async throws -> any ForkHandle {
        throw AFPVolumeError(.objectNotFound, path)
    }
    func setFileDirParams(directoryID: UInt32, path: String, params: SettableFileDirParams) async throws {}
    func move(directoryID: UInt32, path: String, to destinationID: UInt32, newName: String?) async throws {}
}

@Suite("MCP Hardening", .timeLimit(.minutes(2)))
struct MCPHardeningTests {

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
        #expect(throws: AfterTalkMCPError.self) {
            _ = try StandaloneMCPBackend.parseEPPCTarget("eppc://user:password@host", transport: nil)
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
        let transportError = #expect(throws: AfterTalkMCPError.self) {
            _ = try MCPToolRegistrar.decodeOpt(TransportSpec.self, .object(["host": .string("a"), "port": .int(99_999)]))
        }
        #expect(transportError?.localizedDescription.hasPrefix("Invalid argument: Malformed TransportSpec object:") == true)
        #expect(throws: AfterTalkMCPError.self) {
            _ = try MCPServiceConfigParser.parseAFPServer(
                ["transport": .object(["port": .string("x")])],
                requireVolumes: false
            )
        }
    }

    @Test("A backup job without an ID gets the same one each time, and another target gets another")
    func backupJobID() throws {
        let config: [String: Value] = [
            "host": .string("10.0.0.7"), "volume": .string("Macintosh HD"), "destination": .string("/tmp/b"),
        ]
        func id(_ changes: [String: Value] = [:]) throws -> String {
            try MCPServiceConfigParser.parseBackupJob(config.merging(changes) { $1 }).0.id
        }
        #expect(try id() == id())
        #expect(try id(["schedule": .string("weekly")]) == id())
        for change in ["host", "volume", "destination"] {
            #expect(try id([change: .string("/other")]) != id())
        }
        #expect(try id(["id": .string("mine")]) == "mine")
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

    @Test("Only clients that may change things can turn off the masking of captured passwords")
    func credentialMasking() {
        for (allowed, argument, masked) in [(true, nil, true), (true, false, false), (false, nil, true), (false, false, true)]
            as [(Bool, Bool?, Bool)] {
            MCPStoredSecrets.$areAllowed.withValue(allowed) {
                let args: [String: Value] = argument.map { ["redact_credentials": .bool($0)] } ?? [:]
                #expect(MCPToolRegistrar.redactsCredentials(args) == masked)
            }
        }
    }

    @Test("Read-only clients cannot use passwords stored on this computer")
    func readOnlyClientsCannotUseStoredPasswords() async throws {
        let name = "AFTERTALK_TEST_\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
        setenv(name, "classic9", 1)
        defer { unsetenv(name) }
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        try await withAFPServer(
            volumes: [LocalFilesystemVolume(name: "V", volumeID: 1, rootPath: root)],
            users: [AFPServerUser(username: "eric", password: "classic9")]
        ) { spec in
            let store = MCPApprovalStore(storageURL: nil)
            let tokens = [
                "Viewer": await store.preApprove(name: "Viewer", readOnly: true),
                "Editor": await store.preApprove(name: "Editor"),
            ]
            let backend = StandaloneMCPBackend(configuration: MCPConfiguration(mode: .standalone))
            let transport = Value.object([
                "type": .string("tcp"), "host": .string("127.0.0.1"), "port": .int(Int(try #require(spec.port))),
            ])

            func call(_ clientName: String, _ tool: String, _ arguments: [String: Value]) async throws -> CallTool.Result {
                let token = tokens[clientName]
                let (server, events) = await MCPServerFactory.makeServer(
                    backend: backend, approvalStore: store, sessionClientToken: { token }
                )
                let (clientSide, serverSide) = InMemoryTransport.makePair()
                try await server.start(transport: serverSide)
                let client = Client(name: clientName, version: "1")
                _ = try await client.connect(transport: clientSide)
                let result = try await client.callTool(name: tool, arguments: arguments)
                await client.disconnect()
                await server.stop()
                events.cancel()
                return result
            }
            func connect(_ clientName: String, _ credentials: [String: Value]) async throws -> CallTool.Result {
                try await call(clientName, "afp_connect", [
                    "transport": transport,
                    "credentials": .object(credentials.merging(["username": .string("eric")]) { old, _ in old }),
                ])
            }

            let refusedCredentials: [[String: Value]] = [
                ["password_env": .string(name)],
                ["mode": .string("env")],
                ["mode": .string("saved")],
                ["mode": .string("Keychain")],
                ["password": .string("classic9"), "volume_password_env": .string(name)],
            ]
            for credentials in refusedCredentials {
                let result = try await connect("Viewer", credentials)
                #expect(result.isError == true)
                #expect("\(result.content)".contains("Read-only clients cannot use passwords stored on this computer"))
            }
            let opened = try await connect("Viewer", ["password": .string("classic9")])
            #expect(opened.isError != true)
            let session = try #require(opened.structuredContent?.objectValue?["session_id"]?.stringValue)
            let volume = try await call("Viewer", "afp_volumes", [
                "session_id": .string(session), "action": .string("open"),
                "volume": .string("V"), "volume_password_env": .string(name),
            ])
            #expect(volume.isError == true)
            #expect(try await connect("Editor", ["password_env": .string(name)]).isError != true)
            await backend.shutdown()
        }

        // Sources that no argument names are skipped too.
        MCPStoredSecrets.$areAllowed.withValue(false) {
            #expect(CredentialRef(username: "u", passwordEnv: name).resolve().password == "")
            #expect(CredentialRef(passwordEnv: name).passwordWithoutUsername() == nil)
            #expect(CredentialRef(volumePasswordEnv: name).resolveVolumePassword() == nil)
        }
    }

    @Test("Passwords saved by the desktop app are found for their own user, and only when allowed")
    func desktopAppPasswords() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("aftertalk-mcp-saved-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("servers.json")
        try Data("""
            [{"name":"Mac9","transportType":"tcp","host":"10.0.0.9","port":548,"isGuest":false,"username":"anna",
              "lastVolume":"Vol","hasSavedPassword":true,"savedAccounts":["anna","ben"],"preferredReadOnly":false,
              "preferredOpenInFinder":false,"lastConnected":"2026-01-01T00:00:00Z"}]
            """.utf8).write(to: url)
        // The names are written out here, as the desktop app stores them.
        let vault = EncryptedFileCredentialStore(vaultURL: dir.appendingPathComponent("credentials.enc"))
        let key = "tcp://10.0.0.9:548"
        try vault.setSecret("bens", forKey: "com.codebutler.aftertalk.gui.login#\(key)#user=ben")
        let store = SavedPasswordStore(vault: vault)

        try MCPStoredSecrets.$areAllowed.withValue(true) {
            #expect(StandaloneMCPBackend.loadSavedServers(from: url, passwords: store).map(\.password) == [""])
            #expect(CredentialRef(username: "anna").resolve(serverKey: key, savedPasswords: store).password == "")

            try vault.setSecret("annas", forKey: "com.codebutler.aftertalk.gui.login#\(key)#user=anna")
            try vault.setSecret("vols", forKey: "com.codebutler.aftertalk.gui.volume#\(key)")
            let servers = StandaloneMCPBackend.loadSavedServers(from: url, passwords: store)
            #expect(servers.map(\.password) == ["annas"])
            #expect(servers.map(\.volumePassword) == ["vols"])
            #expect(CredentialRef(username: "ben").resolve(serverKey: key, savedPasswords: store).password == "bens")
            // Mode `env` asks for the password in the environment, not for a saved one.
            #expect(CredentialRef(mode: "env", username: "ben").resolve(serverKey: key, savedPasswords: store).password != "bens")
        }
        MCPStoredSecrets.$areAllowed.withValue(false) {
            let servers = StandaloneMCPBackend.loadSavedServers(from: url, passwords: store)
            #expect(servers.map(\.name) == ["Mac9"])
            #expect(servers.map(\.password) == [""])
            #expect(servers.map(\.volumePassword) == [""])
            #expect(CredentialRef(username: "anna").resolve(serverKey: key, savedPasswords: store).password == "")
            #expect(CredentialRef().resolveVolumePassword(serverKey: key, volumeName: "Vol", savedPasswords: store) == nil)
        }
    }

    @Test("A saved server cannot be combined with another address")
    func savedServerKeepsItsAddress() async throws {
        let backend = StandaloneMCPBackend(configuration: MCPConfiguration(mode: .standalone))
        do {
            _ = try await backend.connectAFP(
                savedServer: "Mine", transport: TransportSpec(type: "tcp", host: "127.0.0.1", port: 9),
                credentials: nil, volume: nil, readOnly: nil, openInGUI: false, uam: nil
            )
            Issue.record("The combination was accepted")
        } catch let error as AfterTalkMCPError {
            #expect(error.localizedDescription.contains("not both"))
        }
        await backend.shutdown()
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
        #expect(open.volumes.map { $0.access(allowGuest: true).guestReadOnly } == [false, true, true, false, false])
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
        _ = try await backend.stopService(serviceID: "guest_write_test", graceSeconds: nil, message: nil)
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

    @Test("A remote client cannot use the daemon's own files, whatever folders it may browse", arguments: [AdminRole.readOnly, .admin], [true, false])
    func daemonFilesAreOutOfReach(role: AdminRole, hasRoots: Bool) async throws {
        let folder = try makeTempDir("daemon-files")
        defer { try? FileManager.default.removeItem(at: folder) }
        let configURL = folder.appendingPathComponent("daemon.json")
        let identityURL = folder.appendingPathComponent("elsewhere.json")
        let own = ["daemon.json", "daemon-identity.json", "credentials.key", "credentials.enc", "elsewhere.json"]
        for name in own + ["notes.txt"] {
            try Data("text".utf8).write(to: folder.appendingPathComponent(name))
        }
        try FileManager.default.createSymbolicLink(
            at: folder.appendingPathComponent("link.txt"), withDestinationURL: folder.appendingPathComponent("credentials.key")
        )
        var config = DaemonConfig(hostName: "Test")
        if hasRoots { config.remoteManagement.allowedBrowseRoots = [folder.path] }
        let backend = StandaloneMCPBackend(configuration: DaemonMCPTunnelFactory.configuration(
            for: role, config: config, configURL: configURL, keyFiles: [identityURL]
        ))
        for name in own + ["link.txt"] {
            let path = folder.appendingPathComponent(name).path
            await #expect(throws: AfterTalkMCPError.self, "\(name)") {
                _ = try await backend.readFile(
                    target: .local(path: path), fork: "data", encoding: "utf8", offset: nil, length: nil
                )
            }
        }
        // The other files are there for clients whose folders include this one. Without configured
        // folders that is nobody: an admin gets the home folder, and this one is elsewhere.
        let notes = FileTarget.local(path: folder.appendingPathComponent("notes.txt").path)
        guard hasRoots else {
            await #expect(throws: AfterTalkMCPError.self) {
                _ = try await backend.readFile(target: notes, fork: "data", encoding: "utf8", offset: nil, length: nil)
            }
            return
        }
        _ = try await backend.readFile(target: notes, fork: "data", encoding: "utf8", offset: nil, length: nil)
        let listing = try RemoteHostPathBrowser.browse(
            path: folder.path, config: config, configURL: configURL, keyFiles: [identityURL]
        )
        #expect(listing.entries.map(\.name) == ["notes.txt"])

        // A folder chooser opens the first folder that it may show.
        config.remoteManagement.allowedBrowseRoots = [configURL.path, folder.path]
        let first = try RemoteHostPathBrowser.browse(path: nil, config: config, configURL: configURL, keyFiles: [identityURL])
        #expect(first.entries.map(\.name) == ["notes.txt"])
    }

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
        let token = await store.preApprove(name: "Agent")
        let agentID = try #require(await store.snapshot().approvedClients.first?.id)
        #expect(await store.isClientReadOnly(agentID) == false)

        let backend = StandaloneMCPBackend(configuration: MCPConfiguration(mode: .standalone))
        let (server, events) = await MCPServerFactory.makeServer(
            backend: backend, approvalStore: store, sessionClientToken: { token }
        )
        let (clientSide, serverSide) = InMemoryTransport.makePair()
        try await server.start(transport: serverSide)
        let client = Client(name: "Agent", version: "1")
        _ = try await client.connect(transport: clientSide)
        #expect(await store.snapshot().connectedClients.count == 1)

        await store.revoke(clientID: agentID)
        #expect(await store.isClientReadOnly(agentID))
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

    @Test("Folders with a slash in the name are measured and deleted, and other folders are left alone")
    func slashInFolderName() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        // The server shows ":" of a host name as "/" (the two are swapped, as on Mac OS X).
        let files = ["Top/A:B/inside": "12345", "Top/A/B/nested": "123", "A/B/outside": "1"]
        for (path, content) in files {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(content.utf8).write(to: url)
        }
        try await withAFPServer(volumes: [LocalFilesystemVolume(name: "V", volumeID: 1, rootPath: root)]) { spec in
            let backend = StandaloneMCPBackend(configuration: MCPConfiguration(mode: .standalone))
            let session = try await connectGuest(backend, spec)
            let listed = try await backend.listFiles(
                target: .afp(sessionID: session, volume: "V", path: "/Top"), includeHidden: true
            )
            #expect("\(listed)".contains("A/B"))
            let stat = try await backend.statFile(
                target: .afp(sessionID: session, volume: "V", path: "/Top"), includeRecursiveSize: true
            )
            #expect(stat.objectValue?["recursive_total_bytes"]?.intValue == 8)
            let middle = try await backend.readFile(
                target: .afp(sessionID: session, volume: "V", path: "/Top/A/B/nested"),
                fork: "data", encoding: "utf8", offset: 1, length: 1
            )
            #expect(middle.objectValue?["text"]?.stringValue == "2")
            _ = try await backend.manageEntry(
                sessionID: session, action: "delete", path: "/Top", destination: nil, volume: "V", recursive: true
            )
            #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("Top").path))
            #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("A/B/outside").path))
            await backend.shutdown()
        }
    }

    @Test("Folders that contain themselves or never end are an error when measured or deleted", arguments: [0, 1] as [UInt32])
    func endlessFolders(step: UInt32) async throws {
        let volume = EndlessVolume(step: step)
        try await withAFPServer(volumes: [volume]) { spec in
            let backend = StandaloneMCPBackend(configuration: MCPConfiguration(mode: .standalone))
            let session = try await connectGuest(backend, spec)
            await #expect(throws: AfterTalkMCPError.self) {
                _ = try await backend.statFile(
                    target: .afp(sessionID: session, volume: "V", path: "/Dir"), includeRecursiveSize: true
                )
            }
            await #expect(throws: AfterTalkMCPError.self) {
                _ = try await backend.manageEntry(
                    sessionID: session, action: "delete", path: "/Dir", destination: nil, volume: "V", recursive: true
                )
            }
            #expect(await volume.listings < 200)
            #expect(await volume.deletions == 0)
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

    private static let token = LocalMCPHTTPServer.makeBearerToken()

    private func post(
        _ port: Int, _ body: Data, session: String? = nil,
        authorization: String? = "Bearer \(Self.token)"
    ) async throws -> HTTPURLResponse {
        var request = URLRequest(url: try #require(URL(string: "http://127.0.0.1:\(port)/mcp")))
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        if let session { request.setValue(session, forHTTPHeaderField: "Mcp-Session-Id") }
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
        let (_, response) = try await URLSession.shared.data(for: request)
        return try #require(response as? HTTPURLResponse)
    }

    private static let initialize = Data("""
        {"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26",\
        "capabilities":{},"clientInfo":{"name":"t","version":"1"}}}
        """.utf8)
    private static let ping = Data(#"{"jsonrpc":"2.0","id":2,"method":"ping"}"#.utf8)

    @Test("HTTP requests need the bearer token, also on loopback")
    func httpToken() async throws {
        let backend = StandaloneMCPBackend(configuration: MCPConfiguration(mode: .standalone))
        let server = LocalMCPHTTPServer(
            bindHost: "127.0.0.1", port: 0, bearerToken: Self.token
        ) { _ in await MCPServerFactory.makeServer(backend: backend).0 }
        try await server.start()
        let port = await server.boundPort

        for header in [nil, "", "Bearer ", Self.token, "Bearer \(Self.token.dropLast())", "Bearer \(Self.token)0",
                       "Bearer \(LocalMCPHTTPServer.makeBearerToken())", "Basic \(Self.token)"] {
            let refused = try await post(port, Self.initialize, authorization: header)
            #expect(refused.statusCode == 401, "\(header ?? "no header")")
            #expect(refused.value(forHTTPHeaderField: "WWW-Authenticate") == "Bearer")
        }
        #expect(try await post(port, Self.initialize).statusCode == 200)
        #expect(try await post(port, Self.initialize, authorization: "bearer \(Self.token)").statusCode == 200)
        await server.stop()
        await backend.shutdown()
    }

    @Test("A stateless request that names an approved client without its token is asked about again",
          .timeLimit(.minutes(1)))
    func statelessClientNameIsNotIdentity() async throws {
        let store = MCPApprovalStore(storageURL: nil)
        let tokenA = await store.preApprove(name: "A")
        let tokenViewer = await store.preApprove(name: "Viewer", readOnly: true)
        let backend = StandaloneMCPBackend(configuration: MCPConfiguration(mode: .standalone))
        let server = LocalMCPHTTPServer(
            bindHost: "127.0.0.1", port: 0, bearerToken: Self.token,
            acceptsClientToken: { await store.isClientToken($0) }
        ) { desc in
            await MCPServerFactory.makeServer(backend: backend, approvalStore: store, transportDescription: desc).0
        }
        try await server.start()
        let port = await server.boundPort

        func statelessCall(id: Int, claiming name: String, bearer: String) async throws -> (Int, String) {
            let body = Data("""
                {"jsonrpc":"2.0","id":\(id),"method":"tools/call","params":{"name":"talk_list_interfaces","arguments":{},\
                "_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28",\
                "io.modelcontextprotocol/clientCapabilities":{},\
                "io.modelcontextprotocol/clientInfo":{"name":"\(name)","version":"1"}}}}
                """.utf8)
            var request = URLRequest(url: try #require(URL(string: "http://127.0.0.1:\(port)/mcp")))
            request.httpMethod = "POST"
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
            request.setValue("2026-07-28", forHTTPHeaderField: "MCP-Protocol-Version")
            request.setValue("tools/call", forHTTPHeaderField: "Mcp-Method")
            request.setValue("talk_list_interfaces", forHTTPHeaderField: "Mcp-Name")
            request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
            let (data, response) = try await URLSession.shared.data(for: request)
            return (try #require(response as? HTTPURLResponse).statusCode, String(decoding: data, as: UTF8.self))
        }

        // Claiming A's name with the shared token waits for the user, who denies it.
        let spoofed = Task { try await statelessCall(id: 1, claiming: "A", bearer: Self.token) }
        let promptDeadline = ContinuousClock.now + .seconds(10)
        while await store.snapshot().pendingApprovals.isEmpty, ContinuousClock.now < promptDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard let prompt = await store.snapshot().pendingApprovals.first else {
            Issue.record("No approval prompt: \(try await spoofed.value)")
            return
        }
        #expect(prompt.displayName == "A")
        await store.deny(requestID: prompt.id)
        let (_, spoofedBody) = try await spoofed.value
        #expect(spoofedBody.contains("was not approved"))
        #expect(await store.snapshot().recentActivity.isEmpty)

        // A's token admits it at once, whatever name the request reports.
        let (_, genuine) = try await statelessCall(id: 2, claiming: "Someone else", bearer: tokenA)
        #expect(!genuine.contains("\"error\""))
        #expect(await store.snapshot().recentActivity.first?.clientName == "A")

        // A handshake session that sends A's token is A without a prompt.
        let session = Task { try await post(port, Self.initialize, authorization: "Bearer \(tokenA)") }
        try await Task.sleep(for: .milliseconds(500))
        #expect(await store.snapshot().pendingApprovals.isEmpty)
        for pending in await store.snapshot().pendingApprovals { await store.deny(requestID: pending.id) }
        let opened = try await session.value
        #expect(opened.statusCode == 200)

        // The session answers only to the credential that opened it.
        let sessionID = try #require(opened.value(forHTTPHeaderField: "Mcp-Session-Id"))
        #expect(try await post(port, Self.ping, session: sessionID, authorization: "Bearer \(tokenViewer)").statusCode == 404)
        #expect(try await post(port, Self.ping, session: sessionID).statusCode == 404)
        #expect(try await post(port, Self.ping, session: sessionID, authorization: "Bearer \(tokenA)").statusCode == 200)

        // Another approved client claiming A's name stays itself.
        _ = try await statelessCall(id: 3, claiming: "A", bearer: tokenViewer)
        #expect(await store.snapshot().recentActivity.first?.clientName == "Viewer")
        #expect(await store.snapshot().pendingApprovals.isEmpty)

        await server.stop()
        await backend.shutdown()
    }

    @Test("Clients with the same name get separate approvals, tokens and revocation", .timeLimit(.minutes(1)))
    func sameNameApprovalsAreIndependent() async throws {
        let store = MCPApprovalStore(storageURL: nil)
        func approveNext(readOnly: Bool) async throws -> Task<MCPClientIdentity?, Never> {
            let before = await store.snapshot().pendingApprovals.count
            let admission = Task { await store.admitClient(name: "Agent", version: "1", transportDescription: "HTTP") }
            let deadline = ContinuousClock.now + .seconds(10)
            while await store.snapshot().pendingApprovals.count == before, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            let prompt = try #require(await store.snapshot().pendingApprovals.last)
            await store.approve(requestID: prompt.id, readOnly: readOnly)
            return admission
        }
        let first = try #require(await approveNext(readOnly: false).value)
        let second = try #require(await approveNext(readOnly: true).value)
        #expect(first.clientID != second.clientID)
        #expect(await store.snapshot().approvedClients.count == 2)
        let firstToken = try #require(await store.clientToken(for: first.clientID))
        let secondToken = try #require(await store.clientToken(for: second.clientID))
        #expect(firstToken != secondToken)
        #expect(await store.isClientReadOnly(first.clientID) == false)
        #expect(await store.isClientReadOnly(second.clientID))
        let firstName = await store.activityName(for: first)
        let secondName = await store.activityName(for: second)
        #expect(firstName.hasPrefix("Agent #") && secondName.hasPrefix("Agent #") && firstName != secondName)

        await store.revoke(clientID: first.clientID)
        #expect(await store.activityName(for: second) == "Agent")
        #expect(await store.identity(forClientToken: firstToken) == nil)
        #expect(await store.identity(forClientToken: secondToken) == second)
        #expect(await store.isClientReadOnly(second.clientID))
    }

    @Test("A name-only record from before client tokens grants nothing and keeps its settings")
    func legacyNameOnlyRecord() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("approved.json")
        try Data(#"[{"id":"agent","displayName":"Agent","version":"1","approvedAt":"2026-01-01T00:00:00Z","lastSeenAt":"2026-01-01T00:00:00Z","readOnly":true}]"#.utf8)
            .write(to: url)
        let store = MCPApprovalStore(storageURL: url)
        let legacy = try #require(await store.snapshot().approvedClients.first)
        #expect(legacy.needsReapproval && legacy.readOnly)
        #expect(await store.clientToken(for: "agent") == nil)
        #expect(await store.isClientReadOnly("agent"))
        let byName = await store.authorizeClient(
            name: "Agent", version: "1", transportDescription: "HTTP", timeout: .milliseconds(50)
        )
        #expect(byName == false)

        // Approving the client again makes a new record and leaves the old one as it was.
        let admission = Task { await store.admitClient(name: "Agent", version: "2", transportDescription: "HTTP") }
        let deadline = ContinuousClock.now + .seconds(10)
        while await store.snapshot().pendingApprovals.isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        await store.approve(requestID: try #require(await store.snapshot().pendingApprovals.first).id)
        let renewed = try #require(await admission.value)
        #expect(renewed.clientID != "agent")
        let reloaded = await MCPApprovalStore(storageURL: url).snapshot().approvedClients
        #expect(reloaded.count == 2)
        #expect(reloaded.first { $0.id == "agent" } == legacy)
    }

    @Test("Generated HTTP tokens are 256-bit and differ")
    func httpTokenGeneration() {
        let tokens = (0..<50).map { _ in LocalMCPHTTPServer.makeBearerToken() }
        #expect(tokens.allSatisfy { $0.count == 64 && $0.allSatisfy(\.isHexDigit) })
        #expect(Set(tokens).count == tokens.count)
    }

    @Test("HTTP sessions are replaced when full, expire when idle, and oversized bodies get 413")
    func httpLimits() async throws {
        let backend = StandaloneMCPBackend(configuration: MCPConfiguration(mode: .standalone))
        let server = LocalMCPHTTPServer(
            bindHost: "127.0.0.1", port: 0, bearerToken: Self.token,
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

    @Test("HTTP connections that send no request are limited and closed")
    func httpIdleConnections() async throws {
        let backend = StandaloneMCPBackend(configuration: MCPConfiguration(mode: .standalone))
        let server = LocalMCPHTTPServer(
            bindHost: "127.0.0.1", port: 0, bearerToken: Self.token, maxConnections: 2, requestTimeout: .seconds(2)
        ) { _ in await MCPServerFactory.makeServer(backend: backend).0 }
        try await server.start()
        let port = await server.boundPort
        let group = MultiThreadedEventLoopGroup.singleton
        let connect = { try await ClientBootstrap(group: group).connect(host: "127.0.0.1", port: port).get() }
        let first = try await connect(), second = try await connect()
        // Half a request does not count.
        try await first.writeAndFlush(ByteBuffer(string: "POST /mcp HTTP/1.1\r\nHost: x\r\n"))
        try await Task.sleep(for: .milliseconds(200))
        let third = try await connect()
        try await third.closeFuture.get()
        #expect(first.isActive && second.isActive)
        try await first.closeFuture.get()
        try await second.closeFuture.get()
        #expect(try await post(port, Self.initialize).statusCode == 200)
        await server.stop()
        await backend.shutdown()
    }

    @Test("Devices and pipes are not read as files")
    func onlyRegularFiles() throws {
        let folder = try makeTempDir("regular")
        defer { try? FileManager.default.removeItem(at: folder) }
        let pipe = folder.appendingPathComponent("pipe").path
        #expect(mkfifo(pipe, 0o600) == 0)
        for path in ["/dev/zero", pipe, folder.path] {
            #expect(throws: AfterTalkMCPError.self, "\(path)") { _ = try StandaloneMCPBackend.readLocalFile(path) }
        }
        let file = folder.appendingPathComponent("file")
        try Data("text".utf8).write(to: file)
        #expect(try StandaloneMCPBackend.readLocalFile(file.path) == Data("text".utf8))
    }

    @Test("A reply to a client that has left goes nowhere, even when its descriptor is in use again")
    func descriptorReuse() async throws {
        for _ in 0..<20 {
            var ends: [Int32] = [0, 0]
            #if canImport(Glibc)
            #expect(socketpair(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0, &ends) == 0)
            #else
            #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &ends) == 0)
            #endif
            let transport = UnixSocketTransport(fd: ends[0])
            try await transport.connect()
            // More than the socket holds, so the write waits for the client.
            let reply = Task { try await transport.send(Data(count: 4 * 1024 * 1024)) }
            try await Task.sleep(for: .milliseconds(2))
            let started = ContinuousClock.now
            await transport.disconnect()
            await #expect(throws: (any Error).self) { try await reply.value }
            #expect(ContinuousClock.now - started < .seconds(4))
            await #expect(throws: (any Error).self) { try await transport.send(Data("late".utf8)) }
            close(ends[1])
        }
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

@Suite("Numbers and passwords in service_start settings")
struct ServiceConfigValueTests {
    /// Quietly using the nearest number would start the service on another node or network.
    @Test("Numbers that do not fit are refused")
    func rangesAreChecked() {
        func refused(_ parse: () throws -> Any, _ label: String) {
            #expect(throws: AfterTalkMCPError.self, "\(label)") { _ = try parse() }
        }
        refused({ try MCPServiceConfigParser.parseAFPServer(
            ["transport": .object(["type": .string("ethertalk"), "local_node": .int(300)])], requireVolumes: false
        ) }, "node")
        refused({ try MCPServiceConfigParser.parseTimeServer(["socket": .int(256)]) }, "time socket")
        refused({ try MCPServiceConfigParser.parseTimeServer(["stratum": .int(999)]) }, "stratum")
        refused({ try MCPServiceConfigParser.parseMacIP(["socket": .int(1000)]) }, "MacIP socket")
        refused({ try MCPServiceConfigParser.parseARAP(["network": .int(70_000)]) }, "ARAP network")
        refused({ try MCPServiceConfigParser.parseARAP(["ppp_mru": .int(70_000)]) }, "MRU")
        func router(_ port: [String: Value]) -> [String: Value] {
            ["ports": .array([.object(port.merging(["kind": .string("ethertalk"), "interface": .string("en0")]) { $1 })])]
        }
        refused({ try MCPServiceConfigParser.parseRouter(router(["network_start": .int(70_000)])) }, "range")
        refused({ try MCPServiceConfigParser.parseRouter(router(["preferred_node": .int(300)])) }, "router node")
    }

    @Test("Passwords can come from the environment for proxy volumes and NetBoot")
    func passwordsFromEnvironment() throws {
        unsafe setenv("AFTERTALK_TEST_VOLUME_PW", "sesame", 1)
        defer { unsafe unsetenv("AFTERTALK_TEST_VOLUME_PW") }
        let server = try MCPServiceConfigParser.parseAFPServer(["proxy_volumes": .array([.object([
            "host": .string("10.0.0.5"), "volume": .string("Old"), "volume_password_env": .string("AFTERTALK_TEST_VOLUME_PW"),
        ])])])
        #expect(server.volumes.first?.remoteAFPConfig?.volumePassword == "sesame")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("netboot-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let netboot = try MCPServiceConfigParser.parseNetBoot([
            "images_dir": .string(folder.path), "afp_username": .string("boot"),
            "afp_password_env": .string("AFTERTALK_TEST_VOLUME_PW"),
        ])
        #expect(netboot.afpPassword == "sesame")
        #expect(throws: AfterTalkMCPError.self) {
            _ = try MCPServiceConfigParser.parseNetBoot(["images_dir": .string(folder.path), "afp_password_env": .string("HOME")])
        }
    }

    /// The headless server reads settings with the daemon's parser, where the owner's own
    /// `daemon.json` may name any variable. A client may not, whatever the service or action.
    @Test("A client cannot name just any environment variable, on the headless server either")
    func environmentRuleOnHeadlessServer() async throws {
        let backend = StandaloneMCPBackend(configuration: MCPConfiguration(mode: .standalone))
        func refused(_ label: String, _ call: () async throws -> Value) async {
            do {
                _ = try await call()
                Issue.record("\(label) was accepted")
            } catch {
                #expect(error is AfterTalkMCPError, "\(label)")
                #expect(error.localizedDescription.contains("begins with AFTERTALK_"), "\(label): \(error.localizedDescription)")
            }
        }
        let loopback: [String: Value] = ["enable_appletalk": .bool(false), "tcp_host": .string("127.0.0.1"), "tcp_port": .int(0)]
        let share = Value.object(["local_path": .string(NSTemporaryDirectory()), "name": .string("A")])
        // PATH is set in every test environment, so only the name rule can refuse it.
        let proxy: [String: Value] = [
            "host": .string("127.0.0.1"), "volume": .string("V"), "username": .string("u"), "password_env": .string("PATH"),
        ]
        let job: [String: Value] = [
            "host": .string("127.0.0.1"), "username": .string("u"), "volume": .string("V"),
            "destination": .string("/tmp/aftertalk-unused"), "password_env": .string("PATH"),
        ]
        let configurations: [(String, [String: Value])] = [
            ("afp_server", loopback.merging(["proxy_volumes": .array([.object(proxy)])]) { $1 }),
            ("afp_server", loopback.merging([
                "volumes": .array([share]), "auth_user": .string("u"), "auth_pass_env": .string("PATH"),
            ]) { $1 }),
            ("arap", ["auth_user": .string("u"), "auth_pass_env": .string("PATH"), "tcp_port": .int(0)]),
            ("netboot", ["afp_password_env": .string("PATH")]),
            ("backup", ["jobs": .array([.object(job)])]),
        ]
        for (kind, config) in configurations {
            await refused(kind) { try await backend.startService(kind: kind, config: config, serviceID: nil) }
        }

        _ = try await backend.startService(
            kind: "afp_server", config: loopback.merging(["volumes": .array([share])]) { $1 }, serviceID: "files"
        )
        await refused("add_volume") {
            try await backend.serviceAction(serviceID: "files", action: "add_volume", params: proxy)
        }
        _ = try await backend.startService(kind: "backup", config: [:], serviceID: "backups")
        await refused("add_job") {
            try await backend.serviceAction(serviceID: "backups", action: "add_job", params: job)
        }
        await refused("run_now") {
            try await backend.serviceAction(
                serviceID: "backups", action: "run_now", params: ["job_id": .string("x"), "password_env": .string("PATH")]
            )
        }
        await backend.shutdown()
    }

    @Test("add_volume tells folders, disk images and bridged volumes apart")
    func volumeParameters() throws {
        let folder = try MCPServiceConfigParser.parseVolume([
            "local_path": .string(" /tmp "), "time_machine": .bool(true), "quota_mb": .int(500),
        ])
        #expect(folder.kind == .folder && folder.path == "/tmp" && folder.name.isEmpty)
        #expect(folder.isTimeMachineTarget && folder.quotaMegabytes == 500 && folder.guestReadOnly)
        let image = try MCPServiceConfigParser.parseVolume(["image_path": .string("/tmp/Disk.img"), "quota_mb": .int(500)])
        #expect(image.kind == .diskImage && image.isReadOnly && image.quotaMegabytes == nil)
        #expect(try MCPServiceConfigParser.parseVolume(["url": .string("afp://h/V")]).kind == .remoteAFP)
        #expect(throws: AfterTalkMCPError.self) { try MCPServiceConfigParser.parseVolume(["name": .string("A")]) }
        #expect(throws: AfterTalkMCPError.self) {
            try MCPServiceConfigParser.parseVolume(["local_path": .string("/tmp"), "quota_mb": .int(.max)])
        }
    }
}
