// BinaryTunnelMux.swift
// AfterTalkDaemon
//
// Plane 2 multiplexed binary tunnel protocol carried over the ordered/reliable
// `"admin"` WebRTC DataChannel (and optional air-gapped LAN HTTPS/WSS `/ws`).
//
// Wire framing specification:
//   [0]      0x02 (`AdminWireFrameKind.binaryTunnel`)
//   [1..4]   channelID (`UInt32`, big-endian; odd = client-initiated, even = daemon-initiated)
//   [5]      opcode (`BinaryTunnelOpcode`)
//   [6..]    opcode-specific payload:
//            - `open` (0x01):    RFC 8949 CBOR `BinaryTunnelOpenRequest`
//            - `openAck` (0x02): RFC 8949 CBOR `BinaryTunnelOpenAck`
//            - `data` (0x03):    Raw binary bytes (zero base64 / JSON overhead)
//            - `credit` (0x04):  4-byte big-endian `UInt32` flow-control window grant
//            - `eof` (0x05):     empty (clean half-close)
//            - `close` (0x06):   empty (immediate teardown)
//            - `error` (0x07):   UTF-8 error description

public import Foundation

// MARK: - Wire Constants & Opcodes (WASI-Compatible)

/// Multiplexed binary tunnel frame opcodes (Plane 2).
public enum BinaryTunnelOpcode: UInt8, Sendable, Equatable {
    case open = 0x01
    case openAck = 0x02
    case data = 0x03
    case credit = 0x04
    case eof = 0x05
    case close = 0x06
    case error = 0x07
}

/// Logical channel kinds carried over the multiplexed binary tunnel plane.
public enum BinaryTunnelChannelKind: String, Codable, Equatable, Hashable, Sendable {
    /// Standard MCP JSON-RPC 2.0 stream (`aft mcp --remote`).
    case mcp = "mcp"
    /// Flow-controlled streaming file upload (client -> remote daemon host).
    case fileUpload = "file_upload"
    /// Flow-controlled streaming file download (remote daemon host -> client).
    case fileDownload = "file_download"
    /// Tunneled AFP/DSI or AFP/ASP session (Phase 3).
    case afp = "afp"
    /// Tunneled AppleTalk DDP datagram socket (Phase 3).
    case ddp = "ddp"
    /// Tunneled Timbuktu Pro TCP/ADSP stream (Phase 3).
    case timbuktu = "timbuktu"
    /// Tunneled Program Linking / `eppc://` byte stream (Phase 3).
    case eppc = "eppc"
    /// Tunneled Apple Network Assistant UDP + Audio stream (Phase 3).
    case anaUDP = "ana_udp"
    /// Batched live AppleTalk Packet Monitor frame stream (Phase 3).
    case packetMonitor = "packet_monitor"
}

/// Request payload inside a `BinaryTunnelOpcode.open` frame (RFC 8949 CBOR).
public struct BinaryTunnelOpenRequest: Codable, Equatable, Sendable {
    public var kind: BinaryTunnelChannelKind
    public var initialWindowBytes: UInt32
    public var params: [String: DaemonValue]

    enum CodingKeys: String, CodingKey {
        case kind
        case initialWindowBytes = "initial_window_bytes"
        case params
    }

    public init(
        kind: BinaryTunnelChannelKind,
        initialWindowBytes: UInt32 = BinaryTunnelFrame.defaultWindowBytes,
        params: [String: DaemonValue] = [:]
    ) {
        self.kind = kind
        self.initialWindowBytes = initialWindowBytes
        self.params = params
    }
}

/// Acknowledgement payload inside a `BinaryTunnelOpcode.openAck` frame (RFC 8949 CBOR).
public struct BinaryTunnelOpenAck: Codable, Equatable, Sendable {
    public var ok: Bool
    public var initialWindowBytes: UInt32
    public var error: String?
    public var metadata: [String: DaemonValue]

