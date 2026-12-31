// TashTalkRouterPort.swift
// AppleTalkRouter
//
// TashTalk router port (native USB LocalTalk through a serial port or a VirtualTashTalkBus).

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
import Logging
public import AppleTalkCore

/// Non-extended Phase 1 LocalTalk router port communicating directly with a
/// TashTalk USB serial adapter (1 Mbps, 8N1, RTS/CTS) or an injected
/// `SerialByteStream` (such as `VirtualTashTalkPort` for deterministic tests).
///
/// Protocol references:
/// - *Inside AppleTalk, Second Edition* (1990), Ch. 1 (LLAP, pp. 1-4–1-15),
///   Ch. 4 (DDP Short/Long header conversion, pp. 4-13–4-19), Ch. 5 (RTMP non-extended
///   router port, pp. 5-12–5-20), Appendix B (LLAP `AcquireAddress` p. B-7, SDLC FCS pp. B-20–B-22).
/// - `lampmerchant/tashtalk/documentation/protocol.md` (Host ↔ TashTalk UART commands & RX escapes).
public actor TashTalkRouterPort: RouterPort {
    public nonisolated let id: String
    public nonisolated let config: RouterPortConfig
    public nonisolated var isExtended: Bool { false }
    public nonisolated var supportsMulticast: Bool { false }

    private var additionalClaimedNodes: Set<UInt8>

    /// The adapter, with its recovery after an unplug.
    private let link: TashTalkSerialLink
    private let prober: LLAPNodeProber

    private var activeBitmap = TashTalkNodeBitmap()
    private var trackedInterface: String?

    private var isOpen = false
    private var address: AppleTalkAddress = AppleTalkAddress(network: 0, node: 0, socket: 0)

    public init(
        config: RouterPortConfig,
        serialStream: (any SerialByteStream)? = nil,
        streamFactory: (@Sendable () async throws -> any SerialByteStream)? = nil,
        configuration: SerialPortConfiguration = .tashTalk,
        hotplugPolicy: TashTalkHotplugPolicy? = nil,
        additionalClaimedNodes: Set<UInt8> = [],
        probeCount: Int = 5,
        probeInterval: Duration = .milliseconds(15)
    ) {
        self.id = config.id
        self.config = config
        self.additionalClaimedNodes = additionalClaimedNodes.filter { (1...254).contains($0) }
        self.link = TashTalkSerialLink(
            name: config.id,
            configuration: configuration,
            hotplugPolicy: hotplugPolicy ?? (config.tashTalkHotplugEnabled ? .default : .disabled),
            serialStream: serialStream,
            streamFactory: streamFactory
        )
        self.prober = LLAPNodeProber(
            nodes: LLAPNodeProber.serverNodes,
            preferredNode: config.preferredNode,
            probeCount: probeCount,
            probeInterval: probeInterval
        )
    }

    /// Current serial link state (`.disconnected`, `.connected`, or `.reconnecting(attempt:)`).
    public func currentLinkState() async -> TashTalkLinkState {
        await link.state
    }

    /// TashTalk v2 Self-ID response observed on this router port, if supported by firmware.
    public func currentSelfID() async -> TashTalkSelfID? {
        await link.selfID
    }

    /// Count of completed USB hotplug reconnect recoveries on this router port.
    public func hotplugReconnectCount() async -> UInt64 {
        await link.reconnectCount
    }

    private var isOpening = false
    private var openGeneration: UInt64 = 0

    public func open(
        onPacket: @escaping @Sendable (IncomingRouterPacket) -> Void,
        onExteriorEvent: @escaping @Sendable (ExteriorPortRoutingEvent) async -> Void,
        exportRoutesAndZones: @escaping @Sendable () async -> (routes: [AURPRouteTuple], zones: [UInt16: [String]])
    ) async throws -> AppleTalkAddress {
        guard !isOpen else { return address }
        guard !isOpening else { throw AppleTalkIOError.deviceNotOpen }
        self.isOpening = true
        self.openGeneration &+= 1
        let gen = openGeneration
        defer {
            if openGeneration == gen {
                self.isOpening = false
            }
        }

        // `nil` looks for an adapter. The link starts with no claimed node ID, so the firmware
        // leaves probing to us.
        let device = TashTalkConstants.isAutoSpec(config.interface)
            ? nil
            : TashTalkConstants.parseSpec(config.interface) ?? TashTalkConstants.trimWhitespace(config.interface)
        try await link.open(device: device) { [weak self] frame in
            await self?.handleLLAPFrame(frame, onPacket: onPacket)
        }
        let activeDevicePath = await link.devicePath
        guard openGeneration == gen else {
            // Closed meanwhile, and not opened again.
            if !isOpening && !isOpen { await link.close() }
            throw CancellationError()
        }
        self.isOpen = true
        self.trackedInterface = TashTalkConstants.interfaceString(
            device: activeDevicePath.isEmpty ? device ?? "auto" : activeDevicePath
        )

        do {
            let acquiredNode = try await prober.acquire { [link] node in
                try await link.transmit(LLAPFrame.enq(node: node))
            }
            guard isOpen, openGeneration == gen else { throw CancellationError() }
            // Inside AppleTalk, 2nd Ed., Ch. 4 p. 4-18 & Ch. 5 p. 5-17: `.softSeed` probes from
            // `THIS-NET = 0` so existing LocalTalk routers reply locally instead of dropping/routing.
            let initialNet = (config.seedMode == .seed ? config.networkRange?.start : nil) ?? 0
            self.address = AppleTalkAddress(network: initialNet, node: acquiredNode, socket: 0)

            // Program TashTalk firmware's 256-bit node-ID bitmap
            try await syncNodeBitmap()

            portLogger.info("TashTalk router port '\(id)' opened at \(initialNet).\(acquiredNode) on \(trackedInterface ?? "")")
            return self.address
        } catch {
            if openGeneration == gen {
                await close()
            }
            throw error
        }
    }

    public func updateAddress(network: UInt16, node: UInt8) async throws {
        guard isOpen else { throw AppleTalkIOError.deviceNotOpen }
        let previousNode = address.node
        let finalNode = (1...254).contains(node) ? node : previousNode
        self.address = AppleTalkAddress(network: network, node: finalNode, socket: 0)
        if finalNode != previousNode && finalNode != 0 {
            try await syncNodeBitmap()
        }
    }

    public func currentAddress() async -> AppleTalkAddress {
        address
    }

    /// Transmit a routed DDP datagram over the LocalTalk segment via TashTalk command `0x01`.
    ///
    /// Always encodes as Long DDP (`lapType = 0x02`) so source/destination network numbers
    /// and hop count are preserved across routed internets (*Inside AppleTalk*, Ch. 4 p. 4-19).
    public func sendDDP(_ datagram: DDPDatagram, target: RouterPortDeliveryTarget) async throws {
        guard isOpen else { throw AppleTalkIOError.deviceNotOpen }
        let ddpBytes = DDPHelper.buildLongHeader(
            destination: datagram.destination,
            source: datagram.source,
            protocolType: datagram.protocolType,
            payload: datagram.payload,
            hopCount: datagram.hopCount,
            checksum: datagram.checksum
        )

        let dstNode: UInt8
        switch target {
        case .broadcast, .phase1Broadcast, .zoneMulticast:
            dstNode = 0xFF
        case .directLink(let bytes):
            dstNode = bytes.first ?? 0xFF
        case .phase1DirectLink(_, let node):
            dstNode = node
        case .unicast(let nextHop):
            dstNode = nextHop.node == 0 ? 0xFF : nextHop.node
        }

        let frame = LLAPFrame(
            destinationNode: dstNode,
            sourceNode: address.node,
            lapType: TashTalkConstants.lapDDPLong,
            payload: ddpBytes
        )
        try await link.transmit(frame)
    }

    public func close() async {
        openGeneration &+= 1
        isOpening = false
        isOpen = false
        prober.cancel()
        activeBitmap = TashTalkNodeBitmap()
        await link.close()
    }

    private func syncNodeBitmap() async throws {
        var bitmap = TashTalkNodeBitmap(nodeIDs: additionalClaimedNodes)
        if address.node >= 1 && address.node <= 254 {
            bitmap.insert(address.node)
        }
        activeBitmap = bitmap
        try await link.setNodeIDs(bitmap)
    }

    /// Process one verified LLAP frame decoded from TashTalk's RX stream.
    ///
    /// Note per `lampmerchant/tashtalk/documentation/protocol.md`: TashTalk firmware handles
    /// `lapENQ` → `lapACK` and `lapRTS` → `lapCTS` automatically for every node bit enabled
    /// in the `0x02` bitmap while still echoing the received frame to the host, so the host
    /// only uses inbound `lapENQ`/`lapACK` for collision detection during initial probing.
    private func handleLLAPFrame(
        _ frame: LLAPFrame,
        onPacket: @escaping @Sendable (IncomingRouterPacket) -> Void
    ) {
        guard isOpen else { return }
        if prober.isCollision(lapType: frame.lapType, destination: frame.destinationNode, source: frame.sourceNode) {
            return
        }
        switch frame.lapType {
        case TashTalkConstants.lapDDPShort, TashTalkConstants.lapDDPLong:
            guard address.node != 0 else { return }
            let isForUs = frame.destinationNode == address.node
                || frame.destinationNode == 0xFF
                || activeBitmap.contains(frame.destinationNode)
            guard isForUs else {
                if let trackedInterface {
                    LLAPTrafficObserver.recordThirdPartyFlow(
                        lapType: frame.lapType, destination: frame.destinationNode, source: frame.sourceNode,
                        payload: frame.payload, network: address.network, node: address.node,
                        interface: trackedInterface
                    )
                }
                return
            }

            guard let ddp = frame.toDDPDatagram(localNetwork: address.network) else { return }
            let incoming = IncomingRouterPacket(
                portID: id,
                datagram: ddp,
                sourceLinkAddress: [frame.sourceNode],
                wasBroadcastOrMulticast: frame.destinationNode == 0xFF
            )
            onPacket(incoming)

        default:
            break
        }
    }
}
