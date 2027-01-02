// DaemonCoreTests.swift
// AfterTalkDaemonTests
//
// Tests for `DaemonConfig`, `DaemonConfigStore`, `DaemonServiceConfigParser`
// secret resolution, and `DaemonSupervisor` multi-service supervision + reload.

#if !os(WASI)

import Foundation
import Testing
import TestSupport
import AfterTalkChat
import AfterTalkClient
@testable import AfterTalkDaemon

@Suite("AfterTalkDaemon Core Tests")
struct DaemonCoreTests {

    @Test("Initializes, saves, loads, and validates versioned daemon.json")
    func configLifecycleAndValidation() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let configURL = dir.appendingPathComponent("daemon.json")
        let (cfg, store) = try DaemonConfigStore.initializeDefault(
            at: configURL,
            hostName: "Studio Pi",
            defaultInterface: "eth0"
        )
        #expect(cfg.schemaVersion == DaemonConfig.currentSchemaVersion)
        #expect(cfg.hostName == "Studio Pi")
        #expect(cfg.defaultInterface == "eth0")
        #expect(FileManager.default.fileExists(atPath: store.vaultURL.path))
        // A new daemon has a chat room, and nothing that connects to the internet.
        #expect(cfg.services.map(\.kind) == [.chat] && cfg.services.allSatisfy(\.enabled))

        // Re-initializing without --force must fail.
        #expect(throws: DaemonError.self) {
            _ = try DaemonConfigStore.initializeDefault(at: configURL, force: false)
        }

        // Unsupported future schema version must fail validation.
        var future = cfg
        future.schemaVersion = DaemonConfig.currentSchemaVersion + 1
        #expect(throws: DaemonError.self) {
            try future.validate()
        }

        // Duplicate service IDs must fail validation.
        var dup = cfg
        dup.services = [
            DaemonServiceConfig(id: "proxy1", kind: .retroProxy),
            DaemonServiceConfig(id: "proxy1", kind: .timeServer),
        ]
        #expect(throws: DaemonError.self) {
            try dup.validate()
        }
    }

    @Test("The chat room has the name of the host, unless it gets its own")
    func chatRoomName() throws {
        #expect(try DaemonServiceConfigParser.parseChat([:], computerName: "Studio Pi").config.roomName == "Studio Pi")
        let named = try DaemonServiceConfigParser.parseChat(["room": .string("Lounge")], computerName: "Studio Pi").config
        #expect(named.roomName == "Lounge" && named.computerName == "Studio Pi")
    }

    @Test("aft daemon uses the installed daemon's settings when the user has none")
    func settingsOfTheInstalledDaemon() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let own = dir.appendingPathComponent("own/daemon.json")
        let installed = dir.appendingPathComponent("etc/daemon.json")
        #expect(DaemonConfigStore.defaultConfigURL(own: own, installed: installed) == own)

        // Its folder is enough: other users can't look inside.
        try FileManager.default.createDirectory(
            at: installed.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        #expect(DaemonConfigStore.defaultConfigURL(own: own, installed: installed) == installed)

        _ = try DaemonConfigStore.initializeDefault(at: own, hostName: "Mine")
        #expect(DaemonConfigStore.defaultConfigURL(own: own, installed: installed) == own)
    }

    @Test("Supervises services, resolves vault secrets, and hot-reloads config")
    func supervisorLifecycleAndReload() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let shareDir = dir.appendingPathComponent("Share", isDirectory: true)
        try FileManager.default.createDirectory(at: shareDir, withIntermediateDirectories: true)

        let configURL = dir.appendingPathComponent("daemon.json")
        var (cfg, credStore) = try DaemonConfigStore.initializeDefault(at: configURL, hostName: "Lab Host")
        try credStore.setSecret("vault-afp-pass", forKey: "afp.admin")

        cfg.services = [
            DaemonServiceConfig(
                id: "proxy",
                kind: .retroProxy,
                enabled: true,
                config: [
                    "bind_host": .string("127.0.0.1"),
                    "http_port": .int(0),
                    "enable_http": .bool(true),
                    "enable_tls_bridge": .bool(false),
                ]
            ),
            DaemonServiceConfig(
                id: "afp",
                kind: .afpServer,
                enabled: true,
                config: [
                    "server_name": .string("Lab AFP"),
                    "enable_tcp": .bool(true),
                    "enable_appletalk": .bool(false),
                    "tcp_host": .string("127.0.0.1"),
                    "tcp_port": .int(0),
                    "allow_guest": .bool(false),
                    "auth_user": .string("admin"),
                    "auth_pass_secret": .string("afp.admin"),
                    "volumes": .array([
                        .object([
                            "local_path": .string(shareDir.path),
                            "name": .string("Share"),
                        ])
                    ]),
                ]
            ),
        ]
        try DaemonConfigStore.save(cfg, to: configURL)

        let supervisor = DaemonSupervisor(config: cfg, credentialStore: credStore)
        let startResults = await supervisor.startConfiguredServices()
        #expect(startResults.count == 2)
        let allStarted = startResults.allSatisfy(\.started)
        #expect(allStarted)

        let afpStatus = try await supervisor.serviceStatus(serviceID: "afp")
        #expect(afpStatus["config"]?["auth_user"]?.stringValue == "admin")
        #expect((afpStatus["config"]?["tcp_port"]?.intValue ?? 0) > 0)

        let runtime = await supervisor.runtimeStatus(pid: 12345, configPath: configURL.path)
        #expect(runtime.hostName == "Lab Host")
        #expect(runtime.services.count == 2)

        // Hot-reload: disable proxy, add SNTP time server on ephemeral port.
        var updated = cfg
        updated.services[0].enabled = false
        updated.services.append(
            DaemonServiceConfig(
                id: "sntp",
                kind: .timeServer,
                enabled: true,
                config: [
                    "enable_timelord": .bool(false),
                    "enable_sntp": .bool(true),
                    "sntp_host": .string("127.0.0.1"),
                    "sntp_port": .int(0),
                ]
            )
        )
        let reloadDiff = await supervisor.reloadConfig(updated)
        #expect(reloadDiff.stoppedIDs == ["proxy"])
        #expect(reloadDiff.startedIDs == ["sntp"])
        #expect(reloadDiff.failed.isEmpty)

        await supervisor.shutdown()
        let remaining = await supervisor.listServiceSummaries()
        #expect(remaining.map(\.id) == ["afp", "proxy", "sntp"])
        #expect(remaining.allSatisfy { $0.state == .stopped })
    }
}

