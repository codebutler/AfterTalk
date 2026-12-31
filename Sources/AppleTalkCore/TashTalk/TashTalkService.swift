// TashTalkService.swift
// AppleTalkCore
//
// Native TashTalk USB serial LocalTalk transport implementing `AppleTalkDatagramIO`,
// `AppleTalkSelfAddressingIO`, and `AppleTalkRouterConfigurable`.
//
// Communicates directly with TashTalk hardware (PIC12F1840 UART @ 1 Mbps, 8N1,
// RTS/CTS hardware flow control) or an injected `SerialByteStream` (such as
// `VirtualTashTalkPort` for deterministic loopback tests).
//
// Protocol lifecycle:
//   1. Open serial port and send 1024x 0x00 NOP reset sequence + empty 0x02 node bitmap.
//   2. Probe for an unused LocalTalk LLAP node ID via lapENQ (0x81) / lapACK (0x82).
//   3. Program TashTalk's 256-bit node-ID bitmap (0x02) with the acquired node ID
//      (plus any optional additional claimed node IDs for multi-node/bridging mode).
//      Once configured, TashTalk firmware automatically replies to RTS and ENQ on the
//      LocalTalk bus; the host does not emit duplicate lapACK frames.
//   4. Ask for a router with an RTMP Request, to learn the network number at once.
//   5. Frame outbound DDP datagrams as LLAP short (0x01) or long (0x02) frames with
//      SDLC CRC-16 FCS and transmit via command 0x01.
//   6. Decode inbound TashTalk escaped frames, verify FCS, track passive RTMP routers,
//      answer AEP echo requests (socket 4), and deliver DDP datagrams via `readDDP()`.

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
import Logging
import Utilities

private let tashTalkLogger = Logger(label: "com.codebutler.aftertalk.tashtalk")

