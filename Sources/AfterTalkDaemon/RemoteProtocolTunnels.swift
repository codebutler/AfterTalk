// RemoteProtocolTunnels.swift
// AfterTalkDaemon
//
// Phase 3: Full Classic Mac protocol tunnel parity over Plane 2 multiplexed
// `BinaryTunnelChannel` streams (`BinaryTunnelMultiplexer`):
// - `TunneledAFPTransport: AFPTransport` (File Browser, Quick Look, Resource Viewer)
// - `TunneledAppleTalkDatagramIO: AppleTalkDatagramIO` (NBP, AEP Ping, PAP / LaserWriter Utility)
// - `TunneledTimbuktuTransportProvider: TimbuktuTransportProvider` + `TunneledTimbuktuStreamTransport`
// - `TunneledEPPCByteStream: EPPCByteStream` (Program Linking & Script Editor)
// - `TunneledANADatagramTransport: ANADatagramTransport` (ANA Remote Control + Audio)
// - `TunneledPacketMonitorStream` (Batched live Packet Monitor streaming)
//
// Wire efficiency:
// - All binary protocol payloads travel over RFC 8949 Major Type 2 byte strings
//   or direct raw Plane 2 `.data` chunks — zero base64 overhead.
// - All daemon-side socket I/O uses SwiftNIO / non-blocking `AppleTalkDatagramOpener`
//   (never blocking Swift's cooperative thread pool).

#if !os(WASI)

public import Foundation
public import AFPProtocol
import AFPSession
public import AppleTalkCore
public import TimbuktuProtocol
public import PPCToolbox
public import AppleNetworkAssistant
import AfterTalkClient
import Shared
import Utilities
import NIOCore
import NIOPosix

// MARK: - Framed Sub-Message Codec over a BinaryTunnelChannel

/// Length-prefixed sub-message framing (`[u32 BE length][bytes]`) inside a single
/// streaming ``BinaryTunnelChannel`` so arbitrary CBOR RPCs and datagrams preserve
/// exact message boundaries across 32 KiB SCTP/WebRTC chunk splits.
public enum TunnelMessageFraming {
    public static func encode(_ payload: Data) -> Data {
        var out = Data(capacity: 4 + payload.count)
        let len = UInt32(payload.count)
        out.append(UInt8((len >> 24) & 0xFF))
        out.append(UInt8((len >> 16) & 0xFF))
        out.append(UInt8((len >> 8) & 0xFF))
        out.append(UInt8(len & 0xFF))
        out.append(payload)
        return out
    }

    /// Splits a channel into messages. Reads from the channel only when the consumer asks for
    /// the next message, so the channel's flow control reaches the sender.
    public static func makeMessageStream(from channel: BinaryTunnelChannel) -> AsyncStream<Data> {
        let reader = MessageReader(channel: channel)
        return AsyncStream(unfolding: { try? await reader.next() })
    }

    /// Reassembles length-prefixed messages for one consumer.
    actor MessageReader {
        private let channel: BinaryTunnelChannel
        private var buffer = Data()

        init(channel: BinaryTunnelChannel) {
            self.channel = channel
        }

        /// The next message, or `nil` at the end of the stream.
        /// - Throws: `CancellationError` if the task is cancelled while it waits. The next call goes on
        ///   where this one stopped.
        func next() async throws -> Data? {
            while true {
                if buffer.count >= 4 {
                    let length = buffer.prefix(4).reduce(0) { $0 << 8 | Int($1) }
                    guard length <= 32 * 1024 * 1024 else { return nil }
                    if buffer.count >= 4 + length {
                        let message = Data(buffer.dropFirst(4).prefix(length))
                        buffer = Data(buffer.dropFirst(4 + length))
                        return message
                    }
                }
                guard let chunk = try await channel.nextChunk() else { return nil }
                buffer.append(chunk)
            }
        }
    }
}

// MARK: - 1. Tunneled AFPTransport (`AFPProtocol.AFPTransport`)

/// CBOR RPC message exchanged over a `.afp` binary tunnel channel.
enum TunneledAFPMessage: Codable, Sendable {
    case connect(reqID: UInt64)
    case disconnect(reqID: UInt64)
    case getServerStatus(reqID: UInt64)
    case openSession(reqID: UInt64)
    case sendCommand(reqID: UInt64, commandData: Data)
    case sendWrite(reqID: UInt64, commandData: Data, writeData: Data)

    case replyData(reqID: UInt64, data: Data, maxWriteSize: Int?)
    case replyOK(reqID: UInt64, maxWriteSize: Int?)
    case replyError(reqID: UInt64, message: String, afpErrorCode: Int32?, afpErrorPayload: Data?)
    case attention(code: UInt16)
}