#endif

#if !os(WASI)
@Suite("Services set by hand", .timeLimit(.minutes(1)))
struct ServicesSetByHandTests {
    private func clock(_ id: String, enabled: Bool, zone: String = "*") -> DaemonServiceConfig {
        DaemonServiceConfig(id: id, kind: .timeServer, enabled: enabled, config: [
            "enable_timelord": .bool(false), "enable_sntp": .bool(true),
            "sntp_host": .string("127.0.0.1"), "sntp_port": .int(0), "zone": .string(zone),
        ])
    }

    @Test("A reload leaves services as someone set them, unless their entry changed")
    func reloadKeepsThem() async throws {
        var config = DaemonConfig(hostName: "By hand")
        config.services = [clock("stopped", enabled: true), clock("started", enabled: false)]
        let supervisor = DaemonSupervisor(config: config)
        _ = await supervisor.startConfiguredServices()
        _ = try await supervisor.stopService(serviceID: "stopped")
        _ = try await supervisor.startConfiguredService(serviceID: "started")
        func running() async -> [String] {
            await supervisor.listServiceSummaries().filter { $0.state == .running }.map(\.id).sorted()
        }

        config.services.append(clock("new", enabled: true))
        let first = await supervisor.reloadConfig(config)
        #expect(first.startedIDs == ["new"])
        #expect(first.stoppedIDs.isEmpty)
        #expect(await running() == ["new", "started"])

        config.services[0] = clock("stopped", enabled: true, zone: "Lab")
        config.services[1] = clock("started", enabled: false, zone: "Lab")
        _ = await supervisor.reloadConfig(config)
        #expect(await running() == ["new", "stopped"])

        // A running service starts again with its new settings.
        config.services[2] = clock("new", enabled: true, zone: "Lab")
        let last = await supervisor.reloadConfig(config)
        #expect(last.stoppedIDs == ["new"])
        #expect(last.startedIDs == ["new"])
        #expect(await running() == ["new", "stopped"])
        await supervisor.shutdown()
    }
}
#endif

@Suite("Services that start only partly", .timeLimit(.minutes(1)))
struct PartialServiceStartTests {
    /// The web proxy starts before the TLS bridge, whose port is taken here.
    @Test("What already runs is stopped when a later part fails")
    func startedPartsAreStopped() async throws {
        let supervisor = DaemonSupervisor(config: DaemonConfig(hostName: "Partial"))
        func start(tlsPort: Int, httpPort: Int) async throws {
            _ = try await supervisor.startService(kind: "retro_proxy", config: [
                "enable_http": .bool(true), "http_port": .int(httpPort), "bind_host": .string("127.0.0.1"),
                "enable_tls_bridge": .bool(true), "tls_bind_host": .string("127.0.0.1"),
                "tls_forwards": .array([.string("\(tlsPort):127.0.0.1:9")]),
            ])
        }
        // The ports are below those that systems give to outgoing connections, so no other test has them by chance.
        // The first attempt fails: both parts want the same port.
        await #expect(throws: (any Error).self) { try await start(tlsPort: 29_481, httpPort: 29_481) }
        // If the proxy of the first attempt still ran, its port would be taken.
        try await start(tlsPort: 29_482, httpPort: 29_481)
        await supervisor.shutdown()
    }
}
