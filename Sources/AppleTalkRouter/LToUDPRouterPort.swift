// LToUDPRouterPort.swift
// AppleTalkRouter
//
// LocalTalk over UDP router port (real multicast sockets or an in-memory LToUDPPacketBus).

#if !os(WASI)
import Foundation
import Logging
public import AppleTalkCore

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
    private let prober: LLAPNodeProber

    private var socket: LToUDPMulticastSocket?
    private var busSubscriptionID: UUID?
    private var rxTask: Task<Void, Never>?
    private var socketStreamContinuation: AsyncStream<Data>.Continuation?

    private var isOpen = false
    private var address: AppleTalkAddress = AppleTalkAddress(network: 0, node: 0, socket: 0)
    private var trackedInterface: String?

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
        self.prober = LLAPNodeProber(
            nodes: LLAPNodeProber.serverNodes,
            preferredNode: config.preferredNode,
            probeCount: probeCount,
            probeInterval: probeInterval
        )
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
            let (s, cont) = AsyncStream.makeStream(of: Data.self, bufferingPolicy: .bufferingOldest(RouterPortLimits.receiveQueue))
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
            let acquiredNode = try await prober.acquire { [weak self] node in
                try await self?.transmitENQ(node)
            }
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
        prober.cancel()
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

    /// Probe for `node`: a `lapENQ` from and to it (*Inside AppleTalk*, Ch. 1 p. 1-10).
    private func transmitENQ(_ node: UInt8) async throws {
        try await transmitRaw(LToUDPPacket(
            senderID: senderID,
            destinationNode: node,
            sourceNode: node,
            lapType: LToUDPConstants.lapENQ
        ).encode())
    }

    private func handleRawPacket(
        _ raw: Data,
        onPacket: @escaping @Sendable (IncomingRouterPacket) -> Void
    ) async {
        guard let pkt = LToUDPPacket.decode(raw), pkt.senderID != senderID else { return }
        if prober.isCollision(lapType: pkt.lapType, destination: pkt.destinationNode, source: pkt.sourceNode) {
            return
        }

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
            }

        case LToUDPConstants.lapDDPShort, LToUDPConstants.lapDDPLong:
            guard address.node != 0 else { return }
            if pkt.destinationNode != address.node && pkt.destinationNode != 0xFF {
                // Third-party unicast LLAP/DDP frame between two other nodes on the shared
                // LToUDP multicast bus (*Inside AppleTalk, 2nd Ed.* Ch. 1 p. 1-5, Ch. 4 pp. 4-6–4-8):
                // Record the direct `(src -> dst)` peer flow without forwarding or counting as Hub traffic.
                if let trackedInterface {
                    LLAPTrafficObserver.recordThirdPartyFlow(
                        lapType: pkt.lapType, destination: pkt.destinationNode, source: pkt.sourceNode,
                        payload: pkt.payload, network: address.network, node: address.node,
                        interface: trackedInterface
                    )
                }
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
}

#endif // !os(WASI)