    enum CodingKeys: String, CodingKey {
        case ok
        case initialWindowBytes = "initial_window_bytes"
        case error
        case metadata
    }

    public init(
        ok: Bool,
        initialWindowBytes: UInt32 = BinaryTunnelFrame.defaultWindowBytes,
        error: String? = nil,
        metadata: [String: DaemonValue] = [:]
    ) {
        self.ok = ok
        self.initialWindowBytes = initialWindowBytes
        self.error = error
        self.metadata = metadata
    }
}

/// Decoded Plane 2 multiplexed binary tunnel frame.
public struct BinaryTunnelFrame: Equatable, Sendable {
    /// Fixed Plane 2 header length: 1 (0x02) + 4 (channelID BE) + 1 (opcode) = 6 bytes.
    public static let headerLength = 6
    /// Default flow-control receive window per channel (256 KiB).
    public static let defaultWindowBytes: UInt32 = 256 * 1024

    /// Most unread bytes that a channel sends ahead, whatever window the other side names.
    static let maximumSendWindow = 1024 * 1024
    /// Default chunk size for streaming file/protocol transfers (32 KiB, safe for SCTP/WebRTC).
    public static let defaultChunkSize: Int = 32 * 1024

    public var channelID: UInt32
    public var opcode: BinaryTunnelOpcode
    public var payload: Data

    public init(channelID: UInt32, opcode: BinaryTunnelOpcode, payload: Data = Data()) {
        self.channelID = channelID
        self.opcode = opcode
        self.payload = payload
    }

    /// Encodes this frame as `[0x02][u32 BE channelID][u8 opcode][payload]`.
    public func encode() -> Data {
        var out = Data(capacity: Self.headerLength + payload.count)
        out.append(AdminWireFrameKind.binaryTunnel.rawValue)
        out.append(UInt8((channelID >> 24) & 0xFF))
        out.append(UInt8((channelID >> 16) & 0xFF))
        out.append(UInt8((channelID >> 8) & 0xFF))
        out.append(UInt8(channelID & 0xFF))
        out.append(opcode.rawValue)
        out.append(payload)
        return out
    }

    /// Decodes a Plane 2 frame from raw bytes.
    public static func decode(_ data: Data) throws -> BinaryTunnelFrame {
        guard data.count >= headerLength else {
            throw DaemonError.invalidArgument("Truncated binary tunnel frame (\(data.count) bytes).")
        }
        let s = data.startIndex
        guard data[s] == AdminWireFrameKind.binaryTunnel.rawValue else {
            throw DaemonError.invalidArgument("Expected binary tunnel discriminator 0x02.")
        }
        let b0: UInt32 = UInt32(data[s + 1]) << 24
        let b1: UInt32 = UInt32(data[s + 2]) << 16
        let b2: UInt32 = UInt32(data[s + 3]) << 8
        let b3: UInt32 = UInt32(data[s + 4])
        let cid: UInt32 = b0 | b1 | b2 | b3
        let rawOp = data[s + 5]
        guard let op = BinaryTunnelOpcode(rawValue: rawOp) else {
            let hex = (rawOp < 0x10 ? "0" : "") + String(rawOp, radix: 16)
            throw DaemonError.invalidArgument("Unknown binary tunnel opcode 0x\(hex).")
        }
        let payload = data.count > headerLength ? Data(data[(s + headerLength)...]) : Data()
        return BinaryTunnelFrame(channelID: cid, opcode: op, payload: payload)
    }

    /// Encodes a 4-byte big-endian flow-control credit window increment.
    public static func encodeCredit(_ bytesGranted: UInt32) -> Data {
        Data([
            UInt8((bytesGranted >> 24) & 0xFF),
            UInt8((bytesGranted >> 16) & 0xFF),
            UInt8((bytesGranted >> 8) & 0xFF),
            UInt8(bytesGranted & 0xFF),
        ])
    }

