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
//   4. Frame outbound DDP datagrams as LLAP short (0x01) or long (0x02) frames with
//      SDLC CRC-16 FCS and transmit via command 0x01.
//   5. Decode inbound TashTalk escaped frames, verify FCS, track passive RTMP routers,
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
public actor TashTalkService: AppleTalkDatagramIO, AppleTalkSelfAddressingIO, AppleTalkRouterConfigurable {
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
    private var localAddress: AppleTalkAddress?
    private var activeBitmap = TashTalkNodeBitmap()
    private var routerInfo: AppleTalkRouterInfo?
    private var routerExpiresAt: ContinuousClock.Instant?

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
        localAddress
    }

    public func setRouter(_ router: AppleTalkRouterInfo?) async {
        self.routerInfo = router
        if router != nil {
            self.routerExpiresAt = ContinuousClock.now + .seconds(Int(RTMPConstants.agingTimeout))
        } else {
            self.routerExpiresAt = nil
        }
        // Without this, the network number stays 0 until the router's next RTMP Data.
        if let router, let current = localAddress, current.network == 0 {
            localAddress = AppleTalkAddress(network: router.networkRange.start, node: current.node, socket: current.socket)
        }
    }

    private var activeRouter: AppleTalkRouterInfo? {
        guard let router = routerInfo else { return nil }
        if let exp = routerExpiresAt, ContinuousClock.now >= exp {
            return nil
        }
        return router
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
        self.trackedInterface = interface.isEmpty
            ? TashTalkConstants.interfaceString(device: activeDevicePath.isEmpty ? defaultDevicePath : activeDevicePath)
            : interface

        do {
            // Acquire an unused LocalTalk node ID via LLAP ENQ/ACK
            let nodeID = try await prober.acquire { [link] node in
                try await link.transmit(LLAPFrame.enq(node: node))
            }
            guard isOpen, openGeneration == gen else { throw CancellationError() }
            self.localAddress = AppleTalkAddress(network: activeRouter?.networkRange.start ?? 0, node: nodeID, socket: 0)

            // Program TashTalk's 256-bit node-ID bitmap so firmware handles RTS/CTS & ENQ defense
            try await syncNodeBitmapToHardware()

            tashTalkLogger.info("TashTalk opened on \(trackedInterface ?? "") with LLAP node \(nodeID)")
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
        localAddress = nil
        routerInfo = nil
        routerExpiresAt = nil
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
        let previousNode = localAddress?.node
        let resolvedNode = (1...254).contains(node) ? node : (previousNode ?? 0)
        localAddress = AppleTalkAddress(network: network, node: resolvedNode, socket: 0)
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
        let srcAddr = AppleTalkAddress(
            network: localAddress?.network ?? 0,
            node: localAddress?.node ?? 0,
            socket: sourceSocket
        )
        let llapDst = nextHopNode(for: destination)

        let frame = LLAPFrame.fromDDP(
            destination: destination,
            source: srcAddr,
            nextHopNode: llapDst,
            protocolType: protocolType,
            payload: payload,
            preferShortDDP: preferShortDDP
        )
        try await link.transmit(frame)
        if let trackedInterface {
            AppleTalkInterfaceTrafficRegistry.shared.recordTx(
                interface: trackedInterface,
                destinationNetwork: destination.network,
                destinationNode: destination.node
            )
        }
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

    /// Explicitly transmit a Short DDP (`lapType = 0x01`) frame (for tests/diagnostics).
    public func sendShortDDP(
        destination: AppleTalkAddress,
        sourceSocket: UInt8,
        protocolType: UInt8,
        payload: Data
    ) async throws {
        guard isOpen else { throw AppleTalkIOError.deviceNotOpen }
        let srcAddr = AppleTalkAddress(
            network: localAddress?.network ?? 0,
            node: localAddress?.node ?? 0,
            socket: sourceSocket
        )
        let ddpBytes = DDPHelper.buildShortHeader(
            destination: destination,
            source: srcAddr,
            protocolType: protocolType,
            payload: payload
        )
        let frame = LLAPFrame(
            destinationNode: nextHopNode(for: destination),
            sourceNode: srcAddr.node,
            lapType: TashTalkConstants.lapDDPShort,
            payload: ddpBytes
        )
        try await link.transmit(frame)
        if let trackedInterface {
            AppleTalkInterfaceTrafficRegistry.shared.recordTx(
                interface: trackedInterface,
                destinationNetwork: destination.network,
                destinationNode: destination.node
            )
        }
    }

    /// Explicitly transmit a Long DDP (`lapType = 0x02`) frame (for tests/diagnostics).
    public func sendLongDDP(
        destination: AppleTalkAddress,
        sourceSocket: UInt8,
        protocolType: UInt8,
        payload: Data
    ) async throws {
        guard isOpen else { throw AppleTalkIOError.deviceNotOpen }
        let srcAddr = AppleTalkAddress(
            network: localAddress?.network ?? 0,
            node: localAddress?.node ?? 0,
            socket: sourceSocket
        )
        let ddpBytes = DDPHelper.buildLongHeader(
            destination: destination,
            source: srcAddr,
            protocolType: protocolType,
            payload: payload
        )
        let frame = LLAPFrame(
            destinationNode: nextHopNode(for: destination),
            sourceNode: srcAddr.node,
            lapType: TashTalkConstants.lapDDPLong,
            payload: ddpBytes
        )
        try await link.transmit(frame)
        if let trackedInterface {
            AppleTalkInterfaceTrafficRegistry.shared.recordTx(
                interface: trackedInterface,
                destinationNetwork: destination.network,
                destinationNode: destination.node
            )
        }
    }

    /// Read the next incoming DDP datagram, waiting up to ~20ms if none is queued.
    public func readDDP() async throws -> AppleTalkDatagram? {
        guard isOpen else { throw AppleTalkIOError.deviceNotOpen }
        guard let datagram = await received.popForService() else { return nil }
        recordTrafficRx(datagram)
        return datagram
    }

    private var trackedInterface: String?

    private func recordTrafficRx(_ datagram: AppleTalkDatagram) {
        if let trackedInterface {
            AppleTalkInterfaceTrafficRegistry.shared.recordRx(
                interface: trackedInterface,
                sourceNetwork: datagram.sourceNet,
                sourceNode: datagram.sourceNode
            )
        }
    }

    // MARK: - Next-Hop Routing

    private func isLocalNetwork(_ network: UInt16, router: AppleTalkRouterInfo) -> Bool {
        network == 0
            || router.networkRange.contains(network)
            || (0xFF00...0xFFFE).contains(network)
    }

    /// Compute the LocalTalk link-layer destination node ID for an outbound DDP datagram
    /// (*Inside AppleTalk, 2nd Ed.*, Ch. 4 pp. 4-18–4-19):
    /// - Broadcast (`0xFF`) or local-network destinations are addressed directly to `destination.node`.
    /// - Off-network destinations are addressed to `A-ROUTER`'s LLAP node ID so the LocalTalk
    ///   router forwards the Long DDP packet across the internet.
    public func nextHopNode(for destination: AppleTalkAddress) -> UInt8 {
        if destination.node == 0xFF {
            if destination.network == 0 { return 0xFF }
            if let router = activeRouter, !isLocalNetwork(destination.network, router: router) {
                return router.address.node
            }
            return 0xFF
        }
        if let router = activeRouter, !isLocalNetwork(destination.network, router: router) {
            return router.address.node
        }
        return destination.node
    }

    // MARK: - Node Bitmap & Acquisition

    private func syncNodeBitmapToHardware() async throws {
        var bitmap = TashTalkNodeBitmap(nodeIDs: additionalClaimedNodes)
        if let myNode = localAddress?.node {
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

        // 2. DDP data frames: Short DDP (0x01) or Long DDP (0x02)
        guard frame.lapType == TashTalkConstants.lapDDPShort
            || frame.lapType == TashTalkConstants.lapDDPLong else {
            return
        }

        let myNode = localAddress?.node
        if let myNode {
            let isForUs = frame.destinationNode == myNode
                || frame.destinationNode == 0xFF
                || activeBitmap.contains(frame.destinationNode)
            guard isForUs else {
                if let trackedInterface {
                    LLAPTrafficObserver.recordThirdPartyFlow(
                        lapType: frame.lapType, destination: frame.destinationNode, source: frame.sourceNode,
                        payload: frame.payload, network: localAddress?.network ?? 0, node: myNode,
                        interface: trackedInterface
                    )
                }
                return
            }
        } else {
            // While still probing, only observe broadcasts (e.g. RTMP Data)
            guard frame.destinationNode == 0xFF else { return }
        }

        let currentNet = localAddress?.network ?? routerInfo?.networkRange.start ?? 0
        guard let parsed = frame.toDDPDatagram(localNetwork: currentNet) else { return }

        // Drop bogus source node 0x00 (including Linux 6.9+ 0.0 datagrams; tashrouter #8)
        // and broadcast source node 0xFF (*Inside AppleTalk* Ch. 1 p. 1-5, Ch. 4 pp. 4-6–4-7).
        guard parsed.source.node != 0 && parsed.source.node != 0xFF else { return }

        if frame.lapType == TashTalkConstants.lapDDPLong, let myNode {
            let ddpDst = parsed.destination.node
            let ddpForUs = ddpDst == myNode
                || ddpDst == 0xFF
                || ddpDst == 0
                || activeBitmap.contains(ddpDst)
            guard ddpForUs else { return }
        }

        let datagram = AppleTalkDatagram(
            sourceNet: parsed.source.network,
            sourceNode: parsed.source.node,
            sourceSocket: parsed.source.socket,
            destinationNet: parsed.destination.network,
            destinationNode: parsed.destination.node,
            destinationSocket: parsed.destination.socket,
            protocolType: parsed.protocolType,
            payload: parsed.payload
        )

        // 3. Passive RTMP router tracking (learns router & local network on LocalTalk)
        if datagram.protocolType == RTMPConstants.dataProtocolType,
           let rtmp = RTMPParser.parseData(datagram.payload) {
            let detected = AppleTalkRouterInfo(
                address: rtmp.routerAddress,
                networkRange: rtmp.networkRange,
                isExtended: rtmp.isExtended,
                defaultZone: routerInfo?.defaultZone,
                multicastAddress: routerInfo?.multicastAddress,
                onlyOneZone: routerInfo?.onlyOneZone ?? false,
                useBroadcast: routerInfo?.useBroadcast ?? false
            )
            self.routerInfo = detected
            self.routerExpiresAt = ContinuousClock.now + .seconds(Int(RTMPConstants.agingTimeout))
            if let current = localAddress, current.network == 0, rtmp.routerNet != 0 {
                self.localAddress = AppleTalkAddress(
                    network: rtmp.routerNet,
                    node: current.node,
                    socket: current.socket
                )
            }
        }

        // Deliver only once node acquisition has completed
        guard myNode != nil else { return }

        // Always-on AEP Echoer on DDP socket 4 (Inside AppleTalk Ch. 6)
        if autoRespondToAEP,
           let reply = AEPResponder.makeReply(
               for: datagram,
               localAddress: localAddress,
               networkRange: activeRouter?.networkRange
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
