// RouterPort.swift
// AppleTalkRouter
//
// Router port abstraction + EtherTalk, LToUDP, and AURP port implementations.
// Every port supports both live OS transports and deterministic in-memory
// test injection (`QueuedFrameDevice`, `LToUDPPacketBus`, `AURPLoopbackWireLink`).

#if os(WASI)
import FoundationEssentials
#else
import Foundation
import NIOCore
#endif
import Logging
public import AppleTalkCore

private let portLogger = Logger(label: "com.codebutler.aftertalk.router.port")

/// A DDP datagram received on a router port with link-layer metadata.
public struct IncomingRouterPacket: Sendable {
    public let portID: String
    public let datagram: DDPDatagram
    /// 6-byte Ethernet source MAC (EtherTalk) or 1-byte LLAP source node (LToUDP), if applicable.
    public let sourceLinkAddress: [UInt8]?
    public let wasBroadcastOrMulticast: Bool
    /// `true` when received via EtherTalk Phase 1 Ethernet II framing (`EtherType 0x809B` +
    /// 3-byte LLAP header) on an Ethernet transition port, so RTMP/ZIP/AEP replies preserve
    /// Phase 1 framing and non-extended semantics.
    public let isPhase1Frame: Bool

    public init(
        portID: String,
        datagram: DDPDatagram,
        sourceLinkAddress: [UInt8]? = nil,
        wasBroadcastOrMulticast: Bool = false,
        isPhase1Frame: Bool = false
    ) {
        self.portID = portID
        self.datagram = datagram
        self.sourceLinkAddress = sourceLinkAddress
        self.wasBroadcastOrMulticast = wasBroadcastOrMulticast
        self.isPhase1Frame = isPhase1Frame
    }
}

/// Link-layer delivery target for transmitting a DDP datagram out a `RouterPort`.
public enum RouterPortDeliveryTarget: Sendable {
    /// Unicast to the specified AppleTalk next-hop address (AARP / LLAP node / AURP tunnel).
    case unicast(AppleTalkAddress)
    /// Cable-wide AppleTalk broadcast (`09:00:07:FF:FF:FF` on EtherTalk Phase 2, `0xFF` on LToUDP/TashTalk).
    case broadcast
    /// Phase 1 Ethernet II cable-wide broadcast (`FF:FF:FF:FF:FF:FF`, EtherType `0x809B`, LLAP dst `0xFF`).
    case phase1Broadcast
    /// Phase 2 zone multicast (`09:00:07:00:00:xx` on EtherTalk, `0xFF` fallback on LToUDP/TashTalk).
    case zoneMulticast(String)
    /// Direct hardware link address reply (e.g. replying to a startup-range `GetNetInfo`).
    case directLink([UInt8])
    /// Direct Phase 1 Ethernet II hardware link reply (`EtherType 0x809B` + 3-byte LLAP header).
    case phase1DirectLink(mac: [UInt8], node: UInt8)
}

/// Events surfaced by an exterior-router AURP port to `AppleTalkRouter`.
public enum ExteriorPortRoutingEvent: Sendable {
    case routesSynced(portID: String, routes: [AURPRouteTuple], zonesByNetwork: [UInt16: [String]])
    case routeEvents(portID: String, events: [AURPEventTuple], zonesByNetwork: [UInt16: [String]])
    case peerDisconnected(portID: String)
}

/// Abstract AppleTalk router port (EtherTalk, LToUDP, TashTalk, AURP, P2P, or ARAP).
public protocol RouterPort: Sendable {
    var id: String { get }
    var config: RouterPortConfig { get }
    var isExtended: Bool { get }
    var supportsMulticast: Bool { get }
    /// `true` when an extended Ethernet port also accepts and transmits EtherTalk Phase 1
    /// Ethernet II (`0x809B` DDP / `0x80F3` AARP) transition frames alongside Phase 2 SNAP.
    var phase1TransitionEnabled: Bool { get }

    func open(
        onPacket: @escaping @Sendable (IncomingRouterPacket) -> Void,
        onExteriorEvent: @escaping @Sendable (ExteriorPortRoutingEvent) async -> Void,
        exportRoutesAndZones: @escaping @Sendable () async -> (routes: [AURPRouteTuple], zones: [UInt16: [String]])
    ) async throws -> AppleTalkAddress

    func updateAddress(network: UInt16, node: UInt8) async throws
    func currentAddress() async -> AppleTalkAddress
    func sendDDP(_ datagram: DDPDatagram, target: RouterPortDeliveryTarget) async throws
    func pushExteriorUpdate(_ events: [AURPEventTuple]) async
    func close() async
}

public extension RouterPort {
    var phase1TransitionEnabled: Bool { false }
    func pushExteriorUpdate(_ events: [AURPEventTuple]) async {}
}

// MARK: - EtherTalkRouterPort (WASI-safe over injected RawFrameDevice, live BPF/AF_PACKET off WASI)

