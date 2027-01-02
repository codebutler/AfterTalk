// EmbedStation.swift
// AfterTalkEmbedKit
//
// One AppleTalk station on an embedder's LAN: one port, one node address,
// and every role at once on its own DDP sockets: the node's NBP and echo
// services (2, 4), an AFP server (its listening socket, normally 250), any
// number of NBP lookups (NBP ids on socket 2) and any number of AFP client
// sessions (one dynamic socket each).
//
// Threading: in the wasm module every task runs on the executor the embedder
// pumps (`at_poll`); natively tasks run on a thread pool, so shared state is
// in `state`, behind its lock.

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
public import AFPProtocol
public import AFPServer
import AFPSession
public import AppleTalkCore
import Logging
import Shared
import Utilities

/// What the station needs from its embedder. None of these may call back
/// into the station synchronously: an embedder queues frames and replies and
/// delivers them on a later turn.
public struct EmbedHost: Sendable {
    /// A frame the station transmits onto the LAN.
    public var sendFrame: @Sendable ([UInt8]) -> Void
    /// An event record (`EmbedOp.responseReady`, `EmbedOp.sessionLost`).
    public var event: @Sendable ([UInt8]) -> Void
    /// A volume call record, answered through `EmbedStation.volumeReply`.
    public var volumeCall: @Sendable ([UInt8]) -> Void

    public init(
        sendFrame: @escaping @Sendable ([UInt8]) -> Void,
        event: @escaping @Sendable ([UInt8]) -> Void,
        volumeCall: @escaping @Sendable ([UInt8]) -> Void
    ) {
        self.sendFrame = sendFrame
        self.event = event
        self.volumeCall = volumeCall
    }
}

/// A failure with an embed status and a message for the host.
struct EmbedFailure: Error {
    let status: EmbedStatus
    let message: String
}

/// A computer on the host program's AppleTalk network that serves files and connects to other servers.
public final class EmbedStation: VolumeCalling, Sendable {
    /// Limits and timing of a station.
    public struct Options: Sendable {
        /// ASP tickle interval and session maintenance timeout.
        public var sessionTiming = ASPSessionTiming.standard
        /// Client sessions held at once (each holds one dynamic socket).
        public var maxSessions = 32
        public var node = AppleTalkNode.Limits()
        /// The server's session maintenance (tickles, timeout).
        public var serverTiming = ASPServerTiming.standard
        /// Maximum data-fork bytes `clientRead` returns whole (defaults to `EmbedStation.maxWholeRead` = 16 MiB).
        public var maxWholeRead = EmbedStation.maxWholeRead
        public init() {}
    }

    /// The most entities one discovery keeps: replies are network input, and
    /// anyone on the LAN can send them.
    public static let maxDiscovered = 64
    /// The largest data fork `clientRead` returns whole.
    public static let maxWholeRead = 16 * 1024 * 1024
    /// The longest discovery a host may ask for.
    public static let maxDiscoveryMs: UInt32 = 600_000
    /// The AFP server's listening socket when it is free.
    public static let serverSocket: UInt8 = 250

    private static let logger = Logger(label: "com.codebutler.aftertalk.embed")

    public let mac: [UInt8]
    public let options: Options
    private let device: QueuedFrameDevice
    public let node: AppleTalkNode
    private let host: EmbedHost
    /// Whether the file server runs, with what stops it.
    private enum ServerState {
        case stopped
        case starting
        case running(AFPServerCore, Task<Void, any Error>)
        case stopping(AFPServerCore, Task<Void, any Error>)
    }

    private struct State {
        var server = ServerState.stopped
        var sessions: [UInt32: ClientSession] = [:]
        var nextHandle: UInt32 = 0
        var nextRequestID: UInt32 = 0
        var responses: [UInt32: [UInt8]] = [:]
        var calls: [UInt32: CheckedContinuation<RecordReader, any Error>] = [:]
        var closed = false
        /// Volume calls are refused (the station closed and its server has
        /// drained). Until then a closing station still asks the host.
        var callsClosed = false
        var finished = false
    }

    private let state = Locked(State())
    /// The station closed and everything it had to send went out.
    public var isFinished: Bool { state.withLock { $0.finished } }
    /// Volume call IDs come from one counter for every station in the
    /// process, so a reply for a closing station can never be taken for a
    /// call of the station that replaced it.
    private static let lastCallID = Locked<UInt32>(0)
    private static func nextCallID() -> UInt32 {
        lastCallID.withLock { lastCallID in
            lastCallID = lastCallID == UInt32.max ? 1 : lastCallID + 1
            return lastCallID
        }
    }

    /// How long a stopping server waits for the volume to answer the command
    /// a session has in progress (then the client gets ServerGoingDown), and
    /// again for its forks to close, unless serverStop says otherwise.
    public static let defaultReplyTimeoutMs: UInt32 = 10_000
    /// The longest a serverStop may ask for.
    public static let maxReplyTimeoutMs: UInt32 = 600_000

