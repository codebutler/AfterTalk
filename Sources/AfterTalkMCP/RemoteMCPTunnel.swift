// RemoteMCPTunnel.swift
// AfterTalkMCP
//
// Carries standard MCP JSON-RPC 2.0 messages (newline-delimited UTF-8) over an
// ordered, reliable `AfterTalkDaemon.BinaryTunnelChannel` (`.mcp`), powering:
// 1. Daemon-side `MCPTunnelTransport` attached to `MCPServerFactory.makeServer(...)`
//    (enforcing `AdminRole.readOnly` automatically).
// 2. Client-side `aft mcp --remote` stdio <-> `.mcp` tunnel proxy so local AI
//    clients (Claude, Codex, Antigravity, Cursor) control headless remote daemons
//    with zero port forwarding or SSH tunnels.

#if !os(WASI)

public import Foundation
import Dispatch
public import Logging
public import MCP
public import AfterTalkDaemon
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// `MCP.Transport` adapter bridging a single `AfterTalkDaemon.BinaryTunnelChannel`
/// (newline-delimited JSON-RPC 2.0 messages) to `MCP.Server`.
public actor MCPBinaryTunnelTransport: Transport {
    public nonisolated let logger: Logger

    private let channel: BinaryTunnelChannel
    private var receiveStream: AsyncThrowingStream<Data, any Error>
    private var receiveContinuation: AsyncThrowingStream<Data, any Error>.Continuation
    private var pumpTask: Task<Void, Never>?
    private var isConnected = false

    public init(channel: BinaryTunnelChannel, logger: Logger = Logger(label: "com.codebutler.aftertalk.mcp.tunnel")) {
        self.channel = channel
        self.logger = logger
        let (stream, cont) = AsyncThrowingStream.makeStream(of: Data.self)
        self.receiveStream = stream
        self.receiveContinuation = cont
    }

    public func connect() async throws {
        guard !isConnected else { return }
        isConnected = true
        let ch = channel
        let cont = receiveContinuation
        pumpTask = Task {
            var lineBuffer = Data()
            for await chunk in ch.incoming {
                lineBuffer.append(chunk)
                while let nlIdx = lineBuffer.firstIndex(of: 0x0A) {
                    let line = Data(lineBuffer[lineBuffer.startIndex..<nlIdx])
                    lineBuffer.removeSubrange(lineBuffer.startIndex...nlIdx)
                    if !line.isEmpty {
                        cont.yield(line)
                    }
                }
            }
            if !lineBuffer.isEmpty {
                cont.yield(lineBuffer)
            }
            cont.finish()
        }
    }

    public func disconnect() async {
        isConnected = false
        pumpTask?.cancel()
        pumpTask = nil
        receiveContinuation.finish()
        await channel.close()
    }

    public func send(_ data: Data, options: TransportSendOptions) async throws {
        _ = options
        var framed = data
        if framed.last != 0x0A {
            framed.append(0x0A)
        }
        try await channel.send(framed)
    }

    public func receive() async -> AsyncThrowingStream<Data, any Error> {
        receiveStream
    }
}

/// Daemon-side factory handling incoming `.mcp` binary tunnel channels by
/// attaching an isolated `MCP.Server` backed by the daemon's `DaemonSupervisor`.
public enum DaemonMCPTunnelFactory {

    /// Accepts an incoming `.mcp` channel on the daemon, enforcing
    /// `config.remoteManagement.allowMCPTunneling` and mapping `AdminRole.readOnly`
    /// directly onto `MCPConfiguration(readOnly: true)`.
    public static func acceptMCPChannel(
        channel: BinaryTunnelChannel,
        supervisor: DaemonSupervisor,
        config: DaemonConfig,
        role: AdminRole
    ) -> BinaryTunnelOpenAck {
        guard config.remoteManagement.allowMCPTunneling else {
            return BinaryTunnelOpenAck(ok: false, error: "MCP tunneling is disabled on this daemon.")
        }

        let effectiveReadOnly = (role != .admin)
        let mcpConfig = MCPConfiguration(
            serverName: config.hostName,
            serverVersion: "1.0.0",
            mode: .standalone,
            enabledProfiles: MCPProfile.defaultStandalone,
            readOnly: effectiveReadOnly,
            defaultInterface: config.defaultInterface,
            defaultTransportType: config.defaultTransport,
            defaultReceiveInterface: config.defaultReceiveInterface
        )
        let backend = StandaloneMCPBackend(
            configuration: mcpConfig,
            daemonSupervisor: supervisor
        )

        Task {
            let transport = MCPBinaryTunnelTransport(channel: channel)
            let (server, eventTask) = await MCPServerFactory.makeServer(
                backend: backend,
                approvalStore: nil,
                transportDescription: "remote-mcp-tunnel(\(role.rawValue))"
            )
            defer { eventTask.cancel() }
            do {
                try await server.start(transport: transport)
                try? await server.waitUntilFinished()
            } catch {
                await channel.sendError(error.localizedDescription)
            }
            await server.stop()
        }

        return BinaryTunnelOpenAck(
            ok: true,
            metadata: [
                "host_name": .string(config.hostName),
                "read_only": .bool(effectiveReadOnly),
            ]
        )
    }
}

/// Non-blocking stdio <-> `BinaryTunnelChannel` bridge used by `aft mcp --remote`.
///
/// Uses a dedicated non-cooperative `DispatchQueue` for `STDIN`/`STDOUT` POSIX
/// reads/writes so Swift's cooperative thread pool is NEVER blocked.
public enum RemoteMCPStdioBridge {
    private static let stdinQueue = DispatchQueue(label: "com.codebutler.aftertalk.mcp.remote.stdin", qos: .userInitiated)
    private static let stdoutQueue = DispatchQueue(label: "com.codebutler.aftertalk.mcp.remote.stdout", qos: .userInitiated)

    /// Proxies newline-delimited MCP JSON-RPC 2.0 between local `stdin`/`stdout`
    /// and a remote daemon's `.mcp` ``BinaryTunnelChannel`` until EOF or disconnect.
    public static func run(channel: BinaryTunnelChannel) async throws {
        // 1. Remote -> local stdout pump
        let remoteToStdout = Task {
            for await chunk in channel.incoming {
                await writeStdoutNonBlocking(chunk)
            }
        }

        // 2. Local stdin -> remote pump (off cooperative pool)
        let stdinToRemote = Task {
            while !Task.isCancelled {
                let data = await readStdinChunkNonBlocking()
                if data.isEmpty {
                    try? await channel.sendEOF()
                    break
                }
                do {
                    try await channel.send(data)
                } catch {
                    break
                }
            }
        }

        await stdinToRemote.value
        // Give remote a brief window to flush final response before tearing down if stdin closed immediately.
        await remoteToStdout.value
        await channel.close()
    }

    private static func readStdinChunkNonBlocking() async -> Data {
        await withCheckedContinuation { cont in
            stdinQueue.async {
                var buf = [UInt8](repeating: 0, count: 16_384)
                let n = read(STDIN_FILENO, &buf, buf.count)
                if n > 0 {
                    cont.resume(returning: Data(buf[0..<n]))
                } else {
                    cont.resume(returning: Data())
                }
            }
        }
    }

    private static func writeStdoutNonBlocking(_ data: Data) async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            stdoutQueue.async {
                data.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    var written = 0
                    while written < raw.count {
                        let n = write(STDOUT_FILENO, base.advanced(by: written), raw.count - written)
                        if n <= 0 {
                            if errno == EINTR { continue }
                            break
                        }
                        written += n
                    }
                }
                cont.resume()
            }
        }
    }
}

#endif
