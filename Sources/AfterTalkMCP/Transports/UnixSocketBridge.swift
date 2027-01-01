// UnixSocketBridge.swift
// AfterTalkMCP
//
// Local owner-only (0600) Unix domain socket (AF_UNIX) MCP transport, listener,
// and transparent stdio <-> UDS proxy so `aft mcp` attaches automatically to a
// running AfterTalkGUI instance with zero port/BPF/P2P contention.
//
// Concurrency design:
// All POSIX socket I/O (`accept`, `read`, `send`, `poll`) runs strictly off Swift's
// cooperative thread pool via `DispatchSource.makeReadSource` with `O_NONBLOCK`
// (kqueue on macOS, epoll on Linux) and dedicated non-cooperative `DispatchQueue`s,
// so no Swift cooperative worker thread is ever blocked by a syscall — even on
// low-core hosts (e.g. 3-core macOS CI runners).
//
// Authoritative specifications:
// - Model Context Protocol (2025-11-25 / 2026-07-28), "Transports" (newline-delimited JSON-RPC 2.0)
// - POSIX.1-2017 `socket(AF_UNIX, SOCK_STREAM)`, `bind`, `listen`, `accept`, `connect`, `O_NONBLOCK`

#if !os(WASI)
import Dispatch
public import Foundation
public import Logging
public import MCP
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

/// The program on the other end of `mcp.sock` as the system reports it, and the program that started it.
///
/// MCP approvals are bound to ``approvalKey``, which a client cannot set by what it sends, unlike `clientInfo.name`.
/// Assistants start `aft mcp` themselves, so the program that started it is the assistant. Another program that connects
/// to the socket, or starts `aft mcp` itself, has a key of its own and needs its own approval.
///
/// An interpreter such as `node` or `python3` runs whatever script its command line names, and a command line proves
/// nothing, so it does not tell one assistant from another. Such a peer gets a key of its own for each connection: it is
/// asked for every time, and its approval is neither saved nor given to another connection.
public struct MCPLocalPeer: Sendable, Equatable {
    /// The program connected to the socket, normally `aft`.
    public let executablePath: String
    /// The program that started it, not counting shells and `env` in between: the assistant.
    public let launcherPath: String
    /// Names the approval this program gets.
    public let approvalKey: String

    public init(executablePath: String, launcherPath: String) {
        self.executablePath = executablePath
        self.launcherPath = launcherPath
        if Self.isInterpreter(launcherPath) {
            self.approvalKey = MCPApprovalStore.singleConnectionKeyPrefix + UUID().uuidString
        } else {
            // Any `aft` counts as the same bridge: an AppImage runs it from a new folder each time.
            let bridge = URL(fileURLWithPath: executablePath).lastPathComponent == "aft" ? "aft" : executablePath
            self.approvalKey = "\(launcherPath)\n\(bridge)"
        }
    }

    /// Whether the approval lasts for this connection only, because the launcher does not identify an assistant.
    public var isSingleConnection: Bool { approvalKey.hasPrefix(MCPApprovalStore.singleConnectionKeyPrefix) }

    /// Programs that start another without being the assistant.
    static let passThroughPrograms: Set<String> = ["sh", "bash", "dash", "zsh", "fish", "env"]

    /// Programs that run code named on their command line, by name without a version (`python3.12` is `python`).
    static let interpreters: Set<String> = [
        "node", "nodejs", "bun", "deno", "python", "pypy", "ruby", "perl", "php", "java", "lua", "luajit",
        "osascript", "tclsh", "wish", "pwsh", "uv", "electron",
    ]

    static func isInterpreter(_ path: String) -> Bool {
        var name = Substring(URL(fileURLWithPath: path).lastPathComponent.lowercased())
        if name.hasSuffix(".exe") { name = name.dropLast(4) }
        while let last = name.last, last.isNumber || last == "." || last == "-" { name = name.dropLast() }
        return interpreters.contains(String(name))
    }