/// Client-side ``AFPTransport`` tunneling AFP/DSI and AFP/ASP traffic over a
/// remote daemon's Plane 2 `.afp` channel.
public actor TunneledAFPTransport: AFPTransport {
    private let mux: BinaryTunnelMultiplexer
    private let openParams: [String: DaemonValue]

    private var channel: BinaryTunnelChannel?
    private var readerTask: Task<Void, Never>?
    private var nextReqID: UInt64 = 1
    private var pending: [UInt64: CheckedContinuation<Data, any Error>] = [:]
    private var attentionHandlers: [@Sendable (UInt16) -> Void] = []
    private var cachedMaxWriteSize: Int = 65_536

    public var maximumWriteSize: Int {
        cachedMaxWriteSize
    }

    public init(
        mux: BinaryTunnelMultiplexer,
        host: String,
        port: UInt16 = 548,
        transportType: String = "tcp",
        interface: String? = nil
    ) {
        self.mux = mux
        var params: [String: DaemonValue] = [
            "transport_type": .string(transportType),
            "host": .string(host),
            "port": .int(Int(port)),
        ]
        if let interface, !interface.isEmpty {
            params["interface"] = .string(interface)
        }
        self.openParams = params
    }

    public func connect() async throws {
        if channel == nil {
            let (ch, _) = try await mux.openChannel(kind: .afp, params: openParams)
            self.channel = ch
            let messages = TunnelMessageFraming.makeMessageStream(from: ch)
            self.readerTask = Task { [weak self] in
                for await raw in messages {
                    guard let self else { break }
                    await self.handleIncoming(raw)
                }
                await self?.channelEnded(ch)
            }
        }
        _ = try await call { .connect(reqID: $0) }
    }

    public func disconnect() async {
        if channel != nil {
            _ = try? await call { .disconnect(reqID: $0) }
        }
        readerTask?.cancel()
        readerTask = nil
        if let ch = channel {
            channel = nil
            await ch.close()
        }
        failAllPending("AFP tunnel disconnected.")
    }

    public func getServerStatus() async throws -> Data {
        try await call { .getServerStatus(reqID: $0) }
    }

    public func openSession() async throws {
        _ = try await call { .openSession(reqID: $0) }
    }

    public func sendAFPCommand(_ commandData: Data) async throws -> Data {
        try await call { .sendCommand(reqID: $0, commandData: commandData) }
    }

    public func sendAFPWrite(_ commandData: Data, writeData: Data) async throws -> Data {
        try await call { .sendWrite(reqID: $0, commandData: commandData, writeData: writeData) }
    }

    public func onAttention(_ handler: @escaping @Sendable (UInt16) -> Void) async {
        attentionHandlers.append(handler)
    }

    private func call(_ build: (UInt64) -> TunneledAFPMessage) async throws -> Data {
        guard let ch = channel else {
            throw DaemonError.operationFailed("TunneledAFPTransport is not connected.")
        }
        let rid = nextReqID
        nextReqID += 1
        let msg = build(rid)
        let framed = TunnelMessageFraming.encode(try CBORCodableEncoder().encode(msg))
        return try await withCheckedThrowingContinuation { cont in
            pending[rid] = cont
            Task {
                do {
                    try await ch.send(framed)
                } catch {
                    self.failOne(rid, error: error)
                }
            }
        }
    }

    private func handleIncoming(_ raw: Data) {
        guard let msg = try? CBORCodableDecoder().decode(TunneledAFPMessage.self, from: raw) else { return }
        switch msg {
        case .replyData(let rid, let data, let maxW):
            if let maxW, maxW > 0 { cachedMaxWriteSize = maxW }
            pending.removeValue(forKey: rid)?.resume(returning: data)
        case .replyOK(let rid, let maxW):
            if let maxW, maxW > 0 { cachedMaxWriteSize = maxW }
            pending.removeValue(forKey: rid)?.resume(returning: Data())
        case .replyError(let rid, let err, let afpCode, let afpPayload):
            if let afpCode {
                pending.removeValue(forKey: rid)?.resume(
                    throwing: AFPError.afpError(code: afpCode, payload: afpPayload ?? Data())
                )
            } else {
                pending.removeValue(forKey: rid)?.resume(throwing: DaemonError.operationFailed(err))
            }
        case .attention(let code):
            for handler in attentionHandlers { handler(code) }
        default:
            break
        }
    }

    private func failOne(_ id: UInt64, error: any Error) {
        pending.removeValue(forKey: id)?.resume(throwing: error)
    }

    /// Fails the requests that wait for `ended`. After a reconnect the waiting requests belong to the
    /// new channel, and the end of the old one says nothing about them.
    private func channelEnded(_ ended: BinaryTunnelChannel) {
        guard channel === ended else { return }
        failAllPending("AFP tunnel closed.")
    }

    private func failAllPending(_ message: String) {
        let all = pending
        pending.removeAll()
        let err = DaemonError.operationFailed(message)
        for (_, cont) in all { cont.resume(throwing: err) }
    }
}

// MARK: - 2. Tunneled AppleTalkDatagramIO (`AppleTalkCore.AppleTalkDatagramIO`)

/// Wire payload carried over a `.ddp` binary tunnel channel.
enum TunneledDDPMessage: Codable, Sendable {
    case setLocalAddress(network: UInt16, node: UInt8)
    case datagram(
        sourceNet: UInt16,
        sourceNode: UInt8,
        sourceSocket: UInt8,
        destNet: UInt16,
        destNode: UInt8,
        destSocket: UInt8,
        protocolType: UInt8,
        payload: Data
    )
}

