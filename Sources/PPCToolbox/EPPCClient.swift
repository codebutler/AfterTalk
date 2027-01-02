// EPPCClient.swift
// PPCToolbox
//
// Program Linking over TCP (`eppc://`, port 3031), as Mac OS 9 has it: the connection and the client.
//
// Authoritative references:
// - Mac OS 9.2.2 `System` -> `nlib` ID `-20987` (`PPCToolbox` PEF):
//   `FUN_10006b54`/`6c20` symmetric `'PPCT'` handshake, `FUN_10008288` two-message
//   `'LPRT'`/`'LRSP'`, `FUN_10009044`/`9304` 12-byte `PPCWrite`/`PPCRead`,
//   `FUN_100073fc`/`28c8` direct `PPCEnd` close, `FUN_100029fc`/`2df0` mandatory
//   20-byte COBS-ZPE trailer, `FUN_1000c41c @ 0x1000c4a0` 16-byte-inner HMAC-SHA1.

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
import NIOCore
import NIOPosix
#endif
import AppleTalkCore
import Utilities

// MARK: - Mac OS 9 EPPC Byte Stream & Client (TCP Port 3031)

/// Bidirectional raw TCP byte stream carrying Mac OS 9 `eppc://` (TCP port 3031) frames.
///
/// Implemented on native macOS/Linux via SwiftNIO (`NIOPosix`) and on browser WebAssembly via
/// `WASIVNetTCPConnection`, allowing ``EPPCClient`` to share one verified `'PPCT'` / COBS-ZPE /
/// PBKDF2-DES / chained-HMAC-SHA1 protocol implementation across all platforms
/// (`docs/reverse-engineering/04-ppc-eppc.md` §2).
public protocol EPPCByteStream: Sendable {
    /// Write raw bytes to the remote `eppc://` TCP stream.
    func write(_ data: Data) async throws
    /// Read the next chunk of raw bytes from the remote `eppc://` TCP stream, or `nil` on EOF.
    func read() async throws -> Data?
    /// Close the underlying TCP stream and release its resources.
    func close() async
}

#if !os(WASI)

/// Outcome of checking ``EPPCInboundQueue`` under its lock. Declared at file scope
/// to avoid Swift 6.2 IRGen crashes on local enums inside continuation closures.
private enum EPPCQueuePopResult {
    case chunk(Data)
    case finished((any Error)?)
    case cancelled
    case parked(UInt64)
}

/// Holds the received bytes of an `eppc://` connection until they are read, in order.
///
/// Synchronous lock-guarded `push(_:)` and `finish(throwing:)` preserve exact TCP stream
/// ordering on the NIO `EventLoop` thread: when a Mac OS 9.2.2 `eppc://` responder (or
/// ``EPPCResponder``) sends `'LRSP'`, `'SREJ'`, or `'UREJ'` and immediately closes the
/// TCP connection (`nlib -20987` `FUN_10008200`), `channelInactive` can never overtake
/// `channelRead` and drop buffered reply bytes.
internal final class EPPCInboundQueue: Sendable {
    private struct State {
        var chunks: [Data] = []
        /// Total bytes held in `chunks`, bounded by ``PPCConstants/maxInboundMessageBytes``.
        var bufferedBytes = 0
        var isFinished = false
        var terminalError: (any Error)?
        var waiter: (id: UInt64, continuation: CheckedContinuation<Data?, any Error>)?
        var nextWaiterID: UInt64 = 0
        var cancelledWaiterID: UInt64?

        /// Removes and returns the oldest chunk. There must be one.
        mutating func popFirstChunk() -> Data {
            let chunk = chunks.removeFirst()
            bufferedBytes -= chunk.count
            return chunk
        }
    }

    private let state = Locked(State())

    /// Enqueue inbound TCP bytes synchronously in exact NIO `channelRead` order.
    ///
    /// A peer that sends faster than the client reads cannot grow the queue without limit: past
    /// ``PPCConstants/maxInboundMessageBytes`` the queue fails with ``PPCError/protocolError(_:)``.
    func push(_ data: Data) {
        let pending: CheckedContinuation<Data?, any Error>? = state.withLock { state in
            guard !state.isFinished else { return nil }
            if let existing = state.waiter {
                state.waiter = nil
                return existing.continuation
            }
            guard state.bufferedBytes + data.count <= PPCConstants.maxInboundMessageBytes else {
                state.isFinished = true
                state.terminalError = PPCError.protocolError(
                    "EPPC inbound buffer exceeds \(PPCConstants.maxInboundMessageBytes) bytes"
                )
                return nil
            }
            state.chunks.append(data)
            state.bufferedBytes += data.count
            return nil
        }
        pending?.resume(returning: data)
    }