    /// The peer of the connected `AF_UNIX` socket `fd`, or `nil` when the system does not say which program it is,
    /// or the program that started it has ended.
    ///
    /// Reads `/proc` on Linux and `libproc` on macOS, so call it off Swift's cooperative thread pool.
    public static func of(socket fd: Int32) -> MCPLocalPeer? {
        guard let pid = peerPID(fd), let executable = executablePath(of: pid) else { return nil }
        var ancestor = parentPID(of: pid)
        // A few levels cover an assistant that starts `aft mcp` through a shell.
        for _ in 0..<8 {
            // Process 1 adopts programs whose parent ended, so it names no assistant.
            guard let current = ancestor, current > 1, let path = executablePath(of: current) else { return nil }
            if !passThroughPrograms.contains(URL(fileURLWithPath: path).lastPathComponent) {
                return MCPLocalPeer(executablePath: executable, launcherPath: path)
            }
            ancestor = parentPID(of: current)
        }
        return nil
    }

    private static func peerPID(_ fd: Int32) -> Int32? {
        #if canImport(Darwin)
        var pid: pid_t = 0
        var length = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &length) == 0, pid > 0 else { return nil }
        return pid
        #elseif canImport(Glibc)
        // `struct ucred`: pid, uid and gid.
        var credentials: (pid_t, uid_t, gid_t) = (0, 0, 0)
        var length = socklen_t(MemoryLayout<(pid_t, uid_t, gid_t)>.size)
        guard getsockopt(fd, SOL_SOCKET, SO_PEERCRED, &credentials, &length) == 0, credentials.0 > 0 else { return nil }
        return credentials.0
        #else
        return nil
        #endif
    }

    private static func executablePath(of pid: Int32) -> String? {
        #if canImport(Darwin)
        // PROC_PIDPATHINFO_MAXSIZE is 4 * MAXPATHLEN.
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(decoding: buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
        #else
        guard let path = try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/\(pid)/exe"),
              !path.isEmpty else { return nil }
        return path
        #endif
    }

    private static func parentPID(of pid: Int32) -> Int32? {
        #if canImport(Darwin)
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return Int32(bitPattern: info.pbi_ppid)
        #else
        // proc(5): "pid (comm) state ppid ...". The name may hold spaces and parentheses, so read after the last ')'.
        guard let stat = try? String(contentsOfFile: "/proc/\(pid)/stat", encoding: .utf8),
              let close = stat.lastIndex(of: ")") else { return nil }
        let fields = stat[stat.index(after: close)...].split(separator: " ")
        guard fields.count > 1 else { return nil }
        return Int32(fields[1])
        #endif
    }
}

/// Thread-safe one-shot file descriptor owner guaranteeing `shutdown` + `close`
/// executes at most once and never races with an active `DispatchSource`.
///
/// The system reuses the number of a closed descriptor. Close it on the queue that writes to it, and
/// check ``isClosed`` there before each write, or bytes meant for one client can reach another.
private final class OwnedSocketFD: @unchecked Sendable {
    let fd: Int32
    private let lock = NSLock()
    private var closed = false

    init(_ fd: Int32) {
        self.fd = fd
    }

    var isClosed: Bool { lock.withLock { closed } }

    func shutdownReadWrite() {
        lock.withLock {
            guard !closed, fd >= 0 else { return }
            #if canImport(Darwin)
            _ = Darwin.shutdown(fd, SHUT_RDWR)
            #elseif canImport(Glibc)
            _ = Glibc.shutdown(fd, Int32(SHUT_RDWR))
            #endif
        }
    }

    func closeOnce() {
        let shouldClose = lock.withLock { () -> Bool in
            guard !closed, fd >= 0 else { return false }
            closed = true
            return true
        }
        guard shouldClose else { return }
        #if canImport(Darwin)
        _ = Darwin.shutdown(fd, SHUT_RDWR)
        _ = Darwin.close(fd)
        #elseif canImport(Glibc)
        _ = Glibc.shutdown(fd, Int32(SHUT_RDWR))
        _ = Glibc.close(fd)
        #endif
    }
}

