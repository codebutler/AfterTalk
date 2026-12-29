// TimbuktuTransport.swift
// TimbuktuProtocol
//
// Unified non-blocking transport abstractions and concrete implementations for
// Farallon / Netopia Timbuktu Pro over:
// 1. Native AppleTalk (ATP single-packet transactions for `0x0023`/`0x0020` discovery & setup;
//    raw unframed ADSP byte streams for Control/Observe/Send; optional raw DDP for legacy `< v9`
//    4-byte mouse datagrams).
// 2. IPv4 / TCP/IP (`#if !os(WASI)`) via SwiftNIO (`DatagramBootstrap` UDP 407/1419 for
//    transactions; `ClientBootstrap` TCP for raw unframed service streams) — zero blocking
//    POSIX I/O on Swift's cooperative thread pool.
// 3. In-memory loopback transport for deterministic unit & integration testing.
//
// Authoritative reverse-engineered specifications:
// - `docs/reverse-engineering/11-timbuktu.md` §2 (AppleTalk & TCP/IP transports)
// - `AppleTalk_Transport_DropIn.pef @ 0x1000a800..0x1000b300` (ATP 4-byte reply quirk, ADSP)
// - `pef_0_Host.TCPIPOTTransport.ppc.pef @ 0x100020b0, 0x1000eb7c, 0x1000f4e4` (UDP 407/1419, TCP)
// - *Inside AppleTalk, Second Edition* (1990), Ch. 9 (ATP Fig. 9-7 p. 9-14) & Ch. 12 (ADSP).

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
import Dispatch
import NIOCore
import NIOPosix
#endif
public import AppleTalkCore
import Logging

private let transportLogger = Logger(label: "com.codebutler.aftertalk.timbuktu.transport")

/// Lightweight WASI-safe lock matching `AppleTalkCore.FrameDeviceLock`.
internal final class TimbuktuLock: @unchecked Sendable {
    #if !os(WASI)
    private let lock = NSLock()
    #endif
    @inline(__always)
    func withLock<T>(_ body: () throws -> T) rethrows -> T {
        #if !os(WASI)
        lock.lock()
        defer { lock.unlock() }
        #endif
        return try body()
    }
}

// MARK: - Transport Protocols

/// Full-duplex raw unframed byte stream carrying a Timbuktu service session (ADSP or TCP).
///
/// Verified in `AppleTalk_Transport_DropIn.pef` and `pef_0_Host.TCPIPOTTransport.ppc.pef`:
/// Timbuktu Pro streams carry zero transport-level framing headers (no ADSP attention messages,
/// no TCP length prefixes).
public protocol TimbuktuStreamTransport: Sendable {
    /// Write `data` to the remote stream.
    func send(_ data: Data) async throws
    /// Read up to `maxBytes` from the remote stream, or return `nil` on clean EOF.
    func receive(maxBytes: Int) async throws -> Data?
    /// Close the stream cleanly and release underlying sockets/channels.
    func close() async
}

/// Optional unreliable datagram channel for legacy `< v9` 4-byte mouse move packets
/// (`pef_2_Host.ScreenSharingHost.ppc.pef @ 0x10004eb4`).
public protocol TimbuktuDatagramTransport: Sendable {
    /// Send a single datagram payload to the host's mouse datagram port/socket.
    func send(_ data: Data) async throws
    /// Release the datagram socket.
    func close() async
}

/// Factory pairing a request/reply transaction channel (ATP or UDP 407/1419) with
/// dynamic stream opening (ADSP socket or TCP port) for a single Timbuktu host.
public protocol TimbuktuTransportProvider: Sendable {
    /// Human-readable description of the target host address (for logs and errors).
    var endpointDescription: String { get }

    /// Execute one Timbuktu transaction (`0x0023 / 0x00`, `0x0023 / 0x07`, or `0x0020 / 0x00`)
    /// with automatic retransmission until a matching reply arrives or `timeout` expires.
    func sendTransaction(_ payload: Data, timeout: Duration) async throws -> Data

    /// Open a raw unframed byte stream (ADSP or TCP) to the dynamic `port` (TCP port or
    /// AppleTalk socket number) returned by the host in `0x0023 / 0x07` or `0x0020 / 0x00`.
    func openStream(port: UInt16, timeout: Duration) async throws -> any TimbuktuStreamTransport
}

// MARK: - Minimal ATP Header Codec (Inside AppleTalk Ch. 9 Fig. 9-7)