/// Client-side ``AppleTalkDatagramIO`` tunneling AppleTalk DDP datagrams over
/// a remote daemon's Plane 2 `.ddp` channel (enabling remote NBP discovery, AEP
/// ping, PAP / LaserWriter Utility, and AppleTalk Inspector).
public actor TunneledAppleTalkDatagramIO: AppleTalkDatagramIO {
    private let mux: BinaryTunnelMultiplexer
    private let transportType: String
    private var channel: BinaryTunnelChannel?
    /// Received datagrams that nobody has read yet. DDP is best effort, so the oldest are dropped when
    /// there are too many.
    private let received = DatagramQueue(capacity: DatagramQueue.serviceCapacity)
    private var readerTask: Task<Void, Never>?
    private var isClosed = false
    private var localNet: UInt16 = 0
    private var localNode: UInt8 = 0

    public init(mux: BinaryTunnelMultiplexer, transportType: String = "ethertalk") {
        self.mux = mux
        self.transportType = transportType
    }

    public func open(interface: String, promiscuous: Bool) async throws {
        guard channel == nil else { return }
        let (ch, _) = try await mux.openChannel(
            kind: .ddp,
            params: [
                "interface": .string(interface),
                "transport_type": .string(transportType),
                "promiscuous": .bool(promiscuous),
            ]
        )
        self.channel = ch
        let msgs = TunnelMessageFraming.makeMessageStream(from: ch)
        self.readerTask = Task { [weak self] in
            for await raw in msgs {
                guard let self else { break }
                await self.handleIncoming(raw)
            }
            await self?.finishReaders()
        }
    }

    public func close() async {
        guard !isClosed else { return }
        isClosed = true
        readerTask?.cancel()
        readerTask = nil
        if let ch = channel {
            channel = nil
            await ch.close()
        }
        finishReaders()
    }

    public func setLocalAddress(network: UInt16, node: UInt8) async throws {
        localNet = network
        localNode = node
        guard let ch = channel else { return }
        let msg = TunneledDDPMessage.setLocalAddress(network: network, node: node)
        try await ch.send(TunnelMessageFraming.encode(try CBORCodableEncoder().encode(msg)))
    }

    public func sendDDP(
        destination: AppleTalkAddress,
        sourceSocket: UInt8,
        protocolType: UInt8,
        payload: Data
    ) async throws {
        guard let ch = channel, !isClosed else {
            throw DaemonError.operationFailed("TunneledAppleTalkDatagramIO is closed.")
        }
        let msg = TunneledDDPMessage.datagram(
            sourceNet: localNet,
            sourceNode: localNode,
            sourceSocket: sourceSocket,
            destNet: destination.network,
            destNode: destination.node,
            destSocket: destination.socket,
            protocolType: protocolType,
            payload: payload
        )
        try await ch.send(TunnelMessageFraming.encode(try CBORCodableEncoder().encode(msg)))
    }

    public func sendDDPBatch(
        destination: AppleTalkAddress,
        sourceSocket: UInt8,
        protocolType: UInt8,
        payloads: [Data]
    ) async throws {
        for payload in payloads {
            try await sendDDP(
                destination: destination,
                sourceSocket: sourceSocket,
                protocolType: protocolType,
                payload: payload
            )
        }
    }

    public func readDDP() async throws -> AppleTalkDatagram? {
        do {
            return try await received.pop()
        } catch AppleTalkIOError.deviceClosed {
            return nil
        }
    }

    private func handleIncoming(_ raw: Data) {
        guard let msg = try? CBORCodableDecoder().decode(TunneledDDPMessage.self, from: raw) else { return }
        if case .datagram(let sn, let snode, let ss, let dn, let dnode, let ds, let proto, let payload) = msg {
            received.push(AppleTalkDatagram(
                sourceNet: sn,
                sourceNode: snode,
                sourceSocket: ss,
                destinationNet: dn,
                destinationNode: dnode,
                destinationSocket: ds,
                protocolType: proto,
                payload: payload
            ))
        }
    }

    private func finishReaders() {
        isClosed = true
        // What arrived before the end can still be read.
        received.close(keepingQueued: true)
    }
}

// MARK: - 3. Tunneled TimbuktuTransportProvider & TimbuktuStreamTransport

/// Client-side ``TimbuktuStreamTransport`` carrying raw unframed Timbuktu screen/control
/// stream bytes directly over a `.timbuktu` binary tunnel channel.
public actor TunneledTimbuktuStreamTransport: TimbuktuStreamTransport {
    private let channel: BinaryTunnelChannel
    private var buffer = Data()
    private var ended = false

    init(channel: BinaryTunnelChannel) {
        self.channel = channel
    }

    public func send(_ data: Data) async throws {
        try await channel.send(data)
    }

    public func receive(maxBytes: Int) async throws -> Data? {
        if !buffer.isEmpty {
            let n = min(maxBytes, buffer.count)
            let out = Data(buffer.prefix(n))
            buffer.discardFirst(n)
            return out
        }
        if ended { return nil }
        guard let chunk = try await channel.nextChunk() else {
            ended = true
            return nil
        }
        if chunk.count <= maxBytes {
            return chunk
        }
        let out = Data(chunk.prefix(maxBytes))
        buffer.append(chunk.dropFirst(maxBytes))
        return out
    }

    public func close() async {
        ended = true
        await channel.close()
    }
}

/// Client-side ``TimbuktuTransportProvider`` tunneling Timbuktu Pro transactions
/// and raw byte streams through a remote daemon.
public final class TunneledTimbuktuTransportProvider: TimbuktuTransportProvider, Sendable {
    public let endpointDescription: String
    private let mux: BinaryTunnelMultiplexer
    private let host: String
    private let transactionPort: UInt16

    public init(
        mux: BinaryTunnelMultiplexer,
        host: String,
        transactionPort: UInt16 = 407
    ) {
        self.mux = mux
        self.host = host
        self.transactionPort = transactionPort
        self.endpointDescription = "remote:\(host):\(transactionPort)"
    }

    public func sendTransaction(_ payload: Data, timeout: Duration) async throws -> Data {
        let timeoutMs = Int(timeout.components.seconds * 1000) + Int(timeout.components.attoseconds / 1_000_000_000_000_000)
        let (ch, _) = try await mux.openChannel(
            kind: .timbuktu,
            params: [
                "mode": .string("tx"),
                "host": .string(host),
                "port": .int(Int(transactionPort)),
                "timeout_ms": .int(max(250, timeoutMs)),
            ]
        )
        defer { Task { await ch.close() } }
        try await ch.send(payload)
        try await ch.sendEOF()
        var reply = Data()
        for await chunk in ch.incoming {
            reply.append(chunk)
        }
        if let err = await ch.lastError() {
            throw DaemonError.operationFailed(err)
        }
        return reply
    }

    public func openStream(port: UInt16, timeout: Duration) async throws -> any TimbuktuStreamTransport {
        let timeoutMs = Int(timeout.components.seconds * 1000) + Int(timeout.components.attoseconds / 1_000_000_000_000_000)
        let (ch, _) = try await mux.openChannel(
            kind: .timbuktu,
            params: [
                "mode": .string("stream"),
                "host": .string(host),
                "port": .int(Int(port)),
                "timeout_ms": .int(max(250, timeoutMs)),
            ]
        )
        return TunneledTimbuktuStreamTransport(channel: ch)
    }
}

