// DaemonServiceConfigTests.swift
// AfterTalkDaemonTests
//
// Regression tests for the checks on daemon.json service entries and RPC parameters.

#if !os(WASI)

import AFPProtocol
import AFPServer
import AfterTalkClient
import Foundation
import Testing
import TestSupport
@testable import AfterTalkDaemon

@Suite("Daemon service configuration checks")
struct DaemonServiceConfigTests {

    private func afpConfig(_ extra: [String: DaemonValue], volume: [String: DaemonValue] = [:]) -> [String: DaemonValue] {
        let base: [String: DaemonValue] = [
            "server_name": .string("Test"),
            "enable_tcp": .bool(true),
            "enable_appletalk": .bool(false),
            "tcp_host": .string("127.0.0.1"),
            "tcp_port": .int(0),
            "allow_guest": .bool(true),
            "volumes": .array([.object(
                ["local_path": .string(NSTemporaryDirectory()), "name": .string("Share")].merging(volume) { $1 }
            )]),
        ]
        return base.merging(extra) { $1 }
    }

    private func parse(_ extra: [String: DaemonValue], volume: [String: DaemonValue] = [:]) throws -> DaemonServiceConfigParser.ParsedAFPServerConfig {
        try DaemonServiceConfigParser.parseAFPServer(afpConfig(extra, volume: volume), secrets: .owner(credentialStore: nil))
    }