/// Single-packet AppleTalk Transaction Protocol (ATP, DDP type `3`) header codec used by
/// `TimbuktuAppleTalkTransportProvider` for `0x0023` / `0x0020` transactions
/// (*Inside AppleTalk, Second Edition*, Ch. 9 Fig. 9-7 p. 9-14).
internal enum TimbuktuATP {
    static let ddpTypeATP: UInt8 = 3
    static let headerSize = 8
    static let funcMask: UInt8 = 0xC0
    static let funcTReq: UInt8 = 0x40
    static let funcTResp: UInt8 = 0x80
    static let flagEOM: UInt8 = 0x10

    /// Encodes a single-response ALO ATP `TReq` carrying a Timbuktu request `payload` (up to 508 B).
    ///
    /// **Verified Wire Layout (`AppleTalk_Transport_DropIn.pef` `FUN_1000b3f4`/`FUN_1000b0c4` +
    /// live System 7.5.5 Timbuktu Pro 3.0 pcap):**
    /// Open Transport `"atp"` maps the first 4 bytes of `TUnitRequest.udata` directly into the
    /// 4-byte ATP header `userBytes` field (`ddp[17..20]`) and bytes `4...` into ATP `data`
    /// (`ddp[21...]`), while `OTSndUReply` (`FUN_1000ac24`) prepends 4 zero bytes so replies
    /// place `00 00 00 00` in `TResp.userBytes` and the full Timbuktu reply in `TResp.data`!
    static func encodeTReq(tid: UInt16, payload: Data) -> Data {
        let userByteCount = min(4, payload.count)
        let dataTail = payload.dropFirst(userByteCount)
        var out = Data(capacity: headerSize + dataTail.count)
        // Control byte: Func=01 (TReq = 0x40), XO=0 (ALO), EOM=0, STS=0, TRel=0
        out.append(funcTReq)
        // Bitmap: bit 0 set -> request up to 1 response packet (seqNum 0)
        out.append(0x01)
        // Transaction ID (big-endian)
        out.append(UInt8((tid >> 8) & 0xFF))
        out.append(UInt8(tid & 0xFF))
        // ATP userBytes (bytes 4..7): first 4 bytes of Timbuktu request (zero-padded if < 4 B)
        for i in 0..<4 {
            if i < userByteCount {
                out.append(payload[payload.startIndex + i])
            } else {
                out.append(0x00)
            }
        }
        // ATP data (bytes 8..): remaining Timbuktu request bytes
        out.append(dataTail)
        return out
    }

    /// Decodes an ATP `TResp` packet, returning `(tid, seqNum, userBytes, data)` if valid.
    static func decodeTResp(_ raw: Data) -> (tid: UInt16, seqNum: UInt8, userBytes: UInt32, data: Data)? {
        guard raw.count >= headerSize else { return nil }
        let base = raw.startIndex
        let control = raw[base]
        guard (control & funcMask) == funcTResp else { return nil }
        let seqNum = raw[base + 1]
        let tid = (UInt16(raw[base + 2]) << 8) | UInt16(raw[base + 3])
        let userBytes = (UInt32(raw[base + 4]) << 24)
            | (UInt32(raw[base + 5]) << 16)
            | (UInt32(raw[base + 6]) << 8)
            | UInt32(raw[base + 7])
        let payload = Data(raw[(base + headerSize)..<raw.endIndex])
        return (tid, seqNum, userBytes, payload)
    }

    /// Normalizes a raw ATP `TResp` payload to handle the Open Transport ATP 4-byte reply quirk
    /// verified in `AppleTalk_Transport_DropIn.pef` (`OT_TTransactionResponder::SendReply @ 0x1000ac24`,
    /// `OT_TTransactionRequester::HandleReply @ 0x1000b15c`).
    ///
    /// On Open Transport ATP, the responder prepends 4 zero bytes in the OT buffer (which correspond
    /// to ATP `userBytes` when using `T_DATA` with `OTATPPacket`, OR may appear as 4 leading zero
    /// bytes in the ATP data body on some OT/Classic versions). If the ATP data body starts with
    /// `00 00 00 00` followed by a valid Timbuktu protocol version (`0x0023`, `0x0024`, `0x0020`),
    /// strip those 4 leading bytes automatically.
    static func normalizeATPReplyPayload(_ payload: Data) -> Data {
        guard payload.count >= 8 else { return payload }
        let b = payload.startIndex
        if payload[b] == 0x00 && payload[b + 1] == 0x00 && payload[b + 2] == 0x00 && payload[b + 3] == 0x00 {
            let ver = (UInt16(payload[b + 4]) << 8) | UInt16(payload[b + 5])
            if ver == TimbuktuConstants.modernProtocolVersion
                || ver == TimbuktuConstants.extendedProtocolVersion
                || ver == TimbuktuConstants.legacyInfoProtocolVersion {
                return Data(payload[(b + 4)..<payload.endIndex])
            }
        }
        return payload
    }
}

// MARK: - AppleTalk Transport Provider (ATP + ADSP)

