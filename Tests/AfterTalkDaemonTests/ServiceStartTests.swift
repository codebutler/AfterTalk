// ServiceStartTests.swift
// AfterTalkDaemonTests
//
// Files and settings a service refuses to start with.

import AFPServer
import AfterTalkClient
import Foundation
import Shared
import Testing
@testable import AfterTalkDaemon

@Suite("Starting services")
struct ServiceStartTests {
    @Test("A TLS certificate that can't be used is reported, not replaced")
    func damagedCertificate() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("tls-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let cert = folder.appendingPathComponent("cert.pem"), key = folder.appendingPathComponent("key.pem")
        func load() throws -> String {
            try SelfSignedTLSIdentity.loadOrCreate(certPath: cert, keyPath: key, commonName: "Test").sha256Fingerprint
        }

        let fingerprint = try load()
        #expect(try load() == fingerprint)
        let mode = try FileManager.default.attributesOfItem(atPath: key.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)

        let saved = try Data(contentsOf: key)
        try FileManager.default.removeItem(at: key)
        #expect(throws: DaemonError.self) { try load() }
        try saved.write(to: key)
        try Data("damaged".utf8).write(to: cert)
        #expect(throws: DaemonError.self) { try load() }
        // A key alone is left when making the pair was interrupted.
        try FileManager.default.removeItem(at: cert)
        let renewed = try load()
        #expect(renewed != fingerprint)
    }

