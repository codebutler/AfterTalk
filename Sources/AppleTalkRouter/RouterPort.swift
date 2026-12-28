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

    public init(
        portID: String,
        datagram: DDPDatagram,
        sourceLinkAddress: [UInt8]? = nil,
        wasBroadcastOrMulticast: Bool = false
    ) {
        self.portID = portID
        self.datagram = datagram
        self.sourceLinkAddress = sourceLinkAddress
        self.wasBroadcastOrMulticast = wasBroadcastOrMulticast
    }
}

/// Link-layer delivery target for transmitting a DDP datagram out a `RouterPort`.
public enum RouterPortDeliveryTarget: Sendable {
    /// Unicast to the specified AppleTalk next-hop address (AARP / LLAP node / AURP tunnel).
    case unicast(AppleTalkAddress)
    /// Cable-wide AppleTalk broadcast (`09:00:07:FF:FF:FF` on EtherTalk, `0xFF` on LToUDP).
    case broadcast
    /// Phase 2 zone multicast (`09:00:07:00:00:xx` on EtherTalk, `0xFF` fallback on LToUDP).
    case zoneMulticast(String)
    /// Direct hardware link address reply (e.g. replying to a startup-range `GetNetInfo`).
    case directLink([UInt8])
}

/// Events surfaced by an exterior-router AURP port to `AppleTalkRouter`.
public enum ExteriorPortRoutingEvent: Sendable {
    case routesSynced(portID: String, routes: [AURPRouteTuple], zonesByNetwork: [UInt16: [String]])
    case routeEvents(portID: String, events: [AURPEventTuple], zonesByNetwork: [UInt16: [String]])
    case peerDisconnected(portID: String)
}

/// Abstract AppleTalk router port (EtherTalk, LToUDP, or AURP).
public protocol RouterPort: Sendable {
    var id: String { get }
    var config: RouterPortConfig { get }
    var isExtended: Bool { get }
    var supportsMulticast: Bool { get }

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
    func pushExteriorUpdate(_ events: [AURPEventTuple]) async {}
}

// MARK: - EtherTalkRouterPort (WASI-safe over injected RawFrameDevice, live BPF/AF_PACKET off WASI)