    /// Decodes a 4-byte big-endian flow-control credit window increment.
    public static func decodeCredit(_ payload: Data) -> UInt32? {
        guard payload.count >= 4 else { return nil }
        let s = payload.startIndex
        let b0: UInt32 = UInt32(payload[s]) << 24
        let b1: UInt32 = UInt32(payload[s + 1]) << 16
        let b2: UInt32 = UInt32(payload[s + 2]) << 8
        let b3: UInt32 = UInt32(payload[s + 3])
        return b0 | b1 | b2 | b3
    }
}

// MARK: - Flow-Controlled Multiplexed Channel & Multiplexer

/// Received chunks of one ``BinaryTunnelChannel`` that its consumer has not read yet.
///
/// A `.credit` frame lets the peer send that many more bytes, so it is sent when the consumer
/// takes a chunk and not when the chunk arrives. Unread data then stays within the receive
/// window, however slow the consumer (a disk, a TCP peer, a UI) is.
actor BinaryTunnelInbox {
    private var chunks: [Data] = []
    private var bufferedBytes = 0
    private var consumedBytes = 0
    private var finished = false
    private var nextWaiterID: UInt64 = 0
    private var waiter: (id: UInt64, cont: CheckedContinuation<Data?, Never>)?

    /// Consumed bytes after which a grant is sent: half the window, so that grants overlap sends.
    private let grantThreshold: Int
    /// Most unread bytes kept before the peer counts as ignoring flow control.
    private let bufferLimit: Int
    /// Most unread chunks kept. The window limits only their bytes, and a chunk can be empty.
    private static let maximumChunks = 16_384
    private let sendGrant: @Sendable (UInt32) async -> Void

    init(windowBytes: UInt32, sendGrant: @escaping @Sendable (UInt32) async -> Void) {
        let window = max(BinaryTunnelFrame.defaultChunkSize, Int(windowBytes))
        self.grantThreshold = max(BinaryTunnelFrame.defaultChunkSize, window / 2)
        // A conforming peer never has more than one window outstanding. The second window
        // allows for peers that were granted credit for data they had already sent.
        self.bufferLimit = window * 2
        self.sendGrant = sendGrant
    }

    /// Adds a received chunk. Returns `false` when the peer sent more than its window allows.
    func push(_ chunk: Data) async -> Bool {
        guard !finished else { return true }
        if let waiter {
            self.waiter = nil
            waiter.cont.resume(returning: chunk)
            await consumed(chunk.count)
            return true
        }
        guard bufferedBytes + chunk.count <= bufferLimit, chunks.count < Self.maximumChunks else { return false }
        chunks.append(chunk)
        bufferedBytes += chunk.count
        return true
    }

    /// Returns the next chunk, or `nil` at the end of the stream or when the task is cancelled.
    func next() async -> Data? {
        if !chunks.isEmpty {
            let chunk = chunks.removeFirst()
            bufferedBytes -= chunk.count
            await consumed(chunk.count)
            return chunk
        }
        guard !finished, !Task.isCancelled else { return nil }
        nextWaiterID += 1
        let id = nextWaiterID
        return await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                // Only one consumer reads a channel. A second one ends the first one's wait.
                waiter?.cont.resume(returning: nil)
                waiter = (id, cont)
            }
        } onCancel: {
            Task { await self.cancelWaiter(id) }
        }
    }

    /// Ends the stream. Chunks that were already received can still be read.
    func finish() {
        finished = true
        waiter?.cont.resume(returning: nil)
        waiter = nil
    }

    private func cancelWaiter(_ id: UInt64) {
        guard waiter?.id == id else { return }
        waiter?.cont.resume(returning: nil)
        waiter = nil
    }

    private func consumed(_ count: Int) async {
        consumedBytes += count
        guard consumedBytes >= grantThreshold, !finished else { return }
        let grant = UInt32(clamping: consumedBytes)
        consumedBytes = 0
        await sendGrant(grant)
    }
}

