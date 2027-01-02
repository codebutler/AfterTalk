// ServiceReloadTests.swift
// AfterTalkDaemonTests
//
// What a reload of `daemon.json` does to services, and which settings a client on another computer may send.

#if !os(WASI)

import AFPServer
import Foundation
import TestSupport
import Testing
import Utilities
@testable import AfterTalkDaemon

@Suite("Daemon reload and remote settings", .timeLimit(.minutes(2)))
struct ServiceReloadTests {
    private static func share(_ folder: URL, name: String, id: String = "files") -> DaemonServiceConfig {
        DaemonServiceConfig(id: id, kind: .afpServer, config: [
            "volumes": .array([.object(["local_path": .string(folder.path), "name": .string(name)])]),
            "enable_appletalk": .bool(false), "tcp_host": .string("127.0.0.1"), "tcp_port": .int(0),
            "enable_bonjour": .bool(false), "enable_slp": .bool(false),
        ])
    }

    @Test("Reloads that come at once leave the services as the last one says")
    func reloadsAtOnce() async throws {
        let folder = try makeTempDir("reload")
        defer { try? FileManager.default.removeItem(at: folder) }
        let supervisor = DaemonSupervisor(config: DaemonConfig(hostName: "Test"))
        let configs = (0..<6).map { index in
            var config = DaemonConfig(hostName: "Test")
            config.services = [Self.share(folder, name: "Volume \(index)")]
            return config
        }
        // In this order: the actor takes them one by one.
        var reloads: [Task<DaemonReloadResult, Never>] = []
        for config in configs {
            reloads.append(Task { await supervisor.reloadConfig(config) })
            try await Task.sleep(for: .milliseconds(5))
        }
        for reload in reloads { #expect(await reload.value.failed == [:]) }
        let status = try await supervisor.serviceStatus(serviceID: "files")
        #expect("\(status)".contains("Volume 5"))
        #expect(!"\(status)".contains("Volume 4"))
        await supervisor.shutdown()
    }

    @Test("A service without a network of its own follows a changed default, others keep running")
    func changedDefaultNetwork() async throws {
        var config = DaemonConfig(hostName: "Test")
        let folder = try makeTempDir("default-network")
        defer { try? FileManager.default.removeItem(at: folder) }
        config.services = [
            DaemonServiceConfig(id: "router", kind: .router, config: [
                "ports": .array([.string("ltoudp@239.192.77.32:1954:232:Lab")]),
            ]),
            Self.share(folder, name: "Disk"),
            DaemonServiceConfig(id: "clock", kind: .timeServer, config: ["enable_timelord": .bool(true), "enable_sntp": .bool(false)]),
        ]
        let supervisor = DaemonSupervisor(config: DaemonConfig(hostName: "Test"))
        #expect(await supervisor.reloadConfig(config).failed == [:])
        config.defaultTransport = "ltoudp"
        let reload = await supervisor.reloadConfig(config)
        #expect(await supervisor.networkDefaults.transportType == "ltoudp")
        #expect(reload.failed == [:])
        #expect(reload.startedIDs == ["clock"])
        await supervisor.shutdown()
    }

    @Test("A service that moves to another default network keeps the settings that it runs with")
    func movedServiceKeepsSettings() async throws {
        var config = DaemonConfig(hostName: "Test")
        config.services = [DaemonServiceConfig(id: "clock", kind: .timeServer, config: [
            "enable_timelord": .bool(true), "enable_sntp": .bool(false),
        ])]
        let supervisor = DaemonSupervisor(config: DaemonConfig(hostName: "Test"))
        #expect(await supervisor.reloadConfig(config).failed == [:])
        _ = try await supervisor.stopService(serviceID: "clock")
        _ = try await supervisor.startService(kind: "time_server", config: [
            "enable_timelord": .bool(true), "enable_sntp": .bool(true), "sntp_host": .string("127.0.0.1"), "sntp_port": .int(0),
        ], serviceID: "clock")
        config.defaultTransport = "ltoudp"
        // The reload comes while the service is starting, or after.
        let reload = await supervisor.reloadConfig(config)
        #expect(reload.startedIDs == ["clock"] && reload.failed == [:])
        let status = try await supervisor.serviceStatus(serviceID: "clock").objectValue
        #expect(status?["sntp"] != nil && status?["sntp"] != .null, "\(String(describing: status))")
        #expect(await supervisor.reloadConfig(config).startedIDs.isEmpty)
        await supervisor.shutdown()
    }

    @Test("Peers keep their file server when another one restarts")
    func peersKeepServer() async throws {
        let folder = try makeTempDir("peer-servers")
        defer { try? FileManager.default.removeItem(at: folder) }
        func server() async throws -> AFPServerCore {
            try await AFPServerCore(
                config: AFPServerConfig.build(
                    serverName: "S", enableAppleTalk: false, enableTCP: true, tcpHost: "127.0.0.1", tcpPort: 0,
                    enableBonjour: false, enableSLP: false
                ),
                volumes: [LocalFilesystemVolume(name: "Disk", volumeID: 1, rootPath: folder)]
            )
        }
        let peers = DaemonPeers(manager: nil)
        let (first, last, restarted) = (try await server(), try await server(), try await server())
        await peers.offer(first, of: "first", volumes: [])
        await peers.offer(last, of: "last", volumes: [])
        await peers.withdraw(first, of: "first")
        await peers.offer(restarted, of: "first", volumes: [])
        #expect(await peers.offered === last)
        // Stopped and started again, it is the last one.
        await peers.withdraw(restarted, of: "first")
        await peers.forget("first", keeping: nil)
        await peers.offer(first, of: "first", volumes: [])
        #expect(await peers.offered === first)
        await peers.withdraw(first, of: "first")
        #expect(await peers.offered === last)
    }

    @Test("New settings and restarts leave peers their file server, a new start gives them another")
    func reloadedFileServers() async throws {
        let folder = try makeTempDir("peer-reload")
        defer { try? FileManager.default.removeItem(at: folder) }
        let supervisor = DaemonSupervisor(config: DaemonConfig(hostName: "Test"))
        func offered() async -> String {
            guard let server = await supervisor.peers.offered else { return "none" }
            for id in ["first", "last"] {
                if let service = await supervisor.runningService(id) as? AFPServerService, service.server === server { return id }
            }
            return "unknown"
        }
        var config = DaemonConfig(hostName: "Test")
        config.services = [Self.share(folder, name: "A", id: "first"), Self.share(folder, name: "B", id: "last")]
        #expect(await supervisor.reloadConfig(config).failed == [:])
        #expect(await offered() == "last")

        config.services[0] = Self.share(folder, name: "C", id: "first")
        #expect(await supervisor.reloadConfig(config).startedIDs == ["first"])
        #expect(await offered() == "last")

        // Some of these are refused, because another restart has already taken the service.
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<4 { group.addTask { _ = try? await supervisor.restartService(serviceID: "first") } }
        }
        #expect(await offered() == "last")

        let taker = AFPSharedVolumeConfig(name: "C", path: "/other")
        config.services[0].enabled = false
        _ = await supervisor.reloadConfig(config)
        #expect(await supervisor.peers.takesName(taker), "a disabled service can come back with its volumes")
        // A folder that is taken out of the settings does not come back.
        let settings = config.services[0].config
        config.services[0].config = Self.share(folder, name: "D").config
        _ = await supervisor.reloadConfig(config)
        #expect(await !supervisor.peers.takesName(taker))
        #expect(await supervisor.peers.takesName(AFPSharedVolumeConfig(name: "d", path: "/other")), "its new name is taken")
        config.services[0].config["volumes"] = .array([])
        _ = await supervisor.reloadConfig(config)
        config.services[0].config = settings
        _ = await supervisor.reloadConfig(config)
        #expect(await supervisor.peers.takesName(taker), "also a folder that is new in a disabled service")
        config.services[0].enabled = true
        #expect(await supervisor.reloadConfig(config).startedIDs == ["first"])
        #expect(await offered() == "first")
        #expect(await supervisor.peers.takesName(taker))
        config.services.removeFirst()
        _ = await supervisor.reloadConfig(config)
        #expect(await !supervisor.peers.takesName(taker))
        await supervisor.shutdown()
    }

