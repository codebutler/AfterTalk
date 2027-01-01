// MCPCommand.swift
// AfterTalkCLI
//
// `aft mcp` — Official Model Context Protocol (MCP) server for AfterTalk.
// Automatically proxies stdio <-> AfterTalkGUI's owner-only Unix socket when
// AfterTalkGUI is running, or starts a full StandaloneMCPBackend when headless.

import ArgumentParser
import Dispatch
import Foundation
import Logging
import MCP
import AFPServer
import AfterTalkDaemon
import AfterTalkMCP
import AFPSession
import AppleTalkCore
import AppleTalkP2P
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

struct MCPCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "mcp",
        abstract: "Run the AfterTalk Model Context Protocol (MCP) server (auto-connects to the AfterTalk desktop app or runs standalone)"
    )

    @OptionGroup var root: AFTCommand

    @Option(name: .long, help: "Comma-separated MCP tool profiles to enable: all, core, services, p2p, mounts, remote, gui. A list other than all runs standalone instead of attaching to the desktop app")
    var profile: String = "all"

    @Flag(name: .long, help: "Disable mutating tools (writes, deletes, service start/stop, printing, remote events). Runs standalone instead of attaching to the desktop app")
    var readOnly: Bool = false

    @Flag(name: .long, help: "Force standalone headless mode even if the AfterTalk desktop app is running")
    var standalone: Bool = false

    @Flag(name: .long, help: "Fail if the AfterTalk MCP bridge socket is not running (do not fall back to standalone)")
    var requireGui: Bool = false

    @Option(name: .long, help: "Override the Unix domain socket path used to attach to the AfterTalk desktop app")
    var socket: String?

    @Option(name: .long, help: "Default Ethernet interface for AppleTalk operations (e.g. vmenet0, en0)")
    var defaultInterface: String?

    @Option(name: .long, help: "Default transport type (ethertalk, ltoudp, tashtalk, aurp, tcp)")
    var defaultTransport: String?

    @Option(name: .long, help: "MCP transport mode: stdio (default) or http (Streamable HTTP)")
    var transport: String = "stdio"

    @Option(name: .long, help: "Bind host for --transport http (default: 127.0.0.1)")
    var bind: String = "127.0.0.1"

    @Option(name: .long, help: "TCP port for --transport http (default: 8748)")
    var port: UInt16 = UInt16(LocalMCPHTTPServer.defaultPort)

    @Option(name: .long, help: "Environment variable name holding the Bearer token for --transport http (must be set and not empty). Without this option, a new token is generated and printed at each start")
    var authTokenEnv: String?

    @Flag(name: .long, help: "Explicitly allow binding --transport http to a non-loopback address (requires --auth-token-env)")
    var allowRemoteHttp: Bool = false

    @Option(name: .long, help: "Optional per-machine command pacing in milliseconds for vintage 68k Macs (default: 0)")
    var pacingMs: Int = 0

    @Option(name: .long, help: "Tunnel MCP stdio to a paired remote daemon by peer code (aft1...) or host:port")
    var remote: String?

    @Option(name: .long, help: "Pair using a single-use aftadmin1... key and tunnel MCP stdio to the remote daemon. With '-', the key is read from AFTERTALK_ADMIN_KEY, where other users of this computer cannot see it")
    var pair: String?

    @Option(name: .long, help: "Direct host:port endpoint for --remote / --pair (omit to connect over P2P WebRTC)")
    var remoteEndpoint: String?

    @Option(name: .long, help: "Comma-separated Nostr relay URLs for P2P WebRTC signaling")
    var relays: String?

    @Option(name: .long, help: "Custom client identity JSON path for --remote / --pair")
    var identityPath: String?

    /// Whether the caller limits which tools may run. The desktop app applies its own MCP settings to
    /// attached clients and never sees these options, so such a run must not attach to it.
    private var restrictsTools: Bool {
        readOnly || MCPProfile.parseList(profile).profiles != Set(MCPProfile.allCases)
    }

    func validate() throws {
        if restrictsTools {
            if requireGui {
                throw ValidationError("--read-only and --profile cannot be used with --require-gui. Set them in the AfterTalk desktop app (Settings, MCP) instead.")
            }
            if remote != nil || pair != nil {
                throw ValidationError("--read-only and --profile have no effect on a remote daemon. Pair with a read-only admin key instead.")
            }
        }
        if let authTokenEnv, ProcessInfo.processInfo.environment[authTokenEnv]?.isEmpty ?? true {
            throw ValidationError("--auth-token-env names '\(authTokenEnv)', but that environment variable is not set or is empty.")
        }
        if standalone && requireGui {
            throw ValidationError("--standalone and --require-gui cannot be used together.")
        }
        let tx = transport.lowercased()
        guard tx == "stdio" || tx == "http" else {
            throw ValidationError("Invalid --transport '\(transport)'. Expected 'stdio' or 'http'.")
        }
        let (_, invalid) = MCPProfile.parseList(profile)
        if !invalid.isEmpty {
            throw ValidationError("Unknown MCP profile(s): \(invalid.joined(separator: ", ")). Valid profiles: all, core, services, p2p, mounts, remote, gui.")
        }
        if tx == "http" {
            let isLoopback = bind == "127.0.0.1" || bind == "::1" || bind.lowercased() == "localhost"
            if !isLoopback {
                guard allowRemoteHttp else {
                    throw ValidationError("Binding MCP HTTP to non-loopback address '\(bind)' requires --allow-remote-http and --auth-token-env.")
                }
                guard authTokenEnv != nil else {
                    throw ValidationError("Non-loopback MCP HTTP requires --auth-token-env pointing to a non-empty Bearer token.")
                }
            }
        }
    }

    func run() async throws {
        // CRITICAL for MCP stdio: logs MUST NEVER be written to stdout.
        // `GlobalOptions.configureLogging()` routes exclusively to stderr or NoOp.
        root.globalOptions.configureLogging()

        // 0. Remote MCP tunneling (`aft mcp --remote ...` or `aft mcp --pair aftadmin1...`)
        if remote != nil || pair != nil {
            try await runRemoteMCPTunnel()
            return
        }

        let socketPath = socket ?? MCPConfiguration.defaultSocketPath()
        let txMode = transport.lowercased()

        // 1. Auto-attach to running AfterTalkGUI over owner-only Unix domain socket in stdio mode
        if txMode == "stdio" && !standalone && restrictsTools {
            let isAppRunning = await UnixSocketStdioProxy.canConnectAsync(socketPath: socketPath)
            if isAppRunning {
                // stdout carries the MCP protocol, so notes go to stderr.
                FileHandle.standardError.write(Data(
                    "aft mcp: running standalone, not attached to the AfterTalk desktop app, so that --read-only and --profile apply.\n".utf8
                ))
            }
        } else if txMode == "stdio" && !standalone {
            let proxied = try await UnixSocketStdioProxy.runIfAvailable(socketPath: socketPath)
            if proxied {
                return
            }
            if requireGui {
                throw ValidationError(
                    "AfterTalk MCP bridge is not running at '\(socketPath)'. Launch AfterTalk (and enable MCP Server in Settings -> MCP) or omit --require-gui."
                )
            }
        }

        // 2. Build standalone MCP backend
        var (profiles, _) = MCPProfile.parseList(profile)
        // Standalone mode has no GUI window tree unless explicitly requested (will report gui_attached=false).
        if profile.lowercased() == "all" {
            profiles = MCPProfile.defaultStandalone
        }

        var config = MCPConfiguration(
            serverName: "AfterTalk",
            mode: .standalone,
            enabledProfiles: profiles,
            readOnly: readOnly,
            defaultInterface: defaultInterface,
            defaultTransportType: defaultTransport,
            defaultReceiveInterface: root.globalOptions.receiveInterface,
            useXPC: root.globalOptions.mode == .xpc,
            perMachinePacingMilliseconds: max(0, pacingMs),
            socketPath: socketPath
        )
        config.volumeStateDirectory = AFPVolumeStateStore.defaultDirectory
        let backend = StandaloneMCPBackend(configuration: config)

        if txMode == "http" {
            try await runHTTP(backend: backend)
        } else {
            try await runStdio(backend: backend)
        }
    }

    private func runRemoteMCPTunnel() async throws {
        let idURL: URL
        if let customID = identityPath, !customID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            idURL = URL(fileURLWithPath: DaemonConfigStore.expandPath(customID))
        } else {
            idURL = DaemonConfigStore.defaultConfigDirectory().appendingPathComponent("client-identity.json")
        }
        let clientIdentity = try NodeIdentity.loadOrCreate(at: idURL)

        // `--remote` names a peer. With `--pair` the key names the daemon, so it may be the address.
        let isRemoteAnAddress = remote.map { (try? NodeIdentity.parsePeerReference($0)) == nil && $0.contains(":") } ?? false
        if isRemoteAnAddress, pair == nil {
            throw ValidationError(
                "--remote takes the daemon's Peer ID, which proves its identity. Give the address with --remote-endpoint host:port."
            )
        }
        let endpointRaw = remoteEndpoint ?? (isRemoteAnAddress ? remote : nil)

        // Standard input belongs to the MCP client.
        var pairKey: String?
        if let pair { pairKey = try await AdminKeyInput.resolve(pair, readsInput: false) }

        let client: RemoteAdminClient
        if let ep = endpointRaw, !ep.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            // RFC 3986, §3.2: an IPv6 address stands in brackets, as in [fe80::1]:8749.
            guard let url = URLComponents(string: "//" + ep.trimmingCharacters(in: .whitespacesAndNewlines)),
                  let bracketed = url.host, !bracketed.isEmpty, let port = url.port.flatMap(UInt16.init(exactly:)),
                  url.path.isEmpty, url.user == nil else {
                throw ValidationError("Invalid remote endpoint '\(ep)'. Expected host:port or [IPv6 address]:port.")
            }
            let host = bracketed.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            if let pairKey {
                let parsed = try AdminPairingKey.parse(pairKey)
                let (c, _) = try await LocalAdminControlClientConnector.connectAndPair(
                    host: host,
                    port: port,
                    clientIdentity: clientIdentity,
                    clientLabel: "aft mcp",
                    pairingKey: parsed
                )
                client = c
            } else if let peerID = remote {
                let (c, _) = try await LocalAdminControlClientConnector.connectAuthenticated(
                    host: host,
                    port: port,
                    clientIdentity: clientIdentity,
                    daemonPeerID: peerID
                )
                client = c
            } else {
                throw ValidationError("Provide --remote <aft1...> or --pair <aftadmin1...>.")
            }
        } else {
            let relayList = P2PAdminSignalingConfig.resolveRelays(explicit: relays)
            if let pairKey {
                let (c, _) = try await P2PAdminSignalingClient.connectWithPairingKey(
                    adminKey: pairKey,
                    clientIdentity: clientIdentity,
                    clientLabel: "aft mcp",
                    relayURLs: relayList
                )
                client = c
            } else if let peerID = remote {
                let (c, _) = try await P2PAdminSignalingClient.connectAuthenticated(
                    daemonPeerID: peerID,
                    clientIdentity: clientIdentity,
                    relayURLs: relayList
                )
                client = c
            } else {
                throw ValidationError("Provide --remote <aft1...> or --pair <aftadmin1...>.")
            }
        }

        let mux = await client.makeBinaryTunnelMultiplexer()
        let (mcpChannel, _) = try await mux.openChannel(kind: .mcp)
        try await RemoteMCPStdioBridge.run(channel: mcpChannel)
        await mux.closeAll()
        await client.close()
    }

    private func runStdio(backend: StandaloneMCPBackend) async throws {
        let (server, eventTask) = await MCPServerFactory.makeServer(
            backend: backend,
            approvalStore: nil,
            transportDescription: "stdio"
        )
        let stdio = ReplyDrainingTransport(StdioTransport())

        let signalTask = installShutdownHandler {
            Task {
                eventTask.cancel()
                await server.stop()
                await backend.shutdown()
            }
        }
        defer {
            signalTask?.cancel()
            eventTask.cancel()
        }

        try await CLIServerTelemetry.withHeartbeat {
            try await server.start(transport: stdio)
            try? await server.waitUntilFinished()
        }
        await backend.shutdown()
    }

    private func runHTTP(backend: StandaloneMCPBackend) async throws {
        let configuredToken = authTokenEnv.flatMap { ProcessInfo.processInfo.environment[$0] }
        let token = configuredToken ?? LocalMCPHTTPServer.makeBearerToken()
        let httpServer = LocalMCPHTTPServer(
            bindHost: bind,
            port: Int(port),
            bearerToken: token,
            idleTimeout: .seconds(backend.configuration.sessionIdleTimeoutSeconds),
            makeServer: { transportDesc in
                let (srv, _) = await MCPServerFactory.makeServer(
                    backend: backend,
                    approvalStore: nil,
                    transportDescription: transportDesc
                )
                return srv
            }
        )
        try await httpServer.start()
        let actualPort = await httpServer.boundPort
        var banner = "AfterTalk MCP Streamable HTTP server listening on http://\(bind):\(actualPort)/mcp (Ctrl-C to stop)\n"
        if configuredToken == nil {
            banner += "Clients must send this header: Authorization: Bearer \(token)\n"
                + "The token changes at each start. Use --auth-token-env to keep the same one.\n"
        }
        if let data = banner.data(using: .utf8) {
            FileHandle.standardError.write(data)
        }

        // The SIGINT source stops delivering when released, and SIGINT itself is ignored by then.
        nonisolated(unsafe) var interruptSource: (any DispatchSourceSignal)?
        defer { interruptSource?.cancel() }
        await CLIServerTelemetry.withHeartbeat {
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
                interruptSource = installShutdownHandler(onSignal: resumeOnce)
            }
        }

        await httpServer.stop()
        await backend.shutdown()
    }

    private func installShutdownHandler(onSignal: @escaping @Sendable () -> Void) -> (any DispatchSourceSignal)? {
        signal(SIGINT, SIG_IGN)
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global(qos: .utility))
        source.setEventHandler(handler: onSignal)
        source.resume()
        let termSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global(qos: .utility))
        termSource.setEventHandler {
            onSignal()
            termSource.cancel()
        }
        termSource.resume()
        return source
    }
}