    /// Mark EOF or transport error synchronously in exact NIO `channelInactive` / `errorCaught`
    /// order. Any chunks already enqueued before `finish` remain buffered and are drained by
    /// ``next()`` before EOF is reported.
    func finish(throwing error: (any Error)? = nil) {
        let pending: CheckedContinuation<Data?, any Error>? = state.withLock { state in
            guard !state.isFinished else { return nil }
            state.isFinished = true
            state.terminalError = error
            guard let existing = state.waiter else { return nil }
            state.waiter = nil
            return existing.continuation
        }
        guard let pending else { return }
        if let error {
            pending.resume(throwing: error)
        } else {
            pending.resume(returning: nil)
        }
    }

    /// Pop the next inbound chunk in FIFO order, returning `nil` only after all queued bytes
    /// have been consumed and the channel has closed cleanly.
    func next() async throws -> Data? {
        let fast: EPPCQueuePopResult = state.withLock { state in
            if !state.chunks.isEmpty {
                return .chunk(state.popFirstChunk())
            }
            if state.isFinished {
                return .finished(state.terminalError)
            }
            if Task.isCancelled {
                return .cancelled
            }
            state.nextWaiterID &+= 1
            return .parked(state.nextWaiterID)
        }
        let waiterID: UInt64
        switch fast {
        case .chunk(let data):
            return data
        case .finished(let error):
            if let error { throw error }
            return nil
        case .cancelled:
            throw CancellationError()
        case .parked(let id):
            waiterID = id
        }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data?, any Error>) in
                let outcome: EPPCQueuePopResult = state.withLock { state in
                    if !state.chunks.isEmpty {
                        return .chunk(state.popFirstChunk())
                    }
                    if state.isFinished {
                        return .finished(state.terminalError)
                    }
                    if state.cancelledWaiterID == waiterID || Task.isCancelled {
                        state.cancelledWaiterID = nil
                        return .cancelled
                    }
                    state.waiter = (id: waiterID, continuation: cont)
                    return .parked(waiterID)
                }
                switch outcome {
                case .parked:
                    break
                case .chunk(let data):
                    cont.resume(returning: data)
                case .finished(let error):
                    if let error {
                        cont.resume(throwing: error)
                    } else {
                        cont.resume(returning: nil)
                    }
                case .cancelled:
                    cont.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            let pending: CheckedContinuation<Data?, any Error>? = state.withLock { state in
                if let existing = state.waiter, existing.id == waiterID {
                    state.waiter = nil
                    return existing.continuation
                }
                state.cancelledWaiterID = waiterID
                return nil
            }
            pending?.resume(throwing: CancellationError())
        }
    }
}

/// Puts what arrives on a connection into an ``EPPCInboundQueue``, right away so that the order stays.
internal final class EPPCByteCollectorHandler: ChannelInboundHandler, Sendable {
    typealias InboundIn = ByteBuffer

    private let queue: EPPCInboundQueue

    init(queue: EPPCInboundQueue) {
        self.queue = queue
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var buffer = unwrapInboundIn(data)
        if let bytes = buffer.readBytes(length: buffer.readableBytes), !bytes.isEmpty {
            queue.push(Data(bytes))
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        queue.finish()
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        queue.finish(throwing: error)
        context.close(promise: nil)
    }
}

/// SwiftNIO-backed ``EPPCByteStream`` connecting to a Mac OS 9 `eppc://` host over TCP port 3031
/// without blocking Swift's cooperative thread pool.
internal final class NIOEPPCByteStream: EPPCByteStream, Sendable {
    private let channel: any Channel
    private let inboundQueue: EPPCInboundQueue
    private let isClosed = Locked(false)

    private init(
        channel: any Channel,
        queue: EPPCInboundQueue
    ) {
        self.channel = channel
        self.inboundQueue = queue
    }

    static func connect(
        host: String,
        port: UInt16 = PPCConstants.defaultEPPCPort
    ) async throws -> NIOEPPCByteStream {
        let group = NIOSingletons.posixEventLoopGroup
        let queue = EPPCInboundQueue()
        let bootstrap = ClientBootstrap(group: group)
            .channelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .channelInitializer { channel in
                channel.pipeline.addHandler(EPPCByteCollectorHandler(queue: queue))
            }
        let channel = try await bootstrap.connect(host: host, port: Int(port)).get()
        return NIOEPPCByteStream(channel: channel, queue: queue)
    }

