// VirtualTashTalkBus.swift
// AppleTalkCore
//
// Deterministic in-memory LocalTalk wire + simulated TashTalk PIC12F1840 UART
// firmware for unit & end-to-end loopback tests (WASI-safe, zero hardware needed).
//
// Each endpoint attached via `attachPort()` speaks the exact binary TashTalk UART
// protocol (`0x00` NOP, `0x01` TX frame with FCS, `0x02` 32-byte node-ID bitmap,
// `0x03` Set Features; RX escaped with `0x00 0xFF` and delimited by `0x00 0xFD`).
// Just like real TashTalk firmware:
//   - A port does NOT echo frames it transmitted itself back to its own host.
//   - A port automatically answers `lapENQ` with `lapACK` on the bus for any node ID
//     enabled in its configured 256-bit node-ID bitmap.

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif

/// Simulated shared LocalTalk wire connecting multiple `VirtualTashTalkPort` adapters.
///
/// Faithfully models the PIC12F1840 TashTalk UART protocol (`lampmerchant/tashtalk`
/// `documentation/protocol.md`):
/// - Parses host `0x00` NOP, `0x01` TX LLAP frame (inferring frame length from LLAP
///   control bit `lapType & 0x80` or 10-bit data length in bytes 3–4 plus 2-byte FCS),
///   `0x02` 32-byte node-ID bitmap, and `0x03` v2.1 feature flags.
/// - Relays transmitted frames to all *other* attached adapters (TashTalk never echoes its
///   own TX back to the transmitting host), escaped with `0x00 0xFF` and delimited by `0x00 0xFD`.
/// - Automatically emits `lapACK` (`0x82`) for any `lapENQ` (`0x81`) targeting a node bit
///   set in another adapter's `0x02` bitmap (*Inside AppleTalk*, Ch. 1 p. 1-11).
public actor VirtualTashTalkBus {
    private struct EndpointState {
        let continuation: AsyncStream<Data>.Continuation
        var nodeBitmap = TashTalkNodeBitmap()
        var features = TashTalkFeatures()
        var selfID: TashTalkSelfID?
        var parser = HostCommandParser()
    }

    /// Minimal TashTalk host-to-PIC UART command parser mirroring PIC12F1840 firmware.
    private struct HostCommandParser {
        enum State {
            case awaitingCommand
            case readingTXHeader([UInt8])
            case readingTXBody([UInt8], expectedTotal: Int)
            case readingNodeBitmap([UInt8])
            case readingFeatures
        }

        enum ParsedCommand {
            case nop
            case transmitFrameWithFCS(Data)
            case setNodeBitmap(TashTalkNodeBitmap)
            case setFeatures(TashTalkFeatures)
            case selfIDQuery
        }

        private var state: State = .awaitingCommand

        mutating func feed(_ data: Data) -> [ParsedCommand] {
            var commands: [ParsedCommand] = []
            for byte in data {
                switch state {
                case .awaitingCommand:
                    switch byte {
                    case TashTalkConstants.cmdNOP:
                        commands.append(.nop)
                    case TashTalkConstants.cmdTransmitFrame:
                        state = .readingTXHeader([])
                    case TashTalkConstants.cmdSetNodeIDs:
                        state = .readingNodeBitmap([])
                    case TashTalkConstants.cmdSetFeatures:
                        state = .readingFeatures
                    case TashTalkConstants.cmdSelfID:
                        commands.append(.selfIDQuery)
                    default:
                        break
                    }

                case .readingTXHeader(var buf):
                    buf.append(byte)
                    if buf.count == 3 {
                        if (buf[2] & 0x80) != 0 {
                            // Control frame: 3 header + 2 FCS = 5 bytes total
                            state = .readingTXBody(buf, expectedTotal: 5)
                        } else {
                            // Data frame: need bytes 3 and 4 to read the 10-bit length field
                            state = .readingTXHeader(buf)
                        }
                    } else if buf.count == 5 {
                        let dataLen = (Int(buf[3] & 0x03) << 8) | Int(buf[4])
                        let total = TashTalkConstants.llapHeaderSize + dataLen + TashTalkConstants.fcsSize
                        if total <= buf.count {
                            commands.append(.transmitFrameWithFCS(Data(buf)))
                            state = .awaitingCommand
                        } else {
                            state = .readingTXBody(buf, expectedTotal: total)
                        }
                    } else {
                        state = .readingTXHeader(buf)
                    }

                case .readingTXBody(var buf, let expectedTotal):
                    buf.append(byte)
                    if buf.count >= expectedTotal {
                        commands.append(.transmitFrameWithFCS(Data(buf)))
                        state = .awaitingCommand
                    } else {
                        state = .readingTXBody(buf, expectedTotal: expectedTotal)
                    }

                case .readingNodeBitmap(var buf):
                    buf.append(byte)
                    if buf.count == TashTalkConstants.nodeBitmapLength {
                        var bitmap = TashTalkNodeBitmap()
                        for id in UInt8(1)...UInt8(254) {
                            if (buf[Int(id >> 3)] & (1 << (id & 0x07))) != 0 {
                                bitmap.insert(id)
                            }
                        }
                        commands.append(.setNodeBitmap(bitmap))
                        state = .awaitingCommand
                    } else {
                        state = .readingNodeBitmap(buf)
                    }

                case .readingFeatures:
                    commands.append(.setFeatures(TashTalkFeatures(rawValue: byte)))
                    state = .awaitingCommand
                }
            }
            return commands
        }
    }

    private var endpoints: [UUID: EndpointState] = [:]
    /// Optional chunk size for simulating fragmented UART delivery in tests (0 = whole frame).
    public var rxChunkSize: Int = 0
    /// Default TashTalk v2 Self-ID advertised by virtual ports (`nil` simulates v1.x firmware
    /// that ignores `0x04`).
    public var defaultSelfID: TashTalkSelfID?

    public init(
        rxChunkSize: Int = 0,
        defaultSelfID: TashTalkSelfID? = TashTalkSelfID(major: 2, minor: 1, patch: 3)
    ) {
        self.rxChunkSize = rxChunkSize
        self.defaultSelfID = defaultSelfID
    }

    /// Create a new virtual TashTalk serial adapter attached to this LocalTalk wire.
    public nonisolated func attachPort(
        name: String = "virtual-tashtalk",
        selfID: TashTalkSelfID? = nil,
        overrideSelfID: Bool = false
    ) -> VirtualTashTalkPort {
        VirtualTashTalkPort(bus: self, name: name, selfID: selfID, overrideSelfID: overrideSelfID)
    }

    /// Inspect the current node-ID bitmap configured on a specific port (for test assertions).
    public func nodeBitmap(for id: UUID) -> TashTalkNodeBitmap? {
        endpoints[id]?.nodeBitmap
    }

    /// Simulate an abrupt USB cable unplug on `targetID` by finishing its host RX stream
    /// and removing it from the virtual bus (`lampmerchant/tashrouter #12`).
    public func simulateDisconnect(endpointID targetID: UUID) {
        if let removed = endpoints.removeValue(forKey: targetID) {
            removed.continuation.finish()
        }
    }

    /// Inject raw UART bytes directly to a specific port's host RX stream (e.g. framing errors/aborts).
    public func injectRawRX(_ bytes: Data, to targetID: UUID) {
        guard let ep = endpoints[targetID] else { return }
        deliver(bytes, to: ep.continuation)
    }

    /// Inject a raw LLAP frame onto the virtual bus as if sent by an external LocalTalk Mac.
    public func injectExternalFrame(_ frame: LLAPFrame) throws {
        let withFCS = try frame.encodeWithFCS()
        relayFrameOnBus(withFCS, excluding: nil)
    }

    fileprivate func registerEndpoint(_ id: UUID, selfID: TashTalkSelfID?, overrideSelfID: Bool) -> AsyncStream<Data> {
        var captured: AsyncStream<Data>.Continuation!
        let stream = AsyncStream<Data> { cont in
            captured = cont
        }
        let resolvedSelfID = overrideSelfID ? selfID : (selfID ?? defaultSelfID)
        endpoints[id] = EndpointState(continuation: captured, selfID: resolvedSelfID)
        return stream
    }

    fileprivate func unregisterEndpoint(_ id: UUID) {
        if let removed = endpoints.removeValue(forKey: id) {
            removed.continuation.finish()
        }
    }

    fileprivate func handleHostWrite(_ data: Data, from senderID: UUID) throws {
        guard var ep = endpoints[senderID] else {
            throw SerialPortError.writeFailed(errno: 5, message: "Virtual TashTalk adapter disconnected")
        }
        let commands = ep.parser.feed(data)
        endpoints[senderID] = ep

        for cmd in commands {
            switch cmd {
            case .nop:
                break
            case .setNodeBitmap(let bitmap):
                endpoints[senderID]?.nodeBitmap = bitmap
            case .setFeatures(let features):
                endpoints[senderID]?.features = features
            case .selfIDQuery:
                // TashTalk v2 Self-ID (`lampmerchant/tashtalk #2`): reply directly to querying host.
                if let selfID = endpoints[senderID]?.selfID, let target = endpoints[senderID] {
                    deliver(TashTalkFrameCodec.encodeSelfIDResponse(selfID), to: target.continuation)
                }
            case .transmitFrameWithFCS(let rawWithFCS):
                var frameWithFCS = rawWithFCS
                // If v2.1 CRC calculation feature is set, firmware overwrites FCS bytes
                if let features = endpoints[senderID]?.features, features.contains(.crcCalculation),
                   frameWithFCS.count >= TashTalkConstants.minFrameWithFCS {
                    let body = Data(frameWithFCS[frameWithFCS.startIndex..<(frameWithFCS.endIndex - 2)])
                    frameWithFCS = LocalTalkFCS.appendFCS(to: body)
                }
                relayFrameOnBus(frameWithFCS, excluding: senderID)
            }
        }
    }

    private func relayFrameOnBus(_ frameWithFCS: Data, excluding senderID: UUID?) {
        let escaped = TashTalkFrameCodec.encodeEscapedRXBytes(frameWithFCS)
        let decoded = LLAPFrame.decodeVerified(frameWithFCS: frameWithFCS)

        // Relay to all other adapters on the LocalTalk bus (TashTalk does not echo its own TX).
        var autoACKs: [(responderID: UUID, ackBytes: Data)] = []
        for (id, ep) in endpoints where id != senderID {
            deliver(escaped, to: ep.continuation)

            // Real TashTalk firmware automatically replies with lapACK to any lapENQ
            // targeting a node ID enabled in its 256-bit bitmap.
            if let frame = decoded,
               frame.lapType == TashTalkConstants.lapENQ,
               ep.nodeBitmap.contains(frame.destinationNode) {
                let ackFrame = LLAPFrame.ack(node: frame.destinationNode)
                if let ackWithFCS = try? ackFrame.encodeWithFCS() {
                    autoACKs.append((id, ackWithFCS))
                }
            }
        }

        // Relay any firmware-generated ENQ ACKs back onto the bus (including to the enquirer).
        for (responderID, ackWithFCS) in autoACKs {
            let escapedAck = TashTalkFrameCodec.encodeEscapedRXBytes(ackWithFCS)
            for (id, ep) in endpoints where id != responderID {
                deliver(escapedAck, to: ep.continuation)
            }
        }
    }

    private func deliver(_ bytes: Data, to continuation: AsyncStream<Data>.Continuation) {
        if rxChunkSize <= 0 || bytes.count <= rxChunkSize {
            continuation.yield(bytes)
            return
        }
        var offset = bytes.startIndex
        while offset < bytes.endIndex {
            let end = bytes.index(offset, offsetBy: rxChunkSize, limitedBy: bytes.endIndex) ?? bytes.endIndex
            continuation.yield(Data(bytes[offset..<end]))
            offset = end
        }
    }
}