/// Native AppleTalk transport provider for Timbuktu Pro using:
/// - **ATP** (DDP type `3`) on the host's NBP-advertised `"Timbuktu Host"` socket for
///   `0x0023` / `0x0020` Info Query and Session Setup transactions.
/// - **ADSP** (DDP type `7`, ``ADSPConnection``) on the dynamic AppleTalk socket returned in
///   `0x0023 / 0x07` (or `0x0020 / 0x00`) for raw unframed service streams.
///
/// WASI-compatible: relies solely on `AppleTalkCore` (`AppleTalkNode` / `ADSPConnection`).
public final class TimbuktuAppleTalkTransportProvider: TimbuktuTransportProvider, @unchecked Sendable {
    private let node: AppleTalkNode
    private let hostAddress: AppleTalkAddress
    private let tidLock = TimbuktuLock()
    private var nextTID: UInt16 = UInt16.random(in: 1...UInt16.max)

    public var endpointDescription: String {
        "\(hostAddress.network).\(hostAddress.node).\(hostAddress.socket)"
    }

    /// Creates an AppleTalk transport provider targeting `hostAddress` over `node`.
    public init(node: AppleTalkNode, hostAddress: AppleTalkAddress) {
        self.node = node
        self.hostAddress = hostAddress
    }

    private func allocateTID() -> UInt16 {
        tidLock.withLock {
            let current = nextTID
            nextTID = (current == UInt16.max) ? 1 : current &+ 1
            return current
        }
    }

    public func sendTransaction(_ payload: Data, timeout: Duration) async throws -> Data {
        guard payload.count <= TimbuktuConstants.maxTransactionPayload else {
            throw TimbuktuError.malformedPacket("ATP transaction payload \(payload.count) B exceeds 508 B limit")
        }
        let socket = try await node.openSocket()
        defer { Task { await socket.close() } }

        let tid = allocateTID()
        let treq = TimbuktuATP.encodeTReq(tid: tid, payload: payload)
        let deadline = ContinuousClock.now.advanced(by: timeout)
        let attempts = 4
        let perAttempt = max(Duration.milliseconds(250), timeout / attempts)

        for attempt in 0..<attempts {
            try await socket.sendDDP(
                destination: hostAddress,
                sourceSocket: socket.number,
                protocolType: TimbuktuATP.ddpTypeATP,
                payload: treq
            )
            let attemptDeadline = min(deadline, ContinuousClock.now.advanced(by: perAttempt))
            while ContinuousClock.now < attemptDeadline && !Task.isCancelled {
                let remaining = attemptDeadline - ContinuousClock.now
                guard remaining > .zero else { break }
                let incoming: AppleTalkDatagram?
                do {
                    incoming = try await withThrowingTaskGroup(of: AppleTalkDatagram?.self) { group in
                        group.addTask { try await socket.readDDP() }
                        group.addTask {
                            try await Task.sleep(for: remaining)
                            throw TimbuktuError.timeout("ATP transaction")
                        }
                        defer { group.cancelAll() }
                        return try await group.next() ?? nil
                    }
                } catch TimbuktuError.timeout {
                    break
                }
                guard let dgram = incoming else {
                    try await Task.sleep(for: .milliseconds(2))
                    continue
                }
                guard dgram.protocolType == TimbuktuATP.ddpTypeATP,
                      dgram.destinationSocket == socket.number,
                      dgram.sourceNode == hostAddress.node else {
                    continue
                }
                if hostAddress.network != 0 && dgram.sourceNet != 0 && dgram.sourceNet != hostAddress.network {
                    continue
                }
                guard let tresp = TimbuktuATP.decodeTResp(dgram.payload),
                      tresp.tid == tid,
                      tresp.seqNum == 0 else {
                    continue
                }
                transportLogger.debug("ATP TResp tid=\(tid) userBytes=0x\(String(tresp.userBytes, radix: 16)) dataLen=\(tresp.data.count)")
                return TimbuktuATP.normalizeATPReplyPayload(tresp.data)
            }
            if attempt == attempts - 1 {
                throw TimbuktuError.timeout("ATP transaction to \(endpointDescription)")
            }
        }
        throw TimbuktuError.timeout("ATP transaction to \(endpointDescription)")
    }

    public func openStream(port: UInt16, timeout: Duration) async throws -> any TimbuktuStreamTransport {
        guard port > 0 && port <= 254 else {
            throw TimbuktuError.malformedPacket("Invalid AppleTalk ADSP target socket \(port)")
        }
        let target = AppleTalkAddress(
            network: hostAddress.network,
            node: hostAddress.node,
            socket: UInt8(port)
        )
        let connection = try await withThrowingTaskGroup(of: ADSPConnection.self) { group in
            group.addTask {
                try await ADSPConnection.connect(to: target, using: self.node)
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw TimbuktuError.timeout("ADSP connect to \(target.network).\(target.node).\(target.socket)")
            }
            defer { group.cancelAll() }
            guard let conn = try await group.next() else {
                throw TimbuktuError.sessionClosed
            }
            return conn
        }
        return TimbuktuADSPStream(connection: connection)
    }
}

