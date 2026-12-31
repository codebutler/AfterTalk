// DaemonCommand.swift
// AfterTalkCLI
//
// `aft daemon` — Headless multi-service AfterTalk daemon supervisor backed by
// `AfterTalkDaemon` (`daemon.json` + `0600` `EncryptedFileCredentialStore`).

import ArgumentParser
import Dispatch
import Foundation
import Logging
import AFPServer
import AfterTalkClient
import AfterTalkDaemon
import AfterTalkMCP
import AFPProtocol
import AFPSession
import AppleTalkCore
import AppleTalkP2P
import Utilities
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
            Invite.self,
            Keys.self,
            Remote.self,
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

        @Option(name: .long, help: "Optional local TCP port for direct admin control listener (0 = ephemeral)")
        var adminPort: Int?

        @Option(name: .long, help: "Bind host for --admin-port (default: 127.0.0.1)")
        var adminBind: String = "127.0.0.1"

        @Option(name: .long, help: "Optional custom path for the daemon's identity JSON file")
        var identityPath: String?

        @Option(name: .long, help: "Comma-separated Nostr relay URLs for P2P remote management")
        var relays: String?

        @Option(name: .long, help: "Optional direct LAN HTTP/HTTPS + WebSocket listen address (host:port, port 0 = ephemeral)")
        var listen: String?

        @Option(name: .long, help: "TLS mode for --listen: auto (self-signed), custom, or proxy (plain HTTP behind reverse proxy)")
        var tlsMode: String?

        @Option(name: .long, help: "Path to PEM certificate for --tls-mode custom")
        var tlsCert: String?

        @Option(name: .long, help: "Path to PEM private key for --tls-mode custom")
        var tlsKey: String?

        @Option(name: .long, help: "Optional directory of static Browser Admin assets to serve at /admin/")
        var adminAssetsDir: String?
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
                afterTalkVersion: version,
                volumeStateDirectory: AFPVolumeStateStore.defaultDirectory
            )

            let supervisor = DaemonSupervisor(
                config: daemonConfig,
                options: options,
                credentialStore: credentialStore
            )

            // Load or create the daemon's persistent NodeIdentity (co-located with daemon.json when custom)
            let idURL = resolveIdentityURL(explicit: identityPath, configURL: configURL)
            let daemonIdentity = try NodeIdentity.loadOrCreate(at: idURL)

            let dispatcher = RemoteAdminDispatcher(
                supervisor: supervisor,
                daemonIdentity: daemonIdentity,
                config: daemonConfig,
                configURL: configURL,
                pid: pid
            )

            let protocolTunnelHandler = DaemonProtocolTunnelHandler(supervisor: supervisor)
            let sharedTunnelHandler: LocalAdminControlServer.TunnelOpenHandler = { channel, req, role in
                let cfg = await dispatcher.currentConfig()
                if req.kind == .mcp {
                    return DaemonMCPTunnelFactory.acceptMCPChannel(
                        channel: channel,
                        supervisor: supervisor,
                        config: cfg,
                        role: role
                    )
                }
                return await protocolTunnelHandler.accept(channel: channel, request: req, role: role)
            }

            var adminServer: LocalAdminControlServer? = nil
            var boundAdminPort: UInt16? = nil
            if let requestedAdminPort = adminPort {
                guard requestedAdminPort >= 0 && requestedAdminPort <= Int(UInt16.max) else {
                    throw ValidationError("--admin-port must be between 0 and 65535.")
                }
                let srv = LocalAdminControlServer(
                    dispatcher: dispatcher,
                    daemonIdentity: daemonIdentity,
                    bindHost: adminBind,
                    port: UInt16(requestedAdminPort),
                    onOpenTunnelChannel: sharedTunnelHandler
                )
                boundAdminPort = try await srv.start()
                adminServer = srv
            }

            // Start P2P WebRTC + Nostr admin signaling when remote management over P2P is enabled
            // or explicit `--relays` / `AFTERTALK_NOSTR_RELAYS` are provided.
            var p2pAdminServer: P2PAdminSignalingServer? = nil
            let explicitRelays = (relays?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
                || (ProcessInfo.processInfo.environment["AFTERTALK_NOSTR_RELAYS"]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            if explicitRelays || (daemonConfig.remoteManagement.enabled && daemonConfig.remoteManagement.allowP2P) {
                let relayList = P2PAdminSignalingConfig.resolveRelays(explicit: relays)
                let p2pSrv = P2PAdminSignalingServer(
                    dispatcher: dispatcher,
                    daemonIdentity: daemonIdentity,
                    relayURLs: relayList,
                    onOpenTunnelChannel: sharedTunnelHandler
                )
                await p2pSrv.start()
                p2pAdminServer = p2pSrv
            }

            // Optional direct LAN HTTP/HTTPS + WebSocket `/ws` listener
            var lanConfig = daemonConfig.remoteManagement.lanFallback
            // `enabled: false` switches the configured listener off. A listener asked for on the
            // command line opens, but refuses every key until Remote Management is switched on.
            lanConfig.enabled = lanConfig.enabled && daemonConfig.remoteManagement.enabled
            if let listenSpec = listen, !listenSpec.isEmpty {
                let (lHost, lPort) = try parseHostPortAllowZero(listenSpec)
                lanConfig.enabled = true
                lanConfig.bindHost = lHost
                lanConfig.port = lPort
            }
            if let rawTLS = tlsMode?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !rawTLS.isEmpty {
                switch rawTLS {
                case "auto", "auto_self_signed", "self-signed":
                    lanConfig.tlsMode = .autoSelfSigned
                case "custom", "custom_cert", "custom_certificate":
                    lanConfig.tlsMode = .customCertificate
                case "proxy", "plain", "behind_reverse_proxy":
                    lanConfig.tlsMode = .behindReverseProxy
                default:
                    throw ValidationError("Unknown --tls-mode '\(rawTLS)' (expected auto, custom, or proxy).")
                }
            }
            if let tlsCert, !tlsCert.isEmpty { lanConfig.certificatePath = tlsCert }
            if let tlsKey, !tlsKey.isEmpty { lanConfig.privateKeyPath = tlsKey }

            var lanServer: LANWebSocketServer? = nil
            var lanServerInfo: LANFallbackServerInfo? = nil
            if lanConfig.enabled {
                let assetsURL = adminAssetsDir.map { URL(fileURLWithPath: DaemonConfigStore.expandPath($0)) }
                let srv = LANWebSocketServer(
                    dispatcher: dispatcher,
                    daemonIdentity: daemonIdentity,
                    config: lanConfig,
                    tlsDirectory: configURL.deletingLastPathComponent(),
                    adminAssetsDirectory: assetsURL,
                    onOpenTunnelChannel: sharedTunnelHandler
                )
                lanServerInfo = try await srv.start()
                lanServer = srv
            }
            let capturedAdminPort = boundAdminPort
            let capturedLANInfo = lanServerInfo
            let writeStatusSnapshot: @Sendable () async -> Void = {
                var status = await supervisor.runtimeStatus(pid: pid, configPath: configURL.path)
                status.p2pPeerCode = status.p2pPeerCode ?? daemonIdentity.peerCode
                status.p2pFingerprint = status.p2pFingerprint ?? daemonIdentity.fingerprint
                var meta = status.services
                if let ap = capturedAdminPort {
                    meta.append(DaemonServiceSummary(
                        id: "_remote_admin",
                        kind: .p2p,
                        state: .running,
                        startedAt: status.startedAt,
                        details: ["admin_port": .int(Int(ap)), "admin_bind": .string(adminBind)]
                    ))
                }
                if let lan = capturedLANInfo {
                    var details: [String: DaemonValue] = [
                        "bind_host": .string(lan.bindHost),
                        "port": .int(Int(lan.port)),
                        "tls_enabled": .bool(lan.tlsEnabled),
                        "tls_mode": .string(lan.tlsMode.rawValue),
                        "http_base_url": .string(lan.httpBaseURL),
                        "websocket_url": .string(lan.webSocketURL),
                    ]
                    if let fp = lan.tlsSHA256Fingerprint {
                        details["tls_sha256_fingerprint"] = .string(fp)
                    }
                    if let sfp = lan.tlsShortFingerprint {
                        details["tls_short_fingerprint"] = .string(sfp)
                    }
                    meta.append(DaemonServiceSummary(
                        id: "_lan_fallback",
                        kind: .p2p,
                        state: .running,
                        startedAt: status.startedAt,
                        details: details
                    ))
                }
                status.services = meta
                try? DaemonConfigStore.writeStatus(status, to: statusURL)
            }

            await supervisor.setCallbacks(onServiceChanged: { _ in
                await writeStatusSnapshot()
            })

            let results = await supervisor.startConfiguredServices()
            await writeStatusSnapshot()

            writeStderr("AfterTalk daemon '\(daemonConfig.hostName)' started (PID \(pid), config: \(configURL.path))\n")
            if p2pAdminServer != nil {
                let relayList = P2PAdminSignalingConfig.resolveRelays(explicit: relays)
                writeStderr("  [P2P]  Admin peer: \(daemonIdentity.peerCode) (relays: \(relayList.joined(separator: ", ")))\n")
            }
            if let lan = lanServerInfo {
                writeStderr("  [LAN]  \(lan.webSocketURL) (HTTP: \(lan.httpBaseURL))\n")
                if let fp = lan.tlsSHA256Fingerprint {
                    writeStderr("  [TLS]  SHA-256 fingerprint: \(fp)\n")
                }
            }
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
            if let p2pAdminServer {
                await p2pAdminServer.stop()
            }
            if let lanServer {
                await lanServer.stop()
            }
            if let adminServer {
                await adminServer.stop()
            }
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
                    struct NotRunning: Encodable {
                        let running = false
                        let status_file: String
                    }
                    let encoder = JSONEncoder()
                    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
                    print(String(decoding: try encoder.encode(NotRunning(status_file: statusURL.path)), as: UTF8.self))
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

    // MARK: - `aft daemon invite`

    struct Invite: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "invite",
            abstract: "Generate a single-use aftadmin1... pairing key for remote management"
        )

        @OptionGroup var root: AFTCommand

        @Option(name: [.short, .long], help: "Path to daemon.json")
        var config: String?

        @Option(name: .long, help: "Role granted to the paired client: admin (default) or read-only")
        var role: String = "admin"

        @Option(name: .long, help: "Optional friendly label for the paired client")
        var label: String = ""

        @Option(name: .long, help: "Invite validity in seconds (default: 600)")
        var ttl: Int = AdminPairingAuthority.defaultInviteTTLSeconds

        @Option(name: .long, help: "Optional custom path for the daemon's identity JSON file")
        var identityPath: String?

        @Flag(name: .long, help: "Emit machine-readable JSON")
        var json: Bool = false

        func run() async throws {
            root.globalOptions.configureLogging()
            let parsedRole: AdminRole
            switch role.lowercased() {
            case "admin": parsedRole = .admin
            case "read-only", "read_only", "readonly": parsedRole = .readOnly
            default:
                throw ValidationError("Invalid --role '\(role)'. Expected 'admin' or 'read-only'.")
            }

            let configURL = resolveConfigURL(config)
            var daemonCfg = try DaemonConfigStore.load(from: configURL)
            let idURL = resolveIdentityURL(explicit: identityPath, configURL: configURL)
            let identity = try NodeIdentity.loadOrCreate(at: idURL)

            let (_, pending, created) = try AdminPairingAuthority.generateInvite(
                daemonIdentity: identity,
                hostName: daemonCfg.hostName,
                role: parsedRole,
                label: label,
                ttlSeconds: ttl
            )
            daemonCfg = try await DaemonConfigStore.update(at: configURL) {
                $0.remoteManagement.enabled = true
                $0.remoteManagement.pendingInvites.append(pending)
            }.config

            if json {
                let enc = JSONEncoder()
                enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
                enc.dateEncodingStrategy = .iso8601
                let data = try enc.encode(created)
                if let text = String(data: data, encoding: .utf8) { print(text) }
            } else {
                print("Single-use AfterTalk Admin Pairing Key (expires in \(ttl)s, role: \(parsedRole.displayName)):")
                print("  Key: \(created.adminKey)")
                print("  URI: \(created.adminURI)")
            }
        }
    }

    // MARK: - `aft daemon keys`

    struct Keys: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "keys",
            abstract: "List or revoke authorized remote admin keys",
            subcommands: [List.self, Revoke.self],
            defaultSubcommand: List.self
        )

        struct List: AsyncParsableCommand {
            static let configuration = CommandConfiguration(commandName: "list", abstract: "List authorized remote admin keys")
            @OptionGroup var root: AFTCommand
            @Option(name: [.short, .long], help: "Path to daemon.json") var config: String?
            @Flag(name: .long, help: "Emit machine-readable JSON") var json: Bool = false

            func run() async throws {
                root.globalOptions.configureLogging()
                let url = resolveConfigURL(config)
                let cfg = try DaemonConfigStore.load(from: url)
                let admins = cfg.remoteManagement.authorizedAdmins
                if json {
                    let enc = JSONEncoder()
                    enc.outputFormatting = [.prettyPrinted, .sortedKeys]
                    enc.dateEncodingStrategy = .iso8601
                    let data = try enc.encode(admins)
                    if let s = String(data: data, encoding: .utf8) { print(s) }
                    return
                }
                if admins.isEmpty {
                    print("No authorized remote admin keys.")
                    return
                }
                for a in admins {
                    print("  \(a.label) [\(a.role.displayName)]  \(a.fingerprint)  \(a.peerID)")
                }
            }
        }

        struct Revoke: AsyncParsableCommand {
            static let configuration = CommandConfiguration(commandName: "revoke", abstract: "Revoke an authorized remote admin key by peer ID or fingerprint")
            @OptionGroup var root: AFTCommand
            @Argument(help: "Peer ID (aft1...) or fingerprint to revoke") var peerOrFingerprint: String
            @Option(name: [.short, .long], help: "Path to daemon.json") var config: String?

            func run() async throws {
                root.globalOptions.configureLogging()
                let url = resolveConfigURL(config)
                let target = peerOrFingerprint
                try await DaemonConfigStore.update(at: url) { cfg in
                    let before = cfg.remoteManagement.authorizedAdmins.count
                    cfg.remoteManagement.authorizedAdmins.removeAll {
                        $0.peerID.caseInsensitiveCompare(target) == .orderedSame
                            || $0.fingerprint.caseInsensitiveCompare(target) == .orderedSame
                    }
                    guard cfg.remoteManagement.authorizedAdmins.count != before else {
                        throw ValidationError("No authorized admin key matching '\(target)'.")
                    }
                }
                print("Revoked authorized admin key '\(peerOrFingerprint)'.")
            }
        }
    }

    // MARK: - `aft daemon remote` (Live CBOR Client CLI)

    struct Remote: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "remote",
            abstract: "Pair with and control a remote AfterTalk host",
            subcommands: [
                Pair.self,
                RemoteStatus.self,
                Browse.self,
                Upload.self,
                Download.self,
                TunneledAFPRoundTrip.self,
                WSStatus.self,
                MountProxy.self,
            ]
        )

        struct Pair: AsyncParsableCommand {
            static let configuration = CommandConfiguration(commandName: "pair", abstract: "Pair using a single-use aftadmin1... key")
            @OptionGroup var root: AFTCommand
            @Argument(help: "Single-use aftadmin1... key or aftertalk://admin/... URI") var adminKey: String
            @Option(name: .long, help: "Optional direct host:port endpoint (omit to connect over P2P WebRTC)") var endpoint: String?
            @Option(name: .long, help: "Comma-separated Nostr relay URLs for P2P WebRTC signaling") var relays: String?
            @Option(name: .long, help: "Client label shown in Authorized Admin Keys") var label: String = "CLI Client"
            @Option(name: .long, help: "Path to client identity JSON file") var identityPath: String

            func run() async throws {
                root.globalOptions.configureLogging()
                let parsedKey = try AdminPairingKey.parse(adminKey)
                let clientIdentity = try NodeIdentity.loadOrCreate(at: URL(fileURLWithPath: DaemonConfigStore.expandPath(identityPath)))
                let (client, ack): (RemoteAdminClient, AdminHandshakeAck)
                if let endpoint, !endpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    let (host, port) = try parseHostPort(endpoint)
                    (client, ack) = try await LocalAdminControlClientConnector.connectAndPair(
                        host: host,
                        port: port,
                        clientIdentity: clientIdentity,
                        clientLabel: label,
                        pairingKey: parsedKey
                    )
                } else {
                    (client, ack) = try await P2PAdminSignalingClient.connectWithPairingKey(
                        adminKey: adminKey,
                        clientIdentity: clientIdentity,
                        clientLabel: label,
                        relayURLs: P2PAdminSignalingConfig.resolveRelays(explicit: relays)
                    )
                }
                let statusResp = try await client.call(.getStatus)
                await client.close()
                if case .accepted(let hostName, _, let daemonPeerID, let role, _) = ack {
                    print("Paired with '\(hostName)' (\(daemonPeerID)) as \(role.displayName).")
                }
                if case .status(let st) = statusResp {
                    print("Remote services: \(st.services.count), platform: \(st.platform)")
                }
            }
        }

        struct RemoteStatus: AsyncParsableCommand {
            static let configuration = CommandConfiguration(commandName: "status", abstract: "Show status of a paired remote AfterTalk host")
            @OptionGroup var root: AFTCommand
            @Option(name: .long, help: "Daemon peer ID (aft1...)") var peer: String
            @Option(name: .long, help: "Optional direct host:port endpoint (omit to connect over P2P WebRTC)") var endpoint: String?
            @Option(name: .long, help: "Comma-separated Nostr relay URLs for P2P WebRTC signaling") var relays: String?
            @Option(name: .long, help: "Path to paired client identity JSON file") var identityPath: String

            func run() async throws {
                root.globalOptions.configureLogging()
                let clientIdentity = try NodeIdentity.loadOrCreate(at: URL(fileURLWithPath: DaemonConfigStore.expandPath(identityPath)))
                let client: RemoteAdminClient
                if let endpoint, !endpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    let (host, port) = try parseHostPort(endpoint)
                    (client, _) = try await LocalAdminControlClientConnector.connectAuthenticated(
                        host: host,
                        port: port,
                        clientIdentity: clientIdentity,
                        daemonPeerID: peer
                    )
                } else {
                    (client, _) = try await P2PAdminSignalingClient.connectAuthenticated(
                        daemonPeerID: peer,
                        clientIdentity: clientIdentity,
                        relayURLs: P2PAdminSignalingConfig.resolveRelays(explicit: relays)
                    )
                }
                let resp = try await client.call(.getStatus)
                await client.close()
                if case .status(let st) = resp {
                    let enc = JSONEncoder()
                    enc.outputFormatting = [.prettyPrinted, .sortedKeys]
                    enc.dateEncodingStrategy = .iso8601
                    let data = try enc.encode(st)
                    if let s = String(data: data, encoding: .utf8) { print(s) }
                } else {
                    throw ValidationError("Unexpected remote status response: \(resp)")
                }
            }
        }

        struct Browse: AsyncParsableCommand {
            static let configuration = CommandConfiguration(commandName: "browse", abstract: "List a directory on a paired remote daemon host")
            @OptionGroup var root: AFTCommand
            @Option(name: .long, help: "Daemon peer ID (aft1...)") var peer: String
            @Option(name: .long, help: "Optional direct host:port endpoint (omit to connect over P2P WebRTC)") var endpoint: String?
            @Option(name: .long, help: "Comma-separated Nostr relay URLs for P2P WebRTC signaling") var relays: String?
            @Option(name: .long, help: "Path to paired client identity JSON file") var identityPath: String
            @Option(name: .long, help: "Remote folder path to list (defaults to first allowed root)") var path: String?

            func run() async throws {
                root.globalOptions.configureLogging()
                let clientIdentity = try NodeIdentity.loadOrCreate(at: URL(fileURLWithPath: DaemonConfigStore.expandPath(identityPath)))
                let client: RemoteAdminClient
                if let endpoint, !endpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    let (host, port) = try parseHostPort(endpoint)
                    (client, _) = try await LocalAdminControlClientConnector.connectAuthenticated(
                        host: host,
                        port: port,
                        clientIdentity: clientIdentity,
                        daemonPeerID: peer
                    )
                } else {
                    (client, _) = try await P2PAdminSignalingClient.connectAuthenticated(
                        daemonPeerID: peer,
                        clientIdentity: clientIdentity,
                        relayURLs: P2PAdminSignalingConfig.resolveRelays(explicit: relays)
                    )
                }
                let resp = try await client.call(.browseHostPath(path: path))
                await client.close()
                switch resp {
                case .hostDirectory(let listing):
                    print("Path: \(listing.path)")
                    for e in listing.entries {
                        print("  \(e.isDirectory ? "[DIR] " : "[FILE]") \(e.name)")
                    }
                    if listing.omittedEntries > 0 {
                        print("  (\(listing.omittedEntries) more items are not shown)")
                    }
                case .error(_, let msg):
                    throw ValidationError(msg)
                default:
                    throw ValidationError("Unexpected response: \(resp)")
                }
            }
        }

        struct Upload: AsyncParsableCommand {
            static let configuration = CommandConfiguration(commandName: "upload", abstract: "Upload a local file to a paired remote daemon host with SHA-256 verification")
            @OptionGroup var root: AFTCommand
            @Argument(help: "Local file path to upload") var localPath: String
            @Argument(help: "Destination path on the remote daemon host") var remotePath: String
            @Option(name: .long, help: "Daemon peer ID (aft1...)") var peer: String
            @Option(name: .long, help: "Optional direct host:port endpoint (omit to connect over P2P WebRTC)") var endpoint: String?
            @Option(name: .long, help: "Comma-separated Nostr relay URLs for P2P WebRTC signaling") var relays: String?
            @Option(name: .long, help: "Path to paired client identity JSON file") var identityPath: String

            func run() async throws {
                root.globalOptions.configureLogging()
                let clientIdentity = try NodeIdentity.loadOrCreate(at: URL(fileURLWithPath: DaemonConfigStore.expandPath(identityPath)))
                let client: RemoteAdminClient
                if let endpoint, !endpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    let (host, port) = try parseHostPort(endpoint)
                    (client, _) = try await LocalAdminControlClientConnector.connectAuthenticated(
                        host: host,
                        port: port,
                        clientIdentity: clientIdentity,
                        daemonPeerID: peer
                    )
                } else {
                    (client, _) = try await P2PAdminSignalingClient.connectAuthenticated(
                        daemonPeerID: peer,
                        clientIdentity: clientIdentity,
                        relayURLs: P2PAdminSignalingConfig.resolveRelays(explicit: relays)
                    )
                }
                let mux = await client.makeBinaryTunnelMultiplexer()
                let localURL = URL(fileURLWithPath: DaemonConfigStore.expandPath(localPath))
                let summary = try await ChunkedFileTransfer.uploadFile(localURL: localURL, toRemotePath: remotePath, via: mux)
                await mux.closeAll()
                await client.close()
                print("Uploaded \(summary.bytesTransferred) bytes to \(summary.path) (sha256: \(summary.sha256Hex))")
            }
        }

        struct Download: AsyncParsableCommand {
            static let configuration = CommandConfiguration(commandName: "download", abstract: "Download a file from a paired remote daemon host with SHA-256 verification")
            @OptionGroup var root: AFTCommand
            @Argument(help: "Source file path on the remote daemon host") var remotePath: String
            @Argument(help: "Destination local file path") var localPath: String
            @Option(name: .long, help: "Daemon peer ID (aft1...)") var peer: String
            @Option(name: .long, help: "Optional direct host:port endpoint (omit to connect over P2P WebRTC)") var endpoint: String?
            @Option(name: .long, help: "Comma-separated Nostr relay URLs for P2P WebRTC signaling") var relays: String?
            @Option(name: .long, help: "Path to paired client identity JSON file") var identityPath: String

            func run() async throws {
                root.globalOptions.configureLogging()
                let clientIdentity = try NodeIdentity.loadOrCreate(at: URL(fileURLWithPath: DaemonConfigStore.expandPath(identityPath)))
                let client: RemoteAdminClient
                if let endpoint, !endpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    let (host, port) = try parseHostPort(endpoint)
                    (client, _) = try await LocalAdminControlClientConnector.connectAuthenticated(
                        host: host,
                        port: port,
                        clientIdentity: clientIdentity,
                        daemonPeerID: peer
                    )
                } else {
                    (client, _) = try await P2PAdminSignalingClient.connectAuthenticated(
                        daemonPeerID: peer,
                        clientIdentity: clientIdentity,
                        relayURLs: P2PAdminSignalingConfig.resolveRelays(explicit: relays)
                    )
                }
                let mux = await client.makeBinaryTunnelMultiplexer()
                let localURL = URL(fileURLWithPath: DaemonConfigStore.expandPath(localPath))
                let summary = try await ChunkedFileTransfer.downloadFile(fromRemotePath: remotePath, toLocalURL: localURL, via: mux)
                await mux.closeAll()
                await client.close()
                print("Downloaded \(summary.bytesTransferred) bytes to \(summary.path) (sha256: \(summary.sha256Hex))")
            }
        }

        struct TunneledAFPRoundTrip: AsyncParsableCommand {
            static let configuration = CommandConfiguration(
                commandName: "afp-check",
                abstract: "Connect to a Classic Mac or AFP server through a remote host"
            )
            @OptionGroup var root: AFTCommand
            @Option(name: .long, help: "Daemon peer ID (aft1...)") var peer: String
            @Option(name: .long, help: "Direct host:port admin endpoint") var endpoint: String
            @Option(name: .long, help: "Path to paired client identity JSON file") var identityPath: String
            @Option(name: .long, help: "AFP server host behind the remote daemon") var afpHost: String = "127.0.0.1"
            @Option(name: .long, help: "AFP server TCP port behind the remote daemon") var afpPort: UInt16 = 548
            @Option(name: .long, help: "Volume name to open") var volume: String
            @Option(name: .long, help: "Optional file name to write & read back") var testFile: String?

            func run() async throws {
                root.globalOptions.configureLogging()
                let (host, port) = try parseHostPort(endpoint)
                let clientIdentity = try NodeIdentity.loadOrCreate(at: URL(fileURLWithPath: DaemonConfigStore.expandPath(identityPath)))
                let (client, _) = try await LocalAdminControlClientConnector.connectAuthenticated(
                    host: host,
                    port: port,
                    clientIdentity: clientIdentity,
                    daemonPeerID: peer
                )
                let mux = await client.makeBinaryTunnelMultiplexer()
                let transport = TunneledAFPTransport(mux: mux, host: afpHost, port: afpPort, transportType: "tcp")
                let afpClient = AFPClient(transport: transport)
                try await afpClient.connect()
                let serverName = await afpClient.serverInfo?.serverName ?? afpHost
                try await afpClient.loginGuest()
                let volID = try await afpClient.openVolume(name: volume)
                let items = try await afpClient.enumerate(volumeID: volID, directoryID: 2)
                print("Tunneled AFP server '\(serverName)', volume '\(volume)', items: \(items.map(\.name).joined(separator: ", "))")
                if let name = testFile, !name.isEmpty {
                    let payload = Data("Tunneled AFP write proof via AfterTalk Phase 3!\n".utf8)
                    try await afpClient.createFile(volumeID: volID, directoryID: 2, name: name)
                    let forkRef = try await afpClient.openFork(volumeID: volID, directoryID: 2, path: name, resourceFork: false, accessMode: .readWrite)
                    _ = try await afpClient.write(forkRefNum: forkRef, offset: 0, data: payload)
                    try await afpClient.closeFork(forkRef)
                    let readRef = try await afpClient.openFork(volumeID: volID, directoryID: 2, path: name, resourceFork: false, accessMode: .readOnly)
                    let readBack = try await afpClient.read(forkRefNum: readRef, offset: 0, length: Int32(payload.count))
                    try await afpClient.closeFork(readRef)
                    guard readBack == payload else {
                        throw ValidationError("Tunneled AFP readback mismatch!")
                    }
                    print("Tunneled AFP write+read verified (\(readBack.count) bytes).")
                }
                try await afpClient.closeVolume(volID)
                await afpClient.disconnect()
                await mux.closeAll()
                await client.close()
            }
        }

        struct WSStatus: AsyncParsableCommand {
            static let configuration = CommandConfiguration(
                commandName: "ws-status",
                abstract: "Connect directly over LAN ws:// or fingerprint-pinned wss:// /ws and query daemon status"
            )
            @OptionGroup var root: AFTCommand
            @Argument(help: "WebSocket URL (e.g. wss://192.168.1.50:8749/ws)") var wsURL: String
            @Option(name: .long, help: "Daemon peer ID (aft1...) for authenticated reconnect") var peer: String?
            @Option(name: .long, help: "Single-use aftadmin1... pairing key (first-time pairing over WSS)") var pair: String?
            @Option(name: .long, help: "Expected SHA-256 TLS certificate fingerprint for pinning") var tlsFingerprint: String?
            @Option(name: .long, help: "Client label shown in Authorized Admin Keys") var label: String = "LAN CLI Client"
            @Option(name: .long, help: "Path to client identity JSON file") var identityPath: String

            func run() async throws {
                root.globalOptions.configureLogging()
                let clientIdentity = try NodeIdentity.loadOrCreate(at: URL(fileURLWithPath: DaemonConfigStore.expandPath(identityPath)))
                let client: RemoteAdminClient
                let ack: AdminHandshakeAck
                if let keyStr = pair, !keyStr.isEmpty {
                    let parsed = try AdminPairingKey.parse(keyStr)
                    (client, ack) = try await LANWebSocketClientConnector.connectAndPair(
                        webSocketURL: wsURL,
                        clientIdentity: clientIdentity,
                        clientLabel: label,
                        pairingKey: parsed,
                        expectedTLSFingerprint: tlsFingerprint
                    )
                } else if let peerID = peer, !peerID.isEmpty {
                    (client, ack) = try await LANWebSocketClientConnector.connectAuthenticated(
                        webSocketURL: wsURL,
                        clientIdentity: clientIdentity,
                        daemonPeerID: peerID,
                        expectedTLSFingerprint: tlsFingerprint
                    )
                } else {
                    throw ValidationError("Pass either --pair <aftadmin1...> or --peer <aft1...>.")
                }
                try await withCleanup({ await client.close() }) {
                    let resp = try await client.call(.getStatus)
                    if case .accepted(let hostName, _, let daemonPeer, let role, _) = ack {
                        print("LAN WSS connected to '\(hostName)' (\(daemonPeer)) as \(role.displayName).")
                    }
                    if case .status(let st) = resp {
                        print("Remote host '\(st.hostName)' (\(st.platform), PID \(st.pid)): \(st.services.count) service(s)")
                    }
                }
            }
        }

        struct MountProxy: AsyncParsableCommand {
            static let configuration = CommandConfiguration(
                commandName: "mount-proxy",
                abstract: "Expose a remote daemon's AFP server on 127.0.0.1 for local macOS Finder FSKit or Linux FUSE 3 mounting"
            )
            @OptionGroup var root: AFTCommand
            @Option(name: .long, help: "Daemon peer ID (aft1...)") var peer: String
            @Option(name: .long, help: "Direct host:port admin endpoint or ws:// / wss:// URL") var endpoint: String
            @Option(name: .long, help: "Expected SHA-256 TLS fingerprint when endpoint is wss://") var tlsFingerprint: String?
            @Option(name: .long, help: "Path to paired client identity JSON file") var identityPath: String
            @Option(name: .long, help: "Remote AFP server host behind the daemon") var afpHost: String = "127.0.0.1"
            @Option(name: .long, help: "Remote AFP server TCP port behind the daemon") var afpPort: UInt16 = 548
            @Option(name: .long, help: "Local loopback port to bind (0 = ephemeral)") var localPort: UInt16 = 0
            @Option(name: .long, help: "Optional volume name to include in the printed afp:// URL") var volume: String?

            func run() async throws {
                root.globalOptions.configureLogging()
                let clientIdentity = try NodeIdentity.loadOrCreate(at: URL(fileURLWithPath: DaemonConfigStore.expandPath(identityPath)))
                let client: RemoteAdminClient
                if endpoint.hasPrefix("ws://") || endpoint.hasPrefix("wss://") {
                    (client, _) = try await LANWebSocketClientConnector.connectAuthenticated(
                        webSocketURL: endpoint,
                        clientIdentity: clientIdentity,
                        daemonPeerID: peer,
                        expectedTLSFingerprint: tlsFingerprint
                    )
                } else {
                    let (host, port) = try parseHostPort(endpoint)
                    (client, _) = try await LocalAdminControlClientConnector.connectAuthenticated(
                        host: host,
                        port: port,
                        clientIdentity: clientIdentity,
                        daemonPeerID: peer
                    )
                }
                let mux = await client.makeBinaryTunnelMultiplexer()
                let forwarder = RemoteAFPMountForwarder(
                    mux: mux,
                    remoteHost: afpHost,
                    remotePort: afpPort,
                    bindHost: "127.0.0.1",
                    localPort: localPort
                )
                let boundPort = try await forwarder.start()
                let url = await forwarder.localMountURL(volume: volume) ?? "afp://127.0.0.1:\(boundPort)"
                print("Remote AFP mount proxy listening at \(url)")
                print("Mount in Finder (macOS FSKit) or Linux FUSE 3: aft afp mount --host 127.0.0.1 --port \(boundPort) --volume <Volume> <mountpoint>")
                print("Press Ctrl-C to stop.")
                fflush(nil)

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
                await forwarder.stop()
                await mux.closeAll()
                await client.close()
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
                let sid = (id?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? parsedKind.rawValue
                let entry = DaemonServiceConfig(id: sid, kind: parsedKind, enabled: !disabled, autoRestart: true, config: svcCfg)
                try await DaemonConfigStore.update(at: url) { cfg in
                    if let idx = cfg.services.firstIndex(where: { $0.id == sid }) {
                        cfg.services[idx] = entry
                    } else {
                        cfg.services.append(entry)
                    }
                }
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
                let sid = id
                try await DaemonConfigStore.update(at: url) { cfg in
                    let before = cfg.services.count
                    cfg.services.removeAll { $0.id == sid }
                    guard cfg.services.count != before else { throw DaemonError.serviceNotFound(sid) }
                }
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
                let sid = id
                try await DaemonConfigStore.update(at: url) { cfg in
                    guard let idx = cfg.services.firstIndex(where: { $0.id == sid }) else {
                        throw DaemonError.serviceNotFound(sid)
                    }
                    cfg.services[idx].enabled = true
                }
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
                let sid = id
                try await DaemonConfigStore.update(at: url) { cfg in
                    guard let idx = cfg.services.firstIndex(where: { $0.id == sid }) else {
                        throw DaemonError.serviceNotFound(sid)
                    }
                    cfg.services[idx].enabled = false
                }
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

private func resolveIdentityURL(explicit: String?, configURL: URL) -> URL {
    if let explicit, !explicit.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        return URL(fileURLWithPath: DaemonConfigStore.expandPath(explicit))
    }
    return configURL.deletingLastPathComponent().appendingPathComponent("daemon-identity.json")
}

private func parseHostPort(_ spec: String) throws -> (String, UInt16) {
    let parts = spec.split(separator: ":")
    guard parts.count == 2, let port = UInt16(parts[1]) else {
        throw ValidationError("Expected host:port endpoint, got '\(spec)'.")
    }
    return (String(parts[0]), port)
}

private func parseHostPortAllowZero(_ spec: String) throws -> (String, UInt16) {
    let trimmed = spec.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.hasPrefix(":"), let port = UInt16(trimmed.dropFirst()) {
        return ("0.0.0.0", port)
    }
    return try parseHostPort(trimmed)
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