// MARK: - 4. Tunneled EPPCByteStream (`PPCToolbox.EPPCByteStream`)

/// Client-side ``EPPCByteStream`` tunneling Program Linking / Mac OS 9 `eppc://`
/// (TCP 3031) over a remote daemon's Plane 2 `.eppc` channel.
public actor TunneledEPPCByteStream: EPPCByteStream {
    private let channel: BinaryTunnelChannel
    private var ended = false

    public init(channel: BinaryTunnelChannel) {
        self.channel = channel
    }

    public static func connect(
        via mux: BinaryTunnelMultiplexer,
        host: String,
        port: UInt16 = 3031
    ) async throws -> TunneledEPPCByteStream {
        let (ch, _) = try await mux.openChannel(
            kind: .eppc,
            params: [
                "host": .string(host),
                "port": .int(Int(port)),
            ]
        )
        return TunneledEPPCByteStream(channel: ch)
    }

    public func write(_ data: Data) async throws {
        try await channel.send(data)
    }

    public func read() async throws -> Data? {
        if ended { return nil }
        guard let chunk = try await channel.nextChunk() else {
            ended = true
            return nil
        }
        return chunk
    }

    public func close() async {
        ended = true
        await channel.close()
    }
}

// MARK: - 5. Tunneled ANADatagramTransport (ANA UDP + Audio)

/// Wire packet for ANA UDP / Audio datagrams over a `.anaUDP` binary tunnel channel.
/// Layout: `[u16 BE handlerID][payload]` (identical to NetCommander UDP wire header).
public actor TunneledANADatagramTransport: ANADatagramTransport {
    public nonisolated let transportKind: ANATransportKind = .udpIPv4
    public nonisolated let maxPayloadSize: Int = 1450
    public nonisolated let localNetAddress: ANANetAddress

    private let channel: BinaryTunnelChannel
    private let messages: TunnelMessageFraming.MessageReader
    private var closed = false

    public init(channel: BinaryTunnelChannel, localNetAddress: ANANetAddress) {
        self.channel = channel
        self.localNetAddress = localNetAddress
        self.messages = TunnelMessageFraming.MessageReader(channel: channel)
    }

    public static func connect(
        via mux: BinaryTunnelMultiplexer,
        host: String,
        port: UInt16 = 3283,
        includeAudio: Bool = false
    ) async throws -> TunneledANADatagramTransport {
        let (ch, ack) = try await mux.openChannel(
            kind: .anaUDP,
            params: [
                "host": .string(host),
                "port": .int(Int(port)),
                "include_audio": .bool(includeAudio),
            ]
        )
        let localIP = ack.metadata["local_ip"]?.stringValue ?? "127.0.0.1"
        let parts = localIP.split(separator: ".").compactMap { UInt8($0) }
        let ipTuple: (UInt8, UInt8, UInt8, UInt8) = parts.count == 4 ? (parts[0], parts[1], parts[2], parts[3]) : (127, 0, 0, 1)
        let ip0: UInt32 = UInt32(ipTuple.0) << 24
        let ip1: UInt32 = UInt32(ipTuple.1) << 16
        let ip2: UInt32 = UInt32(ipTuple.2) << 8
        let ip3: UInt32 = UInt32(ipTuple.3)
        let ipv4U32: UInt32 = ip0 | ip1 | ip2 | ip3
        let localPort = UInt16(clamping: ack.metadata["local_port"]?.intValue ?? 0)
        return TunneledANADatagramTransport(
            channel: ch,
            localNetAddress: .ipv4(address: ipv4U32, port: localPort)
        )
    }

    public func send(_ datagram: ANADatagram) async throws {
        var wire = Data(capacity: 2 + datagram.payload.count)
        wire.append(UInt8((datagram.handlerID >> 8) & 0xFF))
        wire.append(UInt8(datagram.handlerID & 0xFF))
        wire.append(datagram.payload)
        try await channel.send(TunnelMessageFraming.encode(wire))
    }

    public func receive() async throws -> ANADatagram? {
        if closed { return nil }
        guard let msg = try await messages.next() else {
            closed = true
            return nil
        }
        guard msg.count >= 2 else { return nil }
        let s = msg.startIndex
        let handlerID = (UInt16(msg[s]) << 8) | UInt16(msg[s + 1])
        let payload = msg.count > 2 ? Data(msg[(s + 2)...]) : Data()
        return ANADatagram(handlerID: handlerID, payload: payload)
    }

    public func close() async {
        closed = true
        await channel.close()
    }
}

// MARK: - 6. Batched Live Packet Monitor Streaming

/// Compact CBOR-serializable packet summary item streamed in batches over `.packetMonitor`.
public struct TunneledPacketBatchItem: Codable, Equatable, Sendable {
    public var id: UInt64
    public var timestamp: Date
    public var interface: String
    public var protocolLabel: String
    public var sourceAddress: String
    public var destinationAddress: String
    public var sourceMAC: String?
    public var destinationMAC: String?
    public var length: Int
    public var summary: String
    /// Frame bytes, with credentials zeroed (``DecodedAppleTalkPacket/redactedPayload``).
    public var rawPayload: Data

    enum CodingKeys: String, CodingKey {
        case id, timestamp, interface
        case protocolLabel = "protocol"
        case sourceAddress = "source"
        case destinationAddress = "destination"
        case sourceMAC = "source_mac"
        case destinationMAC = "destination_mac"
        case length, summary
        case rawPayload = "raw_payload"
    }

    public init(from packet: DecodedAppleTalkPacket) {
        self.id = packet.id
        self.timestamp = packet.timestamp
        self.interface = packet.interface
        self.protocolLabel = packet.protocolKind.displayLabel
        self.sourceAddress = packet.sourceAddress
        self.destinationAddress = packet.destinationAddress
        self.sourceMAC = packet.sourceMAC
        self.destinationMAC = packet.destinationMAC
        self.length = packet.length
        self.summary = packet.summary
        // Credentials are masked here as in the local Packet Monitor.
        self.rawPayload = packet.redactedPayload
    }
}