    public init(mac: [UInt8], host: EmbedHost, options: Options = Options()) {
        self.mac = mac
        self.host = host
        self.options = options
        let device = QueuedFrameDevice { frame in host.sendFrame(Array(frame)) }
        self.device = device
        self.node = AppleTalkNode(device: device, mac: mac, limits: options.node)
    }

    /// Close the station. Every client session ends (no event: the host
    /// closed it) and pending requests fail at once; new requests fail.
    /// Then, asynchronously (on the following polls): each client session
    /// sends its server a CloseSess, and the server stops as serverStop
    /// does without a grace period: each session's command in progress
    /// finishes and its reply goes out (the host still answers volume calls
    /// meanwhile; one it does not answer within the default reply timeout
    /// is answered ServerGoingDown), the session's forks close (awaiting the
    /// host, as long again at most), then CloseSess. Only then do the
    /// remaining volume calls fail and the node and the port close
    /// (`isFinished`). Nothing blocks the embedder.
    public func close() {
        let (open, running): ([ClientSession], ServerState) = state.withLock { state in
            state.closed = true
            defer {
                state.sessions.removeAll()
                state.server = .stopped
            }
            return (Array(state.sessions.values), state.server)
        }
        for session in open { session.end(failing: "the station closed") }
        let core: (AFPServerCore, Task<Void, any Error>)? = switch running {
        case .running(let core, let task), .stopping(let core, let task): (core, task)
        default: nil
        }
        let node = self.node, device = self.device
        Task {
            for session in open {
                let (transport, socket) = session.attached
                await transport?.closeNow()
                socket?.closeNow()
            }
            if let (core, task) = core {
                await core.stop(replyTimeout: .milliseconds(Int64(Self.defaultReplyTimeoutMs)))
                task.cancel()
            }
            let pendingCalls = state.withLock { state in
                state.callsClosed = true
                defer { state.calls.removeAll() }
                return Array(state.calls.values)
            }
            for call in pendingCalls { call.resume(throwing: EmbedFailure(status: .badState, message: "the station closed")) }
            node.close()
            device.close()
            state.withLock { $0.finished = true }
        }
    }

    // MARK: - Host entry points

    /// One frame from the LAN.
    public func receiveFrame(_ frame: [UInt8]) {
        device.deliver(Data(frame))
    }

    /// Start a request. Returns its id (positive), or a negative
    /// `EmbedStatus` when the record cannot be read.
    public func request(_ bytes: [UInt8]) -> Int32 {
        guard let record = EmbedRecord(decoding: bytes) else { return EmbedStatus.malformed.rawValue }
        guard let op = EmbedOp(rawValue: record.op) else { return EmbedStatus.unknownOp.rawValue }
        let id: UInt32 = state.withLock { state in
            state.nextRequestID = state.nextRequestID >= UInt32(Int32.max) ? 1 : state.nextRequestID + 1
            return state.nextRequestID
        }
        Task {
            let (status, payload) = await run(op, RecordReader(record.payload), id: id)
            if status != EmbedStatus.ok.rawValue {
                Self.logger.debug("request \(id) op \(op) failed: \(status) \(String(decoding: payload, as: UTF8.self))")
            }
            let isClosed: Bool = state.withLock { state in
                if !state.closed { state.responses[id] = EmbedRecord(id: id, op: op, status: status, payload: payload).encoded() }
                return state.closed
            }
            if !isClosed { host.event(EmbedRecord(id: id, op: .responseReady, status: status).encoded()) }
        }
        return Int32(id)
    }

    /// The response to request `id`, once; nil until it is ready.
    public func takeResponse(_ id: UInt32) -> [UInt8]? {
        state.withLock { $0.responses.removeValue(forKey: id) }
    }

    /// The host's answer to a volume call. Returns 0, or a negative
    /// `EmbedStatus` when the record is unreadable or answers no call.
    public func volumeReply(_ bytes: [UInt8]) -> Int32 {
        guard let record = EmbedRecord(decoding: bytes) else { return EmbedStatus.malformed.rawValue }
        guard let continuation = state.withLock({ $0.calls.removeValue(forKey: record.id) }) else {
            return EmbedStatus.badState.rawValue
        }
        if record.status == 0 {
            continuation.resume(returning: RecordReader(record.payload))
        } else {
            let message = String(decoding: record.payload, as: UTF8.self)
            continuation.resume(throwing: AFPVolumeError(resultCode: record.status, message: message))
        }
        return 0
    }