public actor EtherTalkRouterPort: RouterPort {
    public nonisolated let id: String
    public nonisolated let config: RouterPortConfig
    public nonisolated var isExtended: Bool { true }
    public nonisolated var supportsMulticast: Bool { true }
    public nonisolated let phase1TransitionEnabled: Bool

    private let injectedDevice: (any RawFrameDevice)?
    private let injectedMac: MacAddress?
    private let probeCount: Int
    private let probeInterval: Duration
    private let aarpTimeout: Duration

    private var device: (any RawFrameDevice)?
    #if !os(WASI)
    private var frameSource: RawFrameSource?
    #endif
    private var sourceMac: MacAddress?
    private var address: AppleTalkAddress = AppleTalkAddress(network: 0, node: 0, socket: 0)
    private var rxTask: Task<Void, Never>?
    private var isOpen = false

    /// Phase 2 AARP Address Mapping Table (keyed by `(net, node, 0)`).
    private var macTable: [AppleTalkAddress: MacAddress] = [:]
    /// Phase 1 AARP Address Mapping Table (keyed by 8-bit Phase 1 node ID on this cable).
    private var phase1MacTable: [UInt8: MacAddress] = [:]
    private var aarpWaiters: [AppleTalkAddress: [CheckedContinuation<(mac: MacAddress, isPhase1: Bool)?, Never>]] = [:]
    private var probingProto: [UInt8]?
    private var probingPhase1Node: UInt8?
    private var probeCollision = false

    public init(
        config: RouterPortConfig,
        device: (any RawFrameDevice)? = nil,
        mac: [UInt8]? = nil,
        phase1TransitionEnabled: Bool? = nil,
        probeCount: Int = 5,
        probeInterval: Duration = .milliseconds(15),
        aarpTimeout: Duration = .milliseconds(150)
    ) {
        self.id = config.id
        self.config = config
        self.phase1TransitionEnabled = phase1TransitionEnabled ?? config.phase1TransitionEnabled
        self.injectedDevice = device
        self.injectedMac = mac.map { MacAddress(bytes: $0) }
        self.probeCount = max(1, probeCount)
        self.probeInterval = probeInterval
        self.aarpTimeout = aarpTimeout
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
        isOpening = true
        openGeneration &+= 1
        let gen = openGeneration
        defer {
            if openGeneration == gen {
                isOpening = false
            }
        }

        let dev: any RawFrameDevice
        let mac: MacAddress
        if let injectedDevice, let injectedMac {
            dev = injectedDevice
            mac = injectedMac
        } else {
            #if os(WASI)
            throw AppleTalkIOError.rawDevicesUnavailable
            #else
            dev = try await PlatformFactory.createRawEthernetDeviceAsync(
                interface: config.interface,
                promiscuous: true
            )
            guard openGeneration == gen else {
                dev.close()
                throw CancellationError()
            }
            do {
                if let deviceMac = dev.hardwareAddressBytes {
                    mac = MacAddress(bytes: deviceMac)
                } else {
                    mac = try MacAddress(bytes: PlatformFactory.macAddress(for: config.interface))
                }
            } catch {
                dev.close()
                throw error
            }
            #endif
        }

        self.device = dev
        self.sourceMac = mac
        self.isOpen = true

        // Start receive loop before AARP probing so collision replies are observed immediately.
        // Live RawEthernetIO (BPFDevice / AFPacketDevice) uses event-driven kqueue/epoll via
        // RawFrameSource instead of polling readFrames() on the actor executor.
        #if !os(WASI)
        if let rawIO = dev as? any RawEthernetIO {
            let source = RawFrameSource(device: rawIO)
            self.frameSource = source
            source.start()
            self.rxTask = Task { [weak self] in
                for await frame in source.frames {
                    guard !Task.isCancelled else { break }
                    await self?.handleFrame(frame, onPacket: onPacket)
                }
            }
        } else {
            self.rxTask = Task { [weak self] in
                await self?.runReceiveLoop(device: dev, onPacket: onPacket)
            }
        }
        #else
        self.rxTask = Task { [weak self] in
            await self?.runReceiveLoop(device: dev, onPacket: onPacket)
        }
        #endif

        // Inside AppleTalk, 2nd Ed., Ch. 3 (pp. 3-9–3-11, "Provisional Node Acquisition") &
        // Ch. 8 (p. 8-16): only authoritative `.seed` ports immediately acquire an address in
        // their configured cable range. Both `.nonSeed` and `.softSeed` ports MUST open in the
        // link-local startup range (0xFF00...0xFFFE) while probing for an existing seed router
        // via ZIP GetNetInfo / RTMP Route Data Request, so a `.softSeed` port never emits AARP,
        // RTMP, or ZIP frames claiming its fallback range on a LAN that already has a seed router.
        let range: ClosedRange<UInt16>
        if let cfgRange = config.networkRange, config.seedMode == .seed {
            range = cfgRange.start...cfgRange.end
        } else {
            range = 0xFF00...0xFFFE
        }

        do {
            let acquired = try await acquireAddress(in: range, preferredNode: config.preferredNode ?? 1)
            guard isOpen, openGeneration == gen else {
                throw CancellationError()
            }
            self.address = acquired
            try sendGratuitousAARP(for: acquired)
            portLogger.info("EtherTalk router port '\(id)' opened at \(acquired.network).\(acquired.node)")
            return acquired
        } catch {
            if openGeneration == gen {
                await close()
            }
            throw error
        }
    }

    public func updateAddress(network: UInt16, node: UInt8) async throws {
        guard isOpen else { throw AppleTalkIOError.deviceNotOpen }
        let candidate = try await acquireAddress(in: network...network, preferredNode: node)
        self.address = candidate
        try sendGratuitousAARP(for: candidate)
    }

    public func currentAddress() async -> AppleTalkAddress {
        address
    }

    public func sendDDP(_ datagram: DDPDatagram, target: RouterPortDeliveryTarget) async throws {
        guard isOpen, let device, let sourceMac else {
            throw AppleTalkIOError.deviceNotOpen
        }

        let ddpBytes = DDPHelper.buildLongHeader(
            destination: datagram.destination,
            source: datagram.source,
            protocolType: datagram.protocolType,
            payload: datagram.payload,
            hopCount: datagram.hopCount,
            checksum: datagram.checksum
        )

        switch target {
        case .phase1Broadcast:
            // EtherTalk Phase 1 broadcast: Ethernet II 0x809B to FF:FF:FF:FF:FF:FF with 3-byte LLAP dst 0xFF.
            let frame = EtherTalkFramer.buildPhase1AppleTalkFrame(
                destination: EtherTalkConstants.phase1BroadcastMac,
                source: sourceMac,
                destinationNode: 0xFF,
                sourceNode: address.node,
                lapType: 0x02,
                ddpPayload: ddpBytes
            )
            try device.writeFrame(frame)
            return

        case .phase1DirectLink(let bytes, let node):
            let destMac = bytes.count == 6 ? MacAddress(bytes: bytes) : EtherTalkConstants.phase1BroadcastMac
            let frame = EtherTalkFramer.buildPhase1AppleTalkFrame(
                destination: destMac,
                source: sourceMac,
                destinationNode: node,
                sourceNode: address.node,
                lapType: 0x02,
                ddpPayload: ddpBytes
            )
            try device.writeFrame(frame)
            return

        case .broadcast:
            let frame = EtherTalkFramer.buildAppleTalkFrame(
                destination: EtherTalkConstants.broadcastMac,
                source: sourceMac,
                payload: ddpBytes
            )
            try device.writeFrame(frame)
            return

        case .zoneMulticast(let zone):
            let destMac = MacAddress(bytes: ZIPZoneMulticast.ethernetAddress(for: zone))
            let frame = EtherTalkFramer.buildAppleTalkFrame(
                destination: destMac,
                source: sourceMac,
                payload: ddpBytes
            )
            try device.writeFrame(frame)
            return

        case .directLink(let bytes):
            let destMac = bytes.count == 6 ? MacAddress(bytes: bytes) : EtherTalkConstants.broadcastMac
            let frame = EtherTalkFramer.buildAppleTalkFrame(
                destination: destMac,
                source: sourceMac,
                payload: ddpBytes
            )
            try device.writeFrame(frame)
            return

        case .unicast(let nextHop):
            if nextHop.node == 0xFF || nextHop.node == 0x00 {
                let frame = EtherTalkFramer.buildAppleTalkFrame(
                    destination: EtherTalkConstants.broadcastMac,
                    source: sourceMac,
                    payload: ddpBytes
                )
                try device.writeFrame(frame)
                return
            }

            let key = AppleTalkAddress(network: nextHop.network, node: nextHop.node, socket: 0)
            if let cached = macTable[key] {
                let frame = EtherTalkFramer.buildAppleTalkFrame(
                    destination: cached,
                    source: sourceMac,
                    payload: ddpBytes
                )
                try device.writeFrame(frame)
                return
            }

            if phase1TransitionEnabled,
               nextHop.network == address.network,
               let cachedPhase1 = phase1MacTable[nextHop.node] {
                let frame = EtherTalkFramer.buildPhase1AppleTalkFrame(
                    destination: cachedPhase1,
                    source: sourceMac,
                    destinationNode: nextHop.node,
                    sourceNode: address.node,
                    lapType: 0x02,
                    ddpPayload: ddpBytes
                )
                try device.writeFrame(frame)
                return
            }

            if let resolved = await resolveMac(for: key) {
                let frame: Data
                if resolved.isPhase1 {
                    frame = EtherTalkFramer.buildPhase1AppleTalkFrame(
                        destination: resolved.mac,
                        source: sourceMac,
                        destinationNode: nextHop.node,
                        sourceNode: address.node,
                        lapType: 0x02,
                        ddpPayload: ddpBytes
                    )
                } else {
                    frame = EtherTalkFramer.buildAppleTalkFrame(
                        destination: resolved.mac,
                        source: sourceMac,
                        payload: ddpBytes
                    )
                }
                try device.writeFrame(frame)
            } else {
                // Fallback to AppleTalk broadcast if station did not answer AARP in time
                let frame = EtherTalkFramer.buildAppleTalkFrame(
                    destination: EtherTalkConstants.broadcastMac,
                    source: sourceMac,
                    payload: ddpBytes
                )
                try device.writeFrame(frame)
            }
        }
    }

    public func close() async {
        openGeneration &+= 1
        isOpening = false
        isOpen = false
        rxTask?.cancel()
        rxTask = nil

        let pending = aarpWaiters
        aarpWaiters.removeAll()
        for list in pending.values {
            for cont in list {
                cont.resume(returning: nil)
            }
        }

        #if !os(WASI)
        if let frameSource {
            self.frameSource = nil
            frameSource.stop()
        } else if injectedDevice == nil {
            device?.close()
        }
        #else
        if injectedDevice == nil {
            device?.close()
        }
        #endif
        device = nil
        macTable.removeAll()
        phase1MacTable.removeAll()
    }

    // MARK: - Receive Loop & AARP

    private func runReceiveLoop(
        device: any RawFrameDevice,
        onPacket: @escaping @Sendable (IncomingRouterPacket) -> Void
    ) async {
        let isEventDrivenQueue = device is QueuedFrameDevice
        while !Task.isCancelled && isOpen {
            do {
                let frames = try device.readFrames()
                if frames.isEmpty {
                    if isEventDrivenQueue {
                        // QueuedFrameDevice parks with zero timers until `deliver(_:)`, `close()`,
                        // or task cancellation — keeping idle CPU at 0% on WASI (`wasm0`) and tests.
                        _ = try await device.waitForFrames(until: nil)
                    } else {
                        let deadline = ContinuousClock.now + .milliseconds(50)
                        let waited = try await device.waitForFrames(until: deadline)
                        if !waited && ContinuousClock.now < deadline {
                            try? await Task.sleep(for: .milliseconds(5))
                        }
                    }
                    continue
                }
                for frame in frames {
                    handleFrame(frame, onPacket: onPacket)
                }
            } catch {
                if !isOpen || Task.isCancelled { break }
                try? await Task.sleep(for: .milliseconds(10))
            }
        }
    }

    private func handleFrame(
        _ frame: Data,
        onPacket: @escaping @Sendable (IncomingRouterPacket) -> Void
    ) {
        guard let parsed = EtherTalkFramer.parseDetailed(frame),
              let sourceMac else {
            return
        }
        // Ignore our own transmitted frames echoed back by BPF/switch
        if parsed.source == sourceMac {
            return
        }

        switch parsed.framing {
        case .phase1EthernetII:
            // Only process Ethernet II Phase 1 (0x809B / 0x80F3) when transition routing is enabled.
            guard phase1TransitionEnabled else { return }
            if !parsed.isAppleTalk {
                handlePhase1AARP(payload: parsed.payload, srcMac: parsed.source)
                return
            }
            // EtherTalk Phase 1 DDP begins with a 3-byte LLAP header [dstNode, srcNode, lapType].
            guard let llap = EtherTalkFramer.parsePhase1LLAPPayload(parsed.payload),
                  let parsedDDP = DDPHelper.parse(llap.ddpData, lapType: llap.lapType) else {
                return
            }

            let ddp: DDPDatagram
            if llap.lapType == 0x01 {
                // Short DDP header on Phase 1 EtherTalk: synthesize network/nodes from port & LLAP header
                // (*Inside AppleTalk, 2nd Ed.*, Ch. 4 pp. 4-14–4-16; Ch. 5 Fig. 5-7 p. 5-26).
                ddp = DDPDatagram(
                    source: AppleTalkAddress(network: address.network, node: llap.sourceNode, socket: parsedDDP.source.socket),
                    destination: AppleTalkAddress(network: address.network, node: llap.destinationNode, socket: parsedDDP.destination.socket),
                    protocolType: parsedDDP.protocolType,
                    payload: parsedDDP.payload,
                    hopCount: 0,
                    checksum: 0,
                    isShortHeader: true
                )
            } else {
                ddp = parsedDDP
            }

            // Glean Phase 1 node -> MAC mapping for unicast non-broadcast source frames.
            if llap.sourceNode != 0 && llap.sourceNode != 0xFF && (parsed.source.bytes.first ?? 1) & 0x01 == 0 {
                phase1MacTable[llap.sourceNode] = parsed.source
            }

            let isBroadcast = ((parsed.destination.bytes.first ?? 0) & 0x01 != 0) || llap.destinationNode == 0xFF
            let incoming = IncomingRouterPacket(
                portID: id,
                datagram: ddp,
                sourceLinkAddress: parsed.source.bytes,
                wasBroadcastOrMulticast: isBroadcast,
                isPhase1Frame: true
            )
            onPacket(incoming)

        case .phase2SNAP:
            if !parsed.isAppleTalk {
                handleAARP(payload: parsed.payload, srcMac: parsed.source)
                return
            }

            guard let ddp = DDPHelper.parse(parsed.payload, lapType: 2) else { return }

            // Glean unicast source MAC into Phase 2 AARP table
            if ddp.source.node != 0 && ddp.source.node != 0xFF && (parsed.source.bytes.first ?? 1) & 0x01 == 0 {
                let key = AppleTalkAddress(network: ddp.source.network, node: ddp.source.node, socket: 0)
                macTable[key] = parsed.source
            }

            let isMulticast = (parsed.destination.bytes.first ?? 0) & 0x01 != 0
            let incoming = IncomingRouterPacket(
                portID: id,
                datagram: ddp,
                sourceLinkAddress: parsed.source.bytes,
                wasBroadcastOrMulticast: isMulticast,
                isPhase1Frame: false
            )
            onPacket(incoming)
        }
    }

    private func handleAARP(payload: Data, srcMac: MacAddress) {
        guard let aarp = AARPHelper.parse(payload),
              let device, let sourceMac else { return }

        let srcNet = (UInt16(aarp.sourceProto[1]) << 8) | UInt16(aarp.sourceProto[2])
        let srcNode = aarp.sourceProto[3]

        // Check collision while probing
        if let probing = probingProto, aarp.sourceProto == probing || aarp.targetProto == probing {
            if aarp.function == 2 || aarp.function == 3 {
                probeCollision = true
            }
        }

        // Inside AppleTalk Ch. 2 p. 2-11: delete stale AMT entry when a station probes for it.
        if aarp.function == 3 {
            let targetNet = (UInt16(aarp.targetProto[1]) << 8) | UInt16(aarp.targetProto[2])
            let targetNode = aarp.targetProto[3]
            if targetNode != 0 && targetNode != 0xFF {
                macTable.removeValue(forKey: AppleTalkAddress(network: targetNet, node: targetNode, socket: 0))
            }
        }

        // Glean mapping from AARP Request (1) or Response (2) — never from Probe (3) (Ch. 2 p. 2-10).
        if aarp.function != 3 && srcNode != 0 && srcNode != 0xFF {
            let key = AppleTalkAddress(network: srcNet, node: srcNode, socket: 0)
            macTable[key] = aarp.sourceMac
            if let waiters = aarpWaiters.removeValue(forKey: key) {
                for cont in waiters {
                    cont.resume(returning: (aarp.sourceMac, false))
                }
            }
        }

        // Defend our acquired address against AARP Request (1) and AARP Probe (3)
        guard address.node != 0 else { return }
        let myProto = AARPHelper.phase2ProtocolAddress(network: address.network, node: address.node)
        if (aarp.function == 1 || aarp.function == 3) && aarp.targetProto == myProto {
            let resp = AARPHelper.buildResponse(
                sourceMac: sourceMac,
                sourceProto: myProto,
                targetMac: srcMac,
                targetProto: aarp.sourceProto
            )
            let frame = EtherTalkFramer.buildAARPFrame(
                destination: srcMac,
                source: sourceMac,
                payload: resp
            )
            try? device.writeFrame(frame)
        }
    }

    /// Process an EtherTalk Phase 1 AARP (`EtherType 0x80F3`) packet.
    ///
    /// Per *Inside AppleTalk, 1st Ed.* and Ch. 2 (pp. 2-9–2-12):
    /// - Protocol address is 4 bytes with upper 3 bytes zero: `[0x00, 0x00, 0x00, nodeID]`.
    /// - Never glean AMT entries from Probes (`function == 3`), and evict stale entries on Probe.
    /// - Defend our router's node ID with a Phase 1 Ethernet II `0x80F3` AARP Response.
    private func handlePhase1AARP(payload: Data, srcMac: MacAddress) {
        guard let aarp = AARPHelper.parse(payload),
              let device, let sourceMac else { return }

        let srcNode = aarp.sourceProto[3]
        let dstNode = aarp.targetProto[3]

        // Check collision while probing our tentative node ID on Phase 1
        if let probingNode = probingPhase1Node,
           (srcNode == probingNode || dstNode == probingNode),
           (aarp.function == 2 || aarp.function == 3) {
            probeCollision = true
        }

        // Evict stale AMT entry on AARP Probe (Ch. 2 p. 2-11)
        if aarp.function == 3 && dstNode != 0 && dstNode != 0xFF {
            phase1MacTable.removeValue(forKey: dstNode)
        }

        // Glean Phase 1 node -> MAC from Request (1) or Response (2)
        if aarp.function != 3 && srcNode != 0 && srcNode != 0xFF {
            phase1MacTable[srcNode] = aarp.sourceMac
            if address.network != 0 {
                let key = AppleTalkAddress(network: address.network, node: srcNode, socket: 0)
                if let waiters = aarpWaiters.removeValue(forKey: key) {
                    for cont in waiters {
                        cont.resume(returning: (aarp.sourceMac, true))
                    }
                }
            }
        }

        // Defend our acquired node ID against Phase 1 AARP Request (1) and Probe (3)
        guard address.node != 0 else { return }
        let myPhase1Proto = AARPHelper.phase1ProtocolAddress(node: address.node)
        if (aarp.function == 1 || aarp.function == 3) && aarp.targetProto == myPhase1Proto {
            let resp = AARPHelper.buildResponse(
                sourceMac: sourceMac,
                sourceProto: myPhase1Proto,
                targetMac: srcMac,
                targetProto: aarp.sourceProto
            )
            let frame = EtherTalkFramer.buildPhase1AARPFrame(
                destination: srcMac,
                source: sourceMac,
                payload: resp
            )
            try? device.writeFrame(frame)
        }
    }

    private func acquireAddress(in range: ClosedRange<UInt16>, preferredNode: UInt8) async throws -> AppleTalkAddress {
        guard let device, let sourceMac else { throw AppleTalkIOError.deviceNotOpen }

        var candidateNet = range.lowerBound
        var candidateNode = (1...253).contains(preferredNode) ? preferredNode : 1

        for _ in 0..<16 {
            let proto = AARPHelper.phase2ProtocolAddress(network: candidateNet, node: candidateNode)
            probingProto = proto
            probingPhase1Node = phase1TransitionEnabled ? candidateNode : nil
            probeCollision = false

            let probePayload = AARPHelper.buildProbe(sourceMac: sourceMac, sourceProto: proto)
            let probeFrame = EtherTalkFramer.buildAARPFrame(
                destination: EtherTalkConstants.broadcastMac,
                source: sourceMac,
                payload: probePayload
            )
            let phase1ProbeFrame: Data? = phase1TransitionEnabled ? {
                let p1Proto = AARPHelper.phase1ProtocolAddress(node: candidateNode)
                let p1Payload = AARPHelper.buildProbe(sourceMac: sourceMac, sourceProto: p1Proto)
                return EtherTalkFramer.buildPhase1AARPFrame(
                    destination: EtherTalkConstants.phase1BroadcastMac,
                    source: sourceMac,
                    payload: p1Payload
                )
            }() : nil

            for _ in 0..<probeCount {
                try Task.checkCancellation()
                try device.writeFrame(probeFrame)
                if let phase1ProbeFrame {
                    try device.writeFrame(phase1ProbeFrame)
                }
                try await Task.sleep(for: probeInterval)
                if probeCollision { break }
            }

            probingProto = nil
            probingPhase1Node = nil
            if !probeCollision {
                return AppleTalkAddress(network: candidateNet, node: candidateNode, socket: 0)
            }

            candidateNet = UInt16.random(in: range)
            candidateNode = UInt8.random(in: 1...253)
        }

        return AppleTalkAddress(network: range.lowerBound, node: UInt8.random(in: 1...253), socket: 0)
    }

    private func sendGratuitousAARP(for addr: AppleTalkAddress) throws {
        guard let device, let sourceMac else { return }
        let proto = AARPHelper.phase2ProtocolAddress(network: addr.network, node: addr.node)
        let announce = AARPHelper.buildResponse(
            sourceMac: sourceMac,
            sourceProto: proto,
            targetMac: sourceMac,
            targetProto: proto
        )
        let frame = EtherTalkFramer.buildAARPFrame(
            destination: EtherTalkConstants.broadcastMac,
            source: sourceMac,
            payload: announce
        )
        try device.writeFrame(frame)

        if phase1TransitionEnabled {
            let p1Proto = AARPHelper.phase1ProtocolAddress(node: addr.node)
            let p1Announce = AARPHelper.buildResponse(
                sourceMac: sourceMac,
                sourceProto: p1Proto,
                targetMac: sourceMac,
                targetProto: p1Proto
            )
            let p1Frame = EtherTalkFramer.buildPhase1AARPFrame(
                destination: EtherTalkConstants.phase1BroadcastMac,
                source: sourceMac,
                payload: p1Announce
            )
            try device.writeFrame(p1Frame)
        }
    }

    private func resolveMac(for key: AppleTalkAddress) async -> (mac: MacAddress, isPhase1: Bool)? {
        guard let device, let sourceMac else { return nil }
        let myProto = AARPHelper.phase2ProtocolAddress(network: address.network, node: address.node)
        let targetProto = AARPHelper.phase2ProtocolAddress(network: key.network, node: key.node)
        let req = AARPHelper.buildRequest(sourceMac: sourceMac, sourceProto: myProto, targetProto: targetProto)
        let frame = EtherTalkFramer.buildAARPFrame(
            destination: EtherTalkConstants.broadcastMac,
            source: sourceMac,
            payload: req
        )
        try? device.writeFrame(frame)

        // When Phase 1 transition routing is enabled and destination is on our Phase 1 cable network,
        // also send a Phase 1 Ethernet II AARP Request (0x80F3) so Phase 1 hosts can answer.
        if phase1TransitionEnabled && key.network == address.network {
            let p1MyProto = AARPHelper.phase1ProtocolAddress(node: address.node)
            let p1TargetProto = AARPHelper.phase1ProtocolAddress(node: key.node)
            let p1Req = AARPHelper.buildRequest(sourceMac: sourceMac, sourceProto: p1MyProto, targetProto: p1TargetProto)
            let p1Frame = EtherTalkFramer.buildPhase1AARPFrame(
                destination: EtherTalkConstants.phase1BroadcastMac,
                source: sourceMac,
                payload: p1Req
            )
            try? device.writeFrame(p1Frame)
        }

        let timeout = aarpTimeout
        return await withCheckedContinuation { (cont: CheckedContinuation<(mac: MacAddress, isPhase1: Bool)?, Never>) in
            if let cached = self.macTable[key] {
                cont.resume(returning: (cached, false))
                return
            }
            if self.phase1TransitionEnabled && key.network == self.address.network,
               let cachedP1 = self.phase1MacTable[key.node] {
                cont.resume(returning: (cachedP1, true))
                return
            }
            self.aarpWaiters[key, default: []].append(cont)
            Task { [weak self] in
                try? await Task.sleep(for: timeout)
                await self?.expireAARPWaiters(for: key)
            }
        }
    }

    private func expireAARPWaiters(for key: AppleTalkAddress) {
        guard let waiters = aarpWaiters.removeValue(forKey: key) else { return }
        let resolved: (mac: MacAddress, isPhase1: Bool)?
        if let p2 = macTable[key] {
            resolved = (p2, false)
        } else if phase1TransitionEnabled && key.network == address.network,
                  let p1 = phase1MacTable[key.node] {
            resolved = (p1, true)
        } else {
            resolved = nil
        }
        for cont in waiters {
            cont.resume(returning: resolved)
        }
    }
}