/// Client consumer for batched live AppleTalk Packet Monitor frames streamed over `.packetMonitor`.
public actor TunneledPacketMonitorStream {
    private let channel: BinaryTunnelChannel
    private let messages: TunnelMessageFraming.MessageReader

    init(channel: BinaryTunnelChannel) {
        self.channel = channel
        self.messages = TunnelMessageFraming.MessageReader(channel: channel)
    }

    public static func subscribe(
        via mux: BinaryTunnelMultiplexer,
        protocols: [String] = [],
        batchIntervalMs: Int = 50
    ) async throws -> TunneledPacketMonitorStream {
        let (ch, _) = try await mux.openChannel(
            kind: .packetMonitor,
            params: [
                "protocols": .array(protocols.map { .string($0) }),
                "batch_ms": .int(max(10, batchIntervalMs)),
            ]
        )
        return TunneledPacketMonitorStream(channel: ch)
    }

    /// Reads the next CBOR batch of captured AppleTalk packets, or `nil` when closed.
    public func nextBatch() async -> [TunneledPacketBatchItem]? {
        while let raw = try? await messages.next() {
            if let batch = try? CBORCodableDecoder().decode([TunneledPacketBatchItem].self, from: raw) {
                return batch
            }
        }
        return nil
    }

    public func close() async {
        await channel.close()
    }
}

// MARK: - Daemon-Side Protocol Tunnel Handler

/// Daemon-side acceptor wiring Plane 2 `.afp`, `.ddp`, `.timbuktu`, `.eppc`,
/// `.anaUDP`, and `.packetMonitor` channels to real network sockets and `DaemonSupervisor`.
public final class DaemonProtocolTunnelHandler: Sendable {
    public typealias DDPFactory = @Sendable (String, String, Bool) async throws -> any AppleTalkDatagramIO

    private let supervisor: DaemonSupervisor
    private let customDDPFactory: DDPFactory?

    public init(supervisor: DaemonSupervisor, customDDPFactory: DDPFactory? = nil) {
        self.supervisor = supervisor
        self.customDDPFactory = customDDPFactory
    }

    /// Dispatches a Plane 2 `BinaryTunnelOpenRequest` to its matching protocol proxy.
    public func accept(
        channel: BinaryTunnelChannel,
        request: BinaryTunnelOpenRequest,
        role: AdminRole
    ) async -> BinaryTunnelOpenAck {
        switch request.kind {
        case .afp:
            return acceptAFP(channel: channel, request: request, role: role)
        case .ddp:
            return await acceptDDP(channel: channel, request: request, role: role)
        case .timbuktu:
            return acceptTimbuktu(channel: channel, request: request, role: role)
        case .eppc:
            return await acceptEPPC(channel: channel, request: request, role: role)
        case .anaUDP:
            return await acceptANAUDP(channel: channel, request: request, role: role)
        case .packetMonitor:
            return acceptPacketMonitor(channel: channel, request: request, role: role)
        default:
            return BinaryTunnelOpenAck(ok: false, error: "Protocol tunnel handler does not own '\(request.kind.rawValue)'.")
        }
    }

    // MARK: AFP Proxy

    private func acceptAFP(
        channel: BinaryTunnelChannel,
        request: BinaryTunnelOpenRequest,
        role: AdminRole
    ) -> BinaryTunnelOpenAck {
        // It connects to any host and port that this computer can reach, whatever is then read there.
        if let refusal = Self.adminRequired(role, "AFP") { return refusal }
        guard let host = request.params["host"]?.stringValue, !host.isEmpty else {
            return BinaryTunnelOpenAck(ok: false, error: "AFP tunnel requires 'host'.")
        }
        let port: UInt16
        do {
            port = try Self.port(request, default: 548)
        } catch {
            return BinaryTunnelOpenAck(ok: false, error: error.localizedDescription)
        }
        let mode = (request.params["mode"]?.stringValue ?? "rpc").lowercased()
        if mode == "raw_dsi" {
            // Raw DSI-over-TCP passthrough for native macOS Finder FSKit / Linux FUSE 3 mount forwarding.
            Task {
                do {
                    try await Self.bridgeRawTCPStream(host: host, port: port, channel: channel)
                } catch {
                    await channel.sendError(error.localizedDescription)
                }
            }
            return BinaryTunnelOpenAck(ok: true, metadata: ["mode": .string("raw_dsi")])
        }
        let txType = (request.params["transport_type"]?.stringValue ?? "tcp").lowercased()

        Task {
            let transport: any AFPTransport
            if txType == "tcp" {
                transport = DSITransport(host: host, port: port)
            } else {
                await channel.sendError("Unsupported remote AFP transport_type '\(txType)' (use 'tcp' or tunnel via '.ddp').")
                return
            }

            await transport.onAttention { code in
                Task {
                    if let payload = try? CBORCodableEncoder().encode(TunneledAFPMessage.attention(code: code)) {
                        try? await channel.send(TunnelMessageFraming.encode(payload))
                    }
                }
            }

            let messages = TunnelMessageFraming.makeMessageStream(from: channel)
            for await raw in messages {
                guard let msg = try? CBORCodableDecoder().decode(TunneledAFPMessage.self, from: raw) else { continue }
                let reply: TunneledAFPMessage
                do {
                    switch msg {
                    case .connect(let rid):
                        try await transport.connect()
                        reply = .replyOK(reqID: rid, maxWriteSize: await transport.maximumWriteSize)
                    case .disconnect(let rid):
                        await transport.disconnect()
                        reply = .replyOK(reqID: rid, maxWriteSize: nil)
                    case .getServerStatus(let rid):
                        let data = try await transport.getServerStatus()
                        reply = .replyData(reqID: rid, data: data, maxWriteSize: nil)
                    case .openSession(let rid):
                        try await transport.openSession()
                        reply = .replyOK(reqID: rid, maxWriteSize: await transport.maximumWriteSize)
                    case .sendCommand(let rid, let cmdData):
                        let resp = try await transport.sendAFPCommand(cmdData)
                        reply = .replyData(reqID: rid, data: resp, maxWriteSize: nil)
                    case .sendWrite(let rid, let cmdData, let writeData):
                        let resp = try await transport.sendAFPWrite(cmdData, writeData: writeData)
                        reply = .replyData(reqID: rid, data: resp, maxWriteSize: nil)
                    default:
                        continue
                    }
                } catch {
                    let rid: UInt64
                    switch msg {
                    case .connect(let r), .disconnect(let r), .getServerStatus(let r),
                         .openSession(let r), .sendCommand(let r, _), .sendWrite(let r, _, _):
                        rid = r
                    default:
                        continue
                    }
                    if case AFPError.afpError(let code, let afpPayload) = error {
                        reply = .replyError(reqID: rid, message: error.localizedDescription, afpErrorCode: code, afpErrorPayload: afpPayload)
                    } else {
                        reply = .replyError(reqID: rid, message: error.localizedDescription, afpErrorCode: nil, afpErrorPayload: nil)
                    }
                }
                if let encoded = try? CBORCodableEncoder().encode(reply) {
                    try? await channel.send(TunnelMessageFraming.encode(encoded))
                }
            }
            await transport.disconnect()
        }

        return BinaryTunnelOpenAck(ok: true)
    }

