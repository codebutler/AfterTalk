// DaemonCommand.swift
// AfterTalkCLI
//
// `aft daemon` — Headless multi-service AfterTalk daemon supervisor backed by
// `AfterTalkDaemon` (`daemon.json` + `0600` `EncryptedFileCredentialStore`).

import ArgumentParser
import Dispatch
import Foundation
import Logging
import AfterTalkClient
import AfterTalkDaemon
import AFPSession
import AppleTalkCore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

struct DaemonCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "daemon",
        abstract: "Run and manage a headless AfterTalk multi-service daemon",
        subcommands: [
            Init.self,
            Run.self,
            Status.self,
            Config.self,
        ],
        defaultSubcommand: Status.self
    )

    // MARK: - `aft daemon init`

    struct Init: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "init",
            abstract: "Initialize a versioned daemon.json config and 0600 encrypted credential vault"
        )

        @OptionGroup var root: AFTCommand

        @Option(name: [.short, .long], help: "Path to daemon.json (default: platform config directory)")
        var config: String?

        @Option(name: .long, help: "Friendly host name advertised to remote clients")
        var hostName: String?

        @Option(name: .long, help: "Default Ethernet interface for AppleTalk services (e.g. eth0, en0)")
        var interface: String?

        @Flag(name: .long, help: "Overwrite an existing daemon.json")
        var force: Bool = false

        func run() async throws {
            root.globalOptions.configureLogging()
            let configURL = resolveConfigURL(config)
            let (cfg, store) = try DaemonConfigStore.initializeDefault(
                at: configURL,
                hostName: hostName,
                defaultInterface: interface,
                force: force
            )
            print("Initialized AfterTalk daemon configuration:")
            print("  Config:      \(configURL.path)")
            print("  Host Name:   \(cfg.hostName)")
            print("  Host ID:     \(cfg.hostID)")
            print("  Vault:       \(store.vaultURL.path) (mode 0600)")
            print("\nNext steps:")
            print("  1. Add services with: aft daemon config add-service <kind> --config-json '{...}'")
            print("  2. Start the daemon:  aft daemon run --config '\(configURL.path)'")
        }
    }

    // MARK: - `aft daemon run`

    struct Run: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "run",
            abstract: "Run the headless AfterTalk daemon supervisor in the foreground (systemd / launchd / Docker)"
        )

        @OptionGroup var root: AFTCommand

        @Option(name: [.short, .long], help: "Path to daemon.json")
        var config: String?

        @Option(name: .long, help: "Override path for the runtime status JSON file")
        var statusFile: String?

        @Option(name: .long, help: "Override default Ethernet interface for AppleTalk services")
        var interface: String?

        @Flag(name: .long, help: "Auto-initialize a default daemon.json if the file does not exist")
        var autoInit: Bool = false

        func run() async throws {
            root.globalOptions.configureLogging()
            let configURL = resolveConfigURL(config)

            var daemonConfig: DaemonConfig
            if FileManager.default.fileExists(atPath: configURL.path) {
                daemonConfig = try DaemonConfigStore.load(from: configURL)
            } else if autoInit {
                let initialized = try DaemonConfigStore.initializeDefault(
                    at: configURL,
                    defaultInterface: interface
                )
                daemonConfig = initialized.config
            } else {
                throw DaemonError.configNotFound(configURL.path)
            }

            if let interface, !interface.isEmpty {
                daemonConfig.defaultInterface = interface
            }
            if let statusFile, !statusFile.isEmpty {
                daemonConfig.statusFilePath = statusFile
            }

            let credentialStore = try DaemonConfigStore.credentialStore(for: daemonConfig, configURL: configURL)
            try credentialStore.ensureInitialized()

            let statusURL = DaemonConfigStore.statusFileURL(for: daemonConfig, configURL: configURL)
            let pid = getpid()
            let version = AfterTalkVersionResolver.resolve(probe: .current()).displayString
            let options = DaemonSupervisorOptions(
                useXPC: root.globalOptions.mode == .xpc,
                defaultInterface: interface ?? daemonConfig.defaultInterface,
                defaultTransportType: daemonConfig.defaultTransport,
                defaultReceiveInterface: root.globalOptions.receiveInterface ?? daemonConfig.defaultReceiveInterface,
                afterTalkVersion: version
            )

            let supervisor = DaemonSupervisor(
                config: daemonConfig,
                options: options,
                credentialStore: credentialStore
            )

            let writeStatusSnapshot: @Sendable () async -> Void = {
                let status = await supervisor.runtimeStatus(pid: pid, configPath: configURL.path)
                try? DaemonConfigStore.writeStatus(status, to: statusURL)
            }

            await supervisor.setCallbacks(onServiceChanged: { _ in
                await writeStatusSnapshot()
            })

            let results = await supervisor.startConfiguredServices()
            await writeStatusSnapshot()

            writeStderr("AfterTalk daemon '\(daemonConfig.hostName)' started (PID \(pid), config: \(configURL.path))\n")
            if results.isEmpty {
                writeStderr("  No enabled services configured in daemon.json.\n")
            } else {
                for r in results {
                    if r.started {
                        writeStderr("  [OK]   \(r.id) (\(r.kind.rawValue))\n")
                    } else {
                        writeStderr("  [FAIL] \(r.id) (\(r.kind.rawValue)): \(r.error ?? "unknown error")\n")
                    }
                }
            }
            writeStderr("Press Ctrl-C or send SIGTERM to stop; send SIGHUP to reload daemon.json.\n")

            // Periodic status file refresh + signal handling (SIGINT/SIGTERM shutdown, SIGHUP reload).
            let refreshTask = Task {
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(5))
                    if Task.isCancelled { break }
                    await writeStatusSnapshot()
                }
            }

            let sighupSource = installSignalSource(signalNumber: SIGHUP) {
                Task {
                    do {
                        let reloaded = try DaemonConfigStore.load(from: configURL)
                        let diff = await supervisor.reloadConfig(reloaded)
                        await writeStatusSnapshot()
                        writeStderr("Reloaded daemon.json: stopped=\(diff.stoppedIDs.count), started=\(diff.startedIDs.count), failed=\(diff.failed.count)\n")
                    } catch {
                        writeStderr("Failed to reload daemon.json: \(error.localizedDescription)\n")
                    }
                }
            }

            await CLIServerTelemetry.withHeartbeat {
                var intSrc: (any DispatchSourceSignal)?
                var termSrc: (any DispatchSourceSignal)?
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    let lock = NSLock()
                    nonisolated(unsafe) var resumed = false
                    let resumeOnce: @Sendable () -> Void = {
                        let go = lock.withLock {
                            if resumed { return false }
                            resumed = true
                            return true
                        }
                        if go { continuation.resume() }
                    }
                    intSrc = installSignalSource(signalNumber: SIGINT, onSignal: resumeOnce)
                    termSrc = installSignalSource(signalNumber: SIGTERM, onSignal: resumeOnce)
                }
                intSrc?.cancel()
                termSrc?.cancel()
            }

            sighupSource.cancel()
            refreshTask.cancel()
            writeStderr("Shutting down AfterTalk daemon...\n")
            await supervisor.shutdown()
            DaemonConfigStore.removeStatus(at: statusURL)
            writeStderr("AfterTalk daemon stopped.\n")
        }
    }

    // MARK: - `aft daemon status`

    struct Status: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "status",
            abstract: "Show live status of a running AfterTalk daemon"
        )

        @OptionGroup var root: AFTCommand

        @Option(name: [.short, .long], help: "Path to daemon.json")
        var config: String?

        @Option(name: .long, help: "Override path for the runtime status JSON file")
        var statusFile: String?

        @Flag(name: .long, help: "Emit machine-readable JSON")
        var json: Bool = false

        func run() async throws {
            root.globalOptions.configureLogging()
            let configURL = resolveConfigURL(config)
            let loadedConfig = try? DaemonConfigStore.load(from: configURL)
            let statusURL: URL
            if let statusFile, !statusFile.isEmpty {
                statusURL = URL(fileURLWithPath: DaemonConfigStore.expandPath(statusFile))
            } else {
                statusURL = DaemonConfigStore.statusFileURL(for: loadedConfig, configURL: configURL)
            }

            guard let status = DaemonConfigStore.readStatus(from: statusURL) else {
                if json {
                    print("{\"running\":false,\"status_file\":\"\(statusURL.path)\"}")
                } else {
                    print("AfterTalk daemon is not running (no status file at \(statusURL.path)).")
                }
                throw ExitCode(1)
            }

            let alive = DaemonConfigStore.isProcessAlive(pid: status.pid)
            if json {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
                encoder.dateEncodingStrategy = .iso8601
                var payload: [String: DaemonValue] = [
                    "running": .bool(alive),
                    "status": DaemonValue.fromEncodable(status),
                ]
                if !alive {
                    payload["stale_pid"] = .int(Int(status.pid))
                }
                let data = try encoder.encode(DaemonValue.object(payload))
                if let str = String(data: data, encoding: .utf8) {
                    print(str)
                }
                if !alive { throw ExitCode(1) }
                return
            }

            if !alive {
                print("AfterTalk daemon is not running (stale PID \(status.pid) in \(statusURL.path)).")
                throw ExitCode(1)
            }

            let uptimeSeconds = max(0, Int(Date().timeIntervalSince(status.startedAt)))
            print("AfterTalk daemon: RUNNING")
            print("  Host Name:  \(status.hostName)")
            print("  Host ID:    \(status.hostID)")
            print("  PID:        \(status.pid)")
            print("  Platform:   \(status.platform)")
            print("  Version:    \(status.version)")
            print("  Uptime:     \(uptimeSeconds)s")
            if let cfgPath = status.configPath {
                print("  Config:     \(cfgPath)")
            }
            if let peer = status.p2pPeerCode {
                print("  P2P Peer:   \(peer)")
            }
            print("  Services:   \(status.services.count)")
            for svc in status.services {
                var line = "    - \(svc.id) [\(svc.kind.rawValue)]: \(svc.state.rawValue)"
                if let err = svc.lastError, !err.isEmpty {
                    line += " (\(err))"
                }
                print(line)
            }
        }
    }

    // MARK: - `aft daemon config`

    struct Config: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "config",
            abstract: "Inspect, validate, and manage daemon.json and encrypted vault secrets",
            subcommands: [
                Path.self,
                Show.self,
                Validate.self,
                AddService.self,
                RemoveService.self,
                EnableService.self,
                DisableService.self,
                SetSecret.self,
                GetSecret.self,
                ListSecrets.self,
                DeleteSecret.self,
            ],
            defaultSubcommand: Show.self
        )

        struct Path: AsyncParsableCommand {
            static let configuration = CommandConfiguration(commandName: "path", abstract: "Print default daemon.json path")
            func run() {
                print(DaemonConfigStore.defaultConfigURL().path)
            }
        }

        struct Show: AsyncParsableCommand {
            static let configuration = CommandConfiguration(commandName: "show", abstract: "Print the validated daemon.json")
            @OptionGroup var root: AFTCommand
            @Option(name: [.short, .long], help: "Path to daemon.json") var config: String?

            func run() async throws {
                root.globalOptions.configureLogging()
                let url = resolveConfigURL(config)
                let cfg = try DaemonConfigStore.load(from: url)
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
                encoder.dateEncodingStrategy = .iso8601
                let data = try encoder.encode(cfg)
                if let text = String(data: data, encoding: .utf8) {
                    print(text)
                }
            }
        }

        struct Validate: AsyncParsableCommand {
            static let configuration = CommandConfiguration(commandName: "validate", abstract: "Validate daemon.json syntax and schema")
            @OptionGroup var root: AFTCommand
            @Option(name: [.short, .long], help: "Path to daemon.json") var config: String?

            func run() async throws {
                root.globalOptions.configureLogging()
                let url = resolveConfigURL(config)
                let cfg = try DaemonConfigStore.load(from: url)
                print("Valid daemon.json (schema v\(cfg.schemaVersion), host '\(cfg.hostName)', \(cfg.services.count) service(s)).")
            }
        }

        struct AddService: AsyncParsableCommand {
            static let configuration = CommandConfiguration(commandName: "add-service", abstract: "Add or update a supervised service entry in daemon.json")
            @OptionGroup var root: AFTCommand
            @Argument(help: "Service kind (afp_server, print_server, airprint_bridge, router, p2p, backup, netboot, retro_proxy, macip, arap, time_server, packet_monitor)")
            var kind: String
            @Option(name: .long, help: "Service ID (defaults to the service kind)") var id: String?
            @Option(name: .long, help: "JSON object of kind-specific configuration") var configJson: String = "{}"
            @Flag(name: .long, help: "Add the service in disabled state") var disabled: Bool = false
            @Option(name: [.short, .long], help: "Path to daemon.json") var config: String?

            func run() async throws {
                root.globalOptions.configureLogging()
                guard let parsedKind = DaemonServiceKind.parse(kind) else {
                    throw ValidationError("Unknown service kind '\(kind)'.")
                }
                guard let data = configJson.data(using: .utf8),
                      let decoded = try? JSONDecoder().decode(DaemonValue.self, from: data),
                      case .object(let svcCfg) = decoded else {
                    throw ValidationError("--config-json must be a valid JSON object.")
                }
                let url = resolveConfigURL(config)
                var daemonCfg = try DaemonConfigStore.load(from: url)
                let sid = (id?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? parsedKind.rawValue
                let entry = DaemonServiceConfig(id: sid, kind: parsedKind, enabled: !disabled, autoRestart: true, config: svcCfg)
                if let idx = daemonCfg.services.firstIndex(where: { $0.id == sid }) {
                    daemonCfg.services[idx] = entry
                } else {
                    daemonCfg.services.append(entry)
                }
                try DaemonConfigStore.save(daemonCfg, to: url)
                print("Saved service '\(sid)' (\(parsedKind.rawValue)) in \(url.path).")
            }
        }

        struct RemoveService: AsyncParsableCommand {
            static let configuration = CommandConfiguration(commandName: "remove-service", abstract: "Remove a service entry from daemon.json")
            @OptionGroup var root: AFTCommand
            @Argument(help: "Service ID to remove") var id: String
            @Option(name: [.short, .long], help: "Path to daemon.json") var config: String?

            func run() async throws {
                root.globalOptions.configureLogging()
                let url = resolveConfigURL(config)
                var daemonCfg = try DaemonConfigStore.load(from: url)
                let before = daemonCfg.services.count
                daemonCfg.services.removeAll { $0.id == id }
                guard daemonCfg.services.count != before else {
                    throw DaemonError.serviceNotFound(id)
                }
                try DaemonConfigStore.save(daemonCfg, to: url)
                print("Removed service '\(id)' from \(url.path).")
            }
        }

        struct EnableService: AsyncParsableCommand {
            static let configuration = CommandConfiguration(commandName: "enable-service", abstract: "Enable a service entry in daemon.json")
            @OptionGroup var root: AFTCommand
            @Argument(help: "Service ID to enable") var id: String
            @Option(name: [.short, .long], help: "Path to daemon.json") var config: String?

            func run() async throws {
                root.globalOptions.configureLogging()
                let url = resolveConfigURL(config)
                var daemonCfg = try DaemonConfigStore.load(from: url)
                guard let idx = daemonCfg.services.firstIndex(where: { $0.id == id }) else {
                    throw DaemonError.serviceNotFound(id)
                }
                daemonCfg.services[idx].enabled = true
                try DaemonConfigStore.save(daemonCfg, to: url)
                print("Enabled service '\(id)'.")
            }
        }

        struct DisableService: AsyncParsableCommand {
            static let configuration = CommandConfiguration(commandName: "disable-service", abstract: "Disable a service entry in daemon.json")
            @OptionGroup var root: AFTCommand
            @Argument(help: "Service ID to disable") var id: String
            @Option(name: [.short, .long], help: "Path to daemon.json") var config: String?

            func run() async throws {
                root.globalOptions.configureLogging()
                let url = resolveConfigURL(config)
                var daemonCfg = try DaemonConfigStore.load(from: url)
                guard let idx = daemonCfg.services.firstIndex(where: { $0.id == id }) else {
                    throw DaemonError.serviceNotFound(id)
                }
                daemonCfg.services[idx].enabled = false
                try DaemonConfigStore.save(daemonCfg, to: url)
                print("Disabled service '\(id)'.")
            }
        }

        struct SetSecret: AsyncParsableCommand {
            static let configuration = CommandConfiguration(commandName: "set-secret", abstract: "Store a secret in the 0600 encrypted credential vault")
            @OptionGroup var root: AFTCommand
            @Argument(help: "Secret key name (referenced via *_secret in daemon.json)") var key: String
            @Option(name: .long, help: "Read secret value from an environment variable") var env: String?
            @Flag(name: .long, help: "Read secret value from stdin (single line)") var valueStdin: Bool = false
            @Option(name: [.short, .long], help: "Path to daemon.json") var config: String?

            func run() async throws {
                root.globalOptions.configureLogging()
                let url = resolveConfigURL(config)
                let cfg = try DaemonConfigStore.load(from: url)
                let store = try DaemonConfigStore.credentialStore(for: cfg, configURL: url)
                let secretValue: String
                if let envName = env {
                    guard let val = ProcessInfo.processInfo.environment[envName], !val.isEmpty else {
                        throw ValidationError("Environment variable '\(envName)' is unset or empty.")
                    }
                    secretValue = val
                } else if valueStdin {
                    let data = try await readStdinLineNonBlocking()
                    secretValue = data
                } else {
                    throw ValidationError("Provide --value-stdin or --env <VAR> to supply the secret securely.")
                }
                try store.setSecret(secretValue, forKey: key)
                print("Stored encrypted secret '\(key)' in \(store.vaultURL.path).")
            }
        }

        struct GetSecret: AsyncParsableCommand {
            static let configuration = CommandConfiguration(commandName: "get-secret", abstract: "Check whether a secret key exists in the encrypted vault")
            @OptionGroup var root: AFTCommand
            @Argument(help: "Secret key name") var key: String
            @Flag(name: .long, help: "Print the decrypted secret value to stdout") var reveal: Bool = false
            @Option(name: [.short, .long], help: "Path to daemon.json") var config: String?

            func run() async throws {
                root.globalOptions.configureLogging()
                let url = resolveConfigURL(config)
                let cfg = try DaemonConfigStore.load(from: url)
                let store = try DaemonConfigStore.credentialStore(for: cfg, configURL: url)
                guard let val = try store.getSecret(forKey: key) else {
                    throw ValidationError("Secret '\(key)' not found in vault.")
                }
                if reveal {
                    print(val)
                } else {
                    print("Secret '\(key)' is present (\(val.utf8.count) bytes). Pass --reveal to print value.")
                }
            }
        }

        struct ListSecrets: AsyncParsableCommand {
            static let configuration = CommandConfiguration(commandName: "list-secrets", abstract: "List key names stored in the encrypted credential vault")
            @OptionGroup var root: AFTCommand
            @Option(name: [.short, .long], help: "Path to daemon.json") var config: String?

            func run() async throws {
                root.globalOptions.configureLogging()
                let url = resolveConfigURL(config)
                let cfg = try DaemonConfigStore.load(from: url)
                let store = try DaemonConfigStore.credentialStore(for: cfg, configURL: url)
                let keys = try store.listSecretKeys()
                if keys.isEmpty {
                    print("(no secrets stored)")
                } else {
                    for k in keys { print(k) }
                }
            }
        }

        struct DeleteSecret: AsyncParsableCommand {
            static let configuration = CommandConfiguration(commandName: "delete-secret", abstract: "Remove a secret from the encrypted credential vault")
            @OptionGroup var root: AFTCommand
            @Argument(help: "Secret key name") var key: String
            @Option(name: [.short, .long], help: "Path to daemon.json") var config: String?

            func run() async throws {
                root.globalOptions.configureLogging()
                let url = resolveConfigURL(config)
                let cfg = try DaemonConfigStore.load(from: url)
                let store = try DaemonConfigStore.credentialStore(for: cfg, configURL: url)
                try store.removeSecret(forKey: key)
                print("Removed secret '\(key)' from \(store.vaultURL.path).")
            }
        }
    }
}

