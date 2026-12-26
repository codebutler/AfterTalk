// UnixSocketBridge.swift
// AfterTalkMCP
//
// Local owner-only (0600) Unix domain socket (AF_UNIX) MCP transport, listener,
// and transparent stdio <-> UDS proxy so `aft mcp` attaches automatically to a
// running AfterTalkGUI instance with zero port/BPF/P2P contention.
//
// Authoritative specifications:
// - Model Context Protocol (2025-11-25 / 2026-07-28), "Transports" (newline-delimited JSON-RPC 2.0)
// - POSIX.1-2017 `socket(AF_UNIX, SOCK_STREAM)`, `bind`, `listen`, `accept`, `connect`

#if !os(WASI)
import Foundation
import Logging
import MCP
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Optional 1-line metadata preamble written by `aft mcp` before splicing raw JSON-RPC
/// traffic to `AfterTalkGUI`'s `mcp.sock`, so `MCPActivityScreen` can show the caller's PID/parent.
public struct MCPBridgePreamble: Codable, Equatable, Sendable {
    public let aftertalkBridge: Int
    public let pid: Int32
    public let parentProcess: String

    enum CodingKeys: String, CodingKey {
        case aftertalkBridge = "aftertalk_bridge"
        case pid
        case parentProcess = "parent_process"
    }

    public init(pid: Int32 = ProcessInfo.processInfo.processIdentifier, parentProcess: String = "") {
        self.aftertalkBridge = 1
        self.pid = pid
        self.parentProcess = parentProcess
    }
}

/// Official `MCP.Transport` conformance running newline-delimited JSON-RPC 2.0
/// over an accepted POSIX `AF_UNIX` stream socket file descriptor.
public actor UnixSocketTransport: Transport {
    public nonisolated let logger: Logger

    private let fd: Int32
    private var isConnected = false
    private var isClosed = false
    private var readTask: Task<Void, Never>?
    private let messageStream: AsyncThrowingStream<Data, Swift.Error>
    private let messageContinuation: AsyncThrowingStream<Data, Swift.Error>.Continuation
    /// Optional bridge preamble parsed from the first line if the peer is `aft mcp`.
    public private(set) var preamble: MCPBridgePreamble?
    private let onPreamble: (@Sendable (MCPBridgePreamble) -> Void)?

    public init(
        fd: Int32,
        logger: Logger = Logger(label: "com.codebutler.aftertalk.mcp.uds"),
        onPreamble: (@Sendable (MCPBridgePreamble) -> Void)? = nil
    ) {
        self.fd = fd
        self.logger = logger
        self.onPreamble = onPreamble
        var cont: AsyncThrowingStream<Data, Swift.Error>.Continuation!
        self.messageStream = AsyncThrowingStream { cont = $0 }
        self.messageContinuation = cont
    }

    public func connect() async throws {
        guard !isConnected else { throw MCPError.alreadyConnected }
        guard !isClosed else { throw MCPError.connectionClosed }
        isConnected = true

        #if canImport(Darwin)
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        #endif

        let socketFD = fd
        let continuation = messageContinuation
        let preambleHook = onPreamble

        readTask = Task.detached(priority: .userInitiated) { [weak self] in
            var buffer = Data()
            var chunk = [UInt8](repeating: 0, count: 16384)
            var checkedPreamble = false
            let maxLineBytes = 16 * 1024 * 1024

            while !Task.isCancelled {
                let n = Self.posixRead(socketFD, &chunk, chunk.count)
                if n > 0 {
                    buffer.append(contentsOf: chunk[0..<n])
                    if buffer.count > maxLineBytes {
                        continuation.finish(throwing: MCPError.internalError("Unix socket MCP message exceeded 16 MiB limit"))
                        return
                    }
                    while let newlineIndex = buffer.firstIndex(of: 0x0A) {
                        var line = buffer.subdata(in: buffer.startIndex..<newlineIndex)
                        buffer.removeSubrange(buffer.startIndex...newlineIndex)
                        if line.last == 0x0D {
                            line.removeLast()
                        }
                        guard !line.isEmpty else { continue }

                        // Intercept optional 1-line bridge preamble from `aft mcp` before passing JSON-RPC to Server.
                        if !checkedPreamble {
                            checkedPreamble = true
                            if let decoded = try? JSONDecoder().decode(MCPBridgePreamble.self, from: line),
                               decoded.aftertalkBridge == 1 {
                                await self?.storePreamble(decoded)
                                preambleHook?(decoded)
                                continue
                            }
                        }
                        continuation.yield(line)
                    }
                } else if n == 0 {
                    continuation.finish()
                    return
                } else {
                    let err = errno
                    if err == EINTR { continue }
                    if err == EBADF || err == ECONNRESET || err == EPIPE {
                        continuation.finish()
                    } else {
                        continuation.finish(throwing: MCPError.transportError(POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)))
                    }
                    return
                }
            }
            continuation.finish()
        }
    }

    private func storePreamble(_ value: MCPBridgePreamble) {
        self.preamble = value
    }

    public func disconnect() async {
        guard !isClosed else { return }
        isClosed = true
        isConnected = false
        readTask?.cancel()
        readTask = nil
        #if canImport(Darwin)
        _ = Darwin.shutdown(fd, SHUT_RDWR)
        _ = Darwin.close(fd)
        #elseif canImport(Glibc)
        _ = Glibc.shutdown(fd, Int32(SHUT_RDWR))
        _ = Glibc.close(fd)
        #endif
        messageContinuation.finish()
    }

    public func send(_ data: Data, options: TransportSendOptions) async throws {
        guard isConnected else { throw isClosed ? MCPError.connectionClosed : MCPError.notConnected }
        var framed = data
        framed.append(0x0A)
        try Self.writeAll(fd: fd, data: framed)
    }

    public func receive() async -> AsyncThrowingStream<Data, Swift.Error> {
        messageStream
    }

    // MARK: - POSIX I/O Helpers

    private nonisolated static func posixRead(_ fd: Int32, _ buf: UnsafeMutablePointer<UInt8>, _ count: Int) -> Int {
        #if canImport(Darwin)
        return Darwin.read(fd, buf, count)
        #elseif canImport(Glibc)
        return Glibc.read(fd, buf, count)
        #endif
    }

    nonisolated static func writeAll(fd: Int32, data: Data) throws {
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < raw.count {
                let ptr = base.advanced(by: written)
                let remaining = raw.count - written
                #if canImport(Darwin)
                let n = Darwin.send(fd, ptr, remaining, 0)
                #elseif canImport(Glibc)
                let n = Glibc.send(fd, ptr, remaining, Int32(MSG_NOSIGNAL))
                #endif
                if n > 0 {
                    written += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    throw MCPError.connectionClosed
                }
            }
        }
    }
}