/// In-memory `SerialByteStream` connected to a `VirtualTashTalkBus`.
public actor VirtualTashTalkPort: SerialByteStream {
    public nonisolated let id = UUID()
    public nonisolated let deviceDescription: String

    private let bus: VirtualTashTalkBus
    private let configuredSelfID: TashTalkSelfID?
    private let overrideSelfID: Bool
    private var stream: AsyncStream<Data>?
    private var isOpen = false

    fileprivate init(
        bus: VirtualTashTalkBus,
        name: String,
        selfID: TashTalkSelfID? = nil,
        overrideSelfID: Bool = false
    ) {
        self.bus = bus
        self.deviceDescription = "virtual://\(name)"
        self.configuredSelfID = selfID
        self.overrideSelfID = overrideSelfID
    }

    public func open() async throws {
        guard !isOpen else { return }
        stream = await bus.registerEndpoint(id, selfID: configuredSelfID, overrideSelfID: overrideSelfID)
        isOpen = true
    }

    public func write(_ data: Data) async throws {
        guard isOpen else { throw SerialPortError.notOpen }
        try await bus.handleHostWrite(data, from: id)
    }

    /// Simulate an abrupt physical USB disconnect for this port (`tashrouter #12`).
    public func simulateDisconnect() async {
        isOpen = false
        await bus.simulateDisconnect(endpointID: id)
    }

    public func incomingBytes() async -> AsyncStream<Data> {
        if let stream {
            return stream
        }
        return AsyncStream { $0.finish() }
    }

    public func close() async {
        guard isOpen else { return }
        isOpen = false
        stream = nil
        await bus.unregisterEndpoint(id)
    }
}