    // MARK: - Settings from another computer

    private func home() throws -> (folder: URL, options: DaemonSupervisorOptions) {
        let folder = try makeTempDir("daemon-files")
        let config = folder.appendingPathComponent("config", isDirectory: true)
        try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: config.appendingPathComponent("daemon.json"))
        try Data("key".utf8).write(to: config.appendingPathComponent("identity.json"))
        return (folder, DaemonSupervisorOptions(configURL: config.appendingPathComponent("daemon.json")))
    }

    @Test("A remote client's services keep away from the daemon's own files", arguments: [
        ("backup", ["config_path": "config/daemon.json"]),
        ("backup", ["destination": "config"]),
        ("backup", ["destination": "."]),
        ("netboot", ["hfs_image": "config/daemon.json"]),
        ("afp_server", ["local_path": "config/daemon.json", "name": "Disk"]),
    ])
    func remotePaths(kind: String, paths: [String: String]) async throws {
        let (folder, options) = try home()
        defer { try? FileManager.default.removeItem(at: folder) }
        let supervisor = DaemonSupervisor(config: DaemonConfig(hostName: "Test"), options: options)
        let settings = Dictionary(uniqueKeysWithValues: paths.map { key, value in
            (key, DaemonValue.string(key == "name" ? value : folder.appendingPathComponent(value).standardizedFileURL.path))
        })
        let config = kind == "afp_server" ? ["volumes": .array([.object(settings)])] : settings
        let error = await #expect(throws: DaemonError.self) {
            _ = try await supervisor.startService(kind: kind, config: config, serviceID: "x", secrets: .remoteClient)
        }
        #expect(error?.localizedDescription.contains("own configuration and keys") == true, "\(String(describing: error))")
        await supervisor.shutdown()
    }

    @Test func aRemoteClientSendsOnlyPicturesFromItsFolders() async throws {
        let (folder, options) = try home()
        defer { try? FileManager.default.removeItem(at: folder) }
        let shared = folder.appendingPathComponent("shared"), secret = folder.appendingPathComponent("secret.png")
        try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
        try Data().write(to: secret)
        try FileManager.default.createSymbolicLink(at: shared.appendingPathComponent("link.png"), withDestinationURL: secret)
        var config = DaemonConfig(hostName: "Test")
        config.remoteManagement.allowedBrowseRoots = [shared.path]
        let supervisor = DaemonSupervisor(config: config, options: options)
        for path in [secret.path, shared.appendingPathComponent("link.png").path, shared.path + "/../secret.png"] {
            let error = await #expect(throws: DaemonError.self) {
                _ = try await supervisor.serviceAction(
                    serviceID: "chat", action: "send_message", params: ["picture": .string(path)], secrets: .remoteClient
                )
            }
            #expect(error?.localizedDescription.contains("outside") == true, "\(path): \(String(describing: error))")
        }
        // Downloads, where files go without a folder, is not in the list.
        for params in [[:], ["folder": .int(1)]] as [[String: DaemonValue]] {
            let error = await #expect(throws: DaemonError.self) {
                _ = try await supervisor.serviceAction(
                    serviceID: "p2p", action: "save_file", params: params.merging(["computer": "Anna"]) { $1 }, secrets: .remoteClient
                )
            }
            #expect(error?.localizedDescription.contains("outside") == true, "\(String(describing: error))")
        }
        await supervisor.shutdown()
    }

    @Test("A folder around the daemon's own files is shared without them")
    func sharedParent() async throws {
        let (folder, options) = try home()
        defer { try? FileManager.default.removeItem(at: folder) }
        let volume = LocalFilesystemVolume(
            name: "Disk", volumeID: 1, rootPath: folder, readOnly: false,
            privatePaths: DaemonPrivateFiles.paths(config: DaemonConfig(hostName: "Test"), configURL: options.configURL)
        )
        let names = try await volume.enumerate(directoryID: 2, path: "config").map(\.name)
        #expect(names.contains("identity.json") && !names.contains("daemon.json"))
        await #expect(throws: (any Error).self) {
            _ = try await volume.openFork(directoryID: 2, path: "config/daemon.json", resourceFork: false, accessMode: 1)
        }
        await #expect(throws: (any Error).self) { try await volume.rename(directoryID: 2, oldPath: "config", newName: "old") }
        await #expect(throws: (any Error).self) { try await volume.delete(directoryID: 2, path: "config") }
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("config/daemon.json").path))
    }

    @Test("A remote client sends passwords, not names of variables or vault keys", arguments: ["password_env", "password_secret"])
    func remotePasswords(field: String) throws {
        let config: [String: DaemonValue] = [field: .string("PATH")]
        #expect(throws: DaemonError.self) {
            _ = try ServiceSecretSource.remoteClient.value(of: "password", in: config)
        }
        #expect(try ServiceSecretSource.remoteClient.value(of: "password", in: ["password": .string("given")]) == "given")
    }
}

#endif