/// AppleTalk transport provider running over any generic ``AppleTalkDatagramIO``
/// (EtherTalk `LocalAppleTalkService`, LToUDP, TashTalk, AURP, or XPC Helper).
///
/// Used when a full ``AppleTalkNode`` is not available (e.g., LToUDP multicast, TashTalk
/// serial, AURP exterior router tunnel, or sandboxed XPC helper).
public final class TimbuktuAppleTalkIOTransportProvider: TimbuktuTransportProvider, @unchecked Sendable {
    private let io: any AppleTalkDatagramIO
    private let localSocket: UInt8
    private let hostAddress: AppleTalkAddress
    private let tidLock = TimbuktuLock()
    private var nextTID: UInt16 = UInt16.random(in: 1...UInt16.max)

    public var endpointDescription: String {
        "\(hostAddress.network).\(hostAddress.node).\(hostAddress.socket)"
    }

    public init(
        io: any AppleTalkDatagramIO,
        localSocket: UInt8,
        hostAddress: AppleTalkAddress
    ) {
        self.io = io
        self.localSocket = localSocket
        self.hostAddress = hostAddress
    }

    private func allocateTID() -> UInt16 {
        tidLock.withLock {
            let current = nextTID
            nextTID = (current == UInt16.max) ? 1 : current &+ 1
            return current
        }
    }

    public func sendTransaction(_ payload: Data, timeout: Duration) async throws -> Data {
        guard payload.count <= TimbuktuConstants.maxTransactionPayload else {
            throw TimbuktuError.malformedPacket("ATP transaction payload \(payload.count) B exceeds 508 B limit")
        }
        let tid = allocateTID()
        let treq = TimbuktuATP.encodeTReq(tid: tid, payload: payload)
        let deadline = ContinuousClock.now.advanced(by: timeout)
        let attempts = 4
        let perAttempt = max(Duration.milliseconds(250), timeout / attempts)

        for attempt in 0..<attempts {
            try await io.sendDDP(
                destination: hostAddress,
                sourceSocket: localSocket,
                protocolType: TimbuktuATP.ddpTypeATP,
                payload: treq
            )
            let attemptDeadline = min(deadline, ContinuousClock.now.advanced(by: perAttempt))
            while ContinuousClock.now < attemptDeadline && !Task.isCancelled {
                let remaining = attemptDeadline - ContinuousClock.now
                guard remaining > .zero else { break }
                let incoming: AppleTalkDatagram?
                do {
                    incoming = try await withThrowingTaskGroup(of: AppleTalkDatagram?.self) { group in
                        group.addTask { try await self.io.readDDP() }
                        group.addTask {
                            try await Task.sleep(for: remaining)
                            throw TimbuktuError.timeout("ATP transaction")
                        }
                        defer { group.cancelAll() }
                        return try await group.next() ?? nil
                    }
                } catch TimbuktuError.timeout {
                    break
                }
                guard let dgram = incoming else {
                    try await Task.sleep(for: .milliseconds(2))
                    continue
                }
                guard dgram.protocolType == TimbuktuATP.ddpTypeATP,
                      dgram.destinationSocket == localSocket,
                      dgram.sourceNode == hostAddress.node else {
                    continue
                }
                if hostAddress.network != 0 && dgram.sourceNet != 0 && dgram.sourceNet != hostAddress.network {
                    continue
                }
                guard let tresp = TimbuktuATP.decodeTResp(dgram.payload),
                      tresp.tid == tid,
                      tresp.seqNum == 0 else {
                    continue
                }
                return TimbuktuATP.normalizeATPReplyPayload(tresp.data)
            }
            if attempt == attempts - 1 {
                throw TimbuktuError.timeout("ATP transaction to \(endpointDescription)")
            }
        }
        throw TimbuktuError.timeout("ATP transaction to \(endpointDescription)")
    }