    public func callVolume(_ op: EmbedOp, _ payload: [UInt8]) async throws -> RecordReader {
        try await withCheckedThrowingContinuation { continuation in
            let id: UInt32? = state.withLock { state in
                guard !state.callsClosed else { return nil }
                let id = Self.nextCallID()
                state.calls[id] = continuation
                return id
            }
            guard let id else {
                // A closed station still tells the host to close its forks
                // (id 0: nothing awaits the answer); every other call fails.
                if op == .forkClose {
                    host.volumeCall(EmbedRecord(id: 0, op: op, payload: payload).encoded())
                    continuation.resume(returning: RecordReader([]))
                } else {
                    continuation.resume(throwing: EmbedFailure(status: .badState, message: "the station closed"))
                }
                return
            }
            host.volumeCall(EmbedRecord(id: id, op: op, payload: payload).encoded())
        }
    }

    // MARK: - Operations

    private func run(_ op: EmbedOp, _ input: RecordReader, id: UInt32) async -> (Int32, [UInt8]) {
        var input = input
        do {
            switch op {
            case .discover, .serverStart, .serverStop, .serverSessions, .serverMessage, .clientConnect, .clientSessions,
                 .clientServerInfo:
                return (EmbedStatus.ok.rawValue, try await performStationOp(op, &input))
            case .clientLoginGuest, .clientVolumes, .clientOpenVolume, .clientList, .clientRead, .clientWrite,
                 .clientRename, .clientDelete, .clientOpenFork, .clientWriteFork, .clientCloseFork:
                let handle = try input.u32()
                let session = try clientSession(handle)
                let rest = input
                let maxWholeRead = options.maxWholeRead
                return await session.perform(id: id, timeoutSuspects: node) { afp in
                    try await Self.performClientOp(op, rest, on: afp, maxWholeRead: maxWholeRead)
                }
            case _ where EmbedClientOps.handles(op):
                let handle = try input.u32()
                let session = try clientSession(handle)
                let rest = input
                return await session.perform(id: id, timeoutSuspects: node) { afp in try await EmbedClientOps.perform(op, rest, on: afp) }
            case .clientDisconnect:
                try await disconnect(try input.u32())
                return (EmbedStatus.ok.rawValue, [])
            default:
                throw EmbedFailure(status: .unknownOp, message: "op \(op) is not a request")
            }
        } catch {
            return Self.failure(error)
        }
    }

    private func performStationOp(_ op: EmbedOp, _ input: inout RecordReader) async throws -> [UInt8] {
        var output = RecordWriter()
        switch op {
        case .discover:
            let timeout = try input.u32()
            let type = try input.string()
            try await discover(type: type, timeoutMs: timeout, into: &output)
        case .serverStart:
            try await startServer(&input, into: &output)
        case .serverStop:
            // Optional: u32 grace seconds, str message, u32 reply timeout ms.
            let grace = input.remaining >= 4 ? try input.u32() : 0
            let message = input.remaining >= 2 ? try input.string() : ""
            let replyMs = input.remaining >= 4 ? try input.u32() : Self.defaultReplyTimeoutMs
            try await stopServer(
                grace: .seconds(Int64(min(grace, Self.maxGraceSeconds))), message: message,
                replyTimeout: .milliseconds(Int64(min(replyMs, Self.maxReplyTimeoutMs)))
            )
        case .serverSessions:
            try await listServerSessions(into: &output)
        case .serverMessage:
            let message = try input.string()
            guard case .running(let core, _) = state.withLock({ $0.server }) else {
                throw EmbedFailure(status: .badState, message: "no server running")
            }
            output.u16(UInt16(clamping: await core.sendServerMessage(message)))
        case .clientConnect:
            let address = try Self.address(&input)
            // Optional trailing u32 tickle interval ms, u32 session timeout ms (mirroring serverStart)
            // so callers connecting to servers with shortened ASP maintenance timers can match them.
            let timing: ASPSessionTiming
            if input.remaining >= 8 {
                let tickle = Int64(max(250, try input.u32())), timeout = Int64(try input.u32())
                timing = ASPSessionTiming(
                    tickleInterval: .milliseconds(tickle),
                    maintenanceTimeout: .milliseconds(max(timeout, 2 * tickle))
                )
            } else {
                timing = options.sessionTiming
            }
            try await connect(to: address, timing: timing, into: &output)
        case .clientSessions:
            listSessions(into: &output)
        case .clientServerInfo:
            let info = try await serverInfo(at: try Self.address(&input))
            Self.write(info, into: &output)
        default:
            throw EmbedFailure(status: .unknownOp, message: "op \(op) is not a request")
        }
        return output.buffer
    }

    private static func address(_ input: inout RecordReader) throws -> AppleTalkAddress {
        AppleTalkAddress(network: try input.u16(), node: try input.u8(), socket: try input.u8())
    }