public actor EtherTalkRouterPort: RouterPort {
    public nonisolated let id: String
    public nonisolated let config: RouterPortConfig
    public nonisolated var isExtended: Bool { true }
    public nonisolated var supportsMulticast: Bool { true }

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

    private var macTable: [AppleTalkAddress: MacAddress] = [:]
    private var aarpWaiters: [AppleTalkAddress: [CheckedContinuation<MacAddress?, Never>]] = [:]
    private var probingProto: [UInt8]?
    private var probeCollision = false

    public init(
        config: RouterPortConfig,
        device: (any RawFrameDevice)? = nil,
        mac: [UInt8]? = nil,
        probeCount: Int = 5,
        probeInterval: Duration = .milliseconds(15),
        aarpTimeout: Duration = .milliseconds(150)
    ) {
        self.id = config.id
        self.config = config
        self.injectedDevice = device
        self.injectedMac = mac.map { MacAddress(bytes: $0) }
        self.probeCount = max(1, probeCount)
        self.probeInterval = probeInterval
        self.aarpTimeout = aarpTimeout
    }

    public func open(
        onPacket: @escaping @Sendable (IncomingRouterPacket) -> Void,
        onExteriorEvent: @escaping @Sendable (ExteriorPortRoutingEvent) async -> Void,
        exportRoutesAndZones: @escaping @Sendable () async -> (routes: [AURPRouteTuple], zones: [UInt16: [String]])
    ) async throws -> AppleTalkAddress {
        guard !isOpen else { return address }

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
            if let deviceMac = dev.hardwareAddressBytes {
                mac = MacAddress(bytes: deviceMac)
            } else {
                mac = try MacAddress(bytes: PlatformFactory.macAddress(for: config.interface))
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

        let range: ClosedRange<UInt16>
        if let cfgRange = config.networkRange, config.seedMode != .nonSeed {
            range = cfgRange.start...cfgRange.end
        } else {
            range = 0xFF00...0xFFFE
        }

        do {
            let acquired = try await acquireAddress(in: range, preferredNode: config.preferredNode ?? 1)
            self.address = acquired
            try sendGratuitousAARP(for: acquired)
            portLogger.info("EtherTalk router port '\(id)' opened at \(acquired.network).\(acquired.node)")
            return acquired
        } catch {
            await close()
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

        let destMac: MacAddress
        switch target {
        case .broadcast:
            destMac = EtherTalkConstants.broadcastMac
        case .zoneMulticast(let zone):
            destMac = MacAddress(bytes: ZIPZoneMulticast.ethernetAddress(for: zone))
        case .directLink(let bytes):
            destMac = bytes.count == 6 ? MacAddress(bytes: bytes) : EtherTalkConstants.broadcastMac
        case .unicast(let nextHop):
            if nextHop.node == 0xFF || nextHop.node == 0x00 {
                destMac = EtherTalkConstants.broadcastMac
            } else {
                let key = AppleTalkAddress(network: nextHop.network, node: nextHop.node, socket: 0)
                if let cached = macTable[key] {
                    destMac = cached
                } else if let resolved = await resolveMac(for: key) {
                    destMac = resolved
                } else {
                    // Fallback to AppleTalk broadcast if station did not answer AARP in time
                    destMac = EtherTalkConstants.broadcastMac
                }
            }
        }

        let frame = EtherTalkFramer.buildAppleTalkFrame(
            destination: destMac,
            source: sourceMac,
            payload: ddpBytes
        )
        try device.writeFrame(frame)
    }

    public func close() async {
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
    }

    // MARK: - Receive Loop & AARP

    private func runReceiveLoop(
        device: any RawFrameDevice,
        onPacket: @escaping @Sendable (IncomingRouterPacket) -> Void
    ) async {
        while !Task.isCancelled && isOpen {
            do {
                let frames = try device.readFrames()
                if frames.isEmpty {
                    let deadline = ContinuousClock.now + .milliseconds(50)
                    let waited = try await device.waitForFrames(until: deadline)
                    if !waited && ContinuousClock.now < deadline {
                        try? await Task.sleep(for: .milliseconds(5))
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
        guard let parsed = EtherTalkFramer.parseFull(frame),
              let sourceMac else {
            return
        }
        // Ignore our own transmitted frames echoed back by BPF/switch
        if parsed.source == sourceMac {
            return
        }

        if !parsed.isAppleTalk {
            handleAARP(payload: parsed.payload, srcMac: parsed.source)
            return
        }

        guard let ddp = DDPHelper.parse(parsed.payload, lapType: 2) else { return }

        // Glean unicast source MAC into AARP table
        if ddp.source.node != 0 && ddp.source.node != 0xFF && (parsed.source.bytes.first ?? 1) & 0x01 == 0 {
            let key = AppleTalkAddress(network: ddp.source.network, node: ddp.source.node, socket: 0)
            macTable[key] = parsed.source
        }

        let isMulticast = (parsed.destination.bytes.first ?? 0) & 0x01 != 0
        let incoming = IncomingRouterPacket(
            portID: id,
            datagram: ddp,
            sourceLinkAddress: parsed.source.bytes,
            wasBroadcastOrMulticast: isMulticast
        )
        onPacket(incoming)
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

        // Glean mapping from AARP Request (1) or Response (2)
        if aarp.function != 3 && srcNode != 0 && srcNode != 0xFF {
            let key = AppleTalkAddress(network: srcNet, node: srcNode, socket: 0)
            macTable[key] = aarp.sourceMac
            if let waiters = aarpWaiters.removeValue(forKey: key) {
                for cont in waiters {
                    cont.resume(returning: aarp.sourceMac)
                }
            }
        }

        // Defend our acquired address against AARP Request (1) and AARP Probe (3)
        guard address.node != 0 else { return }
        let myProto: [UInt8] = [0, UInt8(address.network >> 8), UInt8(address.network & 0xFF), address.node]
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

    private func acquireAddress(in range: ClosedRange<UInt16>, preferredNode: UInt8) async throws -> AppleTalkAddress {
        guard let device, let sourceMac else { throw AppleTalkIOError.deviceNotOpen }

        var candidateNet = range.lowerBound
        var candidateNode = (1...253).contains(preferredNode) ? preferredNode : 1

        for _ in 0..<16 {
            let proto: [UInt8] = [0, UInt8(candidateNet >> 8), UInt8(candidateNet & 0xFF), candidateNode]
            probingProto = proto
            probeCollision = false

            let probePayload = AARPHelper.buildProbe(sourceMac: sourceMac, sourceProto: proto)
            let probeFrame = EtherTalkFramer.buildAARPFrame(
                destination: EtherTalkConstants.broadcastMac,
                source: sourceMac,
                payload: probePayload
            )

            for _ in 0..<probeCount {
                try Task.checkCancellation()
                try device.writeFrame(probeFrame)
                try await Task.sleep(for: probeInterval)
                if probeCollision { break }
            }

            probingProto = nil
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
        let proto: [UInt8] = [0, UInt8(addr.network >> 8), UInt8(addr.network & 0xFF), addr.node]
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
    }

    private func resolveMac(for key: AppleTalkAddress) async -> MacAddress? {
        guard let device, let sourceMac else { return nil }
        let myProto: [UInt8] = [0, UInt8(address.network >> 8), UInt8(address.network & 0xFF), address.node]
        let targetProto: [UInt8] = [0, UInt8(key.network >> 8), UInt8(key.network & 0xFF), key.node]
        let req = AARPHelper.buildRequest(sourceMac: sourceMac, sourceProto: myProto, targetProto: targetProto)
        let frame = EtherTalkFramer.buildAARPFrame(
            destination: EtherTalkConstants.broadcastMac,
            source: sourceMac,
            payload: req
        )
        try? device.writeFrame(frame)

        let timeout = aarpTimeout
        return await withCheckedContinuation { (cont: CheckedContinuation<MacAddress?, Never>) in
            if let cached = self.macTable[key] {
                cont.resume(returning: cached)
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
        let cached = macTable[key]
        for cont in waiters {
            cont.resume(returning: cached)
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

    public func open(
        onPacket: @escaping @Sendable (IncomingRouterPacket) -> Void,
        onExteriorEvent: @escaping @Sendable (ExteriorPortRoutingEvent) async -> Void,
        exportRoutesAndZones: @escaping @Sendable () async -> (routes: [AURPRouteTuple], zones: [UInt16: [String]])
    ) async throws -> AppleTalkAddress {
        guard !isOpen else { return address }

        let parsed = LToUDPConstants.parseSpec(config.interface)
            ?? (LToUDPConstants.defaultMulticastGroup, LToUDPConstants.defaultPort)

        let stream: AsyncStream<Data>
        if let bus {
            let sub = await bus.subscribe()
            self.busSubscriptionID = sub.id
            stream = sub.stream
        } else {
            let (s, cont) = AsyncStream.makeStream(of: Data.self)
            self.socketStreamContinuation = cont
            let sock = LToUDPMulticastSocket()
            try sock.open(group: parsed.group, port: parsed.port) { data in
                cont.yield(data)
            }
            self.socket = sock
            stream = s
        }

        self.isOpen = true
        self.rxTask = Task { [weak self] in
            for await raw in stream {
                guard let self else { break }
                await self.handleRawPacket(raw, onPacket: onPacket)
            }
        }

        let acquiredNode = try await acquireLLAPNodeID(preferred: config.preferredNode)
        let initialNet = (config.seedMode != .nonSeed ? config.networkRange?.start : nil) ?? 0
        self.address = AppleTalkAddress(network: initialNet, node: acquiredNode, socket: 0)
        portLogger.info("LToUDP router port '\(id)' opened at \(initialNet).\(acquiredNode) on \(parsed.group):\(parsed.port)")
        return self.address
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
        case .broadcast, .zoneMulticast:
            dstNode = 0xFF
        case .directLink(let bytes):
            dstNode = bytes.first ?? 0xFF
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
            guard pkt.destinationNode == address.node || pkt.destinationNode == 0xFF else { return }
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

    public func open(
        onPacket: @escaping @Sendable (IncomingRouterPacket) -> Void,
        onExteriorEvent: @escaping @Sendable (ExteriorPortRoutingEvent) async -> Void,
        exportRoutesAndZones: @escaping @Sendable () async -> (routes: [AURPRouteTuple], zones: [UInt16: [String]])
    ) async throws -> AppleTalkAddress {
        guard !isOpen else { return address }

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
        let ids = try await activeLink.open { data in
            cont.yield(data)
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
                startTickleLoop()
            } catch {
                portLogger.warning("AURP router port '\(id)' initial handshake failed (\(String(describing: error))); remaining open for peer reconnection")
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
        let wasOpen = isOpen
        let wasConnected = receiverOpen
        let connID = receiverConnID
        let activeLink = link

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

        isOpen = false
        receiverOpen = false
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
        if let activeLink {
            await activeLink.close()
        }
        link = nil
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
        case .openReq(_, _):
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
            guard header.connectionID == receiverConnID else { return }
            if rateOrError < 0 {
                openWaiter?.resume(throwing: AURPError.peerRejected(rateOrError))
                openWaiter = nil
            } else {
                receiverOpen = true
                openWaiter?.resume()
                openWaiter = nil
            }

        case .riReq:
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
            for r in routes {
                learnedRoutes[r.rangeStart] = r
            }
            expectedRecvSeq = AURPHeader.nextSequence(header.sequenceNumber)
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
            break

        case .riUpd(let events):
            var newNetsToQuery: [UInt16] = []
            for ev in events {
                guard let route = ev.route else { continue }
                switch ev.eventCode {
                case .netAdded, .netDistChange, .netRouteChange:
                    learnedRoutes[route.rangeStart] = route
                    if learnedZones[route.rangeStart] == nil {
                        newNetsToQuery.append(route.rangeStart)
                    }
                case .netDeleted:
                    learnedRoutes.removeValue(forKey: route.rangeStart)
                    learnedZones.removeValue(forKey: route.rangeStart)
                case .netZoneChange:
                    newNetsToQuery.append(route.rangeStart)
                case .null:
                    break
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

        case .ziRsp(_, _, let tuples):
            var byNet: [UInt16: [String]] = [:]
            for t in tuples {
                byNet[t.network, default: []].append(t.zoneName)
            }
            for (net, zones) in byNet {
                learnedZones[net] = zones
            }
            zonesWaiter?.resume()
            zonesWaiter = nil
            await emitRoutesSynced()

        case .gznReq(let zoneName):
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
            learnedRoutes.removeAll()
            learnedZones.removeAll()
            receiverOpen = false
            await onExteriorEventCallback?(.peerDisconnected(portID: id))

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
    private let serialConfig: SerialPortConfiguration
    private var additionalClaimedNodes: Set<UInt8>
    private let probeCount: Int
    private let probeInterval: Duration

    private var stream: (any SerialByteStream)?
    private var rxTask: Task<Void, Never>?
    private var rxDecoder = TashTalkFrameCodec.RXDecoder()
    private var activeBitmap = TashTalkNodeBitmap()

    private var isOpen = false
    private var address: AppleTalkAddress = AppleTalkAddress(network: 0, node: 0, socket: 0)
    private var probingNode: UInt8?
    private var collisionDetected = false

    public init(
        config: RouterPortConfig,
        serialStream: (any SerialByteStream)? = nil,
        configuration: SerialPortConfiguration = .tashTalk,
        additionalClaimedNodes: Set<UInt8> = [],
        probeCount: Int = 5,
        probeInterval: Duration = .milliseconds(15)
    ) {
        self.id = config.id
        self.config = config
        self.injectedStream = serialStream
        self.serialConfig = configuration
        self.additionalClaimedNodes = additionalClaimedNodes.filter { (1...254).contains($0) }
        self.probeCount = max(1, probeCount)
        self.probeInterval = probeInterval
    }

    public func open(
        onPacket: @escaping @Sendable (IncomingRouterPacket) -> Void,
        onExteriorEvent: @escaping @Sendable (ExteriorPortRoutingEvent) async -> Void,
        exportRoutesAndZones: @escaping @Sendable () async -> (routes: [AURPRouteTuple], zones: [UInt16: [String]])
    ) async throws -> AppleTalkAddress {
        guard !isOpen else { return address }

        let targetStream: any SerialByteStream
        if let injected = injectedStream {
            targetStream = injected
        } else {
            #if os(WASI)
            throw AppleTalkIOError.rawDevicesUnavailable
            #else
            let devPath = TashTalkConstants.parseSpec(config.interface)
                ?? TashTalkConstants.trimWhitespace(config.interface)
            guard !devPath.isEmpty else {
                throw SerialPortError.emptyDevicePath
            }
            targetStream = POSIXSerialPort(path: devPath, configuration: serialConfig)
            #endif
        }

        try await targetStream.open()
        self.stream = targetStream
        self.rxDecoder.reset()
        self.isOpen = true

        do {
            // Reset TashTalk UART receiver and clear node bitmap before ENQ probing
            try await targetStream.write(TashTalkFrameCodec.encodeResetSequence())
            self.activeBitmap = TashTalkNodeBitmap()
            try await targetStream.write(TashTalkFrameCodec.encodeSetNodeIDs(activeBitmap))

            let incoming = await targetStream.incomingBytes()
            self.rxTask = Task { [weak self] in
                for await chunk in incoming {
                    guard let self else { break }
                    await self.handleSerialChunk(chunk, onPacket: onPacket)
                }
            }

            let acquiredNode = try await acquireLLAPNodeID(preferred: config.preferredNode)
            let initialNet = (config.seedMode != .nonSeed ? config.networkRange?.start : nil) ?? 0
            self.address = AppleTalkAddress(network: initialNet, node: acquiredNode, socket: 0)

            // Program TashTalk firmware's 256-bit node-ID bitmap
            try await syncNodeBitmap()

            portLogger.info("TashTalk router port '\(id)' opened at \(initialNet).\(acquiredNode) on \(targetStream.deviceDescription)")
            return self.address
        } catch {
            await close()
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
        case .broadcast, .zoneMulticast:
            dstNode = 0xFF
        case .directLink(let bytes):
            dstNode = bytes.first ?? 0xFF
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
        isOpen = false
        probingNode = nil
        rxTask?.cancel()
        rxTask = nil
        if let active = stream {
            try? await active.write(TashTalkFrameCodec.encodeSetNodeIDs(TashTalkNodeBitmap()))
            await active.close()
        }
        stream = nil
        activeBitmap = TashTalkNodeBitmap()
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
        guard let stream else { throw AppleTalkIOError.deviceNotOpen }
        let wire = try TashTalkFrameCodec.encodeTransmit(frame)
        try await stream.write(wire)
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
            guard case .frame(let frame) = event else { continue }
            handleLLAPFrame(frame, onPacket: onPacket)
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
