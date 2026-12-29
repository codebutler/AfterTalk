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

/// Flow-controlled bidirectional byte/chunk channel multiplexed over Plane 2.
///
/// Tracks remote send credits so producers suspend cooperatively when the
/// peer's receive window reaches zero (preventing OOM in WASI browsers or slow
/// WAN WebRTC sessions) and automatically sends `.credit` grants as local
/// consumers drain received chunks.
public actor BinaryTunnelChannel {
    public nonisolated let channelID: UInt32
    public nonisolated let kind: BinaryTunnelChannelKind
    public nonisolated let incoming: AsyncStream<Data>

    private let incomingContinuation: AsyncStream<Data>.Continuation
    private let sendRawFrame: @Sendable (Data) async throws -> Void
    private let onClosed: @Sendable (UInt32) async -> Void

    private var sendWindowRemaining: Int
    private var creditWaiters: [CheckedContinuation<Void, any Error>] = []
    private var unackedReceivedBytes: Int = 0
    private let receiveWindowThreshold: Int
    private var closed = false
    private var remoteError: String?

    init(
        channelID: UInt32,
        kind: BinaryTunnelChannelKind,
        initialSendWindow: UInt32,
        receiveWindowBytes: UInt32 = BinaryTunnelFrame.defaultWindowBytes,
        sendRawFrame: @escaping @Sendable (Data) async throws -> Void,
        onClosed: @escaping @Sendable (UInt32) async -> Void
    ) {
        self.channelID = channelID
        self.kind = kind
        self.sendWindowRemaining = max(BinaryTunnelFrame.defaultChunkSize, Int(initialSendWindow))
        self.receiveWindowThreshold = max(BinaryTunnelFrame.defaultChunkSize, Int(receiveWindowBytes) / 2)
        self.sendRawFrame = sendRawFrame
        self.onClosed = onClosed
        let (stream, cont) = AsyncStream.makeStream(of: Data.self)
        self.incoming = stream
        self.incomingContinuation = cont
    }

    /// Sends raw bytes in flow-controlled chunks (default ≤ 32 KiB per SCTP/WS frame).
    public func send(_ data: Data) async throws {
        guard !closed else {
            throw DaemonError.operationFailed(remoteError ?? "Binary tunnel channel \(channelID) is closed.")
        }
        if data.isEmpty {
            try await sendRawFrame(BinaryTunnelFrame(channelID: channelID, opcode: .data, payload: Data()).encode())
            return
        }

        var offset = data.startIndex
        while offset < data.endIndex {
            guard !closed else {
                throw DaemonError.operationFailed(remoteError ?? "Binary tunnel channel \(channelID) closed mid-transfer.")
            }
            // Wait cooperatively if the peer's receive credit window is exhausted.
            while sendWindowRemaining <= 0 && !closed {
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
                    if closed {
                        cont.resume(throwing: DaemonError.operationFailed(remoteError ?? "Channel closed waiting for credit."))
                    } else if sendWindowRemaining > 0 {
                        cont.resume()
                    } else {
                        creditWaiters.append(cont)
                    }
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
            try await sendRawFrame(BinaryTunnelFrame(channelID: channelID, opcode: .data, payload: slice).encode())
            offset = nextOffset
        }
    }

    /// Sends an explicit `.eof` half-close marker indicating no more outgoing data.
    public func sendEOF() async throws {
        guard !closed else { return }
        try await sendRawFrame(BinaryTunnelFrame(channelID: channelID, opcode: .eof).encode())
    }

    /// Sends an explicit `.error` frame and closes the channel.
    public func sendError(_ message: String) async {
        if !closed {
            try? await sendRawFrame(
                BinaryTunnelFrame(channelID: channelID, opcode: .error, payload: Data(message.utf8)).encode()
            )
        }
        await finishLocally(error: message)
    }

    /// Closes this channel and notifies the remote peer.
    public func close() async {
        if !closed {
            try? await sendRawFrame(BinaryTunnelFrame(channelID: channelID, opcode: .close).encode())
        }
        await finishLocally(error: nil)
    }

    /// Returns the terminal remote error message, if closed with an error frame.
    public func lastError() -> String? {
        remoteError
    }

    // MARK: - Internal Demux Callbacks

    func deliverIncomingData(_ payload: Data) async {
        guard !closed else { return }
        incomingContinuation.yield(payload)
        unackedReceivedBytes += payload.count
        if unackedReceivedBytes >= receiveWindowThreshold {
            let grant = UInt32(clamping: unackedReceivedBytes)
            unackedReceivedBytes = 0
            try? await sendRawFrame(
                BinaryTunnelFrame(channelID: channelID, opcode: .credit, payload: BinaryTunnelFrame.encodeCredit(grant)).encode()
            )
        }
    }

    func grantSendCredits(_ bytes: UInt32) {
        sendWindowRemaining += Int(bytes)
        let waiters = creditWaiters
        creditWaiters.removeAll()
        for w in waiters { w.resume() }
    }

    func handleRemoteEOF() {
        incomingContinuation.finish()
    }

    func handleRemoteClose(error: String?) async {
        await finishLocally(error: error)
    }

    private func finishLocally(error: String?) async {
        guard !closed else { return }
        closed = true
        if let error { remoteError = error }
        incomingContinuation.finish()
        let waiters = creditWaiters
        creditWaiters.removeAll()
        let err = DaemonError.operationFailed(error ?? "Binary tunnel channel \(channelID) closed.")
        for w in waiters { w.resume(throwing: err) }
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
            let channel = BinaryTunnelChannel(
                channelID: frame.channelID,
                kind: req.kind,
                initialSendWindow: req.initialWindowBytes,
                sendRawFrame: sendRawFrame,
                onClosed: { [weak self] cid in
                    await self?.removeChannel(cid)
                }
            )
            channels[frame.channelID] = channel
            let ack = await handler(channel, req)
            if !ack.ok {
                channels.removeValue(forKey: frame.channelID)
                await channel.handleRemoteClose(error: ack.error)
            }
            if let payload = try? CBORCodableEncoder().encode(ack) {
                try? await sendRawFrame(BinaryTunnelFrame(channelID: frame.channelID, opcode: .openAck, payload: payload).encode())
            }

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

    public func closeAll() async {
        guard !closed else { return }
        closed = true
        let openChannels = Array(channels.values)
        channels.removeAll()
        for ch in openChannels {
            await ch.handleRemoteClose(error: "Multiplexer closed.")
        }
        let pending = pendingOpens
        pendingOpens.removeAll()
        for (_, p) in pending {
            p.cont.resume(throwing: DaemonError.operationFailed("Multiplexer closed."))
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