/// Multi-client owner-only (`0600`) Unix domain socket listener hosted inside `AfterTalkGUI`
/// (and testable standalone with temporary socket paths).
public actor UnixSocketListener {
    private let socketPath: String
    private let logger = Logger(label: "com.codebutler.aftertalk.mcp.uds.listener")
    private var listenFD: Int32 = -1
    private var acceptTask: Task<Void, Never>?
    private var clientTasks: [UUID: (task: Task<Void, Never>, transport: UnixSocketTransport)] = [:]
    public private(set) var isListening = false

    public init(socketPath: String) {
        self.socketPath = socketPath
    }

    /// Starts listening on `socketPath` and invokes `onClient(transport, description)` for each accepted peer.
    public func start(
        onClient: @escaping @Sendable (UnixSocketTransport, String) async -> Void
    ) throws {
        guard !isListening else { return }

        let url = URL(fileURLWithPath: socketPath)
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )

        // If an old socket file exists, probe whether another live instance owns it.
        if FileManager.default.fileExists(atPath: socketPath) {
            if UnixSocketStdioProxy.canConnect(socketPath: socketPath) {
                throw AfterTalkMCPError.operationFailed("Another AfterTalk MCP server is already listening at \(socketPath).")
            }
            try? FileManager.default.removeItem(atPath: socketPath)
        }

        #if canImport(Darwin)
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        #elseif canImport(Glibc)
        let fd = Glibc.socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
        #endif
        guard fd >= 0 else {
            throw AfterTalkMCPError.operationFailed("Failed to create AF_UNIX socket (errno \(errno)).")
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxPathLen = MemoryLayout.size(ofValue: addr.sun_path)
        let utf8 = Array(socketPath.utf8)
        guard utf8.count < maxPathLen else {
            Self.closeFD(fd)
            throw AfterTalkMCPError.operationFailed("Unix socket path too long (\(utf8.count) >= \(maxPathLen)): \(socketPath)")
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            for (i, b) in utf8.enumerated() {
                raw[i] = b
            }
            raw[utf8.count] = 0
        }

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                #if canImport(Darwin)
                Darwin.bind(fd, saPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
                #elseif canImport(Glibc)
                Glibc.bind(fd, saPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
                #endif
            }
        }
        guard bindResult == 0 else {
            let err = errno
            Self.closeFD(fd)
            throw AfterTalkMCPError.operationFailed("Failed to bind Unix socket \(socketPath) (errno \(err)).")
        }

        // Enforce owner-only (0600) permissions on the socket file.
        _ = chmod(socketPath, 0o600)

        #if canImport(Darwin)
        let listenResult = Darwin.listen(fd, 16)
        #elseif canImport(Glibc)
        let listenResult = Glibc.listen(fd, 16)
        #endif
        guard listenResult == 0 else {
            let err = errno
            Self.closeFD(fd)
            try? FileManager.default.removeItem(atPath: socketPath)
            throw AfterTalkMCPError.operationFailed("Failed to listen on Unix socket \(socketPath) (errno \(err)).")
        }

        listenFD = fd
        isListening = true
        logger.info("AfterTalk MCP Unix socket listening at \(socketPath)")

        acceptTask = Task.detached(priority: .utility) { [weak self] in
            while !Task.isCancelled {
                var peerAddr = sockaddr_un()
                var peerLen = socklen_t(MemoryLayout<sockaddr_un>.size)
                let clientFD: Int32 = withUnsafeMutablePointer(to: &peerAddr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                        #if canImport(Darwin)
                        return Darwin.accept(fd, saPtr, &peerLen)
                        #elseif canImport(Glibc)
                        return Glibc.accept(fd, saPtr, &peerLen)
                        #endif
                    }
                }
                if clientFD < 0 {
                    let err = errno
                    if err == EINTR { continue }
                    break
                }
                let transport = UnixSocketTransport(fd: clientFD)
                let connID = UUID()
                let desc = "Unix socket (\(URL(fileURLWithPath: self?.socketPath ?? "").lastPathComponent))"
                await self?.registerClientTask(id: connID, transport: transport, desc: desc, handler: onClient)
            }
        }
    }

    private func registerClientTask(
        id: UUID,
        transport: UnixSocketTransport,
        desc: String,
        handler: @escaping @Sendable (UnixSocketTransport, String) async -> Void
    ) {
        let task = Task { [weak self] in
            await handler(transport, desc)
            await self?.removeClientTask(id: id)
        }
        clientTasks[id] = (task, transport)
    }

    private func removeClientTask(id: UUID) {
        clientTasks.removeValue(forKey: id)
    }

    /// Stops listening, closes all connected client sockets, and unlinks `socketPath`.
    public func stop() async {
        guard isListening else { return }
        isListening = false
        acceptTask?.cancel()
        acceptTask = nil
        if listenFD >= 0 {
            #if canImport(Darwin)
            _ = Darwin.shutdown(listenFD, SHUT_RDWR)
            #elseif canImport(Glibc)
            _ = Glibc.shutdown(listenFD, Int32(SHUT_RDWR))
            #endif
            Self.closeFD(listenFD)
            listenFD = -1
        }
        let active = Array(clientTasks.values)
        clientTasks.removeAll()
        for entry in active {
            await entry.transport.disconnect()
            entry.task.cancel()
        }
        try? FileManager.default.removeItem(atPath: socketPath)
    }

    private nonisolated static func closeFD(_ fd: Int32) {
        #if canImport(Darwin)
        _ = Darwin.close(fd)
        #elseif canImport(Glibc)
        _ = Glibc.close(fd)
        #endif
    }
}