    private static func performClientOp(
        _ op: EmbedOp,
        _ input: RecordReader,
        on session: AFPSession,
        maxWholeRead: Int
    ) async throws -> [UInt8] {
        var input = input
        var output = RecordWriter()
        switch op {
        case .clientLoginGuest:
            try await session.loginGuest()
        case .clientVolumes:
            let volumes = try await session.listVolumes()
            let count = UInt16(clamping: volumes.count)
            output.u16(count)
            for volume in volumes.prefix(Int(count)) {
                output.u8(volume.hasPassword ? 1 : 0)
                output.string(volume.name)
            }
        case .clientOpenVolume:
            try await session.openVolume(try input.string())
        case .clientList:
            let path = try input.string()
            let listing = try await session.listDirectory(path.isEmpty ? nil : path)
            let count = UInt16(clamping: listing.items.count)
            output.u16(count)
            for item in listing.items.prefix(Int(count)) {
                output.u8(item.isDirectory ? 1 : 0)
                output.u64(UInt64(max(0, item.dataForkLength)))
                output.u64(UInt64(max(0, item.resourceForkLength)))
                output.string(item.name)
            }
        case .clientRead:
            // A whole data fork in one response: at most 16 MiB (a wasm
            // module must not pull in what a server merely reports);
            // larger files are read with clientForkRead.
            // Only the data fork, through bounded ranged reads with a running
            // total, whatever size the server reports.
            let data = try await EmbedClientOps.readWholeDataFork(try input.string(), limit: maxWholeRead, on: session)
            output.bytes(data)
        case .clientWrite:
            let path = try input.string()
            try await session.upload(Data(input.rest()), to: path)
        case .clientRename:
            let path = try input.string()
            try await session.rename(from: path, to: try input.string())
        case .clientDelete:
            try await session.delete(try input.string())
        case .clientOpenFork:
            let path = try input.string()
            let resourceFork = try input.bool()
            let mode = ForkAccessMode(rawValue: try input.u16())
            output.u16(try await session.openFork(path, resourceFork: resourceFork, accessMode: mode))
        case .clientWriteFork:
            let fork = try input.u16()
            let offset = Int32(bitPattern: try input.u32())
            let end = try await session.writeFork(fork, offset: offset, data: Data(input.rest()))
            output.u32(UInt32(bitPattern: end))
        case .clientCloseFork:
            try await session.closeFork(try input.u16())
        default:
            throw EmbedFailure(status: .unknownOp, message: "op \(op) is not a client op")
        }
        return output.buffer
    }

    // MARK: - Discovery

    /// NBP lookup `=:<type>@*` through the node: this station's own names,
    /// then every reply carrying this lookup's NBP id, until `timeoutMs`.
    private func discover(type: String, timeoutMs: UInt32, into output: inout RecordWriter) async throws {
        // As before: a type longer than NBP's 32 bytes is truncated, and an
        // empty one matches nothing.
        let type = NBPNameMatcher.fitted(type)
        let timeout = Duration.milliseconds(Int64(min(timeoutMs, Self.maxDiscoveryMs)))
        let found: [NBPTuple]
        if type.isEmpty {
            try await Task.sleep(for: timeout)
            found = []
        } else {
            found = try await node.lookup(type: type, timeout: timeout, limit: Self.maxDiscovered)
        }
        output.u16(UInt16(clamping: found.count))
        for tuple in found.prefix(Int(UInt16.max)) {
            output.string(tuple.object)
            output.string(tuple.type)
            output.string(tuple.zone)
            output.u16(tuple.network)
            output.u8(tuple.node)
            output.u8(tuple.socket)
        }
    }

    // MARK: - Server

    private func startServer(_ input: inout RecordReader, into output: inout RecordWriter) async throws {
        let request = try ServerStartRequest(&input, host: self, defaultTiming: options.serverTiming)
        let volumes = request.volumes
        try state.withLock { state in
            guard case .stopped = state.server, !state.closed else {
                throw EmbedFailure(status: .badState, message: "the server is already running")
            }
            state.server = .starting
        }
        do {
            let address = try await node.start()
            // The usual SLS; any free dynamic socket if a session holds it
            // (NBP advertises whichever it is).
            let socket: AppleTalkSocket
            do {
                socket = try await node.openSocket(Self.serverSocket, capacity: 256)
            } catch AppleTalkNodeError.socketInUse {
                socket = try await node.openSocket(nil, capacity: 256)
            }
            var config = AFPServerConfig(
                serverName: request.name, interface: "embed", localNode: address.node, network: address.network,
                supportedUAMs: AFPServerUAM.allNames, allowGuest: request.allowGuest, users: request.users,
                sessionTiming: request.timing
            )
            var access = request.access
            // The volume record's own read-only bit decides for volumes without an access record.
            for volume in volumes where access[volume.volumeID] == nil {
                access[volume.volumeID] = AFPVolumeAccess(guestReadOnly: false)
            }
            config.volumeAccess = access
            let core: AFPServerCore
            do {
                core = try await AFPServerCore(config: config, volumes: volumes, ioFactory: { socket })
                await reportSessions(of: core)
            } catch {
                socket.closeNow()
                throw error
            }
            // Advertise before answering, so a lookup made right after
            // serverStart finds the server (the core registers the same name
            // again as it starts listening; that is a no-op).
            let advertised = NBPNameMatcher.fitted(request.name)
            if !advertised.isEmpty {
                do {
                    try socket.registerNBPName(object: advertised, type: "AFPServer", zone: "*")
                } catch {
                    socket.closeNow()
                    throw error
                }
            }
            let task = Task { try await core.start() }
            let stillWanted: Bool = state.withLock { state in
                guard !state.closed, case .starting = state.server else { return false }
                state.server = .running(core, task)
                return true
            }
            guard stillWanted else {
                task.cancel()
                await core.stop()
                throw EmbedFailure(status: .badState, message: "the station closed")
            }
            output.u16(address.network)
            output.u8(address.node)
        } catch {
            state.withLock { if case .starting = $0.server { $0.server = .stopped } }
            throw error
        }
    }