    func write(_ data: Data) async throws {
        var buf = channel.allocator.buffer(capacity: data.count)
        buf.writeBytes(data)
        try await channel.writeAndFlush(buf).get()
    }

    func read() async throws -> Data? {
        try await inboundQueue.next()
    }

    func close() async {
        let shouldClose = isClosed.withLock { isClosed in
            guard !isClosed else { return false }
            isClosed = true
            return true
        }
        guard shouldClose else { return }
        inboundQueue.finish()
        if channel.isActive {
            try? await channel.close().get()
        }
    }
}

#endif // !os(WASI)

/// Connects to Program Linking on Mac OS 9 over TCP (`eppc://`, port 3031).
///
/// Checked against Mac OS 9.2.2 `System` -> `nlib -20987 PPCToolbox`:
/// - Symmetric 12-byte `'PPCT'` version handshake (`'PPCT' + BE32(0) + BE32(0)`, `FUN_10006b54`).
/// - COBS-ZPE `0x00`-delimited framing (`FUN_1000bf9c`/`c10c`) with a **mandatory 20-byte trailer
///   on every frame** (20 zero bytes before `'SAPT'`, chained Mac OS 9 16-byte-inner HMAC-SHA1
///   after `'SAPT'`, `FUN_100029fc`/`2df0`).
/// - Two-message `'LPRT'` -> `PortInfoRec[]` -> `'LRSP'` port listing (`FUN_10008d70`/`8288`).
/// - `'SREQ'` (with `ppcXTIAddrLocation`) + Mac OS 9 16-byte-inner PBKDF2/DES `'ACNT'`/`'ARSP'`
///   authentication (`FUN_1000236c`, `FUN_1000c41c @ 0x1000c4a0`).
/// - 12-byte `PPCWrite`/`PPCRead` block headers + 36-byte `HighLevelEventMsg` + Classic wire `'aevt'`.
public actor EPPCClient {
    private let stream: any EPPCByteStream
    private var frameReader = EPPCFrameReader()
    private var sessionKey: Data?
    private var sendChainMAC = Data(repeating: 0, count: PPCConstants.eppcTrailerLength)
    private var recvChainMAC = Data(repeating: 0, count: PPCConstants.eppcTrailerLength)
    private var nextReturnID: UInt16 = 1
    private var isClosed = false

    private init(stream: any EPPCByteStream) {
        self.stream = stream
    }

    /// Connect over a caller-supplied ``EPPCByteStream`` (native NIO TCP, browser WASI virtual TCP,
    /// or deterministic loopback test stream) and perform the symmetric 12-byte `'PPCT'` v0 handshake
    /// (`nlib -20987` `FUN_10006c20` / `FUN_10006b54`).
    ///
    /// The handshake must finish within `phaseTimeout`; otherwise the stream is closed and
    /// ``PPCError/timedOut`` is thrown.
    public static func connect(
        stream: any EPPCByteStream,
        phaseTimeout: Duration = PPCConstants.phaseTimeout
    ) async throws -> EPPCClient {
        let client = EPPCClient(stream: stream)
        do {
            try await withPPCDeadline(phaseTimeout, onTimeout: { await client.close() }) {
                try await client.performHandshake()
            }
            return client
        } catch {
            await client.close()
            throw error
        }
    }

    /// Resolve a linkable application's exact ``PPCPortRec`` via a dedicated `IPCListPorts` (`'LPRT'`)
    /// stream opened by `streamFactory`.
    ///
    /// Per `nlib -20987` `FUN_10008200` / `FUN_100073fc` (`docs/reverse-engineering/04-ppc-eppc.md`
    /// §2.3 & §2.4), Mac OS 9.2.2 closes TCP 3031 immediately after sending `'LRSP'`, AND `'SREQ'`
    /// rejects wildcard `portTypeStr = "="` with `'SREJ'` code `2` (`destPortErr = -906`).
    public static func resolvePort(
        named appName: String,
        streamFactory: @Sendable () async throws -> any EPPCByteStream
    ) async throws -> PPCPortRec {
        let stream = try await streamFactory()
        let client = try await connect(stream: stream)
        let ports: [PortInfoRec]
        do {
            ports = try await client.listPorts()
        } catch {
            await client.close()
            throw error
        }
        await client.close()
        guard let resolved = PPCClient.matchPort(named: appName, in: ports) else {
            throw PPCError.sessionRejected(code: PPCSessionRejectCode.destPortNotFound.rawValue)
        }
        return resolved
    }

    #if !os(WASI)
    /// Open a native SwiftNIO ``EPPCByteStream`` to `host:port`.
    public static func openStream(
        host: String,
        port: UInt16 = PPCConstants.defaultEPPCPort
    ) async throws -> any EPPCByteStream {
        try await NIOEPPCByteStream.connect(host: host, port: port)
    }

    /// Connect to a Mac OS 9 `eppc://` host on TCP port 3031 (default) and perform the symmetric
    /// 12-byte `'PPCT'` v0 handshake (`nlib -20987` `FUN_10006c20` / `FUN_10006b54`).
    public static func connect(
        host: String,
        port: UInt16 = PPCConstants.defaultEPPCPort
    ) async throws -> EPPCClient {
        let stream = try await NIOEPPCByteStream.connect(host: host, port: port)
        return try await connect(stream: stream)
    }
    #endif

    /// List linkable applications on the remote Mac OS 9 `eppc://` host (`'LPRT'`).
    ///
    /// Performs the authentic two-message exchange (`nlib -20987` `FUN_10008d70`/`8e80`/`8288`),
    /// where every frame carries the mandatory 20-byte zero pre-auth COBS trailer:
    /// 1. Client -> Server: `'LPRT'` (114 B + 20 B zeros)
    /// 2. Server -> Client: `PortInfoRec[]` (`74*N` B + 20 B zeros)
    /// 3. Server -> Client: `'LRSP'` + `BE16 actualCount` (6 B + 20 B zeros)
    ///
    /// Both replies must arrive within `phaseTimeout`; otherwise the stream is closed and
    /// ``PPCError/timedOut`` is thrown.
    public func listPorts(
        matchPort: PPCPortRec = .matchAll,
        startIndex: UInt16 = 0,
        requestCount: UInt16 = 64,
        phaseTimeout: Duration = PPCConstants.phaseTimeout
    ) async throws -> [PortInfoRec] {
        try await withPPCDeadline(phaseTimeout, onTimeout: { await self.close() }) {
            try await self.exchangeListPorts(
                matchPort: matchPort,
                startIndex: startIndex,
                requestCount: requestCount
            )
        }
    }

    /// `'LPRT'` -> `PortInfoRec[]` -> `'LRSP'` exchange without a deadline
    /// (see ``listPorts(matchPort:startIndex:requestCount:phaseTimeout:)``).
    private func exchangeListPorts(
        matchPort: PPCPortRec,
        startIndex: UInt16,
        requestCount: UInt16
    ) async throws -> [PortInfoRec] {
        let req = PPCControlMessage.listPorts(
            startIndex: startIndex,
            requestCount: requestCount,
            matchPort: matchPort,
            userName: ""
        )
        try await sendCOBSFrame(req.encode(), authenticated: false)

        // Message 1: PortInfoRec[] (Mac OS 9.2.2 appends 20 zero trailer bytes -> len % 74 == 20;
        // Mac OS X AEServer omits the trailer while fUseHMAC == 0 -> len % 74 == 0).
        let portListBytes = try await receiveCOBSFrame(authenticated: false, isPortInfoList: true)
        let ports = try PPCControlMessage.decodePortInfoList(portListBytes)

        // Message 2: mandatory 6-byte 'LRSP' + BE16 actualCount.
        let trailerBytes = try await receiveCOBSFrame(authenticated: false)
        let trailer = try PPCControlMessage.decode(trailerBytes)
        guard case .listPortsResponse(let actualCount) = trailer else {
            throw PPCError.protocolError("Expected 'LRSP' completion trailer after PortInfoRec[], got \(trailer)")
        }
        guard Int(actualCount) <= ports.count else {
            throw PPCError.protocolError(
                "'LRSP' declared actualCount=\(actualCount) exceeding received \(ports.count) PortInfoRec entries"
            )
        }
        return Array(ports.prefix(Int(actualCount)))
    }

    /// Resolves `appName` to its concrete registered ``PPCPortRec`` over this `eppc://` link
    /// via `IPCListPorts` (`'LPRT'`/`'LRSP'`) before issuing `'SREQ'` (`PPCStart`).
    public func resolveTargetPort(named appName: String) async -> PPCPortRec {
        let ports = (try? await listPorts()) ?? []
        return PPCClient.matchPort(named: appName, from: ports)
    }

    #if !os(WASI)
    /// Resolve a linkable application's exact ``PPCPortRec`` on a Mac OS 9 `eppc://` host via a
    /// dedicated `IPCListPorts` (`'LPRT'`) TCP connection.
    ///
    /// Per `nlib -20987` `FUN_10008200` / `FUN_100073fc` (`docs/reverse-engineering/04-ppc-eppc.md`
    /// §2.3 & §2.4), Mac OS 9.2.2 closes the TCP 3031 connection immediately after sending `'LRSP'`,
    /// AND `'SREQ'` rejects wildcard `portTypeStr = "="` with `'SREJ'` code `2` (`destPortErr = -906`).
    /// Resolving on a dedicated short-lived TCP connection ensures the subsequent `startSession`
    /// connection passes the exact server-advertised ``PPCPortRec`` (e.g. `kind = .string("MACSep01")`).
    ///
    /// - Throws: ``PPCError/sessionRejected(code:)`` with ``PPCSessionRejectCode/destPortNotFound``
    ///   (`-906`) if `appName` is not advertised by the remote host.
    public static func resolvePort(
        named appName: String,
        host: String,
        port: UInt16 = PPCConstants.defaultEPPCPort
    ) async throws -> PPCPortRec {
        try await resolvePort(named: appName) {
            try await NIOEPPCByteStream.connect(host: host, port: port)
        }
    }
    #endif
    /// Start an authenticated Mac OS 9.2.2 `eppc://` v0 session to `targetPort` using
    /// Mac OS 9 PBKDF2-HMAC-SHA1 (16-byte inner digest quirk) + DES.
    ///
    /// Note: Mac OS 9.2.2 unconditionally rejects Guest sessions over TCP 3031 with `'SREJ'`
    /// code `6` (`guestNotAllowedErr = -932`, `nlib -20987` `FUN_100087ec @ 0x100088c8`).
    ///
    /// The whole handshake must finish within `phaseTimeout`; otherwise the stream is closed and
    /// ``PPCError/timedOut`` is thrown.
    public func startSession(
        targetPort: PPCPortRec,
        auth: PPCAuth,
        sourcePort: PPCPortRec = PPCPortRec(name: "AfterTalk", kind: .creatorAndType(creator: "AFTK", type: "ep01")),
        sourceLocation: LocationNameRec = .xtiIPv4(127, 0, 0, 1),
        phaseTimeout: Duration = PPCConstants.phaseTimeout
    ) async throws {
        try await withPPCDeadline(phaseTimeout, onTimeout: { await self.close() }) {
            try await self.performSessionStart(
                targetPort: targetPort,
                auth: auth,
                sourcePort: sourcePort,
                sourceLocation: sourceLocation
            )
        }
    }

    /// `PPCStart` handshake without a deadline
    /// (see ``startSession(targetPort:auth:sourcePort:sourceLocation:phaseTimeout:)``).
    private func performSessionStart(
        targetPort: PPCPortRec,
        auth: PPCAuth,
        sourcePort: PPCPortRec,
        sourceLocation: LocationNameRec
    ) async throws {
        let req = PPCControlMessage.sessionStart(
            userData: 0,
            sourcePort: sourcePort,
            destinationPort: targetPort,
            sourceLocation: sourceLocation,
            userName: auth.wireUserName
        )
        try await sendCOBSFrame(req.encode(), authenticated: false)
        let firstData = try await receiveCOBSFrame(authenticated: false)
        let firstMsg = try PPCControlMessage.decode(firstData)

        switch firstMsg {
        case .sessionAccept:
            return
        case .authContinue(let challenge):
            guard let password = auth.password else {
                throw PPCError.authenticationRequired
            }
            let (encrypted, derivedKey) = try PPCCrypto.eppcV0Auth(challenge: challenge, password: password)
            let resp = PPCControlMessage.authResponse(encryptedChallenge: encrypted)
            try await sendCOBSFrame(resp.encode(), authenticated: false)

            // 'SAPT' itself still carries 20 zero trailer bytes; chained HMAC activates immediately
            // AFTER 'SAPT' is received (`nlib -20987` `FUN_10007f14 @ 0x10008024`).
            let finalData = try await receiveCOBSFrame(authenticated: false)
            let finalMsg = try PPCControlMessage.decode(finalData)
            switch finalMsg {
            case .sessionAccept:
                self.sessionKey = derivedKey
                self.sendChainMAC = Data(repeating: 0, count: PPCConstants.eppcTrailerLength)
                self.recvChainMAC = Data(repeating: 0, count: PPCConstants.eppcTrailerLength)
            case .sessionReject(let code):
                throw PPCError.sessionRejected(code: code)
            case .userReject(let rejectInfo):
                throw PPCError.userRejected(rejectInfo: rejectInfo)
            default:
                throw PPCError.protocolError("Unexpected EPPC reply after 'ARSP': \(finalMsg)")
            }
        case .sessionReject(let code):
            throw PPCError.sessionRejected(code: code)
        case .userReject(let rejectInfo):
            throw PPCError.userRejected(rejectInfo: rejectInfo)
        default:
            throw PPCError.protocolError("Unexpected EPPC reply after 'SREQ': \(firstMsg)")
        }
    }

    /// Write a single 12-byte-header ``PPCMessageBlock`` over the `eppc://` COBS-ZPE session.
    ///
    /// If the Mac takes no data for `stallTimeout`, the connection is closed and ``PPCError/timedOut`` is thrown.
    public func writeBlock(_ block: PPCMessageBlock, stallTimeout: Duration = PPCConstants.phaseTimeout) async throws {
        guard !isClosed else { throw PPCError.sessionClosed }
        try await sendCOBSFrame(block.encode(), authenticated: sessionKey != nil, stallTimeout: stallTimeout)
    }

    /// Read the next 12-byte-header ``PPCMessageBlock`` from the `eppc://` COBS-ZPE session.
    public func readBlock() async throws -> PPCMessageBlock {
        guard !isClosed else { throw PPCError.sessionClosed }
        let frame = try await receiveCOBSFrame(authenticated: sessionKey != nil)
        return try PPCMessageBlock.decode(frame, more: false)
    }

    /// Send an ``AppleEvent`` over an established Mac OS 9.2.2 `eppc://` v0 session using the
    /// authentic Classic PPC wire format (`12-byte PPCWrite header [eventClass, eventID, 0]` +
    /// `36-byte HighLevelEventMsg` + Classic wire `'aevt'` body + chained 20-byte Mac OS 9 MAC)
    /// and optionally decode the reply.
    ///
    /// When `expectReply` is `true`, attaches `keyTimeoutAttr` (`'timo'`, `3600` ticks = 60 s)
    /// if neither `'timo'` nor `'repq'` is present (`PACK 8 AevtMgr` `FUN_000047fe` / `FUN_00005d40`).
    public func sendAppleEvent(
        _ event: AppleEvent,
        expectReply: Bool = true,
        throwOnReplyError: Bool = false,
        replyTimeout: Duration = .seconds(30)
    ) async throws -> AppleEvent? {
        let returnID = event.returnID == 0 ? allocateReturnID() : event.returnID
        var attributes = event.attributes
        // Mac OS 9.2.2 `PACK 8 AevtMgr` (`FUN_000047fe`, `FUN_00005d40`): `AEProcessAppleEvent`
        // suppresses `'aevt'`/`'ansr'` replies unless `'timo'` or `'repq'` is present before `';;;;'`.
        if expectReply,
           !attributes.contains(where: { $0.keyword == AEConstants.keyTimeoutAttr || $0.keyword == AEConstants.keyReplyRequestedAttr }) {
            attributes.append(AERecordField(keyword: AEConstants.keyTimeoutAttr, value: .int32(3600)))
        }
        let outgoing = AppleEvent(
            eventClass: event.eventClass,
            eventID: event.eventID,
            returnID: returnID,
            transactionID: event.transactionID,
            attributes: attributes,
            parameters: event.parameters
        )
        // Verified in Mac OS 9.2.2 PACK 8 AevtMgr FUN_000047fe @ 0x4a9a..0x4b30 & FUN_00005d40:
        // include 'inte'/'nevi' + 'timo' when expecting a reply and postingOptions = 0x5000.
        let payload = try AEDescCodec.encodeClassicPPCAppleEvent(
            outgoing,
            expectReply: expectReply,
            postingOptions: PPCConstants.postingReceiverIDIsTargetID
        )
        let block = PPCMessageBlock(
            blockCreator: outgoing.eventClass,
            blockType: outgoing.eventID,
            userData: 0,
            more: false,
            data: payload
        )
        try await writeBlock(block, stallTimeout: replyTimeout)

        guard expectReply else { return nil }
        var deadline = ContinuousClock.now + replyTimeout
        while true {
            let replyBlock = try await readBlockWithTimeout(max(.zero, deadline - .now))
            let replyEvent = try AEDescCodec.decodePPCAppleEventPayload(replyBlock.data)
            switch AppleEventReplyRole(of: replyEvent, awaiting: returnID) {
            case .resetsTimer:
                deadline = .now + replyTimeout
                continue
            case .unrelated:
                continue
            case .reply:
                break
            }
            if throwOnReplyError, let errn = replyEvent.errorNumber, errn != 0 {
                throw PPCError.appleEventError(code: errn, message: replyEvent.errorString)
            }
            return replyEvent
        }
    }

    /// Read the next `eppc://` reply block bounded by `timeout`, closing the TCP connection and
    /// throwing ``PPCError/timedOut`` if the remote Classic Mac does not reply in time.
    private func readBlockWithTimeout(_ timeout: Duration) async throws -> PPCMessageBlock {
        try await withPPCDeadline(timeout, closesWhenCancelled: false, onTimeout: { await self.close() }) {
            try await self.readBlock()
        }
    }

    /// Close the TCP connection directly (`PPCEnd` / `OTCloseProvider`, `nlib -20987` `FUN_10002864`).
    public func close() async {
        guard !isClosed else { return }
        isClosed = true
        await stream.close()
    }

    private func allocateReturnID() -> UInt16 {
        let id = nextReturnID
        nextReturnID = nextReturnID == UInt16.max ? 1 : nextReturnID &+ 1
        return id
    }

    // MARK: - Internal Wire Framing

    /// Symmetric 12-byte `'PPCT'` handshake (`nlib -20987` `FUN_10006c20` / `FUN_10006b54`):
    /// both client and server transmit `'PPCT' + BE32(0) + BE32(0)` and verify range overlap
    /// `peerMin <= myMax && myMin <= peerMax`.
    private func performHandshake() async throws {
        let local = EPPCHandshake.macOS9
        try await writeRaw(local.encode())
        let replyBytes = try await readExact(EPPCHandshake.wireSize)
        let peer = try EPPCHandshake.decode(replyBytes)
        guard local.negotiate(with: peer) != nil else {
            throw PPCError.protocolError(
                "Incompatible EPPC version range from peer (min=\(peer.minVersion), max=\(peer.maxVersion); local=0..0)"
            )
        }
    }

    /// COBS-ZPE frame transmission (`nlib -20987` `FUN_100029fc @ 0x10002ac8`):
    /// ALWAYS appends a 20-byte trailer before the `0x00` delimiter — 20 zero bytes prior to
    /// `'SAPT'`, or the chained 20-byte Mac OS 9 HMAC-SHA1 after `'SAPT'`.
    private func sendCOBSFrame(
        _ payload: Data, authenticated: Bool, stallTimeout: Duration = PPCConstants.phaseTimeout
    ) async throws {
        var wireBody = payload
        if authenticated, let key = sessionKey {
            let mac = PPCCrypto.eppcV0ChainedMAC(sessionKey: key, message: payload, previousDigest: sendChainMAC)
            sendChainMAC = mac
            wireBody.append(mac)
        } else {
            wireBody.append(contentsOf: repeatElement(UInt8(0), count: PPCConstants.eppcTrailerLength))
        }
        // In pieces, each with the whole time, so that a large event over a slow link is not cut off.
        var rest = COBSZPE.encodeFrame(wireBody)
        while !rest.isEmpty {
            let piece = Data(rest.prefix(16 * 1024))
            rest = rest.dropFirst(piece.count)
            try await withPPCDeadline(stallTimeout, onTimeout: { await self.close() }) { [stream] in
                try await stream.write(piece)
            }
        }
    }

    /// COBS-ZPE frame reception:
    /// - When `authenticated == true` (post-`'SAPT'`): ALWAYS requires and verifies the 20-byte
    ///   chained Mac OS 9 HMAC-SHA1 (`nlib -20987` `FUN_10002df0 @ 0x10002e90..0x10002fc0`,
    ///   identical in Mac OS X `AE.framework/Versions/A/Support/AEServer` once `fUseHMAC == 1`),
    ///   throwing ``PPCError/integrityCheckFailed`` (`networkErr = -925`) on truncation or mismatch.
    /// - When `authenticated == false` (pre-`'SAPT'`): accepts BOTH Mac OS 9.2.2 (`nlib -20987`
    ///   `FUN_100029fc @ 0x10002ac8`, which appends a 20-byte all-zero trailer to every frame) AND
    ///   Mac OS X `AEServer` (`0x100002272`: `fUseHMAC` at `+0x10c9` is `0` prior to `'SAPT'`, so
    ///   no 20-byte trailer is appended to `PortInfoRec[]`, `'LRSP'`, `'ACNT'`, or `'SAPT'`).
    private func receiveCOBSFrame(authenticated: Bool, isPortInfoList: Bool = false) async throws -> Data {
        let rawEncoded = try await readUntilZeroDelimiter()
        let decoded = try COBSZPE.decode(rawEncoded)
        if authenticated {
            guard decoded.count >= PPCConstants.eppcTrailerLength else {
                throw PPCError.integrityCheckFailed
            }
            let bodyCount = decoded.count - PPCConstants.eppcTrailerLength
            let body = Data(decoded.prefix(bodyCount))
            let trailer = Data(decoded.suffix(PPCConstants.eppcTrailerLength))

            if let key = sessionKey {
                let expectedMAC = PPCCrypto.eppcV0ChainedMAC(sessionKey: key, message: body, previousDigest: recvChainMAC)
                guard constantTimeEqual(trailer, expectedMAC) else {
                    throw PPCError.integrityCheckFailed
                }
                recvChainMAC = trailer
            }
            return body
        }

        // Unauthenticated (pre-'SAPT') framing: distinguish Mac OS 9.2.2 (+20 zero trailer) from
        // Mac OS X AEServer (0-byte trailer).
        if isPortInfoList {
            // PortInfoRec is 74 bytes and 74 does not divide 20, so the two formats are unambiguous
            // even when the final PortInfoRec ends with 20 zero-padded bytes.
            if decoded.count % PortInfoRec.wireSize == 0 {
                return decoded
            }
            if decoded.count >= PPCConstants.eppcTrailerLength,
               (decoded.count - PPCConstants.eppcTrailerLength) % PortInfoRec.wireSize == 0,
               decoded.suffix(PPCConstants.eppcTrailerLength).allSatisfy({ $0 == 0 }) {
                return Data(decoded.prefix(decoded.count - PPCConstants.eppcTrailerLength))
            }
            return decoded
        }

        // Pre-'SAPT' control replies ('LRSP' 6B, 'SAPT'/'SREJ'/'UREJ' 8B, 'ACNT' 12B) are all
        // strictly shorter than 20 bytes without a trailer; strip the 20-byte zero trailer when present.
        if decoded.count >= PPCConstants.eppcTrailerLength,
           decoded.suffix(PPCConstants.eppcTrailerLength).allSatisfy({ $0 == 0 }) {
            return Data(decoded.prefix(decoded.count - PPCConstants.eppcTrailerLength))
        }
        return decoded
    }

    private func writeRaw(_ data: Data) async throws {
        try await stream.write(data)
    }

    private func nextInboundChunk() async throws -> Data? {
        try await stream.read()
    }

    private func readExact(_ count: Int) async throws -> Data {
        while true {
            if let bytes = frameReader.takeExact(count) { return bytes }
            guard let chunk = try await nextInboundChunk() else {
                throw PPCError.sessionClosed
            }
            try frameReader.append(chunk)
        }
    }

    private func readUntilZeroDelimiter() async throws -> Data {
        while true {
            if let frame = frameReader.takeFrame() { return frame }
            guard let chunk = try await nextInboundChunk() else {
                throw PPCError.sessionClosed
            }
            try frameReader.append(chunk)
        }
    }
}

/// Reassembly buffer for the `eppc://` byte stream, shared by ``EPPCClient`` and ``EPPCResponder``:
/// the fixed-size `'PPCT'` handshake followed by `0x00`-delimited COBS-ZPE frames
/// (`docs/reverse-engineering/04-ppc-eppc.md` §2; `nlib -20987` `FUN_1000bf9c`/`c10c`).
///
/// The wire format has no length field, so the buffer is bounded by
/// ``PPCConstants/maxInboundMessageBytes``, and bytes already searched for the delimiter are not
/// searched again (otherwise a slow trickle costs quadratic time).
internal struct EPPCFrameReader {
    private var buffer = Data()
    /// Number of leading bytes in `buffer` known to contain no `0x00` delimiter.
    private var scannedCount = 0

    /// Appends received bytes, throwing ``PPCError/protocolError(_:)`` past the size limit.
    mutating func append(_ chunk: Data) throws {
        guard buffer.count + chunk.count <= PPCConstants.maxInboundMessageBytes else {
            throw PPCError.protocolError("EPPC frame exceeds \(PPCConstants.maxInboundMessageBytes) bytes")
        }
        buffer.append(chunk)
    }

    /// Removes and returns exactly `count` bytes, or `nil` if fewer are buffered.
    mutating func takeExact(_ count: Int) -> Data? {
        guard buffer.count >= count else { return nil }
        let result = Data(buffer.prefix(count))
        buffer = Data(buffer.dropFirst(count))
        scannedCount = 0
        return result
    }

    /// Removes and returns the next frame without its `0x00` delimiter, or `nil` if incomplete.
    mutating func takeFrame() -> Data? {
        let searchStart = buffer.startIndex + scannedCount
        guard let zeroIndex = buffer[searchStart...].firstIndex(of: 0x00) else {
            scannedCount = buffer.count
            return nil
        }
        let frame = Data(buffer[buffer.startIndex..<zeroIndex])
        buffer = Data(buffer[(zeroIndex + 1)...])
        scannedCount = 0
        return frame
    }
}