/// Native TashTalk USB LocalTalk serial transport.
public actor TashTalkService: AppleTalkDatagramIO, AppleTalkSelfAddressingIO, AppleTalkRouterConfigurable, LocalTalkEndNode {
    /// TashTalk drives a physical non-extended LocalTalk link (*Inside AppleTalk*, Ch. 4 p. 4-7).
    public nonisolated var isNonExtendedLocalTalk: Bool { true }
    private let defaultDevicePath: String
    private let isServerNode: Bool
    private let preferShortDDP: Bool
    private let autoRespondToAEP: Bool
    private var additionalClaimedNodes: Set<UInt8>

    /// The adapter, with its recovery after an unplug.
    private let link: TashTalkSerialLink
    private let prober: LLAPNodeProber

    private var isOpen = false
    /// Our address and router, and what we do with packets, as on LToUDP.
    private(set) var station = LocalTalkStation()
    private var activeBitmap = TashTalkNodeBitmap()

    // Newest dropped when full, like a full receive ring.
    private let received = DatagramQueue(capacity: DatagramQueue.serviceCapacity, whenFull: .dropNewest)

    /// Create a native TashTalk USB LocalTalk transport service.
    ///
    /// - Parameters:
    ///   - devicePath: Explicit serial path (`"/dev/cu.usbserial-..."`), `"tashtalk://..."`,
    ///     or `"auto"` / `""` to auto-discover an attached TashTalk v2 bridge via Self-ID (`0x04`).
    ///   - configuration: UART configuration (default `.tashTalk`: 1 Mbps, 8N1, RTS/CTS).
    ///   - isServerNode: When `true`, probes server-class LLAP nodes `128...254`; otherwise `1...127`.
    ///   - preferredNode: Optional initial node ID hint (`1...254`).
    ///   - additionalClaimedNodes: Extra LocalTalk node IDs enabled in the `0x02` bitmap.
    ///   - probeCount: Number of `lapENQ` probes per candidate node during acquisition.
    ///   - probeInterval: Spacing between `lapENQ` probes.
    ///   - preferShortDDP: Prefer Short DDP (`0x01`) for unrouted non-NBP traffic (NBP always uses Long DDP).
    ///   - autoRespondToAEP: Automatically reply to AEP Echo Requests on socket 4.
    ///   - hotplugPolicy: Automatic USB disconnect/reconnect recovery policy (`tashrouter #12`).
    ///   - serialStream: Optional injected single ``SerialByteStream`` (for unit tests).
    ///   - streamFactory: Optional async stream factory for hotplug reconnect testing.
    public init(
        devicePath: String = "",
        configuration: SerialPortConfiguration = .tashTalk,
        isServerNode: Bool = false,
        preferredNode: UInt8? = nil,
        additionalClaimedNodes: Set<UInt8> = [],
        probeCount: Int = TashTalkConstants.defaultProbeCount,
        probeInterval: Duration = TashTalkConstants.defaultProbeInterval,
        preferShortDDP: Bool = false,
        autoRespondToAEP: Bool = true,
        hotplugPolicy: TashTalkHotplugPolicy = .default,
        serialStream: (any SerialByteStream)? = nil,
        streamFactory: (@Sendable () async throws -> any SerialByteStream)? = nil
    ) {
        self.defaultDevicePath = TashTalkConstants.parseSpec(devicePath) ?? TashTalkConstants.trimWhitespace(devicePath)
        self.isServerNode = isServerNode
        self.additionalClaimedNodes = additionalClaimedNodes.filter { (1...254).contains($0) }
        self.preferShortDDP = preferShortDDP
        self.autoRespondToAEP = autoRespondToAEP
        self.link = TashTalkSerialLink(
            name: devicePath.isEmpty ? "auto" : devicePath,
            configuration: configuration,
            hotplugPolicy: hotplugPolicy,
            serialStream: serialStream,
            streamFactory: streamFactory
        )
        self.prober = LLAPNodeProber(
            nodes: isServerNode ? LLAPNodeProber.serverNodes : LLAPNodeProber.userNodes,
            preferredNode: preferredNode,
            probeCount: probeCount,
            probeInterval: probeInterval
        )
    }

    // MARK: - Diagnostics & Link State

    /// Current serial link state (`.disconnected`, `.connected`, or `.reconnecting(attempt:)`).
    public func currentLinkState() async -> TashTalkLinkState {
        await link.state
    }

    /// TashTalk v2 Self-ID response observed during open/reconnect, if the firmware supports `0x04`.
    public func currentSelfID() async -> TashTalkSelfID? {
        await link.selfID
    }

    /// Number of successful USB hotplug reconnect recoveries performed since `open()`.
    public func hotplugReconnectCount() async -> UInt64 {
        await link.reconnectCount
    }

    // MARK: - AppleTalkSelfAddressingIO & AppleTalkRouterConfigurable

    public func acquiredLocalAddress() async -> AppleTalkAddress? {
        station.address
    }

    public func setRouter(_ router: AppleTalkRouterInfo?) async {
        station.setRouter(router, lifetime: .seconds(Int(RTMPConstants.agingTimeout)))
    }

    /// Update the 256-bit TashTalk node-ID bitmap dynamically (e.g. for multi-node or bridge mode).
    /// Always preserves the local acquired node ID if one is set, and masks out 0x00 and 0xFF.
    public func setClaimedNodeIDs(_ nodeIDs: Set<UInt8>) async throws {
        additionalClaimedNodes = nodeIDs.filter { (1...254).contains($0) }
        guard isOpen else { return }
        try await syncNodeBitmapToHardware()
    }

    /// Snapshot of RX decoder framing statistics for diagnostics.
    public func decoderStats() async -> (framesReceived: UInt64, crcErrors: UInt64, framingErrors: UInt64, abortedFrames: UInt64) {
        await link.decoderStats
    }

    // MARK: - AppleTalkDatagramIO

    private var isOpening = false
    private var openGeneration: UInt64 = 0

    public func open(interface: String, promiscuous: Bool) async throws {
        guard !isOpen, !isOpening else { return }
        self.isOpening = true
        self.openGeneration &+= 1
        let gen = openGeneration
        defer {
            if openGeneration == gen {
                self.isOpening = false
            }
        }

        // The link starts with no claimed node ID, so the firmware leaves probing to us.
        try await link.open(device: serialDevice(forInterface: interface)) { [weak self] frame in
            await self?.handleIncomingLLAPFrame(frame)
        }
        let activeDevicePath = await link.devicePath
        guard openGeneration == gen else {
            // Closed meanwhile, and not opened again.
            if !isOpening && !isOpen { await link.close() }
            throw CancellationError()
        }
        self.isOpen = true
        station.interface = interface.isEmpty
            ? TashTalkConstants.interfaceString(device: activeDevicePath.isEmpty ? defaultDevicePath : activeDevicePath)
            : interface

        do {
            // Acquire an unused LocalTalk node ID via LLAP ENQ/ACK
            let nodeID = try await prober.acquire { [link] node in
                try await link.transmit(LLAPFrame.enq(node: node))
            }
            guard isOpen, openGeneration == gen else { throw CancellationError() }
            station.claim(node: nodeID)

            // Program TashTalk's 256-bit node-ID bitmap so firmware handles RTS/CTS & ENQ defense
            try await syncNodeBitmapToHardware()
            await askForRouter()
            guard isOpen, openGeneration == gen else { throw CancellationError() }

            tashTalkLogger.info("TashTalk opened on \(station.interface ?? "") with address \(station.network).\(nodeID)")
        } catch {
            if openGeneration == gen {
                await close()
            }
            throw error
        }
    }

    public func close() async {
        openGeneration &+= 1
        isOpening = false
        isOpen = false
        prober.cancel()
        received.reset()
        activeBitmap = TashTalkNodeBitmap()
        station = LocalTalkStation()
        await link.close()
    }

    /// The serial device that `interface`, or else the configured path, stands for. `nil` means to
    /// look for an adapter.
    private func serialDevice(forInterface interface: String) -> String? {
        let candidateSpec = TashTalkConstants.trimWhitespace(interface).isEmpty ? defaultDevicePath : interface
        if TashTalkConstants.isAutoSpec(candidateSpec) { return nil }
        return TashTalkConstants.parseSpec(candidateSpec) ?? defaultDevicePath
    }

    public func setLocalAddress(network: UInt16, node: UInt8) async throws {
        guard isOpen else { throw AppleTalkIOError.deviceNotOpen }
        let previousNode = station.address?.node
        let resolvedNode = (1...254).contains(node) ? node : (previousNode ?? 0)
        station.address = AppleTalkAddress(network: network, node: resolvedNode, socket: 0)
        if resolvedNode != previousNode && resolvedNode != 0 {
            try await syncNodeBitmapToHardware()
        }
    }

    public func sendDDP(
        destination: AppleTalkAddress,
        sourceSocket: UInt8,
        protocolType: UInt8,
        payload: Data
    ) async throws {
        guard isOpen else { throw AppleTalkIOError.deviceNotOpen }
        try await link.transmit(station.frame(
            to: destination, sourceSocket: sourceSocket, protocolType: protocolType, payload: payload,
            preferShortDDP: preferShortDDP
        ))
        station.recordSent(to: destination)
    }

    /// Read the next incoming DDP datagram, waiting up to ~20ms if none is queued.
    public func readDDP() async throws -> AppleTalkDatagram? {
        guard isOpen else { throw AppleTalkIOError.deviceNotOpen }
        guard let datagram = await received.popForService() else { return nil }
        station.recordDelivered(datagram)
        return datagram
    }

    /// The node that a frame for `destination` goes to: the router for another network, or else the
    /// destination itself (*Inside AppleTalk, 2nd Ed.*, Ch. 4 pp. 4-18–4-19).
    public func nextHopNode(for destination: AppleTalkAddress) -> UInt8 {
        station.nextHopNode(for: destination)
    }

    // MARK: - Node Bitmap & Acquisition

    private func syncNodeBitmapToHardware() async throws {
        var bitmap = TashTalkNodeBitmap(nodeIDs: additionalClaimedNodes)
        if let myNode = station.address?.node {
            bitmap.insert(myNode)
        }
        activeBitmap = bitmap
        try await link.setNodeIDs(bitmap)
    }

    // MARK: - Incoming Frame Handling

    /// Handle one validated inbound LLAP frame decoded from TashTalk's UART stream.
    ///
    /// Implements:
    /// 1. Dynamic node-ID collision detection while probing (*Inside AppleTalk*, Ch. 1 p. 1-11).
    /// 2. Suppression of duplicate host `lapACK` replies — per `documentation/protocol.md`
    ///    ("TashTalk to Host"), firmware automatically replies to ENQ/RTS for nodes in the
    ///    `0x02` bitmap while still relaying the received frame to the host.
    /// 3. Short DDP (`0x01`) and Long DDP (`0x02`) decoding (Ch. 4 pp. 4-14–4-19).
    /// 4. Passive RTMP Data router tracking & 50s aging timer (Ch. 5 p. 5-20).
    /// 5. Always-on AEP Echoer on DDP socket 4 (Ch. 6 pp. 6-3–6-5).
    private func handleIncomingLLAPFrame(_ frame: LLAPFrame) async {
        guard isOpen else { return }

        // 1. Dynamic node ID collision detection during ENQ probing
        if prober.isCollision(lapType: frame.lapType, destination: frame.destinationNode, source: frame.sourceNode) {
            return
        }

        // Note: Per protocol.md, TashTalk firmware automatically replies to ENQ and RTS
        // for all node IDs in our 0x02 bitmap, AND relays those frames to the host.
        // We MUST NOT send a duplicate lapACK for nodes already enabled in `activeBitmap`.
        if frame.isControlFrame {
            return
        }

        // 2. DDP data frames, for our own node or one that the adapter claims for us
        guard let datagram = station.receive(frame, isClaimed: { activeBitmap.contains($0) }) else { return }

        // Always-on AEP Echoer on DDP socket 4 (Inside AppleTalk Ch. 6)
        if autoRespondToAEP,
           let reply = AEPResponder.makeReply(
               for: datagram,
               localAddress: station.address,
               networkRange: station.activeRouter?.networkRange
           ) {
            try? await sendDDP(
                destination: reply.destination,
                sourceSocket: reply.sourceSocket,
                protocolType: reply.protocolType,
                payload: reply.payload
            )
            return
        }

        received.push(datagram)
    }
}