    /// Tells the host program when a Mac connects to the server or leaves it.
    private func reportSessions(of core: AFPServerCore) async {
        let host = self.host
        await core.setSessionObserver { event in
            var payload = RecordWriter()
            switch event {
            case .opened(let info):
                Self.write(info, into: &payload)
                host.event(EmbedRecord(op: .serverSessionOpened, payload: payload.buffer).encoded())
            case .closed(let id, let reason):
                payload.u32(id)
                payload.u8(reason.rawValue)
                host.event(EmbedRecord(op: .serverSessionClosed, payload: payload.buffer).encoded())
            }
        }
    }

    /// The longest grace period a stop may ask for (AFP minutes: 4094).
    public static let maxGraceSeconds: UInt32 = 4094 * 60

    /// Stop the server: with a grace period, warn every session first. A
    /// second stop during the grace period ends it at once. The server is
    /// "stopped" for new requests as soon as the first stop begins.
    private func stopServer(grace: Duration = .zero, message: String = "", replyTimeout: Duration) async throws {
        let running: (AFPServerCore, Task<Void, any Error>)? = state.withLock { state in
            switch state.server {
            case .running(let core, let task):
                state.server = .stopping(core, task)
                return (core, task)
            case .stopping(let core, let task):
                return (core, task)
            default:
                return nil
            }
        }
        guard let running else { throw EmbedFailure(status: .badState, message: "no server running") }
        await running.0.stop(grace: grace, message: message.isEmpty ? nil : message, replyTimeout: replyTimeout)
        running.1.cancel()
        state.withLock { state in
            if case .stopping(let core, _) = state.server, core === running.0 { state.server = .stopped }
        }
    }

    private func listServerSessions(into output: inout RecordWriter) async throws {
        let core: AFPServerCore? = state.withLock { state in
            switch state.server {
            case .running(let core, _), .stopping(let core, _): return core
            default: return nil
            }
        }
        guard let core else { throw EmbedFailure(status: .badState, message: "no server running") }
        let all = await core.sessions()
        output.u16(UInt16(clamping: all.count))
        for info in all.prefix(Int(UInt16.max)) { Self.write(info, into: &output) }
    }

    /// One server session entry (serverSessions, serverSessionOpened).
    static func write(_ info: AFPServerSessionInfo, into output: inout RecordWriter) {
        output.u32(info.id)
        output.u16(info.client?.network ?? 0)
        output.u8(info.client?.node ?? 0)
        output.u8(info.client?.socket ?? 0)
        output.u8((info.isLoggedIn ? 0x01 : 0) | (info.isGuest ? 0x02 : 0))
        output.string(info.userName)
        output.u16(UInt16(clamping: info.openForks))
        output.u8(UInt8(clamping: info.openVolumes.count))
        info.openVolumes.prefix(255).forEach { output.string($0) }
        output.u64(UInt64(max(0, info.connectedSince.timeIntervalSince1970 * 1000)))
    }

    // MARK: - Client sessions

    private func clientSession(_ handle: UInt32) throws -> ClientSession {
        try state.withLock { state in
            guard let session = state.sessions[handle] else {
                throw EmbedFailure(status: .noSession, message: "no session \(handle)")
            }
            return session
        }
    }