    @Test("Numbers outside their range are errors")
    func numbers() throws {
        #expect(DaemonValue.double(9_223_372_036_854_775_808).intValue == nil)
        #expect(DaemonValue.double(.nan).intValue == nil)
        for port in [DaemonValue.int(70_000), .int(-1), .double(1e30)] {
            #expect(throws: DaemonError.self, "\(port)") { _ = try parse(["tcp_port": port]) }
        }
        #expect(throws: DaemonError.self) { _ = try parse([:], volume: ["quota_mb": .int(.max)]) }
        #expect(throws: DaemonError.self) {
            _ = try DaemonServiceConfigParser.parseRetroProxy(["http_port": .int(100_000)])
        }
    }

    @Test("A TCP address in \"transport\" is where the file server listens, and \"tcp_host\" and \"tcp_port\" win over it")
    func transportAddress() throws {
        func address(_ settings: [String: DaemonValue]) throws -> String {
            let parsed = try DaemonServiceConfigParser.parseAFPServer(
                settings, requireVolumes: false, secrets: .owner(credentialStore: nil))
            return "\(parsed.config.tcpHost):\(parsed.config.tcpPort) \(parsed.config.enableAppleTalk)"
        }
        #expect(try address(["transport": ["type": "tcp", "host": "127.0.0.1", "port": 5480]]) == "127.0.0.1:5480 false")
        #expect(try address(["transport": ["host": "127.0.0.1", "port": 5480]]) == "127.0.0.1:5480 false")
        #expect(try address([
            "transport": ["type": "tcp", "host": "127.0.0.1", "port": 5480], "tcp_host": "127.0.0.2", "tcp_port": 5481,
        ]) == "127.0.0.2:5481 false")
    }

    @Test("A service in daemon.json needs only its ID and kind, and an error names what is missing")
    func shortServiceEntry() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("short-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("daemon.json")
        func load(_ service: String) throws -> DaemonConfig {
            _ = try DaemonConfigStore.initializeDefault(at: url, hostName: "x", defaultInterface: nil, force: true)
            var root = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
            root["services"] = [try JSONSerialization.jsonObject(with: Data(service.utf8))]
            try JSONSerialization.data(withJSONObject: root).write(to: url)
            return try DaemonConfigStore.load(from: url)
        }
        let service = try #require(try load(#"{"id": "chat", "kind": "chat"}"#).services.first)
        #expect(service == DaemonServiceConfig(id: "chat", kind: .chat))
        #expect(service.enabled && service.autoRestart)
        let error = #expect(throws: DaemonError.self) { _ = try load(#"{"id": "chat"}"#) }
        #expect(error?.localizedDescription.contains(#"services[0]: missing "kind""#) == true)
    }

    @Test("An unknown protocol in a packet filter is refused")
    func packetFilter() async throws {
        let supervisor = DaemonSupervisor(config: DaemonConfig())
        let error = await #expect(throws: DaemonError.self) {
            _ = try await supervisor.startService(kind: "packet_monitor", config: ["protocols": ["nbp", "nope"]])
        }
        #expect(error?.localizedDescription.contains("nope") == true)
        #expect(await supervisor.listServiceSummaries().isEmpty)
    }

    @Test("A user without a password is an error, not an account with an empty password")
    func emptyPasswords() {
        let cases: [[String: DaemonValue]] = [
            ["auth_user": .string("admin")],
            ["auth_user": .string("admin"), "auth_pass": .string("")],
            ["auth_user": .string("admin"), "auth_pass_env": .string("AFTERTALK_TEST_UNSET_\(UUID().uuidString.prefix(8))")],
            ["users": .array([.object(["username": .string("admin"), "password": .string("")])])],
        ]
        for config in cases {
            #expect(throws: DaemonError.self, "\(config)") { _ = try parse(config) }
        }
    }

    @Test("Guests may write only with guest_write, and never to a read-only volume")
    func guestWrite() throws {
        func guestReadOnly(_ server: [String: DaemonValue], _ volume: [String: DaemonValue]) throws -> Bool {
            try #require(try parse(server, volume: volume).volumes.first).access(allowGuest: true).guestReadOnly
        }
        #expect(try guestReadOnly([:], [:]))
        #expect(try !guestReadOnly(["guest_write": .bool(true)], [:]))
        #expect(try !guestReadOnly([:], ["guest_write": .bool(true)]))
        #expect(try guestReadOnly(["guest_write": .bool(true)], ["guest_write": .bool(false)]))
        #expect(try guestReadOnly(["guest_write": .bool(true)], ["read_only": .bool(true)]))
    }

    @Test("A proxy volume takes guest_write and allow_cleartext_password")
    func proxyVolumeOptions() throws {
        let url = DaemonValue.object([
            "url": .string("afp://user@10.0.0.2/Share"),
            "password": .string("secret"),
            "allow_cleartext_password": .bool(true),
            "guest_write": .bool(true),
        ])
        let fields = DaemonValue.object(["host": .string("10.0.0.2"), "volume": .string("Share")])
        let parsedURL = try DaemonServiceConfigParser.parseProxyVolumeValue(url, secrets: .owner(credentialStore: nil))
        #expect(parsedURL.remoteAFPConfig?.allowCleartextPassword == true)
        #expect(!parsedURL.guestReadOnly)
        let parsedFields = try DaemonServiceConfigParser.parseProxyVolumeValue(fields, secrets: .owner(credentialStore: nil))
        #expect(parsedFields.remoteAFPConfig?.allowCleartextPassword != true)
        #expect(parsedFields.guestReadOnly)
    }

    @Test("The caller decides which environment variables a configuration may name")
    func secretSource() throws {
        // PATH is set in every test environment.
        let config: [String: DaemonValue] = ["pw_env": .string("PATH")]
        #expect(try ServiceSecretSource.owner(credentialStore: nil).value(of: "pw", in: config)?.isEmpty == false)
        let limited = ServiceSecretSource(credentialStore: nil) { name, field in
            #expect(field == "pw_env")
            guard name.hasPrefix("AFTERTALK_") else { throw DaemonError.unauthorized(name) }
            return nil
        }
        #expect(throws: DaemonError.unauthorized("PATH")) { try limited.value(of: "pw", in: config) }
        #expect(try limited.value(of: "pw", in: ["pw": .string("given"), "pw_env": .string("PATH")]) == "given")
        #expect(try limited.value(of: "pw", in: [:]) == nil)
        // Naming a password that cannot be found is an error, never "no password".
        for missing: [String: DaemonValue] in [["pw_env": .string("AFTERTALK_UNSET")], ["pw_secret": .string("key")]] {
            #expect(throws: DaemonError.self) { try limited.value(of: "pw", in: missing) }
        }
    }

    @Test("A volume's own settings win over the server's")
    func volumeDefaults() throws {
        let server: [String: DaemonValue] = ["quota_mb": .int(100), "read_only": .bool(true), "legacy_volume_cap": .string("2gb")]
        let inherited = try #require(try parse(server).volumes.first)
        #expect(inherited.quotaMegabytes == 100 && inherited.isReadOnly && inherited.legacyVolumeSizeCap == .cap2GB)
        let own = try #require(try parse(server, volume: [
            "quota_mb": .int(0), "read_only": .bool(false), "legacy_volume_cap": .string("none"),
        ]).volumes.first)
        #expect(own.quotaMegabytes == nil && !own.isReadOnly && own.legacyVolumeSizeCap == AFPLegacyVolumeSizeCap.none)
    }

    @Test("A disk image never uses a quota, so a wrong one does not stop it from being shared")
    func diskImageQuota() throws {
        let image = try DaemonServiceConfigParser.parseVolume(
            ["image_path": .string("/tmp/A.dsk"), "quota_mb": .string("big")],
            secrets: .owner(credentialStore: nil)
        )
        #expect(image.isDiskImage && image.quotaMegabytes == nil)
        #expect(throws: DaemonError.self) {
            try DaemonServiceConfigParser.parseVolume(
                ["local_path": .string("/tmp"), "quota_mb": .string("big")], secrets: .owner(credentialStore: nil)
            )
        }
    }

    @Test("When a setting has two names, null under the first leaves the second in use")
    func nullLeavesOtherNameInUse() throws {
        let job = try DaemonServiceConfigParser.parseBackupJob([
            "host": .string("127.0.0.1"), "username": .string("u"), "volume": .string("V"), "destination": .string("/tmp/b"),
            "port": .null, "transport": .object(["type": .string("tcp"), "host": .string("127.0.0.1"), "port": .int(5480)]),
        ], secrets: .owner(credentialStore: nil))
        #expect(job.job.transport.port == 5480)
        #expect(throws: DaemonError.self) {
            try DaemonServiceConfigParser.parseRetroProxy(["http_port": .string("x"), "port": .int(8080)])
        }
        let proxy = try DaemonServiceConfigParser.parseRetroProxy(["http_port": .null, "port": .int(8080)])
        #expect("\(proxy)".contains("8080"))
    }

    @Test("A mistake in one backup job leaves the saved jobs alone")
    func refusedBackupStartSavesNothing() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("backups.json")
        func job(_ extra: [String: DaemonValue]) -> DaemonValue {
            .object([
                "host": .string("127.0.0.1"), "username": .string("u"), "volume": .string("V"),
                "destination": .string(dir.appendingPathComponent("b").path),
            ].merging(extra) { $1 })
        }
        func start(_ jobs: [DaemonValue]) async throws {
            let supervisor = DaemonSupervisor(config: DaemonConfig(hostName: "Pi"))
            _ = try await supervisor.startService(
                kind: "backup",
                config: ["config_path": .string(file.path), "start_scheduler": .bool(false), "jobs": .array(jobs)],
                serviceID: "backup"
            )
            _ = try await supervisor.stopService(serviceID: "backup")
        }
        await #expect(throws: DaemonError.self) { try await start([job([:]), job(["port": .int(70_000)])]) }
        #expect(!FileManager.default.fileExists(atPath: file.path))
        try await start([job([:])])
        #expect(FileManager.default.fileExists(atPath: file.path))
    }

    @Test("A proxy volume given as a URL can have a volume password")
    func proxyURLVolumePassword() throws {
        let value = DaemonValue.object(["url": .string("afp://10.0.0.2/Share"), "volume_password": .string("sesame")])
        let parsed = try DaemonServiceConfigParser.parseProxyVolumeValue(value, secrets: .owner(credentialStore: nil))
        #expect(parsed.remoteAFPConfig?.volumePassword == "sesame")
    }

    @Test("A running server applies guest_write at start and in update_volume")
    func guestWriteLive() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let supervisor = DaemonSupervisor(config: DaemonConfig(hostName: "Pi"))
        let status = try await supervisor.startService(
            kind: "afp_server",
            config: afpConfig([:], volume: ["local_path": .string(dir.path)]),
            serviceID: "afp"
        )
        let port = UInt16(status["config"]?["tcp_port"]?.intValue ?? 0)

        func guestCreates(_ name: String, on share: String = "Share") async throws -> Bool {
            let client = AFPClient(transport: DSITransport(host: "127.0.0.1", port: port))
            try await client.connect()
            try await client.loginGuest()
            let volume = try await client.openVolume(name: share)
            var created = true
            do {
                try await client.createFile(volumeID: volume, directoryID: 2, name: name)
            } catch is AFPError {
                created = false
            }
            await client.disconnect()
            return created
        }

        #expect(try await !guestCreates("one"))
        _ = try await supervisor.serviceAction(
            serviceID: "afp", action: "update_volume", params: ["volume_id": .int(1), "guest_write": .bool(true)]
        )
        #expect(try await guestCreates("two"))
        _ = try await supervisor.serviceAction(
            serviceID: "afp", action: "update_volume", params: ["volume_id": .int(1), "read_only": .bool(true)]
        )
        #expect(try await !guestCreates("three"))

        // Shares added while the server runs, without and with `guest_write`.
        for (name, options) in [("Plain", [:]), ("Open", ["guest_write": DaemonValue.bool(true)])] {
            let folder = dir.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            _ = try await supervisor.serviceAction(
                serviceID: "afp", action: "add_volume",
                params: ["local_path": .string(folder.path), "name": .string(name)].merging(options) { $1 }
            )
        }
        _ = try await supervisor.serviceAction(
            serviceID: "afp", action: "add_volume",
            params: ["url": .string("afp://;AUTH=No%20User%20Authent@127.0.0.1:9/Share"), "name": .string("Proxy")]
        )
        #expect(try await !guestCreates("four", on: "Plain"))
        #expect(try await guestCreates("five", on: "Open"))
        let listed = try await supervisor.serviceAction(serviceID: "afp", action: "list_volumes", params: [:])
        let guestWrite = Dictionary(uniqueKeysWithValues: (listed["volumes"]?.arrayValue ?? []).map {
            ($0["name"]?.stringValue ?? "", $0["guest_write"]?.boolValue)
        })
        #expect(guestWrite == ["Share": false, "Plain": false, "Open": true, "Proxy": false])
        await supervisor.shutdown()
    }

    @Test("A second service with the same ID is refused and the first one keeps running")
    func duplicateServiceID() async throws {
        let supervisor = DaemonSupervisor(config: DaemonConfig(hostName: "Pi"))
        let config: [String: DaemonValue] = [
            "enable_timelord": .bool(false), "enable_sntp": .bool(true),
            "sntp_host": .string("127.0.0.1"), "sntp_port": .int(0),
        ]
        async let first = try? supervisor.startService(kind: "time_server", config: config, serviceID: "t")
        async let second = try? supervisor.startService(kind: "time_server", config: config, serviceID: "t")
        let started = await [first, second].compactMap { $0 }
        #expect(started.count == 1)
        #expect(await supervisor.listServiceSummaries().count == 1)
        await supervisor.shutdown()
    }

    @Test("Dial-in admits guests only without accounts or on request, and listens on this computer only")
    func dialInDefaults() throws {
        let account: [String: DaemonValue] = ["auth_user": .string("alice"), "auth_pass": .string("secret")]
        // Mirror, because this target does not depend on ARAPServer.
        func value<T>(_ type: T.Type, _ path: String..., in extra: [String: DaemonValue]) throws -> T {
            let parsed = try DaemonServiceConfigParser.parseARAP(["enable_tcp": .bool(true)].merging(extra) { $1 }, secrets: .owner(credentialStore: nil))
            var current: Any = parsed.config
            for name in path {
                current = try #require(Mirror(reflecting: current).children.first { $0.label == name }).value
            }
            return try #require(current as? T)
        }
        func allowsGuest(_ extra: [String: DaemonValue]) throws -> Bool {
            try value(Bool.self, "authPolicy", "allowGuest", in: extra)
        }
        #expect(try allowsGuest([:]))
        #expect(try !allowsGuest(account))
        #expect(try allowsGuest(account.merging(["allow_guest": .bool(true)]) { $1 }))
        #expect(try value(String.self, "tcpBindHost", in: [:]) == "127.0.0.1")
        #expect(try value(String.self, "tcpBindHost", in: ["tcp_bind_host": .string("0.0.0.0")]) == "0.0.0.0")
    }

    /// Ports on this computer that Macs behind the gateway can reach. Mirror, because this
    /// target does not depend on MacIPGateway.
    private func macIPHostPorts(_ cfg: [String: DaemonValue], services: [UInt16] = [], over kind: String = "tcpPorts") throws -> Set<UInt16> {
        var current: Any = try DaemonServiceConfigParser.parseMacIP(cfg, serviceHostPorts: services).config
        for name in ["hostServices", kind] {
            current = try #require(Mirror(reflecting: current).children.first { $0.label == name }).value
        }
        return try #require(current as? Set<UInt16>)
    }

    @Test("The MacIP gateway reaches only standard, listed and own service ports")
    func macIPPorts() throws {
        let standard = try macIPHostPorts([:])
        #expect(standard.contains(548))
        #expect(!standard.contains(8080))
        let extra = try macIPHostPorts(["additional_host_ports": .array([.int(8080)])], services: [5480])
        #expect(extra == standard.union([8080, 5480]))
        // AfterTalk's own services use TCP only, so UDP on the same port may be another program's.
        let udp = try macIPHostPorts(["additional_host_ports": .array([.int(8080)])], services: [5480], over: "udpPorts")
        #expect(udp == [123, 427, 8080])
        for bad in [DaemonValue.array([.int(0)]), .array([.int(65_536)]), .array([.string("http")]), .array([.null]), .int(8080)] {
            #expect(throws: DaemonError.self, "\(bad)") { _ = try macIPHostPorts(["additional_host_ports": bad]) }
        }
    }

    @Test("MacIP connects directly to the network when its mode says so")
    func macIPMode() throws {
        func direct(_ cfg: [String: DaemonValue]) throws -> String {
            let config = try DaemonServiceConfigParser.parseMacIP(cfg, serviceHostPorts: []).config
            return String(describing: try #require(Mirror(reflecting: config).children.first { $0.label == "direct" }).value)
        }
        #expect(try direct([:]) == "nil")
        #expect(try direct(["mode": .string("shared")]) == "nil")
        #expect(try direct(["mode": .string("direct")]).contains("range: nil"))
        let all = try direct([
            "mode": .string("direct"), "pool_start": .string("10.0.0.5"), "pool_end": .string("10.0.0.9"),
            "lan_interface": .string("eth7"),
        ])
        #expect(all.contains("eth7"))
        #expect(all.contains("10.0.0.5"))
        #expect(all.contains("10.0.0.9"))
        for bad: [String: DaemonValue] in [
            ["mode": .string("bridge")], ["mode": .string("direct"), "pool_start": .string("10.0.0.5")],
            ["mode": .string("direct"), "pool_start": .string("10.0.0.9"), "pool_end": .string("10.0.0.5")],
        ] {
            #expect(throws: (any Error).self, "\(bad)") { _ = try direct(bad) }
        }
    }

    @Test("PPP dial-in adds the listed ports and those of the daemon's own services")
    func dialInPorts() throws {
        func ports(_ cfg: [String: DaemonValue], services: [UInt16] = [], in name: String = "pppAdditionalHostPorts") throws -> [UInt16] {
            let config = try DaemonServiceConfigParser.parseARAP(
                cfg, secrets: .owner(credentialStore: nil), serviceHostPorts: services
            ).config
            let value = try #require(Mirror(reflecting: config).children.first { $0.label == name }).value
            return try #require(value as? [UInt16])
        }
        #expect(try ports([:]).isEmpty)
        #expect(try ports(["additional_host_ports": .array([.int(8080)])], services: [5480]) == [8080])
        #expect(try ports([:], services: [5480], in: "pppServiceTCPPorts") == [5480])
        #expect(throws: DaemonError.self) { _ = try ports(["additional_host_ports": .array([.int(0)])]) }
    }

    @Test("The supervisor knows the ports of its own services, running or declared")
    func ownServicePorts() async throws {
        var config = DaemonConfig(hostName: "Ports")
        config.services = [
            DaemonServiceConfig(id: "afp", kind: .afpServer, config: ["tcp_port": .int(5480)]),
            DaemonServiceConfig(id: "off", kind: .afpServer, enabled: false, config: ["tcp_port": .int(5481)]),
            DaemonServiceConfig(id: "lpr", kind: .printServer, config: ["enable_lpr": .bool(true), "lpr_port": .int(5150)]),
            DaemonServiceConfig(id: "web", kind: .retroProxy, config: ["http_port": .int(8081)]),
            DaemonServiceConfig(id: "time", kind: .timeServer, config: ["sntp_port": .int(1230)]),
        ]
        let supervisor = DaemonSupervisor(config: config)
        #expect(await supervisor.macServicePorts() == [5150, 5480, 8081])

        let status = try await supervisor.startService(kind: "afp_server", config: afpConfig([:]), serviceID: "live")
        let port = UInt16(try #require(status["config"]?["tcp_port"]?.intValue))
        #expect(await supervisor.macServicePorts().contains(port))
        _ = try await supervisor.stopService(serviceID: "live", graceSeconds: nil, message: nil)
    }

    @Test("A backup job without an ID gets the same one each time")
    func backupJobID() throws {
        let config: [String: DaemonValue] = [
            "host": .string("10.0.0.7"), "volume": .string("Macintosh HD"), "destination": .string("/tmp/b"),
        ]
        let first = try DaemonServiceConfigParser.parseBackupJob(config, secrets: .owner(credentialStore: nil)).0
        let second = try DaemonServiceConfigParser.parseBackupJob(config, secrets: .owner(credentialStore: nil)).0
        #expect(first.id == second.id)
        let other = try DaemonServiceConfigParser.parseBackupJob(
            config.merging(["volume": .string("Data")]) { $1 }, secrets: .owner(credentialStore: nil)
        ).0
        #expect(first.id != other.id)
    }
}

#endif