    public func openStream(port: UInt16, timeout: Duration) async throws -> any TimbuktuStreamTransport {
        guard port > 0 && port <= 254 else {
            throw TimbuktuError.malformedPacket("Invalid AppleTalk ADSP target socket \(port)")
        }
        let target = AppleTalkAddress(
            network: hostAddress.network,
            node: hostAddress.node,
            socket: UInt8(port)
        )
        let connection = try await withThrowingTaskGroup(of: ADSPConnection.self) { group in
            group.addTask {
                try await ADSPConnection.connect(
                    to: target,
                    over: self.io,
                    localSocket: self.localSocket,
                    closeIOOnTeardown: false
                )
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw TimbuktuError.timeout("ADSP connect to \(target.network).\(target.node).\(target.socket)")
            }
            defer { group.cancelAll() }
            guard let conn = try await group.next() else {
                throw TimbuktuError.sessionClosed
            }
            return conn
        }
        return TimbuktuADSPStream(connection: connection)
    }
}

/// Raw unframed byte stream wrapper over an ``ADSPConnection``.
///
/// Verified in `AppleTalk_Transport_DropIn.pef`: Timbuktu Pro uses ADSP purely as a raw byte
/// stream with `eom = false` and never uses ADSP out-of-band attention messages.
public final class TimbuktuADSPStream: TimbuktuStreamTransport, @unchecked Sendable {
    private let connection: ADSPConnection
    private let maxChunkSize = 4096

    public init(connection: ADSPConnection) {
        self.connection = connection
    }

    public func send(_ data: Data) async throws {
        guard !data.isEmpty else { return }
        if data.count <= maxChunkSize {
            try await connection.send(data, eom: false)
            return
        }
        var offset = data.startIndex
        while offset < data.endIndex {
            let end = min(data.endIndex, offset + maxChunkSize)
            try await connection.send(Data(data[offset..<end]), eom: false)
            offset = end
        }
    }

    public func receive(maxBytes: Int) async throws -> Data? {
        guard let chunk = try await connection.receive(maxBytes: maxBytes) else {
            return nil
        }
        return chunk.data
    }

    public func close() async {
        await connection.close(abort: false)
    }
}

// MARK: - SwiftNIO TCP/IP Transport Provider (Non-WASI, Zero Blocking POSIX I/O)

#if !os(WASI)

/// Inbound async byte-chunk queue shared between SwiftNIO channel handlers and Swift async callers.
///
/// Waiters are keyed by `UUID` and support cooperative task cancellation via
/// `withTaskCancellationHandler` so timing out a `pop()` inside a task group never hangs.
private final class NIOInboundQueue: @unchecked Sendable {
    private let lock = TimbuktuLock()
    private var buffer: [Data] = []
    private var waiters: [(id: UUID, cont: CheckedContinuation<Data?, any Error>)] = []
    private var cancelledIDs: Set<UUID> = []
    private var finished = false
    private var terminalError: (any Error)?

    func push(_ element: Data) {
        let waiter: CheckedContinuation<Data?, any Error>? = lock.withLock {
            guard !finished else { return nil }
            if !waiters.isEmpty {
                return waiters.removeFirst().cont
            }
            buffer.append(element)
            return nil
        }
        waiter?.resume(returning: element)
    }

    func finish(error: (any Error)? = nil) {
        let pending: [CheckedContinuation<Data?, any Error>] = lock.withLock {
            guard !finished else { return [] }
            finished = true
            terminalError = error
            let w = waiters.map(\.cont)
            waiters.removeAll()
            cancelledIDs.removeAll()
            return w
        }
        for waiter in pending {
            if let error {
                waiter.resume(throwing: error)
            } else {
                waiter.resume(returning: nil)
            }
        }
    }

    private func cancelWaiter(id: UUID) {
        let cont: CheckedContinuation<Data?, any Error>? = lock.withLock {
            if let idx = waiters.firstIndex(where: { $0.id == id }) {
                return waiters.remove(at: idx).cont
            }
            // Cancellation arrived before the waiter registered; remember it so
            // registration fails immediately instead of parking indefinitely.
            cancelledIDs.insert(id)
            return nil
        }
        cont?.resume(throwing: CancellationError())
    }

    func pop() async throws -> Data? {
        enum Immediate {
            case value(Data)
            case eof
            case error(any Error)
            case wait
        }
        let immediate: Immediate = lock.withLock {
            if !buffer.isEmpty {
                return .value(buffer.removeFirst())
            }
            if finished {
                if let err = terminalError { return .error(err) }
                return .eof
            }
            return .wait
        }
        switch immediate {
        case .value(let elem): return elem
        case .eof: return nil
        case .error(let err): throw err
        case .wait:
            try Task.checkCancellation()
            let waiterID = UUID()
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { cont in
                    enum PostAction { case resume(Data?), fail(any Error), none }
                    let action: PostAction = lock.withLock {
                        if cancelledIDs.remove(waiterID) != nil {
                            return .fail(CancellationError())
                        }
                        if !buffer.isEmpty {
                            return .resume(buffer.removeFirst())
                        }
                        if finished {
                            if let err = terminalError { return .fail(err) }
                            return .resume(nil)
                        }
                        waiters.append((id: waiterID, cont: cont))
                        return .none
                    }
                    switch action {
                    case .resume(let v): cont.resume(returning: v)
                    case .fail(let e): cont.resume(throwing: e)
                    case .none: break
                    }
                }
            } onCancel: {
                self.cancelWaiter(id: waiterID)
            }
        }
    }
}