    // MARK: AppleTalk DDP Proxy

    private func acceptDDP(
        channel: BinaryTunnelChannel,
        request: BinaryTunnelOpenRequest,
        role: AdminRole
    ) async -> BinaryTunnelOpenAck {
        // Raw datagrams reach every service on the AppleTalk network, printers and file servers
        // included, so there is no read-only form.
        if let refusal = Self.adminRequired(role, "AppleTalk (DDP)") { return refusal }
        let iface = request.params["interface"]?.stringValue ?? NetworkInterfaces.defaultEthernetInterface()
        let txType = request.params["transport_type"]?.stringValue ?? "ethertalk"
        let promiscuous = request.params["promiscuous"]?.boolValue ?? true

        let io: any AppleTalkDatagramIO
        do {
            if let factory = customDDPFactory {
                io = try await factory(iface, txType, promiscuous)
            } else {
                let spec = DaemonTransportSpec(type: txType, interface: iface)
                let resolvedTransport = try spec.resolveNetworkTransport().transport
                let isUDPEthernet: Bool
                if case .etherTalk(let resolvedInterface) = resolvedTransport,
                   UDPEthernetSpec.isUDPEthernetInterface(resolvedInterface) {
                    isUDPEthernet = true
                } else {
                    isUDPEthernet = false
                }
                let effectiveMode: RuntimeMode
                if isUDPEthernet {
                    // Rootless udp:// and udp-eth:// Ethernet interfaces are multi-socket UDP
                    // devices that do not require BPF or the single-socket macOS XPC helper.
                    effectiveMode = .standalone
                } else if supervisor.options.useXPC,
                          case .etherTalk(let resolvedInterface) = resolvedTransport,
                          !PeerAppleTalkNode.isPeerInterface(resolvedInterface) {
                    return BinaryTunnelOpenAck(
                        ok: false,
                        error: "Raw EtherTalk DDP tunnels require multi-socket and local-address control, which the single-socket macOS XPC helper does not support. Run the daemon in --mode standalone or tunnel over LToUDP, TashTalk, or AURP."
                    )
                } else {
                    effectiveMode = supervisor.options.useXPC ? .xpc : .standalone
                }
                let effectiveReceiveInterface = await Self.resolveDefaultReceiveInterface(supervisor: supervisor)
                // Rootless udp:// and udp-eth:// Ethernet transports send and receive encapsulated
                // frames on the same UDP socket; do not attach a BPF receive interface (e.g. pktap).
                let tunnelReceiveInterface = isUDPEthernet ? nil : effectiveReceiveInterface
                let opened = try await AppleTalkDatagramOpener.open(
                    transport: resolvedTransport,
                    mode: effectiveMode,
                    replySocket: 0x20,
                    receiveInterface: tunnelReceiveInterface,
                    promiscuous: promiscuous
                )
                io = opened.io
            }
        } catch {
            return BinaryTunnelOpenAck(ok: false, error: error.localizedDescription)
        }

        if io.isSingleSocketBound {
            await io.close()
            return BinaryTunnelOpenAck(
                ok: false,
                error: "Raw DDP tunnels require multi-socket and local-address control, which single-socket transports do not support."
            )
        }

        Task {
            // Inbound DDP -> remote client pump
            let rxTask = Task {
                var failures = 0
                while !Task.isCancelled {
                    let received: AppleTalkDatagram?
                    do {
                        received = try await io.readDDP()
                        failures = 0
                    } catch {
                        // One failed read can be a passing problem. After a second of them the interface
                        // is gone, and the other side has to know.
                        failures += 1
                        if failures >= 200, !Task.isCancelled {
                            await channel.sendError(error.localizedDescription)
                            break
                        }
                        received = nil
                    }
                    guard let dg = received else {
                        try? await Task.sleep(for: .milliseconds(5))
                        continue
                    }
                    let msg = TunneledDDPMessage.datagram(
                        sourceNet: dg.sourceNet,
                        sourceNode: dg.sourceNode,
                        sourceSocket: dg.sourceSocket,
                        destNet: dg.destinationNet,
                        destNode: dg.destinationNode,
                        destSocket: dg.destinationSocket,
                        protocolType: dg.protocolType,
                        payload: dg.payload
                    )
                    if let encoded = try? CBORCodableEncoder().encode(msg) {
                        do {
                            try await channel.send(TunnelMessageFraming.encode(encoded))
                        } catch {
                            break
                        }
                    }
                }
            }

            // Outbound client -> DDP pump
            let messages = TunnelMessageFraming.makeMessageStream(from: channel)
            for await raw in messages {
                guard let msg = try? CBORCodableDecoder().decode(TunneledDDPMessage.self, from: raw) else { continue }
                switch msg {
                case .setLocalAddress(let net, let node):
                    try? await io.setLocalAddress(network: net, node: node)
                case .datagram(_, _, let ss, let dn, let dnode, let ds, let proto, let payload):
                    try? await io.sendDDP(
                        destination: AppleTalkAddress(network: dn, node: dnode, socket: ds),
                        sourceSocket: ss,
                        protocolType: proto,
                        payload: payload
                    )
                }
            }
            rxTask.cancel()
            await io.close()
        }

        return BinaryTunnelOpenAck(ok: true, metadata: ["interface": .string(iface)])
    }