/// Flow-controlled bidirectional byte/chunk channel multiplexed over Plane 2.
///
/// Tracks remote send credits so producers suspend cooperatively when the
/// peer's receive window reaches zero (preventing OOM in WASI browsers or slow
/// WAN WebRTC sessions) and automatically sends `.credit` grants as local
/// consumers drain received chunks (``BinaryTunnelInbox``).
public actor BinaryTunnelChannel {
    public nonisolated let channelID: UInt32
    public nonisolated let kind: BinaryTunnelChannelKind
    public nonisolated let incoming: AsyncStream<Data>

    private let inbox: BinaryTunnelInbox
    private let sendRawFrame: @Sendable (Data) async throws -> Void
    private let onClosed: @Sendable (UInt32) async -> Void

    private var sendWindowRemaining: Int
    /// The ``send(_:)`` that waits for credit. There is only one, because sends take turns (``inTurn(_:)``).
    private var creditWaiter: (id: UInt64, cont: CheckedContinuation<Void, any Error>)?
    private var nextCreditWaiterID: UInt64 = 0
    private var closed = false
    private var remoteEOF = false
    private var remoteError: String?
    /// Whether a ``send(_:)`` or ``sendEOF()`` is in progress.
    private var isSending = false
    /// Later sends, in the order they were asked for.
    private var sendWaiters: [CheckedContinuation<Void, Never>] = []
    /// Frames sent before the peer was told that the channel is open, or `nil` afterwards.
    private var heldFrames: [Data]?
    /// Data bytes in ``heldFrames``. Above ``maximumHeldBytes``, a send waits for the acknowledgement.
    private var heldBytes = 0
    private static let maximumHeldBytes = 64 * 1024

    init(
        channelID: UInt32,
        kind: BinaryTunnelChannelKind,
        initialSendWindow: UInt32,
        receiveWindowBytes: UInt32 = BinaryTunnelFrame.defaultWindowBytes,
        holdsFramesUntilAcknowledged: Bool = false,
        sendRawFrame: @escaping @Sendable (Data) async throws -> Void,
        onClosed: @escaping @Sendable (UInt32) async -> Void
    ) {
        self.channelID = channelID
        self.kind = kind
        self.heldFrames = holdsFramesUntilAcknowledged ? [] : nil
        self.sendWindowRemaining = min(
            max(BinaryTunnelFrame.defaultChunkSize, Int(initialSendWindow)), BinaryTunnelFrame.maximumSendWindow
        )
        self.sendRawFrame = sendRawFrame
        self.onClosed = onClosed
        let inbox = BinaryTunnelInbox(windowBytes: receiveWindowBytes) { grant in
            try? await sendRawFrame(
                BinaryTunnelFrame(channelID: channelID, opcode: .credit, payload: BinaryTunnelFrame.encodeCredit(grant)).encode()
            )
        }
        self.inbox = inbox
        self.incoming = AsyncStream(unfolding: { await inbox.next() })
    }

    /// The next received chunk, or `nil` at the end of the stream.
    ///
    /// Unlike ``incoming``, this can be used again after a read that was cancelled. One reader at a time.
    /// - Throws: `CancellationError` if the task is cancelled while it waits. Nothing is lost then.
    public nonisolated func nextChunk() async throws -> Data? {
        if let chunk = await inbox.next() { return chunk }
        try Task.checkCancellation()
        return nil
    }

    /// Sends a frame, or keeps it while the `.openAck` is still to be sent.
    ///
    /// The peer creates the channel when the `.openAck` arrives and drops frames for a channel
    /// that it does not know. The open handler starts its work before it returns the
    /// acknowledgement, so its first data could otherwise overtake it and be lost. Only the beginning is
    /// kept: a peer that reads nothing never gets the acknowledgement.
    private func sendFrame(_ frame: Data) async throws {
        if heldFrames != nil {
            heldFrames?.append(frame)
        } else {
            try await sendRawFrame(frame)
        }
    }

    /// Sends the kept frames in order, after the `.openAck`.
    func releaseHeldFrames() async {
        while let frames = heldFrames, !frames.isEmpty {
            // Frames that are added meanwhile are sent in the next round.
            heldFrames = []
            heldBytes = 0
            for frame in frames { try? await sendRawFrame(frame) }
        }
        heldFrames = nil
        resumeSender()
    }

    /// Whether ``sendChunks(_:)`` may send a chunk now.
    private var canSend: Bool {
        sendWindowRemaining > 0 && (heldFrames == nil || heldBytes < Self.maximumHeldBytes)
    }

    private func resumeSender() {
        creditWaiter?.cont.resume()
        creditWaiter = nil
    }

    /// Waits until the sends that were asked for earlier are done, then runs `body`.
    ///
    /// The channel is one byte stream. A send of several chunks suspends between them, and an actor
    /// lets other calls run then, whose bytes would end up in the middle of the message.
    private func inTurn(_ body: () async throws -> Void) async throws {
        if isSending {
            // `isSending` stays set while the turn passes on, so nobody can get in between.
            await withCheckedContinuation { sendWaiters.append($0) }
        } else {
            isSending = true
        }
        defer {
            if sendWaiters.isEmpty {
                isSending = false
            } else {
                sendWaiters.removeFirst().resume()
            }
        }
        try await body()
    }

    /// Sends raw bytes in flow-controlled chunks (default ≤ 32 KiB per SCTP/WS frame).
    ///
    /// The bytes of one call arrive together, also when several tasks send at once.
    public func send(_ data: Data) async throws {
        try await inTurn { try await sendChunks(data) }
    }

    private func sendChunks(_ data: Data) async throws {
        guard !closed else {
            throw DaemonError.operationFailed(remoteError ?? "Binary tunnel channel \(channelID) is closed.")
        }
        if data.isEmpty {
            try await sendFrame(BinaryTunnelFrame(channelID: channelID, opcode: .data, payload: Data()).encode())
            return
        }

        var offset = data.startIndex
        while offset < data.endIndex {
            guard !closed else {
                throw DaemonError.operationFailed(remoteError ?? "Binary tunnel channel \(channelID) closed mid-transfer.")
            }
            // Wait cooperatively if the peer's receive credit window is exhausted, or it does not know yet
            // that the channel is open.
            while !canSend && !closed {
                do {
                    try await waitForCredit()
                } catch let cancelled as CancellationError {
                    // Half a message is out, so nothing that follows would make sense to the peer.
                    if offset > data.startIndex { await sendError("A message was cancelled halfway.") }
                    throw cancelled
                }
            }
            guard !closed else {
                throw DaemonError.operationFailed(remoteError ?? "Channel closed.")
            }
            let remaining = data.distance(from: offset, to: data.endIndex)
            let chunkLen = min(remaining, min(BinaryTunnelFrame.defaultChunkSize, sendWindowRemaining))
            let nextOffset = data.index(offset, offsetBy: chunkLen)
            let slice = Data(data[offset..<nextOffset])
            sendWindowRemaining -= chunkLen
            if heldFrames != nil { heldBytes += chunkLen }
            try await sendFrame(BinaryTunnelFrame(channelID: channelID, opcode: .data, payload: slice).encode())
            offset = nextOffset
        }
    }

    /// Waits until the peer grants credit or learns that the channel is open.
    ///
    /// - Throws: An error if the channel closes, `CancellationError` if the task is cancelled. A peer that
    ///   no longer reads grants nothing, so a cancelled sender would otherwise never end.
    private func waitForCredit() async throws {
        nextCreditWaiterID += 1
        let id = nextCreditWaiterID
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
                if Task.isCancelled {
                    cont.resume(throwing: CancellationError())
                } else if closed || canSend {
                    cont.resume()
                } else {
                    creditWaiter = (id, cont)
                }
            }
        } onCancel: {
            Task { await self.cancelCreditWait(id) }
        }
    }

    private func cancelCreditWait(_ id: UInt64) {
        guard creditWaiter?.id == id else { return }
        creditWaiter?.cont.resume(throwing: CancellationError())
        creditWaiter = nil
    }

    /// Sends an explicit `.eof` half-close marker indicating no more outgoing data, after all data sent before.
    public func sendEOF() async throws {
        try await inTurn {
            guard !closed else { return }
            try await sendFrame(BinaryTunnelFrame(channelID: channelID, opcode: .eof).encode())
        }
    }

    /// Sends an explicit `.error` frame and closes the channel.
    public func sendError(_ message: String) async {
        if !closed {
            try? await sendFrame(
                BinaryTunnelFrame(channelID: channelID, opcode: .error, payload: Data(message.utf8)).encode()
            )
        }
        await finishLocally(error: message)
    }

    /// Closes this channel and notifies the remote peer.
    public func close() async {
        if !closed {
            try? await sendFrame(BinaryTunnelFrame(channelID: channelID, opcode: .close).encode())
        }
        await finishLocally(error: nil)
    }

    /// Returns the terminal remote error message, if closed with an error frame.
    public func lastError() -> String? {
        remoteError
    }

    /// Whether the peer marked the end of its data with an `.eof` frame.
    ///
    /// ``incoming`` ends the same way after an `.eof`, a `.close` and a lost connection, so a
    /// receiver that needs the complete data must check this before it uses what it received.
    public func receivedEOF() -> Bool {
        remoteEOF
    }

    // MARK: - Internal Demux Callbacks

    func deliverIncomingData(_ payload: Data) async {
        guard !closed, !remoteEOF else { return }
        if await !inbox.push(payload) {
            await sendError("Peer exceeded the receive window of channel \(channelID).")
        }
    }

    func grantSendCredits(_ bytes: UInt32) {
        // Capped, because a faulty peer could grant any amount.
        sendWindowRemaining = min(sendWindowRemaining + Int(bytes), BinaryTunnelFrame.maximumSendWindow)
        resumeSender()
    }

    func handleRemoteEOF() async {
        guard !closed else { return }
        remoteEOF = true
        await inbox.finish()
    }

    func handleRemoteClose(error: String?) async {
        await finishLocally(error: error)
    }

    private func finishLocally(error: String?) async {
        guard !closed else { return }
        closed = true
        if let error { remoteError = error }
        creditWaiter?.cont.resume(throwing: DaemonError.operationFailed(error ?? "Binary tunnel channel \(channelID) closed."))
        creditWaiter = nil
        await inbox.finish()
        await onClosed(channelID)
    }
}