/// Thread-safe one-shot boolean latch for off-pool Dispatch completion synchronization.
private final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var triggered = false

    func triggerOnce() -> Bool {
        lock.withLock {
            if triggered { return false }
            triggered = true
            return true
        }
    }
}

/// Mutable newline-framing state confined strictly to a `UnixSocketTransport`'s serial I/O queue.
private final class UnixSocketReaderState: @unchecked Sendable {
    var buffer = Data()
    var checkedPreamble = false
    var finished = false
}

/// Official `MCP.Transport` conformance running newline-delimited JSON-RPC 2.0
/// over an accepted or connected POSIX `AF_UNIX` stream socket file descriptor.
///
/// Uses non-blocking `O_NONBLOCK` reads driven by `DispatchSource.makeReadSource`
/// and off-pool serial write dispatch so Swift's cooperative thread pool is never blocked.
public actor UnixSocketTransport: Transport {
    public nonisolated let logger: Logger

    private let fdHandle: OwnedSocketFD
    private let ioQueue: DispatchQueue
    private let writeQueue: DispatchQueue
    private var isConnected = false
    private var isClosed = false
    private var readSource: (any DispatchSourceRead)?
    private let messageStream: AsyncThrowingStream<Data, any Swift.Error>
    private let messageContinuation: AsyncThrowingStream<Data, any Swift.Error>.Continuation
    /// Optional bridge preamble parsed from the first line if the peer is `aft mcp`.
    public private(set) var preamble: MCPBridgePreamble?
    private let onPreamble: (@Sendable (MCPBridgePreamble) -> Void)?
    /// The connected program as the system reported it when the listener accepted it.
    public nonisolated let peer: MCPLocalPeer?

    public init(
        fd: Int32,
        peer: MCPLocalPeer? = nil,
        logger: Logger = Logger(label: "com.codebutler.aftertalk.mcp.uds"),
        onPreamble: (@Sendable (MCPBridgePreamble) -> Void)? = nil
    ) {
        self.fdHandle = OwnedSocketFD(fd)
        self.peer = peer
        self.ioQueue = DispatchQueue(label: "com.codebutler.aftertalk.mcp.uds.read.\(fd)")
        self.writeQueue = DispatchQueue(label: "com.codebutler.aftertalk.mcp.uds.write.\(fd)")
        self.logger = logger
        self.onPreamble = onPreamble
        var cont: AsyncThrowingStream<Data, any Swift.Error>.Continuation!
        self.messageStream = AsyncThrowingStream { cont = $0 }
        self.messageContinuation = cont
    }

    public func connect() async throws {
        guard !isConnected else { throw MCPError.alreadyConnected }
        guard !isClosed else { throw MCPError.connectionClosed }
        isConnected = true

        let socketFD = fdHandle.fd
        #if canImport(Darwin)
        var one: Int32 = 1
        _ = setsockopt(socketFD, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        #endif
        Self.setNonBlocking(socketFD)

        let continuation = messageContinuation
        let preambleHook = onPreamble
        let handle = fdHandle
        let writes = writeQueue
        let state = UnixSocketReaderState()
        let maxLineBytes = 16 * 1024 * 1024

        let source = DispatchSource.makeReadSource(fileDescriptor: socketFD, queue: ioQueue)
        source.setEventHandler { [weak self] in
            guard !state.finished else { return }
            var chunk = [UInt8](repeating: 0, count: 16384)

            while !state.finished {
                let n = Self.posixRead(socketFD, &chunk, chunk.count)
                if n > 0 {
                    state.buffer.append(contentsOf: chunk[0..<n])
                    if state.buffer.count > maxLineBytes {
                        state.finished = true
                        continuation.finish(throwing: MCPError.internalError("Unix socket MCP message exceeded 16 MiB limit"))
                        source.cancel()
                        return
                    }
                    while let newlineIndex = state.buffer.firstIndex(of: 0x0A) {
                        var line = state.buffer.subdata(in: state.buffer.startIndex..<newlineIndex)
                        state.buffer.removeSubrange(state.buffer.startIndex...newlineIndex)
                        if line.last == 0x0D {
                            line.removeLast()
                        }
                        guard !line.isEmpty else { continue }

                        // Intercept optional 1-line bridge preamble from `aft mcp` before passing JSON-RPC to Server.
                        if !state.checkedPreamble {
                            state.checkedPreamble = true
                            if let decoded = try? JSONDecoder().decode(MCPBridgePreamble.self, from: line),
                               decoded.aftertalkBridge == 1 {
                                Task { [weak self] in
                                    await self?.storePreamble(decoded)
                                }
                                preambleHook?(decoded)
                                continue
                            }
                        }
                        continuation.yield(line)
                    }
                } else if n == 0 {
                    state.finished = true
                    continuation.finish()
                    source.cancel()
                    return
                } else {
                    let err = errno
                    if err == EINTR { continue }
                    if err == EAGAIN || err == EWOULDBLOCK {
                        // All currently buffered kernel bytes drained; wait for next readability event.
                        return
                    }
                    state.finished = true
                    if err == EBADF || err == ECONNRESET || err == EPIPE {
                        continuation.finish()
                    } else {
                        continuation.finish(throwing: MCPError.internalError("Unix socket read failed (errno \(err))"))
                    }
                    source.cancel()
                    return
                }
            }
        }
        source.setCancelHandler {
            state.finished = true
            continuation.finish()
            // Ends a write that waits for the client, then closes after it.
            handle.shutdownReadWrite()
            writes.async { handle.closeOnce() }
        }
        readSource = source
        source.resume()
    }

    private func storePreamble(_ value: MCPBridgePreamble) {
        self.preamble = value
    }

    public func disconnect() async {
        guard !isClosed else { return }
        isClosed = true
        isConnected = false
        messageContinuation.finish()
        if let source = readSource {
            readSource = nil
            // Cancel the DispatchSource; its cancel handler safely closes the FD once
            // kqueue/epoll has deregistered it and any in-flight read handler has returned.
            source.cancel()
        } else {
            let handle = fdHandle
            handle.shutdownReadWrite()
            writeQueue.async { handle.closeOnce() }
        }
    }

    public func send(_ data: Data, options: TransportSendOptions) async throws {
        guard isConnected else { throw isClosed ? MCPError.connectionClosed : MCPError.notConnected }
        var framed = data
        framed.append(0x0A)
        let handle = fdHandle
        let payload = framed
        let queue = writeQueue

        // Perform POSIX send on a dedicated non-cooperative serial queue so a full socket buffer
        // never blocks Swift's cooperative executor.
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Swift.Error>) in
            queue.async {
                do {
                    guard !handle.isClosed else { throw MCPError.connectionClosed }
                    try Self.writeAll(fd: handle.fd, data: payload)
                    cont.resume()
                } catch {
                    // Part of the message may be sent. The next one would continue that line, and the client
                    // could read neither. The reader sees the end and closes the socket.
                    handle.shutdownReadWrite()
                    cont.resume(throwing: error)
                }
            }
        }
    }

    public func receive() async -> AsyncThrowingStream<Data, any Swift.Error> {
        messageStream
    }

    // MARK: - POSIX I/O Helpers

    nonisolated static func setNonBlocking(_ fd: Int32) {
        #if canImport(Darwin)
        let flags = Darwin.fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = Darwin.fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }
        #elseif canImport(Glibc)
        let flags = Glibc.fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = Glibc.fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }
        #endif
    }

    private nonisolated static func posixRead(_ fd: Int32, _ buf: UnsafeMutablePointer<UInt8>, _ count: Int) -> Int {
        #if canImport(Darwin)
        return Darwin.read(fd, buf, count)
        #elseif canImport(Glibc)
        return Glibc.read(fd, buf, count)
        #endif
    }

    /// Writes all bytes in `data` to `fd`, waiting via `poll(POLLOUT)` on `EAGAIN`/`EWOULDBLOCK`
    /// when `fd` is non-blocking. Must only be called off Swift's cooperative thread pool.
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
                } else if n < 0 {
                    let err = errno
                    if err == EINTR {
                        continue
                    }
                    if err == EAGAIN || err == EWOULDBLOCK {
                        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                        #if canImport(Darwin)
                        let ready = Darwin.poll(&pfd, 1, 5000)
                        #elseif canImport(Glibc)
                        let ready = Glibc.poll(&pfd, 1, 5000)
                        #endif
                        if ready > 0 {
                            continue
                        }
                        if ready < 0 && errno == EINTR {
                            continue
                        }
                        throw MCPError.connectionClosed
                    }
                    throw MCPError.connectionClosed
                } else {
                    throw MCPError.connectionClosed
                }
            }
        }
    }
}