    private func connect(to server: AppleTalkAddress, timing: ASPSessionTiming, into output: inout RecordWriter) async throws {
        let session: ClientSession = try state.withLock { state in
            guard !state.closed else { throw EmbedFailure(status: .badState, message: "the station closed") }
            guard state.sessions.count < options.maxSessions else {
                throw EmbedFailure(status: .badState, message: "too many sessions (\(options.maxSessions))")
            }
            repeat {
                state.nextHandle = state.nextHandle == UInt32(Int32.max) ? 1 : state.nextHandle + 1
            } while state.sessions[state.nextHandle] != nil
            let session = ClientSession(handle: state.nextHandle, server: server)
            state.sessions[state.nextHandle] = session
            return session
        }
        do {
            let socket = try await node.openSocket()
            let transport = AppleTalkTransport(serverSLS: server, socket: socket, timing: timing)
            session.attach(transport: transport, socket: socket)
            let handle = session.handle
            await transport.onSessionLoss { [weak self] loss in self?.sessionLost(handle, loss) }
            await transport.onAttention { [weak self] code in self?.attention(handle, code) }
            try await transport.connect()
            let info = try AFPServerInfo(data: try await transport.getServerStatus())
            let afp = AFPSession(config: AFPSessionConfig(transport: .appleTalk(EtherTalkLink(interface: "embed"))), transport: transport)
            try await afp.connect()
            guard session.open(afp, serverName: info.serverName) else {
                throw EmbedFailure(status: .sessionLost, message: "the session ended while it opened")
            }
            output.u32(handle)
            Self.write(info, into: &output)
        } catch {
            state.withLock { if $0.sessions[session.handle] === session { $0.sessions[session.handle] = nil } }
            session.end(failing: "connect failed")
            // A session already open is closed with the server (close());
            // an OpenSess we gave up on is listened for a little longer, so
            // a late reply's session is closed too. The failure is reported
            // now; the socket goes when that is settled.
            let (transport, socket) = session.attached
            Task {
                await transport?.closeAfterLateReplies()
                socket?.closeNow()
            }
            throw error
        }
    }

    /// Release a handle (also a lost one). The session is closed with the
    /// server if it is still open; pending requests fail.
    private func disconnect(_ handle: UInt32) async throws {
        let session: ClientSession = try state.withLock { state in
            guard let session = state.sessions.removeValue(forKey: handle) else {
                throw EmbedFailure(status: .noSession, message: "no session \(handle)")
            }
            return session
        }
        let afp = session.end(failing: "the session was disconnected")
        if let afp { await afp.disconnect() }
        let (transport, socket) = session.attached
        await transport?.close()
        socket?.closeNow()
    }

    private func sessionLost(_ handle: UInt32, _ loss: ASPSessionLoss) {
        guard let session = state.withLock({ $0.closed ? nil : $0.sessions[handle] }) else { return }
        guard session.markLost() else { return }
        let reason: EmbedSessionLoss = loss == .closedByServer ? .closedByServer : .timedOut
        Self.logger.info("session \(handle) lost: \(loss)")
        var payload = RecordWriter()
        payload.u32(handle)
        payload.u8(reason.rawValue)
        host.event(EmbedRecord(op: .sessionLost, status: EmbedStatus.sessionLost.rawValue, payload: payload.buffer).encoded())
        session.failPending(message: "the session was lost")
        let node = self.node, server = session.server
        Task {
            // Silence: the server's hardware address may be stale.
            if loss == .timedOut { await node.invalidateMapping(for: server) }
            let (transport, socket) = session.attached
            await transport?.close()
            socket?.closeNow()
        }
    }

    /// The server sent an attention on an open session: one event. One for
    /// a session already lost or released is dropped.
    private func attention(_ handle: UInt32, _ code: UInt16) {
        guard let session = state.withLock({ $0.closed ? nil : $0.sessions[handle] }),
              session.snapshot.state == .open else { return }
        Self.logger.info("session \(handle) attention 0x\(String(code, radix: 16))")
        var payload = RecordWriter()
        payload.u32(handle)
        payload.u16(code)
        payload.u16(code & 0x0FFF)
        payload.u8(EmbedAttentionFlags(code: code).rawValue)
        host.event(EmbedRecord(op: .clientAttention, payload: payload.buffer).encoded())
    }

    private func listSessions(into output: inout RecordWriter) {
        let all = state.withLock { Array($0.sessions.values) }.sorted { $0.handle < $1.handle }
        output.u16(UInt16(clamping: all.count))
        for session in all.prefix(Int(UInt16.max)) {
            let snapshot = session.snapshot
            output.u32(session.handle)
            output.u8(snapshot.state.rawValue)
            output.u16(session.server.network)
            output.u8(session.server.node)
            output.u8(session.server.socket)
            output.string(snapshot.name)
        }
    }

    /// FPGetSrvrInfo on a socket of its own, without a session.
    private func serverInfo(at server: AppleTalkAddress) async throws -> AFPServerInfo {
        let socket = try await node.openSocket()
        let transport = AppleTalkTransport(serverSLS: server, socket: socket, timing: options.sessionTiming)
        defer {
            Task {
                await transport.close()
                socket.closeNow()
            }
        }
        try await transport.connect()
        return try AFPServerInfo(data: try await transport.getServerStatus())
    }