/// Manages concurrent ``BinaryTunnelChannel`` streams over one Plane 2 binary transport.
public actor BinaryTunnelMultiplexer {
    public typealias OpenHandler = @Sendable (BinaryTunnelChannel, BinaryTunnelOpenRequest) async -> BinaryTunnelOpenAck

    private let isClient: Bool
    private let sendRawFrame: @Sendable (Data) async throws -> Void
    private var nextChannelID: UInt32
    private var channels: [UInt32: BinaryTunnelChannel] = [:]
    private var pendingOpens: [UInt32: (kind: BinaryTunnelChannelKind, cont: CheckedContinuation<(BinaryTunnelChannel, BinaryTunnelOpenAck), any Error>)] = [:]
    private var openHandler: OpenHandler?
    private var closed = false
    /// Open handlers that have not answered yet, also those whose channel the peer has closed already.
    private var openingCount = 0
    /// Most channels one peer may have open at once. Each holds sockets, tasks and buffers.
    private static let maximumOpenChannels = 256
    /// Most `.mcp` channels among them. Each has an MCP server that keeps requests and answers in memory.
    private static let maximumMCPChannels = 4

    public init(
        isClient: Bool,
        sendRawFrame: @escaping @Sendable (Data) async throws -> Void,
        onOpenChannel: OpenHandler? = nil
    ) {
        self.isClient = isClient
        self.sendRawFrame = sendRawFrame
        // Odd channel IDs for client-initiated streams, even for daemon-initiated streams.
        self.nextChannelID = isClient ? 1 : 2
        self.openHandler = onOpenChannel
    }

    public func setOpenHandler(_ handler: OpenHandler?) {
        self.openHandler = handler
    }

    /// Opens a new multiplexed binary tunnel channel to the peer and awaits `openAck`.
    public func openChannel(
        kind: BinaryTunnelChannelKind,
        params: [String: DaemonValue] = [:],
        initialWindowBytes: UInt32 = BinaryTunnelFrame.defaultWindowBytes
    ) async throws -> (channel: BinaryTunnelChannel, ack: BinaryTunnelOpenAck) {
        guard !closed else { throw DaemonError.operationFailed("BinaryTunnelMultiplexer is closed.") }
        let cid = nextChannelID
        nextChannelID &+= 2
        if nextChannelID == 0 { nextChannelID = isClient ? 1 : 2 }

        let req = BinaryTunnelOpenRequest(kind: kind, initialWindowBytes: initialWindowBytes, params: params)
        let reqPayload = try CBORCodableEncoder().encode(req)
        let frame = BinaryTunnelFrame(channelID: cid, opcode: .open, payload: reqPayload).encode()

        let (channel, ack): (BinaryTunnelChannel, BinaryTunnelOpenAck) = try await withCheckedThrowingContinuation {
            (cont: CheckedContinuation<(BinaryTunnelChannel, BinaryTunnelOpenAck), any Error>) in
            pendingOpens[cid] = (kind: kind, cont: cont)
            Task {
                do {
                    try await sendRawFrame(frame)
                } catch {
                    self.failPendingOpen(channelID: cid, error: error)
                }
            }
        }
        return (channel: channel, ack: ack)
    }

    /// Routes one received Plane 2 binary tunnel frame (`0x02...`) to its channel.
    public func handleIncomingFrame(_ rawFrame: Data) async {
        guard !closed else { return }
        guard let frame = try? BinaryTunnelFrame.decode(rawFrame) else { return }

        switch frame.opcode {
        case .open:
            guard let req = try? CBORCodableDecoder().decode(BinaryTunnelOpenRequest.self, from: frame.payload) else {
                let ack = BinaryTunnelOpenAck(ok: false, error: "Malformed BinaryTunnelOpenRequest.")
                if let payload = try? CBORCodableEncoder().encode(ack) {
                    try? await sendRawFrame(BinaryTunnelFrame(channelID: frame.channelID, opcode: .openAck, payload: payload).encode())
                }
                return
            }
            guard let handler = openHandler else {
                let ack = BinaryTunnelOpenAck(ok: false, error: "Remote peer does not accept incoming '\(req.kind.rawValue)' tunnel channels.")
                if let payload = try? CBORCodableEncoder().encode(ack) {
                    try? await sendRawFrame(BinaryTunnelFrame(channelID: frame.channelID, opcode: .openAck, payload: payload).encode())
                }
                return
            }
            // Reusing the ID of an open channel would orphan the old one with its sockets open.
            guard channels[frame.channelID] == nil,
                  max(channels.count, openingCount) < Self.maximumOpenChannels,
                  req.kind != .mcp || channels.values.count(where: { $0.kind == .mcp }) < Self.maximumMCPChannels else {
                let reason = channels[frame.channelID] != nil
                    ? "Tunnel channel ID \(frame.channelID) is already open."
                    : "Too many open tunnel channels."
                if channels[frame.channelID] == nil,
                   let payload = try? CBORCodableEncoder().encode(BinaryTunnelOpenAck(ok: false, error: reason)) {
                    try? await sendRawFrame(BinaryTunnelFrame(channelID: frame.channelID, opcode: .openAck, payload: payload).encode())
                }
                return
            }
            let channel = BinaryTunnelChannel(
                channelID: frame.channelID,
                kind: req.kind,
                initialSendWindow: req.initialWindowBytes,
                holdsFramesUntilAcknowledged: true,
                sendRawFrame: sendRawFrame,
                onClosed: { [weak self] cid in
                    await self?.removeChannel(cid)
                }
            )
            channels[frame.channelID] = channel
            openingCount += 1
            // Opening can take long, such as looking up a host name, and must not hold up the other channels.
            // What the peer sends on this one meanwhile waits in its inbox.
            Task { await self.accept(channel, req, with: handler) }

        case .openAck:
            guard let pending = pendingOpens.removeValue(forKey: frame.channelID) else { return }
            guard let ack = try? CBORCodableDecoder().decode(BinaryTunnelOpenAck.self, from: frame.payload) else {
                pending.cont.resume(throwing: DaemonError.operationFailed("Malformed BinaryTunnelOpenAck."))
                return
            }
            if ack.ok {
                let channel = BinaryTunnelChannel(
                    channelID: frame.channelID,
                    kind: pending.kind,
                    initialSendWindow: ack.initialWindowBytes,
                    sendRawFrame: sendRawFrame,
                    onClosed: { [weak self] cid in
                        await self?.removeChannel(cid)
                    }
                )
                channels[frame.channelID] = channel
                pending.cont.resume(returning: (channel, ack))
            } else {
                pending.cont.resume(throwing: DaemonError.operationFailed(ack.error ?? "Tunnel channel '\(pending.kind.rawValue)' rejected."))
            }

        case .data:
            if let ch = channels[frame.channelID] {
                await ch.deliverIncomingData(frame.payload)
            }

        case .credit:
            if let ch = channels[frame.channelID], let grant = BinaryTunnelFrame.decodeCredit(frame.payload) {
                await ch.grantSendCredits(grant)
            }

        case .eof:
            if let ch = channels[frame.channelID] {
                await ch.handleRemoteEOF()
            }

        case .close:
            if let ch = channels.removeValue(forKey: frame.channelID) {
                await ch.handleRemoteClose(error: nil)
            }

        case .error:
            let msg = String(data: frame.payload, encoding: .utf8) ?? "Remote tunnel error"
            if let ch = channels.removeValue(forKey: frame.channelID) {
                await ch.handleRemoteClose(error: msg)
            }
        }
    }

    private func accept(
        _ channel: BinaryTunnelChannel, _ request: BinaryTunnelOpenRequest, with handler: OpenHandler
    ) async {
        let ack = await handler(channel, request)
        openingCount -= 1
        if !ack.ok {
            // The peer may have closed the channel meanwhile, and used its ID again.
            if channels[channel.channelID] === channel { channels.removeValue(forKey: channel.channelID) }
            await channel.handleRemoteClose(error: ack.error)
        }
        if let payload = try? CBORCodableEncoder().encode(ack) {
            try? await sendRawFrame(
                BinaryTunnelFrame(channelID: channel.channelID, opcode: .openAck, payload: payload).encode()
            )
        }
        if ack.ok { await channel.releaseHeldFrames() }
    }

    /// Ends all channels, without telling the peer.
    public func closeAll(reason: String = "Multiplexer closed.") async {
        guard !closed else { return }
        closed = true
        let openChannels = Array(channels.values)
        channels.removeAll()
        for ch in openChannels {
            await ch.handleRemoteClose(error: reason)
        }
        let pending = pendingOpens
        pendingOpens.removeAll()
        for (_, p) in pending {
            p.cont.resume(throwing: DaemonError.operationFailed(reason))
        }
    }

    private func removeChannel(_ cid: UInt32) {
        channels.removeValue(forKey: cid)
    }

    private func failPendingOpen(channelID: UInt32, error: any Error) {
        if let pending = pendingOpens.removeValue(forKey: channelID) {
            pending.cont.resume(throwing: error)
        }
    }
}