/// Transparent `stdin`/`stdout` ↔ `AF_UNIX` socket byte proxy used by `aft mcp`
/// when attaching to an already-running `AfterTalkGUI` instance.
public enum UnixSocketStdioProxy {
    /// Connects a client-side `UnixSocketTransport` to a listening `AF_UNIX` socket at `socketPath`.
    public static func connect(socketPath: String) throws -> UnixSocketTransport {
        guard let fd = UnixSocketStdioProxy.connectSocket(socketPath: socketPath) else {
            throw AfterTalkMCPError.operationFailed("Failed to connect to Unix socket at '\(socketPath)'.")
        }
        return UnixSocketTransport(fd: fd)
    }

    /// Returns `true` if a live listener accepts connections at `socketPath`.
    public static func canConnect(socketPath: String) -> Bool {
        guard let fd = connectSocket(socketPath: socketPath) else { return false }
        #if canImport(Darwin)
        _ = Darwin.close(fd)
        #elseif canImport(Glibc)
        _ = Glibc.close(fd)
        #endif
        return true
    }

    /// Connects to `socketPath`, sends the 1-line bridge preamble, and splices
    /// `stdin` ↔ `socket` ↔ `stdout` until either side closes.
    ///
    /// - Returns: `true` if the proxy connected and ran to completion, or `false` if no listener was running.
    public static func runIfAvailable(socketPath: String) async throws -> Bool {
        guard let fd = connectSocket(socketPath: socketPath) else {
            return false
        }

        #if canImport(Darwin)
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        #endif

        // Send 1-line metadata preamble so AfterTalkGUI can identify this bridge process.
        let preamble = MCPBridgePreamble(
            pid: ProcessInfo.processInfo.processIdentifier,
            parentProcess: "aft mcp"
        )
        if let preambleData = try? JSONEncoder().encode(preamble) {
            var line = preambleData
            line.append(0x0A)
            try? UnixSocketTransport.writeAll(fd: fd, data: line)
        }

        await withTaskGroup(of: Void.self) { group in
            // stdin -> socket
            group.addTask {
                var buf = [UInt8](repeating: 0, count: 16384)
                while !Task.isCancelled {
                    #if canImport(Darwin)
                    let n = Darwin.read(STDIN_FILENO, &buf, buf.count)
                    #elseif canImport(Glibc)
                    let n = Glibc.read(STDIN_FILENO, &buf, buf.count)
                    #endif
                    if n > 0 {
                        do {
                            try UnixSocketTransport.writeAll(fd: fd, data: Data(buf[0..<n]))
                        } catch {
                            break
                        }
                    } else if n == 0 {
                        #if canImport(Darwin)
                        _ = Darwin.shutdown(fd, SHUT_WR)
                        #elseif canImport(Glibc)
                        _ = Glibc.shutdown(fd, Int32(SHUT_WR))
                        #endif
                        break
                    } else if errno == EINTR {
                        continue
                    } else {
                        break
                    }
                }
            }

            // socket -> stdout
            group.addTask {
                var buf = [UInt8](repeating: 0, count: 16384)
                while !Task.isCancelled {
                    #if canImport(Darwin)
                    let n = Darwin.read(fd, &buf, buf.count)
                    #elseif canImport(Glibc)
                    let n = Glibc.read(fd, &buf, buf.count)
                    #endif
                    if n > 0 {
                        var offset = 0
                        while offset < n {
                            let w = buf.withUnsafeBytes { raw -> Int in
                                guard let base = raw.baseAddress else { return -1 }
                                #if canImport(Darwin)
                                return Darwin.write(STDOUT_FILENO, base.advanced(by: offset), n - offset)
                                #elseif canImport(Glibc)
                                return Glibc.write(STDOUT_FILENO, base.advanced(by: offset), n - offset)
                                #endif
                            }
                            if w > 0 {
                                offset += w
                            } else if w < 0 && errno == EINTR {
                                continue
                            } else {
                                return
                            }
                        }
                    } else if n == 0 {
                        break
                    } else if errno == EINTR {
                        continue
                    } else {
                        break
                    }
                }
            }

            // Wait for either direction to finish, then tear down.
            await group.next()
            #if canImport(Darwin)
            _ = Darwin.shutdown(fd, SHUT_RDWR)
            _ = Darwin.close(fd)
            #elseif canImport(Glibc)
            _ = Glibc.shutdown(fd, Int32(SHUT_RDWR))
            _ = Glibc.close(fd)
            #endif
            group.cancelAll()
        }
        return true
    }

    private static func connectSocket(socketPath: String) -> Int32? {
        #if canImport(Darwin)
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        #elseif canImport(Glibc)
        let fd = Glibc.socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
        #endif
        guard fd >= 0 else { return nil }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxPathLen = MemoryLayout.size(ofValue: addr.sun_path)
        let utf8 = Array(socketPath.utf8)
        guard utf8.count < maxPathLen else {
            #if canImport(Darwin)
            _ = Darwin.close(fd)
            #elseif canImport(Glibc)
            _ = Glibc.close(fd)
            #endif
            return nil
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            for (i, b) in utf8.enumerated() {
                raw[i] = b
            }
            raw[utf8.count] = 0
        }

        let res = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                #if canImport(Darwin)
                Darwin.connect(fd, saPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
                #elseif canImport(Glibc)
                Glibc.connect(fd, saPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
                #endif
            }
        }
        guard res == 0 else {
            #if canImport(Darwin)
            _ = Darwin.close(fd)
            #elseif canImport(Glibc)
            _ = Glibc.close(fd)
            #endif
            return nil
        }
        return fd
    }
}
#endif