// MARK: - LToUDPRouterPort & AURPRouterPort (POSIX sockets off WASI; in-memory buses everywhere)

#if !os(WASI)

/// Non-extended LocalTalk over UDP (`239.192.76.84:1954`) router port.
/// Supports both real UDP multicast (`LToUDPMulticastSocket`) and deterministic
/// in-process tests (`LToUDPPacketBus`).
public actor LToUDPRouterPort: RouterPort {
    public nonisolated let id: String
    public nonisolated let config: RouterPortConfig
    public nonisolated var isExtended: Bool { false }
    public nonisolated var supportsMulticast: Bool { false }

    private let bus: LToUDPPacketBus?
    private let senderID: UInt32
    private let probeCount: Int
    private let probeInterval: Duration

    private var socket: LToUDPMulticastSocket?
    private var busSubscriptionID: UUID?
    private var rxTask: Task<Void, Never>?
    private var socketStreamContinuation: AsyncStream<Data>.Continuation?

    private var isOpen = false
    private var address: AppleTalkAddress = AppleTalkAddress(network: 0, node: 0, socket: 0)
    private var trackedInterface: String?
    private var probingNode: UInt8?
    private var collisionDetected = false

    public init(
        config: RouterPortConfig,
        bus: LToUDPPacketBus? = nil,
        senderID: UInt32? = nil,
        probeCount: Int = 5,
        probeInterval: Duration = .milliseconds(15)
    ) {
        self.id = config.id
        self.config = config
        self.bus = bus
        self.senderID = senderID ?? {
            var v: UInt32 = 0
            while v == 0 { v = UInt32.random(in: 1...UInt32.max) }
            return v
        }()
        self.probeCount = max(1, probeCount)
        self.probeInterval = probeInterval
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
        isOpening = true
        openGeneration &+= 1
        let gen = openGeneration
        defer {
            if openGeneration == gen {
                isOpening = false
            }
        }

        let parsed = LToUDPConstants.parseSpec(config.interface)
            ?? (LToUDPConstants.defaultMulticastGroup, LToUDPConstants.defaultPort)

        let stream: AsyncStream<Data>
        if let bus {
            let sub = await bus.subscribe()
            guard openGeneration == gen else {
                await bus.unsubscribe(sub.id)
                throw CancellationError()
            }
            self.busSubscriptionID = sub.id
            stream = sub.stream
        } else {
            let (s, cont) = AsyncStream.makeStream(of: Data.self)
            self.socketStreamContinuation = cont
            let sock = LToUDPMulticastSocket()
            do {
                try sock.open(group: parsed.group, port: parsed.port) { data in
                    cont.yield(data)
                }
            } catch {
                cont.finish()
                self.socketStreamContinuation = nil
                throw error
            }
            self.socket = sock
            stream = s
        }

        self.isOpen = true
        self.trackedInterface = LToUDPConstants.interfaceString(group: parsed.group, port: parsed.port)
        self.rxTask = Task { [weak self] in
            for await raw in stream {
                guard let self else { break }
                await self.handleRawPacket(raw, onPacket: onPacket)
            }
        }

        do {
            let acquiredNode = try await acquireLLAPNodeID(preferred: config.preferredNode)
            guard isOpen, openGeneration == gen else {
                throw CancellationError()
            }
            // Inside AppleTalk, 2nd Ed., Ch. 4 p. 4-18 & Ch. 5 p. 5-17: only authoritative `.seed`
            // ports immediately claim their configured network; `.softSeed` and `.nonSeed` MUST probe
            // with `THIS-NET = 0` so an existing LocalTalk router delivers RTMP replies locally.
            let initialNet = (config.seedMode == .seed ? config.networkRange?.start : nil) ?? 0
            self.address = AppleTalkAddress(network: initialNet, node: acquiredNode, socket: 0)
            portLogger.info("LToUDP router port '\(id)' opened at \(initialNet).\(acquiredNode) on \(parsed.group):\(parsed.port)")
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
        let finalNode = node != 0 ? node : address.node
        self.address = AppleTalkAddress(network: network, node: finalNode, socket: 0)
    }

    public func currentAddress() async -> AppleTalkAddress {
        address
    }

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

        let packet = LToUDPPacket(
            senderID: senderID,
            destinationNode: dstNode,
            sourceNode: address.node,
            lapType: LToUDPConstants.lapDDPLong,
            payload: ddpBytes
        )
        try await transmitRaw(packet.encode())
    }

    public func close() async {
        openGeneration &+= 1
        isOpening = false
        isOpen = false
        probingNode = nil
        rxTask?.cancel()
        rxTask = nil
        if let subID = busSubscriptionID, let bus {
            busSubscriptionID = nil
            await bus.unsubscribe(subID)
        }
        socketStreamContinuation?.finish()
        socketStreamContinuation = nil
        socket?.close()
        socket = nil
    }

    private func transmitRaw(_ data: Data) async throws {
        if let bus {
            await bus.broadcast(data)
        } else if let socket {
            try socket.send(data)
        } else {
            throw AppleTalkIOError.deviceNotOpen
        }
    }

    private func acquireLLAPNodeID(preferred: UInt8?) async throws -> UInt8 {
        let range: ClosedRange<UInt8> = 128...254
        var candidate: UInt8 = preferred.flatMap { (1...254).contains($0) ? $0 : nil } ?? UInt8.random(in: range)

        for _ in 0..<24 {
            probingNode = candidate
            collisionDetected = false

            let enq = LToUDPPacket(
                senderID: senderID,
                destinationNode: candidate,
                sourceNode: candidate,
                lapType: LToUDPConstants.lapENQ
            ).encode()

            for _ in 0..<probeCount {
                try Task.checkCancellation()
                try await transmitRaw(enq)
                try await Task.sleep(for: probeInterval)
                if collisionDetected { break }
            }

            probingNode = nil
            if !collisionDetected {
                return candidate
            }
            candidate = UInt8.random(in: range)
        }
        return UInt8.random(in: range)
    }

    private func handleRawPacket(
        _ raw: Data,
        onPacket: @escaping @Sendable (IncomingRouterPacket) -> Void
    ) async {
        guard let pkt = LToUDPPacket.decode(raw), pkt.senderID != senderID else { return }

        switch pkt.lapType {
        case LToUDPConstants.lapENQ:
            if address.node != 0 && pkt.destinationNode == address.node {
                let ack = LToUDPPacket(
                    senderID: senderID,
                    destinationNode: address.node,
                    sourceNode: address.node,
                    lapType: LToUDPConstants.lapACK
                ).encode()
                try? await transmitRaw(ack)
            } else if let probing = probingNode, pkt.destinationNode == probing {
                collisionDetected = true
            }

        case LToUDPConstants.lapACK:
            if let probing = probingNode, pkt.destinationNode == probing || pkt.sourceNode == probing {
                collisionDetected = true
            }

        case LToUDPConstants.lapDDPShort, LToUDPConstants.lapDDPLong:
            guard address.node != 0 else { return }
            if pkt.destinationNode != address.node && pkt.destinationNode != 0xFF {
                // Third-party unicast LLAP/DDP frame between two other nodes on the shared
                // LToUDP multicast bus (*Inside AppleTalk, 2nd Ed.* Ch. 1 p. 1-5, Ch. 4 pp. 4-6–4-8):
                // Record the direct `(src -> dst)` peer flow without forwarding or counting as Hub traffic.
                recordObservedThirdPartyFlow(packet: pkt)
                return
            }
            guard let parsed = DDPHelper.parse(pkt.payload, lapType: pkt.lapType) else { return }

            let ddp: DDPDatagram
            if pkt.lapType == LToUDPConstants.lapDDPShort {
                ddp = DDPDatagram(
                    source: AppleTalkAddress(network: address.network, node: pkt.sourceNode, socket: parsed.source.socket),
                    destination: AppleTalkAddress(network: address.network, node: pkt.destinationNode, socket: parsed.destination.socket),
                    protocolType: parsed.protocolType,
                    payload: parsed.payload,
                    hopCount: 0,
                    checksum: 0,
                    isShortHeader: true
                )
            } else {
                ddp = parsed
            }

            let incoming = IncomingRouterPacket(
                portID: id,
                datagram: ddp,
                sourceLinkAddress: [pkt.sourceNode],
                wasBroadcastOrMulticast: pkt.destinationNode == 0xFF
            )
            onPacket(incoming)

        default:
            break
        }
    }

    /// Passively extracts and records a third-party unicast `(source -> destination)` DDP flow
    /// observed on the shared LToUDP multicast bus without affecting router port RX/TX counts.
    private func recordObservedThirdPartyFlow(packet: LToUDPPacket) {
        guard let trackedInterface,
              packet.destinationNode != 0 && packet.destinationNode != 0xFF,
              packet.sourceNode != 0 && packet.sourceNode != 0xFF,
              packet.sourceNode != address.node,
              let parsed = DDPHelper.parse(packet.payload, lapType: packet.lapType) else {
            return
        }

        let srcNet: UInt16
        let srcNode: UInt8
        let dstNet: UInt16
        let dstNode: UInt8
        if packet.lapType == LToUDPConstants.lapDDPShort {
            srcNet = address.network
            srcNode = packet.sourceNode
            dstNet = address.network
            dstNode = packet.destinationNode
        } else {
            srcNet = parsed.source.network
            srcNode = parsed.source.node
            dstNet = parsed.destination.network
            dstNode = parsed.destination.node
        }

        guard DDPWireDoctor.isValidSource(network: srcNet, node: srcNode),
              dstNode != 0 && dstNode != 0xFF else {
            return
        }
        let myNet = address.network
        let myNode = address.node
        let srcIsLocal = (srcNode == myNode) && (myNet == 0 || srcNet == 0 || srcNet == myNet)
        let dstIsLocal = (dstNode == myNode) && (myNet == 0 || dstNet == 0 || dstNet == myNet)
        guard !srcIsLocal && !dstIsLocal else { return }

        AppleTalkInterfaceTrafficRegistry.shared.recordPeerFlow(
            interface: trackedInterface,
            sourceNetwork: srcNet,
            sourceNode: srcNode,
            destinationNetwork: dstNet,
            destinationNode: dstNode
        )
    }
}

