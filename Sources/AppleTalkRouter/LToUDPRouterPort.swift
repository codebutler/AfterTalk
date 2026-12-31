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
                try await self?.transmit(LLAPFrame.enq(node: node))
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
        try await transmit(.routed(datagram, to: target, from: address.node))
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

    private func transmit(_ frame: LLAPFrame) async throws {
        try await transmitRaw(LToUDPPacket(senderID: senderID, frame: frame).encode())
    }

    private func handleRawPacket(
        _ raw: Data,
        onPacket: @escaping @Sendable (IncomingRouterPacket) -> Void
    ) async {
        guard let pkt = LToUDPPacket.decode(raw), pkt.senderID != senderID else { return }
        let frame = pkt.frame
        if prober.isCollision(lapType: frame.lapType, destination: frame.destinationNode, source: frame.sourceNode) {
            return
        }

        if frame.lapType == LToUDPConstants.lapENQ {
            // Defend our node ID. No firmware does it for us, as with TashTalk.
            if address.node != 0 && frame.destinationNode == address.node {
                try? await transmit(LLAPFrame.ack(node: address.node))
            }
        } else if let packet = frame.incomingPacket(portID: id, address: address, interface: trackedInterface) {
            onPacket(packet)
        }
    }
}

#endif // !os(WASI)