    // MARK: Timbuktu Proxy (TCP Transactions & Raw Unframed Streams)

    private func acceptTimbuktu(
        channel: BinaryTunnelChannel,
        request: BinaryTunnelOpenRequest,
        role: AdminRole
    ) -> BinaryTunnelOpenAck {
        // Timbuktu controls the other computer, and the stream mode is a plain TCP connection to
        // any host and port.
        if let refusal = Self.adminRequired(role, "Timbuktu") { return refusal }
        guard let host = request.params["host"]?.stringValue, !host.isEmpty else {
            return BinaryTunnelOpenAck(ok: false, error: "Timbuktu tunnel requires 'host'.")
        }
        let port: UInt16
        let timeoutMs: Int
        do {
            port = try Self.port(request, default: 407)
            timeoutMs = try DaemonServiceConfigParser.integer(
                request.params["timeout_ms"], "timeout_ms", default: 5000, in: 0...600_000
            )
        } catch {
            return BinaryTunnelOpenAck(ok: false, error: error.localizedDescription)
        }
        let mode = request.params["mode"]?.stringValue ?? "stream"

        if mode == "tx" {
            Task {
                var reqPayload = Data()
                for await chunk in channel.incoming { reqPayload.append(chunk) }
                let provider = TimbuktuTCPIPTransportProvider(host: host, udpPort: port)
                do {
                    let reply = try await provider.sendTransaction(reqPayload, timeout: .milliseconds(timeoutMs))
                    try await channel.send(reply)
                    try await channel.sendEOF()
                } catch {
                    await channel.sendError(error.localizedDescription)
                }
            }
            return BinaryTunnelOpenAck(ok: true)
        }

        // Raw unframed TCP stream proxy
        Task {
            do {
                try await Self.bridgeRawTCPStream(host: host, port: port, channel: channel)
            } catch {
                await channel.sendError(error.localizedDescription)
            }
        }
        return BinaryTunnelOpenAck(ok: true)
    }

    // MARK: EPPC Proxy (TCP 3031)

    private func acceptEPPC(
        channel: BinaryTunnelChannel,
        request: BinaryTunnelOpenRequest,
        role: AdminRole
    ) async -> BinaryTunnelOpenAck {
        guard role == .admin else {
            return BinaryTunnelOpenAck(ok: false, error: "Program Linking (eppc://) tunnel requires the 'admin' role.")
        }
        guard let host = request.params["host"]?.stringValue, !host.isEmpty else {
            return BinaryTunnelOpenAck(ok: false, error: "EPPC tunnel requires 'host'.")
        }
        let port: UInt16
        do {
            port = try Self.port(request, default: 3031)
        } catch {
            return BinaryTunnelOpenAck(ok: false, error: error.localizedDescription)
        }

        Task {
            do {
                try await Self.bridgeRawTCPStream(host: host, port: port, channel: channel)
            } catch {
                await channel.sendError(error.localizedDescription)
            }
        }
        return BinaryTunnelOpenAck(ok: true)
    }

    // MARK: ANA UDP Proxy

    private func acceptANAUDP(
        channel: BinaryTunnelChannel,
        request: BinaryTunnelOpenRequest,
        role: AdminRole
    ) async -> BinaryTunnelOpenAck {
        // Apple Network Assistant can control and restart Macs, and this forwards any UDP payload.
        if let refusal = Self.adminRequired(role, "Apple Network Assistant") { return refusal }
        guard let host = request.params["host"]?.stringValue, !host.isEmpty else {
            return BinaryTunnelOpenAck(ok: false, error: "ANA UDP tunnel requires 'host'.")
        }
        let port: UInt16
        let remoteAddr: SocketAddress
        do {
            port = try Self.port(request, default: 3283)
            // Network Assistant uses IPv4 only, and the socket below is for IPv4.
            let address = try await ANAUDPSocket.resolveIPv4Async(host)
            remoteAddr = try SocketAddress(ipAddress: ANANetAddress.formatIPv4(address), port: Int(port))
        } catch {
            return BinaryTunnelOpenAck(ok: false, error: "Failed to resolve ANA host '\(host)': \(error.localizedDescription)")
        }

        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let (rxStream, rxCont) = AsyncStream.makeStream(of: Data.self, bufferingPolicy: .bufferingNewest(1_024))
        let udpChannel: any Channel
        do {
            udpChannel = try await DatagramBootstrap(group: group)
                .channelOption(.socketOption(.so_reuseaddr), value: 1)
                .channelInitializer { ch in
                    ch.pipeline.addHandler(TunnelUDPInboundHandler(host: remoteAddr, continuation: rxCont))
                }
                .bind(host: "0.0.0.0", port: 0)
                .get()
        } catch {
            try? await group.shutdownGracefully()
            return BinaryTunnelOpenAck(ok: false, error: "Failed to bind ANA UDP socket: \(error.localizedDescription)")
        }

        let localPort = udpChannel.localAddress?.port ?? 0

        Task {
            let rxTask = Task {
                for await dgBytes in rxStream {
                    do {
                        try await channel.send(TunnelMessageFraming.encode(dgBytes))
                    } catch {
                        break
                    }
                }
            }

            let messages = TunnelMessageFraming.makeMessageStream(from: channel)
            for await wire in messages {
                var buf = udpChannel.allocator.buffer(capacity: wire.count)
                buf.writeBytes(wire)
                let env = AddressedEnvelope(remoteAddress: remoteAddr, data: buf)
                try? await udpChannel.writeAndFlush(env).get()
            }
            rxTask.cancel()
            try? await udpChannel.close().get()
            try? await group.shutdownGracefully()
        }

        return BinaryTunnelOpenAck(
            ok: true,
            metadata: [
                "local_ip": .string("127.0.0.1"),
                "local_port": .int(localPort),
            ]
        )
    }