/// Multi-client owner-only (`0600`) Unix domain socket listener hosted inside `AfterTalkGUI`
/// (and testable standalone with temporary socket paths).
///
/// Uses a non-blocking `O_NONBLOCK` listening socket monitored by `DispatchSource.makeReadSource`
/// on a dedicated serial `DispatchQueue` so `accept()` never consumes a Swift cooperative thread.
public actor UnixSocketListener {
    private let socketPath: String
    private let logger = Logger(label: "com.codebutler.aftertalk.mcp.uds.listener")
    private let acceptQueue = DispatchQueue(label: "com.codebutler.aftertalk.mcp.uds.accept")
    private var acceptSource: (any DispatchSourceRead)?
    private var acceptSourceCancelled = false
    private var listenHandle: OwnedSocketFD?
    private var cancelContinuation: CheckedContinuation<Void, Never>?
    private var clientTasks: [UUID: (task: Task<Void, Never>, transport: UnixSocketTransport)] = [:]
    private var isStarting = false
    private var lifecycleGeneration: UInt64 = 0
    public private(set) var isListening = false

    public init(socketPath: String) {
        self.socketPath = socketPath
    }

    /// Starts listening on `socketPath` and invokes `onClient(transport, description)` for each accepted peer.
    public func start(
        onClient: @escaping @Sendable (UnixSocketTransport, String) async -> Void
    ) async throws {
        guard !isListening, !isStarting else { return }
        isStarting = true
        lifecycleGeneration &+= 1
        let gen = lifecycleGeneration
        defer {
            if lifecycleGeneration == gen {
                isStarting = false
            }
        }

        let url = URL(fileURLWithPath: socketPath)
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )

        // If an old socket file exists, probe whether another live instance owns it
        // off Swift's cooperative thread pool so blocking `connect(2)` never pins a worker.
        if FileManager.default.fileExists(atPath: socketPath) {
            if await UnixSocketStdioProxy.canConnectAsync(socketPath: socketPath) {
                throw AfterTalkMCPError.operationFailed("Another AfterTalk MCP server is already listening at \(socketPath).")
            }
            guard lifecycleGeneration == gen else {
                throw CancellationError()
            }
            try? FileManager.default.removeItem(atPath: socketPath)
        }
        guard lifecycleGeneration == gen else {
            throw CancellationError()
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

        UnixSocketTransport.setNonBlocking(fd)
        let handle = OwnedSocketFD(fd)
        self.listenHandle = handle
        self.acceptSourceCancelled = false
        self.isListening = true
        logger.info("AfterTalk MCP Unix socket listening at \(socketPath)")

        let sockName = URL(fileURLWithPath: socketPath).lastPathComponent
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: acceptQueue)
        source.setEventHandler { [weak self, acceptQueue] in
            // Drain all queued pending connections in non-blocking mode.
            while true {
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
                    if err == EAGAIN || err == EWOULDBLOCK { break }
                    // The client gave up before it was accepted.
                    if err == ECONNABORTED { continue }
                    if err == EBADF || err == EINVAL || err == ENOTSOCK {
                        source.cancel()
                        break
                    }
                    // Out of descriptors or memory, which passes. The connection stays queued and the
                    // source would fire again at once, so pause it. A source must not be released while
                    // suspended; the closure keeps it until then.
                    source.suspend()
                    #if canImport(Darwin)
                    let paused = source
                    #else
                    // Dispatch sources are not marked Sendable on Linux, though they are thread-safe.
                    nonisolated(unsafe) let paused = source
                    #endif
                    acceptQueue.asyncAfter(deadline: .now() + .milliseconds(500)) { paused.resume() }
                    break
                }
                let transport = UnixSocketTransport(fd: clientFD, peer: MCPLocalPeer.of(socket: clientFD))
                let connID = UUID()
                let desc = "Unix socket (\(sockName))"
                Task { [weak self] in
                    await self?.registerClientTask(id: connID, transport: transport, desc: desc, handler: onClient)
                }
            }
        }
        source.setCancelHandler { [weak self] in
            handle.closeOnce()
            Task { [weak self] in
                await self?.notifyAcceptSourceCancelled()
            }
        }
        acceptSource = source
        source.resume()
    }

    private func notifyAcceptSourceCancelled() {
        acceptSourceCancelled = true
        if let cont = cancelContinuation {
            cancelContinuation = nil
            cont.resume()
        }
    }

    private func registerClientTask(
        id: UUID,
        transport: UnixSocketTransport,
        desc: String,
        handler: @escaping @Sendable (UnixSocketTransport, String) async -> Void
    ) {
        guard isListening else {
            Task { await transport.disconnect() }
            return
        }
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
        lifecycleGeneration &+= 1
        isStarting = false
        guard isListening else { return }
        isListening = false
        if let source = acceptSource {
            acceptSource = nil
            if !acceptSourceCancelled {
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    cancelContinuation = cont
                    source.cancel()
                }
            }
        } else {
            listenHandle?.closeOnce()
        }
        listenHandle = nil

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
    /// Connects a client-side `UnixSocketTransport` to a listening `AF_UNIX` socket at `socketPath`
    /// off Swift's cooperative thread pool.
    public static func connectAsync(socketPath: String) async throws -> UnixSocketTransport {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                guard let fd = Self.connectSocket(socketPath: socketPath) else {
                    continuation.resume(
                        throwing: AfterTalkMCPError.operationFailed("Failed to connect to Unix socket at '\(socketPath)'.")
                    )
                    return
                }
                continuation.resume(returning: UnixSocketTransport(fd: fd))
            }
        }
    }

    /// Connects a client-side `UnixSocketTransport` to a listening `AF_UNIX` socket at `socketPath`.
    /// Must only be called off Swift's cooperative thread pool; prefer ``connectAsync(socketPath:)`` from async code.
    public static func connect(socketPath: String) throws -> UnixSocketTransport {
        guard let fd = UnixSocketStdioProxy.connectSocket(socketPath: socketPath) else {
            throw AfterTalkMCPError.operationFailed("Failed to connect to Unix socket at '\(socketPath)'.")
        }
        return UnixSocketTransport(fd: fd)
    }

    /// Returns `true` if a live listener accepts connections at `socketPath`, running
    /// blocking `connect(2)` off Swift's cooperative thread pool.
    public static func canConnectAsync(socketPath: String) async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: Self.canConnect(socketPath: socketPath))
            }
        }
    }

    /// Returns `true` if a live listener accepts connections at `socketPath`.
    /// Must only be called off Swift's cooperative thread pool; prefer ``canConnectAsync(socketPath:)`` from async code.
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
    /// Blocking `connect(2)`, preamble `writeAll`, and both POSIX splice loops run on
    /// dedicated non-cooperative `DispatchQueue`s so Swift's cooperative thread pool is
    /// never occupied by blocking socket or stdio I/O.
    ///
    /// - Returns: `true` if the proxy connected and ran to completion, or `false` if no listener was running.
    public static func runIfAvailable(socketPath: String) async throws -> Bool {
        try await runIfAvailable(socketPath: socketPath, input: STDIN_FILENO, output: STDOUT_FILENO)
    }

    /// ``runIfAvailable(socketPath:)`` with explicit descriptors, which the caller keeps ownership of.
    static func runIfAvailable(socketPath: String, input: Int32, output: Int32) async throws -> Bool {
        let preamble = MCPBridgePreamble(
            pid: ProcessInfo.processInfo.processIdentifier,
            parentProcess: "aft mcp"
        )
        let preambleLine: Data? = (try? JSONEncoder().encode(preamble)).map { data in
            var line = data
            line.append(0x0A)
            return line
        }

        // Perform blocking `connect(2)` and initial preamble `send(2)`/`poll(2)` off the cooperative pool.
        let connectedFD: Int32? = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                guard let fd = Self.connectSocket(socketPath: socketPath) else {
                    continuation.resume(returning: nil)
                    return
                }
                #if canImport(Darwin)
                var one: Int32 = 1
                _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
                #endif
                if let line = preambleLine {
                    try? UnixSocketTransport.writeAll(fd: fd, data: line)
                }
                continuation.resume(returning: fd)
            }
        }

        guard let fd = connectedFD else {
            return false
        }

        let handle = OwnedSocketFD(fd)
        let inQueue = DispatchQueue(label: "com.codebutler.aftertalk.mcp.uds.proxy.in")
        let outQueue = DispatchQueue(label: "com.codebutler.aftertalk.mcp.uds.proxy.out")

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let latch = OnceFlag()
            let replies = OutstandingReplies()
            let finishOnce: @Sendable () -> Void = {
                if latch.triggerOnce() {
                    // Shutdown the socket to immediately unblock the peer splice thread.
                    handle.shutdownReadWrite()
                    continuation.resume()
                }
            }

            // stdin -> socket (off cooperative pool)
            inQueue.async {
                var buf = [UInt8](repeating: 0, count: 16384)
                while true {
                    #if canImport(Darwin)
                    let n = Darwin.read(input, &buf, buf.count)
                    #elseif canImport(Glibc)
                    let n = Glibc.read(input, &buf, buf.count)
                    #endif
                    if n > 0 {
                        do {
                            replies.sent(Data(buf[0..<n]))
                            try UnixSocketTransport.writeAll(fd: fd, data: Data(buf[0..<n]))
                        } catch {
                            break
                        }
                    } else if n == 0 {
                        if replies.endInput() { break }
                        // The reader below finishes once the last reply is through.
                        DispatchQueue.global(qos: .utility).asyncAfter(
                            deadline: .now() + .seconds(OutstandingReplies.drainSeconds),
                            execute: finishOnce
                        )
                        return
                    } else if errno == EINTR {
                        continue
                    } else {
                        break
                    }
                }
                finishOnce()
            }

            // socket -> stdout (off cooperative pool)
            outQueue.async {
                var buf = [UInt8](repeating: 0, count: 16384)
                while true {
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
                                return Darwin.write(output, base.advanced(by: offset), n - offset)
                                #elseif canImport(Glibc)
                                return Glibc.write(output, base.advanced(by: offset), n - offset)
                                #endif
                            }
                            if w > 0 {
                                offset += w
                            } else if w < 0 && errno == EINTR {
                                continue
                            } else {
                                finishOnce()
                                return
                            }
                        }
                        if replies.received(Data(buf[0..<n])) { break }
                    } else if n == 0 {
                        break
                    } else if errno == EINTR {
                        continue
                    } else {
                        break
                    }
                }
                finishOnce()
            }
        }

        // Wait for socket->stdout reader to finish before closing the FD so close() never races read().
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            outQueue.async {
                handle.closeOnce()
                cont.resume()
            }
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