    private static func write(_ info: AFPServerInfo, into output: inout RecordWriter) {
        output.string(info.serverName)
        output.string(info.machineType)
        output.u8(UInt8(min(info.afpVersions.count, 255)))
        info.afpVersions.prefix(255).forEach { output.string($0) }
        output.u8(UInt8(min(info.uamList.count, 255)))
        info.uamList.prefix(255).forEach { output.string($0) }
    }

    /// Status and payload for a failed request: AFP result codes pass
    /// through; anything else is `EmbedStatus.failed` with its description.
    static func failure(_ error: any Error) -> (Int32, [UInt8]) {
        switch error {
        case let failure as EmbedFailure:
            return (failure.status.rawValue, Array(failure.message.utf8))
        case let timeout as ATPResponseTimeout:
            return (EmbedStatus.timedOut.rawValue, Array("the server did not answer: \(timeout)".utf8))
        case AFPError.afpError(let code, _):
            return (code, Array("\(error)".utf8))
        case let volumeError as AFPVolumeError:
            return (volumeError.resultCode, Array(volumeError.message.utf8))
        case is RecordError:
            return (EmbedStatus.malformed.rawValue, Array("malformed request".utf8))
        case let nodeError as AppleTalkNodeError:
            let status: EmbedStatus = nodeError == .invalidName ? .malformed : .badState
            return (status.rawValue, Array(nodeError.description.utf8))
        default:
            return (EmbedStatus.failed.rawValue, Array("\(error)".utf8))
        }
    }
}

/// One client session: its socket, transport, AFP session and the requests
/// waiting on it. Requests run one at a time in arrival order; each can be
/// failed early (session lost or released) while its work unwinds.
final class ClientSession: Sendable {
    /// What the list of sessions shows.
    struct Snapshot {
        var state: EmbedSessionState
        var name: String
    }

    let handle: UInt32
    let server: AppleTalkAddress

    private struct State {
        var phase = EmbedSessionState.connecting
        var name = ""
        var afp: AFPSession?
        var transport: AppleTalkTransport?
        var socket: AppleTalkSocket?
        var pending: [UInt32: PendingRequest] = [:]
        /// The newest request. The next one waits for it.
        var tail: Task<Void, Never>?
        var ended: String?
    }

    private let state = Locked(State())

    init(handle: UInt32, server: AppleTalkAddress) {
        self.handle = handle
        self.server = server
    }

    var snapshot: Snapshot { state.withLock { Snapshot(state: $0.phase, name: $0.name) } }
    var attached: (transport: AppleTalkTransport?, socket: AppleTalkSocket?) {
        state.withLock { ($0.transport, $0.socket) }
    }

    func attach(transport: AppleTalkTransport, socket: AppleTalkSocket) {
        state.withLock {
            $0.transport = transport
            $0.socket = socket
        }
    }

    /// Connected; false if the session was lost or released meanwhile.
    func open(_ afp: AFPSession, serverName: String) -> Bool {
        state.withLock { state in
            guard state.phase == .connecting, state.ended == nil else { return false }
            state.afp = afp
            state.name = serverName
            state.phase = .open
            return true
        }
    }

    /// Lost once: true the first time.
    func markLost() -> Bool {
        state.withLock { state in
            guard state.phase != .lost, state.ended == nil else { return false }
            state.phase = .lost
            return true
        }
    }

    func failPending(message: String) {
        let waiting: [PendingRequest] = state.withLock { state in
            defer { state.pending.removeAll() }
            return Array(state.pending.values)
        }
        for request in waiting {
            request.resolve((EmbedStatus.sessionLost.rawValue, Array(message.utf8)))
        }
    }

    /// Released by the host or the station: fail what waits. Returns the AFP
    /// session if it was open (and not lost), for an orderly logout.
    @discardableResult
    func end(failing message: String) -> AFPSession? {
        let (open, waiting): (AFPSession?, [PendingRequest]) = state.withLock { state in
            let wasOpen = state.phase == .open && state.ended == nil
            state.ended = message
            defer { state.pending.removeAll() }
            return (wasOpen ? state.afp : nil, Array(state.pending.values))
        }
        for request in waiting {
            request.resolve((EmbedStatus.sessionLost.rawValue, Array(message.utf8)))
        }
        return open
    }

    /// `perform`, and when the server does not answer (ATP timeout) the
    /// server's hardware address is made suspect on `node`, so the next
    /// send verifies it (it may have moved).
    func perform(
        id: UInt32, timeoutSuspects node: AppleTalkNode, _ body: @escaping @Sendable (AFPSession) async throws -> [UInt8]
    ) async -> (Int32, [UInt8]) {
        let server = self.server
        return await perform(id: id) { afp in
            do {
                return try await body(afp)
            } catch let timeout as ATPResponseTimeout {
                await node.invalidateMapping(for: server)
                throw timeout
            }
        }
    }