/// SwiftNIO UDP channel handler collecting raw datagram payloads for Timbuktu UDP 407/1419,
/// filtering to `expectedRemote` so stray or spoofed packets on the ephemeral port are ignored.
private final class TimbuktuUDPHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = AddressedEnvelope<ByteBuffer>
    private let queue: NIOInboundQueue
    private let expectedRemote: SocketAddress

    init(queue: NIOInboundQueue, expectedRemote: SocketAddress) {
        self.queue = queue
        self.expectedRemote = expectedRemote
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var envelope = unwrapInboundIn(data)
        guard envelope.remoteAddress == expectedRemote else { return }
        if let bytes = envelope.data.readBytes(length: envelope.data.readableBytes) {
            queue.push(Data(bytes))
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        queue.finish(error: error)
        context.close(promise: nil)
    }

    func channelInactive(context: ChannelHandlerContext) {
        queue.finish()
    }
}

/// SwiftNIO TCP channel handler collecting raw stream bytes for Timbuktu TCP service sessions.
private final class TimbuktuTCPHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    private let queue: NIOInboundQueue

    init(queue: NIOInboundQueue) {
        self.queue = queue
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var buf = unwrapInboundIn(data)
        if let bytes = buf.readBytes(length: buf.readableBytes) {
            queue.push(Data(bytes))
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        queue.finish(error: error)
        context.close(promise: nil)
    }

    func channelInactive(context: ChannelHandlerContext) {
        queue.finish()
    }
}

/// Pure SwiftNIO TCP/IP transport provider for Timbuktu Pro (`pef_0_Host.TCPIPOTTransport.ppc.pef`):
/// - Transactions over UDP port `407` (default) or `1419` with zero extra framing header.
/// - Streams over TCP to the dynamic port returned by `0x0023 / 0x07` (or `0x0020 / 0x00`).
///
/// Uses zero blocking POSIX I/O on Swift's cooperative pool.
public final class TimbuktuTCPIPTransportProvider: TimbuktuTransportProvider, @unchecked Sendable {
    public let host: String
    public let udpPort: UInt16

    public var endpointDescription: String {
        "\(host):\(udpPort)"
    }

    public init(host: String, udpPort: UInt16 = TimbuktuConstants.defaultUDPPort) {
        self.host = host
        self.udpPort = udpPort
    }

    public func sendTransaction(_ payload: Data, timeout: Duration) async throws -> Data {
        // Resolve hostname off Swift's cooperative pool BEFORE allocating the EventLoopGroup
        // so blocking `getaddrinfo(3)` never starves cooperative threads and DNS errors never leak `group`.
        let hostToResolve = self.host
        let portToResolve = Int(self.udpPort)
        let remoteAddr: SocketAddress = try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    cont.resume(returning: try SocketAddress.makeAddressResolvingHost(hostToResolve, port: portToResolve))
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
        let bindHost = remoteAddr.protocol == .inet6 ? "::" : "0.0.0.0"
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let queue = NIOInboundQueue()

        let channel: any Channel
        do {
            // Leave SO_REUSEADDR disabled when binding ephemeral port `0` so Linux's
            // `udp_lib_get_port()` guarantees exclusive port ownership across concurrent clients.
            channel = try await DatagramBootstrap(group: group)
                .channelInitializer { ch in
                    ch.pipeline.addHandler(TimbuktuUDPHandler(queue: queue, expectedRemote: remoteAddr))
                }
                .bind(host: bindHost, port: 0)
                .get()
        } catch {
            try? await group.shutdownGracefully()
            throw error
        }

        // Guard teardown with a one-shot lock so `channel.close()` and `group.shutdownGracefully()`
        // execute strictly once. Calling `channel.close().get()` a second time after `group` has
        // already shut down schedules on a dead NIO EventLoop and hangs indefinitely.
        final class TeardownState: @unchecked Sendable {
            let lock = TimbuktuLock()
            var cleanedUp = false
        }
        let teardownState = TeardownState()
        let cleanup: @Sendable () async -> Void = {
            let shouldClean = teardownState.lock.withLock { () -> Bool in
                guard !teardownState.cleanedUp else { return false }
                teardownState.cleanedUp = true
                return true
            }
            guard shouldClean else { return }
            try? await channel.close().get()
            try? await group.shutdownGracefully()
        }

        do {
            let deadline = ContinuousClock.now.advanced(by: timeout)
            let attempts = 3
            let perAttempt = max(Duration.milliseconds(250), timeout / attempts)

            for attempt in 0..<attempts {
                var buf = channel.allocator.buffer(capacity: payload.count)
                buf.writeBytes(payload)
                let envelope = AddressedEnvelope(remoteAddress: remoteAddr, data: buf)
                try await channel.writeAndFlush(envelope).get()

                let attemptDeadline = min(deadline, ContinuousClock.now.advanced(by: perAttempt))
                let remaining = attemptDeadline - ContinuousClock.now
                if remaining > .zero {
                    do {
                        let reply = try await withThrowingTaskGroup(of: Data?.self) { grp in
                            grp.addTask { try await queue.pop() }
                            grp.addTask {
                                try await Task.sleep(for: remaining)
                                throw TimbuktuError.timeout("UDP transaction")
                            }
                            defer { grp.cancelAll() }
                            return try await grp.next() ?? nil
                        }
                        if let reply, !reply.isEmpty {
                            await cleanup()
                            return reply
                        }
                    } catch TimbuktuError.timeout {
                        if attempt == attempts - 1 {
                            throw TimbuktuError.timeout("UDP transaction to \(endpointDescription)")
                        }
                    }
                }
            }
            throw TimbuktuError.timeout("UDP transaction to \(endpointDescription)")
        } catch {
            await cleanup()
            throw error
        }
    }

