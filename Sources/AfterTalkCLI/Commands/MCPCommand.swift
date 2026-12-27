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
import AfterTalkMCP
import AFPSession
import AppleTalkCore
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

    @Option(name: .long, help: "Comma-separated MCP tool profiles to enable: all, core, services, p2p, mounts, remote, gui")
    var profile: String = "all"

    @Flag(name: .long, help: "Disable mutating tools (writes, deletes, service start/stop, printing, remote events)")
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
    var port: Int = LocalMCPHTTPServer.defaultPort

    @Option(name: .long, help: "Environment variable name holding a Bearer token for --transport http")
    var authTokenEnv: String?

    @Flag(name: .long, help: "Explicitly allow binding --transport http to a non-loopback address (requires --auth-token-env)")
    var allowRemoteHttp: Bool = false

    @Option(name: .long, help: "Optional per-machine command pacing in milliseconds for vintage 68k Macs (default: 0)")
    var pacingMs: Int = 0

    func validate() throws {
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
                guard let envVar = authTokenEnv,
                      let token = ProcessInfo.processInfo.environment[envVar],
                      !token.isEmpty else {
                    throw ValidationError("Non-loopback MCP HTTP requires --auth-token-env pointing to a non-empty Bearer token.")
                }
            }
        }
    }

    func run() async throws {
        // CRITICAL for MCP stdio: logs MUST NEVER be written to stdout.
        // `GlobalOptions.configureLogging()` routes exclusively to stderr or NoOp.
        root.globalOptions.configureLogging()

        let socketPath = socket ?? MCPConfiguration.defaultSocketPath()
        let txMode = transport.lowercased()

        // 1. Auto-attach to running AfterTalkGUI over owner-only Unix domain socket in stdio mode
        if txMode == "stdio" && !standalone {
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

        let config = MCPConfiguration(
            serverName: "AfterTalk",
            serverVersion: "1.0.0",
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
        let backend = StandaloneMCPBackend(configuration: config)

        if txMode == "http" {
            try await runHTTP(backend: backend)
        } else {
            try await runStdio(backend: backend)
        }
    }

    private func runStdio(backend: StandaloneMCPBackend) async throws {
        let (server, eventTask) = await MCPServerFactory.makeServer(
            backend: backend,
            approvalStore: nil,
            transportDescription: "stdio"
        )
        let stdio = StdioTransport()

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
        let token = authTokenEnv.flatMap { ProcessInfo.processInfo.environment[$0] }
        let httpServer = LocalMCPHTTPServer(
            bindHost: bind,
            port: port,
            bearerToken: token,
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
        let banner = "AfterTalk MCP Streamable HTTP server listening on http://\(bind):\(actualPort)/mcp (Ctrl-C to stop)\n"
        if let data = banner.data(using: .utf8) {
            FileHandle.standardError.write(data)
        }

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
                _ = installShutdownHandler(onSignal: resumeOnce)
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