    func perform(id: UInt32, _ body: @escaping @Sendable (AFPSession) async throws -> [UInt8]) async -> (Int32, [UInt8]) {
        await withCheckedContinuation { (continuation: CheckedContinuation<(Int32, [UInt8]), Never>) in
            let request = PendingRequest(continuation)
            let refusal: (Int32, String)? = state.withLock { state in
                if state.ended != nil { return (EmbedStatus.noSession.rawValue, "the session was released") }
                switch state.phase {
                case .lost: return (EmbedStatus.sessionLost.rawValue, "the session was lost")
                case .connecting: return (EmbedStatus.badState.rawValue, "the session is still connecting")
                case .open: break
                }
                guard let afp = state.afp else { return (EmbedStatus.badState.rawValue, "no session") }
                state.pending[id] = request
                let previous = state.tail
                state.tail = Task { [weak self] in
                    await previous?.value
                    guard !request.isResolved else { return }
                    let result: (Int32, [UInt8])
                    do {
                        result = (EmbedStatus.ok.rawValue, try await body(afp))
                    } catch {
                        result = EmbedStation.failure(error)
                    }
                    self?.state.withLock { _ = $0.pending.removeValue(forKey: id) }
                    request.resolve(result)
                }
                return nil
            }
            if let refusal { request.resolve((refusal.0, Array(refusal.1.utf8))) }
        }
    }
}

/// A request's continuation, resumed exactly once.
final class PendingRequest: Sendable {
    private let continuation: Locked<CheckedContinuation<(Int32, [UInt8]), Never>?>

    init(_ continuation: CheckedContinuation<(Int32, [UInt8]), Never>) {
        self.continuation = Locked(continuation)
    }

    var isResolved: Bool { continuation.withLock { $0 == nil } }

    func resolve(_ result: (Int32, [UInt8])) {
        let waiting: CheckedContinuation<(Int32, [UInt8]), Never>? = continuation.withLock { continuation in
            defer { continuation = nil }
            return continuation
        }
        waiting?.resume(returning: result)
    }
}

/// The record that starts the file server: its name and volumes, and optionally its users, volume
/// passwords and timing.
private struct ServerStartRequest {
    let name: String
    var volumes: [any AFPServerVolume] = []
    var allowGuest = true
    var users: [AFPServerUser] = []
    var access: [UInt16: AFPVolumeAccess] = [:]
    var timing: ASPServerTiming

    init(_ input: inout RecordReader, host: EmbedStation, defaultTiming: ASPServerTiming) throws {
        // Accepted as before; names are truncated downstream (NBP 32 bytes,
        // the AFP status block 31).
        name = try input.string()
        let count = Int(try input.u16())
        for _ in 0..<count {
            let volumeID = try input.u16()
            let flags = try input.u8()
            volumes.append(HostVolume(
                name: try input.string(), volumeID: volumeID, isReadOnly: flags & 0x01 != 0,
                hostsDesktop: flags & 0x02 != 0, canMove: flags & 0x04 != 0, host: host
            ))
        }
        // The record as first released ends here: guests allowed, no users.
        // Any longer record says everything: guests only if bit 0 is set.
        timing = defaultTiming
        if input.remaining > 0 {
            let options = try input.u16()
            allowGuest = options & 0x0001 != 0
            for _ in 0..<Int(try input.u16()) {
                let user = try input.string()
                let password = try input.bytes(Int(try input.u8()))
                guard !user.isEmpty, user.utf8.count <= 31, password.count <= 8 else {
                    throw EmbedFailure(status: .malformed, message: "a user name is 1-31 bytes, a password at most 8")
                }
                users.append(AFPServerUser(username: user, passwordBytes: password))
            }
            if input.remaining > 0 {
                for _ in 0..<Int(try input.u16()) {
                    let volumeID = try input.u16()
                    let flags = try input.u8()
                    let password = try input.bytes(Int(try input.u8()))
                    guard password.count <= 8 else { throw EmbedFailure(status: .malformed, message: "a volume password is at most 8 bytes") }
                    access[volumeID] = AFPVolumeAccess(
                        guestAllowed: flags & 0x01 == 0, guestReadOnly: flags & 0x02 != 0,
                        password: password.isEmpty ? nil : password
                    )
                }
            }
            // Optional: u32 tickle interval ms, u32 session timeout ms
            // (each at least 1000; the timeout at least twice the interval).
            if input.remaining >= 8 {
                let tickle = Int64(max(1000, try input.u32())), timeout = Int64(try input.u32())
                timing = ASPServerTiming(
                    tickleInterval: .milliseconds(tickle),
                    maintenanceTimeout: .milliseconds(max(timeout, 2 * tickle))
                )
            }
        }
    }
}