    // MARK: Batched Live Packet Monitor Stream

    private func acceptPacketMonitor(
        channel: BinaryTunnelChannel,
        request: BinaryTunnelOpenRequest,
        role: AdminRole
    ) -> BinaryTunnelOpenAck {
        // It streams the raw bytes of every captured frame, including files and messages of other users.
        if let refusal = Self.adminRequired(role, "Packet Monitor") { return refusal }
        let batchMs: Int
        do {
            batchMs = max(15, try DaemonServiceConfigParser.integer(
                request.params["batch_ms"], "batch_ms", default: 50, in: 0...60_000
            ))
        } catch {
            return BinaryTunnelOpenAck(ok: false, error: error.localizedDescription)
        }
        let allowedProtos: Set<String> = Set(
            (request.params["protocols"]?.arrayValue?.compactMap(\.stringValue) ?? []).map { $0.lowercased() }
        )
        let sup = supervisor

        let pollTask = Task {
            var lastSentID: UInt64 = 0
            while !Task.isCancelled {
                let snap = await sup.packetBufferSnapshot()
                let fresh = snap.packets.filter { pkt in
                    guard pkt.id > lastSentID else { return false }
                    if allowedProtos.isEmpty { return true }
                    return allowedProtos.contains(pkt.protocolKind.displayLabel.lowercased())
                }
                if !fresh.isEmpty {
                    lastSentID = fresh.last?.id ?? lastSentID
                    let items = fresh.map(TunneledPacketBatchItem.init(from:))
                    if let encoded = try? CBORCodableEncoder().encode(items) {
                        do {
                            try await channel.send(TunnelMessageFraming.encode(encoded))
                        } catch {
                            break
                        }
                    }
                }
                if await channel.lastError() != nil { break }
                try? await Task.sleep(for: .milliseconds(batchMs))
            }
        }

        Task {
            for await _ in channel.incoming {}
            pollTask.cancel()
        }

        return BinaryTunnelOpenAck(ok: true)
    }

    /// Resolves the daemon's effective receive interface (runtime option override falling back
    /// to `daemon.json`'s `defaultReceiveInterface`, matching `DaemonSupervisor.startService`).
    static func resolveDefaultReceiveInterface(supervisor: DaemonSupervisor) async -> String? {
        if let option = supervisor.options.defaultReceiveInterface {
            return option
        }
        return await supervisor.config.defaultReceiveInterface
    }

    // MARK: Shared Checks

    /// Refuses a tunnel to a session without the `admin` role.
    private static func adminRequired(_ role: AdminRole, _ name: String) -> BinaryTunnelOpenAck? {
        guard role != .admin else { return nil }
        return BinaryTunnelOpenAck(ok: false, error: "\(name) tunnel requires the 'admin' role.")
    }

    private static func port(_ request: BinaryTunnelOpenRequest, default fallback: UInt16) throws -> UInt16 {
        try DaemonServiceConfigParser.integer(request.params["port"], "port", default: fallback, in: 1...UInt16.max)
    }

    // MARK: Shared Non-Blocking SwiftNIO Raw TCP Proxy

    /// Carries a TCP connection to `host` over `channel` until either side is done, then closes both.
    private static func bridgeRawTCPStream(
        host: String,
        port: UInt16,
        channel: BinaryTunnelChannel
    ) async throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let connection: TunnelTCPBridge.TCPConnection
        do {
            connection = try await ClientBootstrap(group: group)
                .connect(host: host, port: Int(port)) { channel in
                    channel.eventLoop.makeCompletedFuture {
                        try TunnelTCPBridge.TCPConnection(wrappingChannelSynchronously: channel)
                    }
                }
        } catch {
            try? await group.shutdownGracefully()
            throw error
        }
        await TunnelTCPBridge.run(connection, tunnel: channel, endsWithTCP: false)
        // Nobody reads the channel from here on. The client may be waiting for credit to send more.
        await channel.close()
        try? await group.shutdownGracefully()
    }
}

// MARK: - SwiftNIO Non-Blocking UDP Bridge Handler

/// Passes on the datagrams of one host. The socket is open to the whole network, so datagrams from any
/// other address are dropped. The port is not compared, because UDP leaves the reply's to the server.
private final class TunnelUDPInboundHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = AddressedEnvelope<ByteBuffer>
    private let host: String?
    private let continuation: AsyncStream<Data>.Continuation

    init(host: SocketAddress, continuation: AsyncStream<Data>.Continuation) {
        self.host = host.ipAddress
        self.continuation = continuation
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var env = unwrapInboundIn(data)
        guard env.remoteAddress.ipAddress == host else { return }
        if let bytes = env.data.readBytes(length: env.data.readableBytes), !bytes.isEmpty {
            continuation.yield(Data(bytes))
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        continuation.finish()
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        continuation.finish()
        context.close(promise: nil)
    }
}

#endif