#endif // !os(WASI)

/// RFC 1504 AURP exterior-router port bridging UDP 387 (or `AURPLoopbackWireLink` /
/// `WASIAURPUDPWireLink`) directly into `AppleTalkRouter`'s routing table, ZIT, and DDP forwarder.
public actor AURPRouterPort: RouterPort {
    public nonisolated let id: String
    public nonisolated let config: RouterPortConfig
    public nonisolated var isExtended: Bool { true }
    public nonisolated var supportsMulticast: Bool { false }

    private let customLink: (any AURPWireLink)?
    private let passiveOnly: Bool
    private let handshakeTimeout: Duration
    private let tickleInterval: Duration

    private var link: (any AURPWireLink)?
    private var localDI: AURPDomainIdentifier = .null
    private var peerDI: AURPDomainIdentifier = .null
    private var address: AppleTalkAddress = AppleTalkAddress(network: 0, node: 0, socket: 0)

    private var isOpen = false
    private var receiverConnID: UInt16 = 0
    private var expectedRecvSeq: UInt16 = 1
    private var receiverOpen = false
    private var senderConnID: UInt16?
    private var nextSendSeq: UInt16 = 1

    private var learnedRoutes: [UInt16: AURPRouteTuple] = [:]
    private var learnedZones: [UInt16: [String]] = [:]
    /// Expected total zone count per network during multi-packet Extended `ZI-Rsp` reassembly (RFC 1504 §6.5.2).
    private var expectedExtendedZoneCount: [UInt16: Int] = [:]

    private var rxTask: Task<Void, Never>?
    private var tickleTask: Task<Void, Never>?
    private var rxContinuation: AsyncStream<Data>.Continuation?
    private var openWaiter: CheckedContinuation<Void, any Error>?
    private var routesWaiter: CheckedContinuation<Void, Never>?
    private var zonesWaiter: CheckedContinuation<Void, Never>?

    private var onPacketCallback: (@Sendable (IncomingRouterPacket) -> Void)?
    private var onExteriorEventCallback: (@Sendable (ExteriorPortRoutingEvent) async -> Void)?
    private var exportProvider: (@Sendable () async -> (routes: [AURPRouteTuple], zones: [UInt16: [String]]))?

    public init(
        config: RouterPortConfig,
        link: (any AURPWireLink)? = nil,
        passiveOnly: Bool = false,
        handshakeTimeout: Duration = .seconds(3),
        tickleInterval: Duration = .seconds(30)
    ) {
        self.id = config.id
        self.config = config
        self.customLink = link
        self.passiveOnly = passiveOnly
        self.handshakeTimeout = handshakeTimeout
        self.tickleInterval = tickleInterval
    }

    private var isOpening = false
    private var openGeneration: UInt64 = 0

    public func open(
        onPacket: @escaping @Sendable (IncomingRouterPacket) -> Void,
        onExteriorEvent: @escaping @Sendable (ExteriorPortRoutingEvent) async -> Void,
        exportRoutesAndZones: @escaping @Sendable () async -> (routes: [AURPRouteTuple], zones: [UInt16: [String]])
    ) async throws -> AppleTalkAddress {
        guard !isOpen else { return address }
        guard !isOpening else { throw AURPError.notOpen }
        isOpening = true
        openGeneration &+= 1
        let gen = openGeneration
        defer {
            if openGeneration == gen {
                isOpening = false
            }
        }

        self.onPacketCallback = onPacket
        self.onExteriorEventCallback = onExteriorEvent
        self.exportProvider = exportRoutesAndZones

        let activeLink: any AURPWireLink
        if let customLink {
            activeLink = customLink
        } else {
            let parsed = AURPConstants.parseSpec(config.interface)
            activeLink = try AURPWireLinkRegistry.makeDefault(
                peerHost: parsed?.peerHost ?? config.interface,
                peerPort: parsed?.peerPort ?? AURPConstants.defaultPort,
                localPort: config.localPort
            )
        }

        let (stream, cont) = AsyncStream.makeStream(of: Data.self)
        self.rxContinuation = cont
        let ids: (localDI: AURPDomainIdentifier, peerDI: AURPDomainIdentifier)
        do {
            ids = try await activeLink.open { data in
                cont.yield(data)
            }
        } catch {
            cont.finish()
            if openGeneration == gen {
                self.rxContinuation = nil
            }
            throw error
        }
        guard openGeneration == gen else {
            cont.finish()
            await activeLink.close()
            throw AURPError.notOpen
        }

        self.link = activeLink
        self.localDI = ids.localDI
        self.peerDI = ids.peerDI
        self.isOpen = true
        self.receiverConnID = UInt16.random(in: 1...UInt16.max)
        self.expectedRecvSeq = 1
        self.receiverOpen = false

        self.rxTask = Task { [weak self] in
            for await raw in stream {
                guard let self else { break }
                await self.handleWirePacket(raw)
            }
        }

        if !passiveOnly {
            do {
                try await performHandshake()
                if isOpen, openGeneration == gen {
                    startTickleLoop()
                }
            } catch {
                if isOpen, openGeneration == gen {
                    portLogger.warning("AURP router port '\(id)' initial handshake failed (\(String(describing: error))); remaining open for peer reconnection")
                }
            }
        }
        return address
    }

    public func updateAddress(network: UInt16, node: UInt8) async throws {
        self.address = AppleTalkAddress(network: network, node: node, socket: 0)
    }

    public func currentAddress() async -> AppleTalkAddress {
        address
    }

    public func sendDDP(_ datagram: DDPDatagram, target: RouterPortDeliveryTarget) async throws {
        guard isOpen, let link else { throw AURPError.notOpen }
        let ddpBytes = DDPHelper.buildLongHeader(
            destination: datagram.destination,
            source: datagram.source,
            protocolType: datagram.protocolType,
            payload: datagram.payload,
            hopCount: datagram.hopCount,
            checksum: datagram.checksum
        )
        let pkt = AURPPacket.appleTalkDDP(
            destinationDI: peerDI,
            sourceDI: localDI,
            ddpBytes: ddpBytes
        )
        try await link.send(pkt.encode())
    }

    public func pushExteriorUpdate(_ events: [AURPEventTuple]) async {
        guard isOpen, !events.isEmpty, let connID = senderConnID, let link else { return }
        let seq = nextSendSeq
        nextSendSeq = AURPHeader.nextSequence(nextSendSeq)
        let pkt = AURPPacket.routing(
            destinationDI: peerDI,
            sourceDI: localDI,
            connectionID: connID,
            sequenceNumber: seq,
            flags: [],
            command: .riUpd(events: events)
        )
        try? await link.send(pkt.encode())
    }

    public func close() async {
        openGeneration &+= 1
        isOpening = false
        let wasOpen = isOpen
        let wasConnected = receiverOpen
        let connID = receiverConnID
        let activeLink = link

        isOpen = false
        receiverOpen = false
        link = nil
        openWaiter?.resume(throwing: AURPError.notOpen)
        openWaiter = nil
        routesWaiter?.resume()
        routesWaiter = nil
        zonesWaiter?.resume()
        zonesWaiter = nil

        tickleTask?.cancel()
        tickleTask = nil
        rxTask?.cancel()
        rxTask = nil
        rxContinuation?.finish()
        rxContinuation = nil

        if wasOpen && wasConnected, let activeLink {
            let rd = AURPPacket.routing(
                destinationDI: peerDI,
                sourceDI: localDI,
                connectionID: connID,
                sequenceNumber: 0,
                flags: [],
                command: .routerDown(errorCode: AURPErrorCode.normalClose.rawValue)
            ).encode()
            try? await activeLink.send(rd)
        }

        if let activeLink {
            await activeLink.close()
        }
    }

    // MARK: - Handshake & Packet Handling

    private func performHandshake() async throws {
        guard let link else { throw AURPError.notOpen }

        let openReq = AURPPacket.routing(
            destinationDI: peerDI,
            sourceDI: localDI,
            connectionID: receiverConnID,
            sequenceNumber: 0,
            flags: .allSUI,
            command: .openReq(version: AURPConstants.aurpVersion, options: [])
        ).encode()

        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                try await self.waitForOpenRsp(sending: openReq, via: link)
            }
            group.addTask {
                try await Task.sleep(for: self.handshakeTimeout)
                throw AURPError.handshakeTimeout(self.config.interface)
            }
            try await group.next()
            group.cancelAll()
        }

        // Request routing table (RI-Req)
        let riReq = AURPPacket.routing(
            destinationDI: peerDI,
            sourceDI: localDI,
            connectionID: receiverConnID,
            sequenceNumber: 0,
            flags: .allSUI,
            command: .riReq
        ).encode()
        try await link.send(riReq)

        await waitForRoutes(timeout: handshakeTimeout)

        // Fetch zone names for learned networks via ZI-Req
        let nets = learnedRoutes.keys.sorted()
        if !nets.isEmpty {
            let ziReq = AURPPacket.routing(
                destinationDI: peerDI,
                sourceDI: localDI,
                connectionID: receiverConnID,
                sequenceNumber: 0,
                flags: [],
                command: .ziReq(networks: nets)
            ).encode()
            try await link.send(ziReq)

            await waitForZones(timeout: handshakeTimeout)
        }

        await emitRoutesSynced()
    }

    private func waitForOpenRsp(sending openReq: Data, via link: any AURPWireLink) async throws {
        try await link.send(openReq)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                if self.receiverOpen {
                    cont.resume()
                } else if Task.isCancelled {
                    cont.resume(throwing: CancellationError())
                } else {
                    self.openWaiter = cont
                }
            }
        } onCancel: {
            Task { await self.cancelOpenWaiter() }
        }
    }

    private func cancelOpenWaiter() {
        openWaiter?.resume(throwing: CancellationError())
        openWaiter = nil
    }

    private func waitForRoutes(timeout: Duration) async {
        guard learnedRoutes.isEmpty else { return }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            if !self.learnedRoutes.isEmpty {
                cont.resume()
                return
            }
            self.routesWaiter = cont
            Task { [weak self] in
                try? await Task.sleep(for: timeout)
                await self?.expireRoutesWaiter()
            }
        }
    }

    private func expireRoutesWaiter() {
        routesWaiter?.resume()
        routesWaiter = nil
    }

    private func waitForZones(timeout: Duration) async {
        guard learnedZones.isEmpty else { return }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            if !self.learnedZones.isEmpty {
                cont.resume()
                return
            }
            self.zonesWaiter = cont
            Task { [weak self] in
                try? await Task.sleep(for: timeout)
                await self?.expireZonesWaiter()
            }
        }
    }

    private func expireZonesWaiter() {
        zonesWaiter?.resume()
        zonesWaiter = nil
    }

    private func startTickleLoop() {
        tickleTask?.cancel()
        tickleTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { break }
                let interval = self.tickleInterval
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled else { break }
                await self.sendTickle()
            }
        }
    }

    private func sendTickle() async {
        guard isOpen, receiverOpen, let link else { return }
        let pkt = AURPPacket.routing(
            destinationDI: peerDI,
            sourceDI: localDI,
            connectionID: receiverConnID,
            sequenceNumber: 0,
            flags: [],
            command: .tickle
        )
        try? await link.send(pkt.encode())
    }

    private func handleWirePacket(_ raw: Data) async {
        guard let pkt = AURPPacket.decode(raw) else { return }

        switch pkt.body {
        case .appleTalkDDP(let ddpBytes):
            guard let ddp = DDPHelper.parse(ddpBytes, lapType: 2) else { return }
            onPacketCallback?(IncomingRouterPacket(
                portID: id,
                datagram: ddp,
                sourceLinkAddress: nil,
                wasBroadcastOrMulticast: false
            ))

        case .routing(let header, let command):
            await handleAURPCommand(header: header, command: command)
        }
    }

    private func handleAURPCommand(header: AURPHeader, command: AURPCommand) async {
        guard let link else { return }

        switch command {
        case .openReq(let version, _):
            // RFC 1504 & AIR 3.0.1 CODE:3 (`09-appletalk-core-aurp.md` §3.3):
            // Open-Req requires non-zero connectionID and sequenceNumber == 0; reject unsupported versions with -5.
            guard header.connectionID != 0, header.sequenceNumber == 0 else { return }
            guard version == AURPConstants.aurpVersion else {
                let errRsp = AURPPacket.routing(
                    destinationDI: peerDI,
                    sourceDI: localDI,
                    connectionID: header.connectionID,
                    sequenceNumber: 0,
                    flags: [],
                    command: .openRsp(updateRateOrError: AURPErrorCode.invalidVersion.rawValue, options: [])
                )
                try? await link.send(errRsp.encode())
                return
            }
            senderConnID = header.connectionID
            nextSendSeq = 1
            let rsp = AURPPacket.routing(
                destinationDI: peerDI,
                sourceDI: localDI,
                connectionID: header.connectionID,
                sequenceNumber: 0,
                flags: [],
                command: .openRsp(updateRateOrError: 3, options: [])
            )
            try? await link.send(rsp.encode())

        case .openRsp(let rateOrError, _):
            guard header.connectionID == receiverConnID, header.sequenceNumber == 0 else { return }
            if rateOrError < 0 {
                openWaiter?.resume(throwing: AURPError.peerRejected(rateOrError))
                openWaiter = nil
            } else {
                receiverOpen = true
                openWaiter?.resume()
                openWaiter = nil
            }

        case .riReq:
            guard header.sequenceNumber == 0, let senderConnID, header.connectionID == senderConnID else { return }
            let exported = await exportProvider?() ?? (routes: [], zones: [:])
            let seq = nextSendSeq
            nextSendSeq = AURPHeader.nextSequence(nextSendSeq)
            let rsp = AURPPacket.routing(
                destinationDI: peerDI,
                sourceDI: localDI,
                connectionID: header.connectionID,
                sequenceNumber: seq,
                flags: .last,
                command: .riRsp(routes: exported.routes)
            )
            try? await link.send(rsp.encode())

        case .riRsp(let routes):
            guard header.connectionID == receiverConnID, header.sequenceNumber != 0 else { return }
            if header.sequenceNumber == expectedRecvSeq {
                for r in routes {
                    learnedRoutes[r.rangeStart] = r
                }
                expectedRecvSeq = AURPHeader.nextSequence(header.sequenceNumber)
            }
            let ack = AURPPacket.routing(
                destinationDI: peerDI,
                sourceDI: localDI,
                connectionID: header.connectionID,
                sequenceNumber: header.sequenceNumber,
                flags: [],
                command: .riAck
            )
            try? await link.send(ack.encode())
            if header.flags.contains(.last) {
                routesWaiter?.resume()
                routesWaiter = nil
                await emitRoutesSynced()
            }

        case .riAck:
            guard let senderConnID, header.connectionID == senderConnID else { return }

        case .riUpd(let events):
            guard header.connectionID == receiverConnID, header.sequenceNumber != 0 else { return }
            var newNetsToQuery: [UInt16] = []
            if header.sequenceNumber == expectedRecvSeq {
                expectedRecvSeq = AURPHeader.nextSequence(header.sequenceNumber)
                for ev in events {
                    guard let route = ev.route else { continue }
                    switch ev.eventCode {
                    case .netAdded, .netDistChange:
                        learnedRoutes[route.rangeStart] = route
                        if learnedZones[route.rangeStart] == nil {
                            newNetsToQuery.append(route.rangeStart)
                        }
                    case .netDeleted, .netRouteChange:
                        // RFC 1504 p. 36 & AIR 3.0.1 CODE:1 `0x628c`: NRC deletes the route.
                        learnedRoutes.removeValue(forKey: route.rangeStart)
                        learnedZones.removeValue(forKey: route.rangeStart)
                        expectedExtendedZoneCount.removeValue(forKey: route.rangeStart)
                    case .netZoneChange:
                        newNetsToQuery.append(route.rangeStart)
                    case .null:
                        break
                    }
                }
            }
            let ack = AURPPacket.routing(
                destinationDI: peerDI,
                sourceDI: localDI,
                connectionID: header.connectionID,
                sequenceNumber: header.sequenceNumber,
                flags: [],
                command: .riAck
            )
            try? await link.send(ack.encode())
            await onExteriorEventCallback?(.routeEvents(portID: id, events: events, zonesByNetwork: learnedZones))
            if !newNetsToQuery.isEmpty {
                let ziReq = AURPPacket.routing(
                    destinationDI: peerDI,
                    sourceDI: localDI,
                    connectionID: receiverConnID,
                    sequenceNumber: 0,
                    flags: [],
                    command: .ziReq(networks: newNetsToQuery)
                )
                try? await link.send(ziReq.encode())
            }

        case .ziReq(let requestedNets):
            guard header.sequenceNumber == 0, let senderConnID, header.connectionID == senderConnID else { return }
            let exported = await exportProvider?() ?? (routes: [], zones: [:])
            var tuples: [AURPZoneTuple] = []
            for net in requestedNets {
                for z in exported.zones[net] ?? [] {
                    tuples.append(AURPZoneTuple(network: net, zoneName: z))
                }
            }
            let rsp = AURPPacket.routing(
                destinationDI: peerDI,
                sourceDI: localDI,
                connectionID: header.connectionID,
                sequenceNumber: 0,
                flags: [],
                command: .ziRsp(isExtended: false, declaredCount: UInt16(min(tuples.count, Int(UInt16.max))), tuples: tuples)
            )
            try? await link.send(rsp.encode())

        case .ziRsp(let isExtended, let declaredCount, let tuples):
            guard header.connectionID == receiverConnID, header.sequenceNumber == 0 else { return }
            var byNet: [UInt16: [String]] = [:]
            for t in tuples {
                byNet[t.network, default: []].append(t.zoneName)
            }
            if isExtended, let firstNet = tuples.first?.network {
                // RFC 1504 §6.5.2 (subcode 2 Extended ZI-Rsp): accumulate across packets until
                // `declaredCount` unique zones have arrived for `firstNet`.
                var existing = learnedZones[firstNet] ?? []
                if expectedExtendedZoneCount[firstNet] == nil {
                    existing = []
                    expectedExtendedZoneCount[firstNet] = Int(declaredCount)
                }
                for z in byNet[firstNet] ?? [] {
                    if !existing.contains(where: { AppleTalkNameCodec.equalsCaseInsensitive($0, z) }) {
                        existing.append(z)
                    }
                }
                learnedZones[firstNet] = existing
                let target = expectedExtendedZoneCount[firstNet] ?? existing.count
                if existing.count >= target {
                    expectedExtendedZoneCount.removeValue(forKey: firstNet)
                    zonesWaiter?.resume()
                    zonesWaiter = nil
                    await emitRoutesSynced()
                }
            } else {
                for (net, zones) in byNet {
                    learnedZones[net] = zones
                    expectedExtendedZoneCount.removeValue(forKey: net)
                }
                zonesWaiter?.resume()
                zonesWaiter = nil
                await emitRoutesSynced()
            }

        case .gznReq(let zoneName):
            guard header.sequenceNumber == 0, !zoneName.isEmpty, let senderConnID, header.connectionID == senderConnID else { return }
            let exported = await exportProvider?() ?? (routes: [], zones: [:])
            var matching: [AURPRouteTuple] = []
            for route in exported.routes {
                let zs = exported.zones[route.rangeStart] ?? []
                if zs.contains(where: { AppleTalkNameCodec.equalsCaseInsensitive($0, zoneName) }) {
                    matching.append(route)
                }
            }
            let rsp = AURPPacket.routing(
                destinationDI: peerDI,
                sourceDI: localDI,
                connectionID: header.connectionID,
                sequenceNumber: 0,
                flags: [],
                command: .gznRsp(zoneName: zoneName, totalTupleCount: Int16(min(matching.count, Int(Int16.max))), routes: matching)
            )
            try? await link.send(rsp.encode())

        case .gdzlReq(let startIndex):
            guard header.sequenceNumber == 0, let senderConnID, header.connectionID == senderConnID else { return }
            let exported = await exportProvider?() ?? (routes: [], zones: [:])
            var seen = Set<[UInt8]>()
            var allZones: [String] = []
            for list in exported.zones.values {
                for z in list where seen.insert(AppleTalkNameCodec.normalizedBytes(z)).inserted {
                    allZones.append(z)
                }
            }
            allZones.sort { $0.lowercased() < $1.lowercased() }
            let start = max(0, Int(startIndex) - 1)
            let slice = start < allZones.count ? Array(allZones[start...]) : []
            let rsp = AURPPacket.routing(
                destinationDI: peerDI,
                sourceDI: localDI,
                connectionID: header.connectionID,
                sequenceNumber: 0,
                flags: .last,
                command: .gdzlRsp(startIndex: Int16(min(Int(startIndex), Int(Int16.max))), zones: slice)
            )
            try? await link.send(rsp.encode())

        case .tickle:
            guard header.sequenceNumber == 0, let senderConnID, header.connectionID == senderConnID else { return }
            let ack = AURPPacket.routing(
                destinationDI: peerDI,
                sourceDI: localDI,
                connectionID: header.connectionID,
                sequenceNumber: 0,
                flags: [],
                command: .tickleAck
            )
            try? await link.send(ack.encode())

        case .routerDown:
            // AIR 3.0.1 CODE:3 `0x5118..0x51a0` (`09-appletalk-core-aurp.md` §3.3):
            // - `seq == 0` tears down our data-sender connection (matching `senderConnID`)
            //   and replies with `RI-Ack(connID: senderConnID, seq: 0)`.
            // - `seq != 0` tears down our data-receiver connection (matching `receiverConnID`)
            //   and replies with `RI-Ack(connID: receiverConnID, seq: header.sequenceNumber)`.
            if header.sequenceNumber == 0 {
                guard let currentSender = senderConnID, header.connectionID == currentSender else { return }
                let ack = AURPPacket.routing(
                    destinationDI: peerDI,
                    sourceDI: localDI,
                    connectionID: currentSender,
                    sequenceNumber: 0,
                    flags: [],
                    command: .riAck
                )
                try? await link.send(ack.encode())
                senderConnID = nil
            } else {
                guard header.connectionID == receiverConnID else { return }
                let ack = AURPPacket.routing(
                    destinationDI: peerDI,
                    sourceDI: localDI,
                    connectionID: receiverConnID,
                    sequenceNumber: header.sequenceNumber,
                    flags: [],
                    command: .riAck
                )
                try? await link.send(ack.encode())
                learnedRoutes.removeAll()
                learnedZones.removeAll()
                expectedExtendedZoneCount.removeAll()
                receiverOpen = false
                await onExteriorEventCallback?(.peerDisconnected(portID: id))
            }

        case .gznRsp, .gdzlRsp, .tickleAck:
            break
        }
    }

    private func emitRoutesSynced() async {
        let routes = learnedRoutes.values.sorted { $0.rangeStart < $1.rangeStart }
        await onExteriorEventCallback?(.routesSynced(portID: id, routes: routes, zonesByNetwork: learnedZones))
    }
}