    @Test("Print settings that name no known output are refused", arguments: [
        ["output_mode": "pfd"], ["output_mode": "cups"], ["output_mode": "cups", "cups_printer": ""],
    ])
    func unknownPrintOutput(settings: [String: String]) {
        #expect(throws: DaemonError.self) {
            try DaemonServiceConfigParser.parsePrintServer(settings.mapValues { .string($0) }, kind: "print_server")
        }
    }

    @Test("BackupService honors daemon useXPC setting when constructing its session opener")
    func backupServiceXPCSessionOpener() throws {
        _ = try BackupService.makeSessionOpener(useXPC: false, receiveInterface: nil)
        #if os(macOS)
        _ = try BackupService.makeSessionOpener(useXPC: true, receiveInterface: "pktap")
        #else
        #expect(throws: ServiceFactoryError.self) {
            _ = try BackupService.makeSessionOpener(useXPC: true, receiveInterface: nil)
        }
        #endif
    }

    @Test("A service can be stopped while it starts", .timeLimit(.minutes(1)))
    func stopWhileStarting() async throws {
        let config = DaemonServiceConfig(id: "files", kind: .afpServer, config: [
            "enable_appletalk": false, "tcp_host": "127.0.0.1", "tcp_port": 0, "enable_bonjour": false,
            "enable_slp": false, "allow_guest": true,
            "volumes": [["local_path": .string(NSTemporaryDirectory()), "name": "Work"]],
        ])
        var stopped = 0
        for _ in 0..<20 {
            let supervisor = DaemonSupervisor(config: DaemonConfig(services: [config]))
            let start = Task { try await supervisor.startConfiguredService(serviceID: "files") }
            var state = DaemonServiceState.stopped
            while state == .stopped {
                await Task.yield()
                state = try #require(await supervisor.listServiceSummaries().first).state
            }
            _ = try await supervisor.stopService(serviceID: "files")
            if state == .starting, case .failure(let error) = await start.result {
                stopped += 1
                #expect(error.localizedDescription.contains("stopped while it was starting"))
            }
            let summary = try #require(await supervisor.listServiceSummaries().first)
            #expect(summary.state == .stopped, "it did not fail, it was stopped")
            await supervisor.shutdown()
        }
        #expect(stopped > 0)
    }

    @Test("Files that a client names for a service action are checked against the daemon's own folder")
    func actionFiles() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("own-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("daemon.json")
        let (config, _) = try DaemonConfigStore.initializeDefault(
            at: url, hostName: "x", defaultInterface: nil, force: true)
        let supervisor = DaemonSupervisor(
            config: config, options: DaemonSupervisorOptions(configURL: url, keyFiles: []))
        let path = folder.appendingPathComponent("credentials.key").path
        let wanted = #expect(throws: (any Error).self) {
            _ = try ChunkedFileTransfer.validatePath(path, config: config, configURL: url)
        }
        let error = await #expect(throws: (any Error).self) {
            _ = try await supervisor.serviceAction(
                serviceID: "p2p", action: "send_message", params: ["peer": "x", "file": .string(path)],
                secrets: .remoteClient)
        }
        #expect(error?.localizedDescription == wanted?.localizedDescription)
    }

    @Test("A file sharing password that another service uses too can't be changed from a Mac")
    func passwordOfTwoServices() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("vault-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let vault = EncryptedFileCredentialStore(vaultURL: folder.appendingPathComponent("credentials.enc"))
        for key in ["both", "own"] { try vault.setSecret("old", forKey: key) }
        let backup = DaemonServiceConfig(
            id: "backup", kind: .backup, config: ["jobs": [["host": "mac", "password_secret": "both"]]]
        )
        for (key, isChangeable) in [("both", false), ("own", true)] {
            let supervisor = DaemonSupervisor(config: DaemonConfig(services: [backup]), credentialStore: vault)
            let status = try await supervisor.startService(kind: "afp_server", config: [
                "enable_appletalk": false, "tcp_host": "127.0.0.1", "tcp_port": 0, "enable_bonjour": false,
                "enable_slp": false, "auth_user": "pat", "auth_pass_secret": .string(key),
                "volumes": [["local_path": .string(folder.path), "name": "Work"]],
            ])
            #expect(status.objectValue?["config"]?.objectValue?["allow_change_password"]?.boolValue == isChangeable)
            await supervisor.shutdown()
        }
    }

    @Test("Users can change a file sharing password only where the vault keeps it")
    func changedFileSharingPassword() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("vault-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let vault = EncryptedFileCredentialStore(vaultURL: folder.appendingPathComponent("credentials.enc"))
        for key in ["admin", "shared"] { try vault.setSecret("old", forKey: key) }
        func parse(_ settings: [String: DaemonValue]) throws -> AFPServerConfig {
            try DaemonServiceConfigParser.parseAFPServer(
                settings.merging(["auth_user": "pat"]) { first, _ in first },
                requireVolumes: false, secrets: .owner(credentialStore: vault)
            ).config
        }

        let config = try parse(["auth_pass_secret": "admin", "users": [["username": "kim", "password": "literal"]]])
        #expect(config.users.filter(\.canChangePassword).map(\.username) == ["pat"])
        // "é" in Mac Roman.
        try await config.userStore?.updatePassword(username: "pat", newPasswordBytes: [0x8E, 0x31])
        #expect(try vault.getSecret(forKey: "admin") == "\u{E9}1")
        var secrets = ServiceSecretSource.owner(credentialStore: vault)
        secrets.currentKeysOfOthers = { ["admin"] }
        await #expect(throws: DaemonError.self) { try await secrets.save("new", forKey: "admin") }

        #expect(try !parse(["auth_pass": "literal"]).supportsPasswordChange)
        #expect(throws: DaemonError.self) { try parse(["auth_pass": "literal", "allow_change_password": true]) }
        #expect(try !parse(["auth_pass_secret": "admin", "allow_change_password": false]).supportsPasswordChange)
        // One entry for two accounts: a change would give both the new password.
        let shared = try parse(["auth_pass_secret": "shared", "users": [["username": "kim", "password_secret": "shared"]]])
        #expect(!shared.supportsPasswordChange)
        // The first entry of a user counts, so the key of the second is never read.
        let twice = try parse(["auth_pass": "literal", "users": [["username": "PAT", "password_secret": "admin"]]])
        #expect(!twice.supportsPasswordChange)
    }
}