    public func openStream(port: UInt16, timeout: Duration) async throws -> any TimbuktuStreamTransport {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let queue = NIOInboundQueue()
        let connectNanos = max(
            Int64(1_000_000),
            timeout.components.seconds.multipliedReportingOverflow(by: 1_000_000_000).partialValue
                + timeout.components.attoseconds / 1_000_000_000
        )
        do {
            let channel = try await withThrowingTaskGroup(of: (any Channel).self) { grp in
                grp.addTask {
                    let bootstrap = ClientBootstrap(group: group)
                        .connectTimeout(.nanoseconds(connectNanos))
                        .channelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
                        .channelOption(ChannelOptions.socketOption(.tcp_nodelay), value: 1)
                        .channelInitializer { ch in
                            ch.pipeline.addHandler(TimbuktuTCPHandler(queue: queue))
                        }
                    return try await bootstrap.connect(host: self.host, port: Int(port)).get()
                }
                grp.addTask {
                    try await Task.sleep(for: timeout)
                    throw TimbuktuError.timeout("TCP connect to \(self.host):\(port)")
                }
                defer { grp.cancelAll() }
                guard let ch = try await grp.next() else {
                    throw TimbuktuError.sessionClosed
                }
                return ch
            }
            return TimbuktuTCPStream(group: group, channel: channel, queue: queue)
        } catch {
            try? await group.shutdownGracefully()
            throw error
        }
    }
}

/// Raw unframed SwiftNIO TCP byte stream for Timbuktu Pro over IP.
private final class TimbuktuTCPStream: TimbuktuStreamTransport, @unchecked Sendable {
    private let group: MultiThreadedEventLoopGroup
    private let channel: any Channel
    private let queue: NIOInboundQueue
    private let closeLock = TimbuktuLock()
    private var closed = false
    private var leftover = Data()
    private let leftoverLock = TimbuktuLock()

    init(group: MultiThreadedEventLoopGroup, channel: any Channel, queue: NIOInboundQueue) {
        self.group = group
        self.channel = channel
        self.queue = queue
    }

    func send(_ data: Data) async throws {
        guard !data.isEmpty else { return }
        var buf = channel.allocator.buffer(capacity: data.count)
        buf.writeBytes(data)
        try await channel.writeAndFlush(buf).get()
    }

    func receive(maxBytes: Int) async throws -> Data? {
        let cached: Data? = leftoverLock.withLock {
            guard !leftover.isEmpty else { return nil }
            let n = min(maxBytes, leftover.count)
            let chunk = Data(leftover.prefix(n))
            leftover.removeFirst(n)
            return chunk
        }
        if let cached { return cached }

        guard let incoming = try await queue.pop() else { return nil }
        if incoming.count <= maxBytes {
            return incoming
        }
        let head = Data(incoming.prefix(maxBytes))
        let tail = Data(incoming.dropFirst(maxBytes))
        leftoverLock.withLock {
            leftover.append(tail)
        }
        return head
    }

    func close() async {
        let shouldClose = closeLock.withLock { () -> Bool in
            guard !closed else { return false }
            closed = true
            return true
        }
        guard shouldClose else { return }
        queue.finish()
        try? await channel.close().get()
        try? await group.shutdownGracefully()
    }
}

#endif // !os(WASI)

// MARK: - In-Memory Loopback Stream Pair (Testing & Mock Host)