// MARK: - TashTalkRouterPort (Native USB LocalTalk via Serial Port or VirtualTashTalkBus)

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

    private let injectedStream: (any SerialByteStream)?
    private let streamFactory: (@Sendable () async throws -> any SerialByteStream)?
    private let serialConfig: SerialPortConfiguration
    private let hotplugPolicy: TashTalkHotplugPolicy
    private var additionalClaimedNodes: Set<UInt8>
    private let probeCount: Int
    private let probeInterval: Duration

    private var stream: (any SerialByteStream)?
    private var activeDevicePath: String = ""
    private var autoDiscoverMode: Bool = false
    private var rxTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var onPacketCallback: (@Sendable (IncomingRouterPacket) -> Void)?
    private var rxDecoder = TashTalkFrameCodec.RXDecoder()
    private var activeBitmap = TashTalkNodeBitmap()

    private var isOpen = false
    private var isClosing = false
    private var linkState: TashTalkLinkState = .disconnected
    private var detectedSelfID: TashTalkSelfID?
    private var reconnectCount: UInt64 = 0
    private var address: AppleTalkAddress = AppleTalkAddress(network: 0, node: 0, socket: 0)
    private var probingNode: UInt8?
    private var collisionDetected = false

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
        self.injectedStream = serialStream
        self.streamFactory = streamFactory
        self.serialConfig = configuration
        self.hotplugPolicy = hotplugPolicy ?? (config.tashTalkHotplugEnabled ? .default : .disabled)
        self.additionalClaimedNodes = additionalClaimedNodes.filter { (1...254).contains($0) }
        self.probeCount = max(1, probeCount)
        self.probeInterval = probeInterval
    }

    /// Current serial link state (`.disconnected`, `.connected`, or `.reconnecting(attempt:)`).
    public func currentLinkState() -> TashTalkLinkState {
        linkState
    }

    /// TashTalk v2 Self-ID response observed on this router port, if supported by firmware.
    public func currentSelfID() -> TashTalkSelfID? {
        detectedSelfID
    }

    /// Count of completed USB hotplug reconnect recoveries on this router port.
    public func hotplugReconnectCount() -> UInt64 {
        reconnectCount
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
        self.isClosing = false
        self.openGeneration &+= 1
        let gen = openGeneration
        defer {
            if openGeneration == gen {
                self.isOpening = false
            }
        }
        self.onPacketCallback = onPacket

        let targetStream = try await createSerialStream()
        guard !isClosing, openGeneration == gen else {
            throw CancellationError()
        }
        try await targetStream.open()
        guard !isClosing, openGeneration == gen else {
            await targetStream.close()
            throw CancellationError()
        }
        self.stream = targetStream
        self.rxDecoder.reset()
        self.isOpen = true
        self.linkState = .connected

        do {
            // Reset TashTalk UART receiver and clear node bitmap before ENQ probing
            try await targetStream.write(TashTalkFrameCodec.encodeResetSequence())
            guard isOpen, !isClosing, openGeneration == gen else { throw CancellationError() }
            self.activeBitmap = TashTalkNodeBitmap()
            try await targetStream.write(TashTalkFrameCodec.encodeSetNodeIDs(activeBitmap))
            guard isOpen, !isClosing, openGeneration == gen else { throw CancellationError() }

            startRXLoop(for: targetStream, onPacket: onPacket)
            // Opportunistic v2 Self-ID query (non-fatal on v1.x firmware; tashtalk #2)
            try? await targetStream.write(TashTalkFrameCodec.encodeSelfIDQuery())

            let acquiredNode = try await acquireLLAPNodeID(preferred: config.preferredNode)
            guard isOpen, !isClosing, openGeneration == gen else { throw CancellationError() }
            // Inside AppleTalk, 2nd Ed., Ch. 4 p. 4-18 & Ch. 5 p. 5-17: `.softSeed` probes from
            // `THIS-NET = 0` so existing LocalTalk routers reply locally instead of dropping/routing.
            let initialNet = (config.seedMode == .seed ? config.networkRange?.start : nil) ?? 0
            self.address = AppleTalkAddress(network: initialNet, node: acquiredNode, socket: 0)

            // Program TashTalk firmware's 256-bit node-ID bitmap
            try await syncNodeBitmap()

            portLogger.info("TashTalk router port '\(id)' opened at \(initialNet).\(acquiredNode) on \(targetStream.deviceDescription)")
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
        try await transmitFrame(frame)
    }

    public func close() async {
        // Cancel reconnect & RX tasks immediately so shutdown after USB unplug never hangs (tashrouter #12).
        openGeneration &+= 1
        isOpening = false
        isClosing = true
        isOpen = false
        linkState = .disconnected
        probingNode = nil
        reconnectTask?.cancel()
        reconnectTask = nil
        rxTask?.cancel()
        rxTask = nil
        onPacketCallback = nil
        if let active = stream {
            stream = nil
            try? await active.write(TashTalkFrameCodec.encodeSetNodeIDs(TashTalkNodeBitmap()))
            await active.close()
        }
        activeBitmap = TashTalkNodeBitmap()
    }

    private func createSerialStream() async throws -> any SerialByteStream {
        if let factory = streamFactory {
            return try await factory()
        }
        if let injected = injectedStream {
            return injected
        }
        #if os(WASI)
        throw AppleTalkIOError.rawDevicesUnavailable
        #else
        if TashTalkConstants.isAutoSpec(config.interface) {
            self.autoDiscoverMode = true
            if let discovered = await TashTalkDiscovery.autoDiscoverFirstDevice(
                timeout: hotplugPolicy.selfIDProbeTimeout
            ) {
                self.activeDevicePath = discovered.device.path
                self.detectedSelfID = discovered.selfID
                portLogger.info("Auto-discovered \(discovered.displayLabel) for router port '\(id)'")
                return POSIXSerialPort(path: discovered.device.path, configuration: serialConfig)
            }
            if let fallback = SerialPortDiscovery.availableDevices().first {
                self.activeDevicePath = fallback.path
                return POSIXSerialPort(path: fallback.path, configuration: serialConfig)
            }
            throw SerialPortError.emptyDevicePath
        }
        let devPath = TashTalkConstants.parseSpec(config.interface)
            ?? TashTalkConstants.trimWhitespace(config.interface)
        guard !devPath.isEmpty else {
            throw SerialPortError.emptyDevicePath
        }
        self.activeDevicePath = devPath
        return POSIXSerialPort(path: devPath, configuration: serialConfig)
        #endif
    }

    private func startRXLoop(
        for targetStream: any SerialByteStream,
        onPacket: @escaping @Sendable (IncomingRouterPacket) -> Void
    ) {
        rxTask?.cancel()
        rxTask = Task { [weak self] in
            let incoming = await targetStream.incomingBytes()
            for await chunk in incoming {
                guard let self, !Task.isCancelled else { break }
                await self.handleSerialChunk(chunk, onPacket: onPacket)
            }
            guard let self, !Task.isCancelled else { return }
            await self.handleUnexpectedDisconnect(from: targetStream)
        }
    }

    private func handleUnexpectedDisconnect(from failedStream: any SerialByteStream) async {
        guard isOpen, !isClosing else { return }
        if let current = stream, ObjectIdentifier(current as AnyObject) != ObjectIdentifier(failedStream as AnyObject) {
            return
        }
        await failedStream.close()
        self.stream = nil

        guard hotplugPolicy.enabled, (streamFactory != nil || injectedStream == nil) else {
            linkState = .disconnected
            return
        }
        guard reconnectTask == nil else { return }

        linkState = .reconnecting(attempt: 1)
        portLogger.warning("TashTalk router port '\(id)' USB link disconnected; starting hotplug recovery")

        reconnectTask = Task { [weak self] in
            await self?.runHotplugReconnectLoop()
        }
    }

    private func runHotplugReconnectLoop() async {
        var attempt = 1
        while !Task.isCancelled && isOpen && !isClosing {
            if let maxRetries = hotplugPolicy.maxRetries, attempt > maxRetries {
                linkState = .disconnected
                reconnectTask = nil
                return
            }
            linkState = .reconnecting(attempt: attempt)
            let delay = hotplugPolicy.retryDelay(forAttempt: attempt)
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            guard !Task.isCancelled && isOpen && !isClosing else { return }

            do {
                let reopened = try await reopenSerialStreamForHotplug()
                guard !Task.isCancelled && isOpen && !isClosing else {
                    await reopened.close()
                    return
                }
                if hotplugPolicy.verifySelfIDOnReconnect {
                    guard let verified = await TashTalkDiscovery.probe(
                        stream: reopened,
                        timeout: hotplugPolicy.selfIDProbeTimeout
                    ) else {
                        attempt += 1
                        continue
                    }
                    guard !Task.isCancelled && isOpen && !isClosing else {
                        await reopened.close()
                        return
                    }
                    self.detectedSelfID = verified
                }
                try await reopened.open()
                guard !Task.isCancelled && isOpen && !isClosing else {
                    await reopened.close()
                    return
                }
                self.stream = reopened
                self.rxDecoder.reset()
                try await reopened.write(TashTalkFrameCodec.encodeResetSequence())
                try await reopened.write(TashTalkFrameCodec.encodeSetNodeIDs(TashTalkNodeBitmap()))
                guard !Task.isCancelled && isOpen && !isClosing else {
                    self.stream = nil
                    await reopened.close()
                    return
                }
                if let cb = onPacketCallback {
                    startRXLoop(for: reopened, onPacket: cb)
                }
                try? await reopened.write(TashTalkFrameCodec.encodeSelfIDQuery())
                try await syncNodeBitmap()
                guard !Task.isCancelled && isOpen && !isClosing else { return }

                self.reconnectCount &+= 1
                self.linkState = .connected
                self.reconnectTask = nil
                portLogger.info("TashTalk router port '\(id)' restored after USB hotplug (reconnect #\(self.reconnectCount))")
                return
            } catch {
                portLogger.debug("TashTalk router port '\(id)' reconnect attempt #\(attempt) failed: \(error)")
                attempt += 1
            }
        }
        reconnectTask = nil
    }

    private func reopenSerialStreamForHotplug() async throws -> any SerialByteStream {
        if let factory = streamFactory {
            return try await factory()
        }
        #if os(WASI)
        throw AppleTalkIOError.rawDevicesUnavailable
        #else
        if autoDiscoverMode {
            if let discovered = await TashTalkDiscovery.autoDiscoverFirstDevice(
                timeout: hotplugPolicy.selfIDProbeTimeout
            ) {
                self.activeDevicePath = discovered.device.path
                self.detectedSelfID = discovered.selfID
                return POSIXSerialPort(path: discovered.device.path, configuration: serialConfig)
            }
            throw SerialPortError.notOpen
        }
        guard !activeDevicePath.isEmpty else {
            throw SerialPortError.emptyDevicePath
        }
        return POSIXSerialPort(path: activeDevicePath, configuration: serialConfig)
        #endif
    }

    private func syncNodeBitmap() async throws {
        guard let stream else { throw AppleTalkIOError.deviceNotOpen }
        var bitmap = TashTalkNodeBitmap(nodeIDs: additionalClaimedNodes)
        if address.node >= 1 && address.node <= 254 {
            bitmap.insert(address.node)
        }
        activeBitmap = bitmap
        try await stream.write(TashTalkFrameCodec.encodeSetNodeIDs(bitmap))
    }

    private func transmitFrame(_ frame: LLAPFrame) async throws {
        guard let activeStream = stream else {
            if case .reconnecting = linkState {
                return
            }
            throw AppleTalkIOError.deviceNotOpen
        }
        let wire = try TashTalkFrameCodec.encodeTransmit(frame)
        do {
            try await activeStream.write(wire)
        } catch {
            if hotplugPolicy.enabled && (streamFactory != nil || injectedStream == nil) {
                await handleUnexpectedDisconnect(from: activeStream)
                return
            }
            throw error
        }
    }

    /// Acquire a server-class LLAP node ID (`128...254`, *Inside AppleTalk* Ch. 1 p. 1-4)
    /// using `lapENQ` (`0x81`) probing before programming the firmware's `0x02` node bitmap.
    private func acquireLLAPNodeID(preferred: UInt8?) async throws -> UInt8 {
        let range: ClosedRange<UInt8> = 128...254
        var candidate: UInt8 = preferred.flatMap { (1...254).contains($0) ? $0 : nil } ?? UInt8.random(in: range)

        for _ in 0..<24 {
            probingNode = candidate
            collisionDetected = false

            let enq = LLAPFrame.enq(node: candidate)
            for _ in 0..<probeCount {
                try Task.checkCancellation()
                try await transmitFrame(enq)
                try await Task.sleep(for: probeInterval)
                if collisionDetected { break }
            }

            probingNode = nil
            if !collisionDetected {
                return candidate
            }
            candidate = UInt8.random(in: range)
        }
        return UInt8.random(in: range)
    }

    private func handleSerialChunk(
        _ chunk: Data,
        onPacket: @escaping @Sendable (IncomingRouterPacket) -> Void
    ) async {
        guard isOpen else { return }
        let events = rxDecoder.feed(chunk)
        for event in events {
            switch event {
            case .frame(let frame):
                handleLLAPFrame(frame, onPacket: onPacket)
            case .selfID(let selfID):
                self.detectedSelfID = selfID
                portLogger.debug("TashTalk router port '\(id)' Self-ID v\(selfID.displayVersion)")
            case .crcError, .framingError, .frameAborted:
                continue
            }
        }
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
        switch frame.lapType {
        case TashTalkConstants.lapENQ:
            if let probing = probingNode, frame.destinationNode == probing {
                collisionDetected = true
            }
            // Note: TashTalk firmware automatically replies lapACK for nodes in `activeBitmap`.

        case TashTalkConstants.lapACK:
            if let probing = probingNode, frame.destinationNode == probing || frame.sourceNode == probing {
                collisionDetected = true
            }

        case TashTalkConstants.lapDDPShort, TashTalkConstants.lapDDPLong:
            guard address.node != 0 else { return }
            let isForUs = frame.destinationNode == address.node
                || frame.destinationNode == 0xFF
                || activeBitmap.contains(frame.destinationNode)
            guard isForUs else { return }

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
