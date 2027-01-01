// EtherTalkRouterPort.swift
// AppleTalkRouter
//
// EtherTalk router port (WASI-safe over an injected RawFrameDevice, live BPF/AF_PACKET off WASI).

#if os(WASI)
import FoundationEssentials
#else
import Foundation
import NIOCore
#endif
import Logging
public import AppleTalkCore

/// Router port on an Ethernet network: takes an address with AARP and sends DDP in EtherTalk frames
/// (*Inside AppleTalk, 2nd Ed.*, Ch. 2, 3 and 5).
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
    private var macTable = StationTable<AppleTalkAddress>()
    /// Phase 1 AARP Address Mapping Table (keyed by 8-bit Phase 1 node ID on this cable).
    private var phase1MacTable: [UInt8: MacAddress] = [:]
    /// Datagrams waiting for their next hop's hardware address, oldest first.
    private var unresolvedDatagrams: [AppleTalkAddress: [(ddp: Data, isRepeat: Bool)]] = [:]
    private static let maxUnresolvedPerHop = 32
    private static let maxUnresolvedHops = 256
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
                if !Task.isCancelled {
                    portLogger.error("Port '\(self?.id ?? "")' no longer receives: reading from the interface failed")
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
            // Random, as *Inside AppleTalk, 2nd Ed.*, Ch. 2 p. 2-8 has it. Two routers on one computer share its
            // hardware address, so if both began with the same node, their probes would be the same bytes, and
            // each would take the other's for the echo of its own (`SentFrames`).
            let acquired = try await acquireAddress(
                in: range, preferredNode: config.preferredNode ?? UInt8.random(in: 1...253)
            )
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

        let ddpBytes = Self.bytes(of: datagram)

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
            if unresolvedDatagrams[key] != nil {
                // Keep the order of datagrams to one destination.
                holdUntilResolved(ddpBytes, for: key)
                return
            }
            if let cached = macTable.address(of: key) {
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

            holdUntilResolved(ddpBytes, for: key)
        }
    }

    /// The stations of this port that are programs on this computer have its hardware address, and take
    /// a datagram for it from the cable themselves. If AARP has to find out first, that is decided then.
    public func repeatDDP(_ datagram: DDPDatagram, to station: AppleTalkAddress) async throws -> Bool {
        guard isOpen, let sourceMac else { throw AppleTalkIOError.deviceNotOpen }
        let key = AppleTalkAddress(network: station.network, node: station.node, socket: 0)
        var known = macTable.address(of: key)
        if known == nil, phase1TransitionEnabled, station.network == address.network {
            known = phase1MacTable[station.node]
        }
        if known == sourceMac { return false }
        if known == nil {
            holdUntilResolved(Self.bytes(of: datagram), for: key, isRepeat: true)
        } else {
            try await sendDDP(datagram, target: .unicast(station))
        }
        return true
    }

    private static func bytes(of datagram: DDPDatagram) -> Data {
        DDPHelper.buildLongHeader(
            destination: datagram.destination,
            source: datagram.source,
            protocolType: datagram.protocolType,
            payload: datagram.payload,
            hopCount: datagram.hopCount,
            checksum: datagram.checksum
        )
    }

    /// Hold a datagram until AARP resolves its next hop, starting the resolution if needed.
    ///
    /// The router handles one packet at a time per ingress port, so waiting here for a station
    /// that does not answer would stall every other destination.
    private func holdUntilResolved(_ ddpBytes: Data, for key: AppleTalkAddress, isRepeat: Bool = false) {
        if var waiting = unresolvedDatagrams[key] {
            if waiting.count >= Self.maxUnresolvedPerHop {
                waiting.removeFirst()
            }
            waiting.append((ddpBytes, isRepeat))
            unresolvedDatagrams[key] = waiting
            return
        }
        guard unresolvedDatagrams.count < Self.maxUnresolvedHops else { return }
        unresolvedDatagrams[key] = [(ddpBytes, isRepeat)]
        Task { [weak self] in
            await self?.resolveAndSendHeld(for: key)
        }
    }

    private func resolveAndSendHeld(for key: AppleTalkAddress) async {
        let resolved = await resolveMac(for: key)
        let waiting = unresolvedDatagrams.removeValue(forKey: key) ?? []
        guard isOpen, let device, let sourceMac else { return }
        for (ddpBytes, isRepeat) in waiting {
            // See `repeatDDP(_:to:)`.
            if isRepeat, resolved?.mac == sourceMac { continue }
            let frame: Data
            if let resolved, resolved.isPhase1 {
                frame = EtherTalkFramer.buildPhase1AppleTalkFrame(
                    destination: resolved.mac,
                    source: sourceMac,
                    destinationNode: key.node,
                    sourceNode: address.node,
                    lapType: 0x02,
                    ddpPayload: ddpBytes
                )
            } else {
                // Fall back to an AppleTalk broadcast if the station did not answer AARP in time.
                frame = EtherTalkFramer.buildAppleTalkFrame(
                    destination: resolved?.mac ?? EtherTalkConstants.broadcastMac,
                    source: sourceMac,
                    payload: ddpBytes
                )
            }
            do {
                try device.writeFrame(frame)
            } catch {
                portLogger.debug("TX failed on port '\(id)': \(error)")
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
        unresolvedDatagrams.removeAll()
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
        macTable = StationTable()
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
        // A frame with this computer's hardware address comes from another program on it, such as
        // AfterTalk's file server: the device leaves out what it sent itself (`SentFrames`).

        // The device is promiscuous, so it also shows us unicast frames between other stations.
        // They never pass through a router (*Inside AppleTalk, 2nd Ed.*, Ch. 4 pp. 4-6-4-8): routing
        // them would put every such datagram on the cable twice.
        let isGroupAddressed = (parsed.destination.bytes.first ?? 0) & 0x01 != 0
        guard isGroupAddressed || parsed.destination == sourceMac else {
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
                macTable.learn(key, at: parsed.source)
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
        // (a probe with our hardware address is our own, sent back to us).
        if let probing = probingProto, aarp.sourceProto == probing || aarp.targetProto == probing {
            if aarp.function == 2 || (aarp.function == 3 && aarp.sourceMac != sourceMac) {
                probeCollision = true
            }
        }

        // Inside AppleTalk Ch. 2 p. 2-11: delete stale AMT entry when a station probes for it.
        if aarp.function == 3 {
            let targetNet = (UInt16(aarp.targetProto[1]) << 8) | UInt16(aarp.targetProto[2])
            let targetNode = aarp.targetProto[3]
            if targetNode != 0 && targetNode != 0xFF {
                macTable.forget(AppleTalkAddress(network: targetNet, node: targetNode, socket: 0))
            }
        }

        // Glean mapping from AARP Request (1) or Response (2) — never from Probe (3) (Ch. 2 p. 2-10).
        if aarp.function != 3 && srcNode != 0 && srcNode != 0xFF {
            let key = AppleTalkAddress(network: srcNet, node: srcNode, socket: 0)
            macTable.learn(key, at: aarp.sourceMac)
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
           aarp.function == 2 || (aarp.function == 3 && aarp.sourceMac != sourceMac) {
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
            if let cached = self.macTable.address(of: key) {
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
        if let p2 = macTable.address(of: key) {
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