// MARK: - Helpers

private func resolveConfigURL(_ explicit: String?) -> URL {
    if let explicit, !explicit.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        return URL(fileURLWithPath: DaemonConfigStore.expandPath(explicit))
    }
    return DaemonConfigStore.defaultConfigURL()
}

private func writeStderr(_ message: String) {
    if let data = message.data(using: .utf8) {
        FileHandle.standardError.write(data)
    }
}

private func installSignalSource(
    signalNumber: Int32,
    onSignal: @escaping @Sendable () -> Void
) -> any DispatchSourceSignal {
    signal(signalNumber, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: signalNumber, queue: .global(qos: .utility))
    source.setEventHandler(handler: onSignal)
    source.resume()
    return source
}

/// Reads stdin on a dedicated non-cooperative DispatchQueue so Swift's cooperative pool is never blocked.
private func readStdinLineNonBlocking() async throws -> String {
    try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.global(qos: .userInitiated).async {
            let data = FileHandle.standardInput.readDataToEndOfFile()
            guard let text = String(data: data, encoding: .utf8) else {
                continuation.resume(throwing: ValidationError("Invalid UTF-8 secret on stdin."))
                return
            }
            let trimmed = text.trimmingCharacters(in: .newlines)
            guard !trimmed.isEmpty else {
                continuation.resume(throwing: ValidationError("Empty secret on stdin."))
                return
            }
            continuation.resume(returning: trimmed)
        }
    }
}