/// Bidirectional in-memory byte stream pair for deterministic unit & loopback testing
/// with zero sockets, zero timers, cooperative task cancellation, and WASI compatibility.
public final class TimbuktuLoopbackStream: TimbuktuStreamTransport, @unchecked Sendable {
    private final class Pipe: @unchecked Sendable {
        private struct Waiter {
            let id: UUID
            let maxBytes: Int
            let cont: CheckedContinuation<Data?, any Error>
        }

        private let lock = TimbuktuLock()
        private var buffer = Data()
        private var waiters: [Waiter] = []
        private var cancelledIDs: Set<UUID> = []
        private var closed = false

        func write(_ data: Data) {
            guard !data.isEmpty else { return }
            // Slice chunks for queued waiters atomically under the lock so excess bytes
            // never get re-inserted out of order relative to subsequent writes/reads.
            let deliveries: [(CheckedContinuation<Data?, any Error>, Data)] = lock.withLock {
                guard !closed else { return [] }
                var out: [(CheckedContinuation<Data?, any Error>, Data)] = []
                var offset = data.startIndex
                while offset < data.endIndex && !waiters.isEmpty {
                    let w = waiters.removeFirst()
                    let count = min(max(1, w.maxBytes), data.endIndex - offset)
                    let slice = Data(data[offset..<(offset + count)])
                    offset += count
                    out.append((w.cont, slice))
                }
                if offset < data.endIndex {
                    buffer.append(contentsOf: data[offset..<data.endIndex])
                }
                return out
            }
            for (cont, slice) in deliveries {
                cont.resume(returning: slice)
            }
        }

        private func cancelWaiter(id: UUID) {
            let cont: CheckedContinuation<Data?, any Error>? = lock.withLock {
                if let idx = waiters.firstIndex(where: { $0.id == id }) {
                    return waiters.remove(at: idx).cont
                }
                // Cancellation arrived before the waiter registered; mark it so
                // registration resumes immediately instead of deadlocking.
                cancelledIDs.insert(id)
                return nil
            }
            cont?.resume(throwing: CancellationError())
        }

        func read(maxBytes: Int) async throws -> Data? {
            let limit = max(1, maxBytes)
            let immediate: Data?? = lock.withLock {
                if !buffer.isEmpty {
                    let n = min(limit, buffer.count)
                    let chunk = Data(buffer.prefix(n))
                    buffer.removeFirst(n)
                    return .some(chunk)
                }
                if closed {
                    return .some(nil)
                }
                return nil
            }
            if let immediate { return immediate }
            try Task.checkCancellation()
            let waiterID = UUID()
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data?, any Error>) in
                    enum Action { case value(Data?), cancelled, park }
                    let action: Action = lock.withLock {
                        if cancelledIDs.remove(waiterID) != nil {
                            return .cancelled
                        }
                        if !buffer.isEmpty {
                            let n = min(limit, buffer.count)
                            let chunk = Data(buffer.prefix(n))
                            buffer.removeFirst(n)
                            return .value(chunk)
                        }
                        if closed {
                            return .value(nil)
                        }
                        waiters.append(Waiter(id: waiterID, maxBytes: limit, cont: cont))
                        return .park
                    }
                    switch action {
                    case .value(let data): cont.resume(returning: data)
                    case .cancelled: cont.resume(throwing: CancellationError())
                    case .park: break
                    }
                }
            } onCancel: {
                self.cancelWaiter(id: waiterID)
            }
        }

        func close() {
            let pending: [CheckedContinuation<Data?, any Error>] = lock.withLock {
                guard !closed else { return [] }
                closed = true
                let w = waiters.map(\.cont)
                waiters.removeAll()
                cancelledIDs.removeAll()
                return w
            }
            for w in pending { w.resume(returning: nil) }
        }
    }

    private let inbound: Pipe
    private let outbound: Pipe

    private init(inbound: Pipe, outbound: Pipe) {
        self.inbound = inbound
        self.outbound = outbound
    }

    /// Creates a connected `(client, server)` pair of in-memory byte streams.
    public static func makePair() -> (client: TimbuktuLoopbackStream, server: TimbuktuLoopbackStream) {
        let c2s = Pipe()
        let s2c = Pipe()
        return (
            client: TimbuktuLoopbackStream(inbound: s2c, outbound: c2s),
            server: TimbuktuLoopbackStream(inbound: c2s, outbound: s2c)
        )
    }

    public func send(_ data: Data) async throws {
        outbound.write(data)
    }

    public func receive(maxBytes: Int) async throws -> Data? {
        try await inbound.read(maxBytes: maxBytes)
    }

    public func close() async {
        outbound.close()
        inbound.close()
    }
}
