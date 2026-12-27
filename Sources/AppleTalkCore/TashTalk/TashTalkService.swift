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
    private let serialConfig: SerialPortConfiguration
    private let isServerNode: Bool
    private let preferredNode: UInt8?
    private let probeCount: Int
    private let probeInterval: Duration
    private let preferShortDDP: Bool
    private let autoRespondToAEP: Bool
    private let injectedStream: (any SerialByteStream)?
    private var additionalClaimedNodes: Set<UInt8>

    private var stream: (any SerialByteStream)?
    private var rxTask: Task<Void, Never>?
    private var rxDecoder = TashTalkFrameCodec.RXDecoder()

    private var isOpen = false
    private var localAddress: AppleTalkAddress?
    private var activeBitmap = TashTalkNodeBitmap()
    private var routerInfo: AppleTalkRouterInfo?
    private var routerExpiresAt: ContinuousClock.Instant?

    // Dynamic node ID probing state
    private var probingNode: UInt8?
    private var collisionDetected = false
    private var collisionWaiter: CheckedContinuation<Void, Never>?
    private var collisionWaiterGen: UInt64 = 0

    // Inbound DDP queue & waiter
    private var pendingDatagrams: [AppleTalkDatagram] = []
    private var readWaiter: CheckedContinuation<AppleTalkDatagram?, Never>?
    private var readWaiterGen: UInt64 = 0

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
        serialStream: (any SerialByteStream)? = nil
    ) {
        self.defaultDevicePath = TashTalkConstants.parseSpec(devicePath) ?? TashTalkConstants.trimWhitespace(devicePath)
        self.serialConfig = configuration
        self.isServerNode = isServerNode
        self.preferredNode = preferredNode.flatMap { (1...254).contains($0) ? $0 : nil }
        self.additionalClaimedNodes = additionalClaimedNodes.filter { (1...254).contains($0) }
        self.probeCount = max(1, probeCount)
        self.probeInterval = probeInterval
        self.preferShortDDP = preferShortDDP
        self.autoRespondToAEP = autoRespondToAEP
        self.injectedStream = serialStream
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
    public func decoderStats() -> (framesReceived: UInt64, crcErrors: UInt64, framingErrors: UInt64, abortedFrames: UInt64) {
        (rxDecoder.framesReceived, rxDecoder.crcErrors, rxDecoder.framingErrors, rxDecoder.abortedFrames)
    }

    // MARK: - AppleTalkDatagramIO

    public func open(interface: String, promiscuous: Bool) async throws {
        guard !isOpen else { return }

        let targetStream: any SerialByteStream
        if let injected = injectedStream {
            targetStream = injected
        } else {
            #if os(WASI)
            throw AppleTalkIOError.rawDevicesUnavailable
            #else
            let resolvedPath = TashTalkConstants.parseSpec(interface)
                ?? (defaultDevicePath.isEmpty ? nil : defaultDevicePath)
            guard let devicePath = resolvedPath, !devicePath.isEmpty else {
                throw SerialPortError.emptyDevicePath
            }
            targetStream = POSIXSerialPort(path: devicePath, configuration: serialConfig)
            #endif
        }

        try await targetStream.open()
        self.stream = targetStream
        self.rxDecoder.reset()
        self.isOpen = true

        do {
            // 1. Return TashTalk PIC UART state machine to a known command state
            //    and clear its node-ID bitmap before probing.
            try await targetStream.write(TashTalkFrameCodec.encodeResetSequence())
            self.activeBitmap = TashTalkNodeBitmap()
            try await targetStream.write(TashTalkFrameCodec.encodeSetNodeIDs(activeBitmap))

            // 2. Start RX reader loop
            let incoming = await targetStream.incomingBytes()
            self.rxTask = Task { [weak self] in
                for await chunk in incoming {
                    guard let self else { break }
                    await self.handleIncomingSerialChunk(chunk)
                }
            }

            // 3. Acquire an unused LocalTalk node ID via LLAP ENQ/ACK
            let nodeID = try await acquireNodeID()
            self.localAddress = AppleTalkAddress(network: 0, node: nodeID, socket: 0)

            // 4. Program TashTalk's 256-bit node-ID bitmap so firmware handles RTS/CTS & ENQ defense
            try await syncNodeBitmapToHardware()

            tashTalkLogger.info("TashTalk opened on \(targetStream.deviceDescription) with LLAP node \(nodeID)")
        } catch {
            await close()
            throw error
        }
    }

    public func close() async {
        isOpen = false
        probingNode = nil

        if let cw = collisionWaiter {
            collisionWaiter = nil
            cw.resume()
        }
        if let rw = readWaiter {
            readWaiter = nil
            rw.resume(returning: nil)
        }

        rxTask?.cancel()
        rxTask = nil

        if let active = stream {
            // Best-effort clear node-ID bitmap so TashTalk stops ACKing frames after shutdown
            try? await active.write(TashTalkFrameCodec.encodeSetNodeIDs(TashTalkNodeBitmap()))
            await active.close()
        }
        stream = nil
        activeBitmap = TashTalkNodeBitmap()
        localAddress = nil
        routerInfo = nil
        routerExpiresAt = nil
        pendingDatagrams.removeAll()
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
        try await transmitFrame(frame)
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
        try await transmitFrame(frame)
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
        try await transmitFrame(frame)
    }

    /// Read the next incoming DDP datagram, waiting up to ~20ms if none is queued.
    public func readDDP() async throws -> AppleTalkDatagram? {
        guard isOpen else { throw AppleTalkIOError.deviceNotOpen }
        if !pendingDatagrams.isEmpty {
            return pendingDatagrams.removeFirst()
        }

        readWaiterGen &+= 1
        let gen = readWaiterGen
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<AppleTalkDatagram?, Never>) in
                if !self.isOpen {
                    cont.resume(returning: nil)
                    return
                }
                if !self.pendingDatagrams.isEmpty {
                    cont.resume(returning: self.pendingDatagrams.removeFirst())
                    return
                }
                self.readWaiter = cont
                Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(20))
                    await self?.expireReadWaiter(generation: gen)
                }
            }
        } onCancel: {
            Task { await self.expireReadWaiter(generation: gen) }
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
        guard let stream else { throw AppleTalkIOError.deviceNotOpen }
        var bitmap = TashTalkNodeBitmap(nodeIDs: additionalClaimedNodes)
        if let myNode = localAddress?.node {
            bitmap.insert(myNode)
        }
        activeBitmap = bitmap
        try await stream.write(TashTalkFrameCodec.encodeSetNodeIDs(bitmap))
    }

    /// Acquire an unused LLAP node ID (`1...127` workstation or `128...254` server) using
    /// dynamic ENQ/ACK probing (*Inside AppleTalk, 2nd Ed.*, Ch. 1 pp. 1-10–1-12 &
    /// Appendix B `AcquireAddress`, p. B-7).
    ///
    /// Probes with `lapENQ` (`0x81`, `dst == src == candidate`) and backs off to a new
    /// random candidate in the same node class if `lapACK` (`0x82`), a colliding `lapENQ`,
    /// or non-broadcast traffic sourced from `candidate` is observed.
    private func acquireNodeID() async throws -> UInt8 {
        let range: ClosedRange<UInt8> = isServerNode ? 128...254 : 1...127
        var tried = Set<UInt8>()
        var candidate: UInt8 = preferredNode ?? UInt8.random(in: range)

        for _ in 0..<24 {
            tried.insert(candidate)
            probingNode = candidate
            collisionDetected = false

            let enq = LLAPFrame.enq(node: candidate)
            var collided = false
            for _ in 0..<probeCount {
                try Task.checkCancellation()
                try await transmitFrame(enq)
                await waitProbeInterval()
                if collisionDetected {
                    collided = true
                    break
                }
            }

            if !collided {
                probingNode = nil
                return candidate
            }

            var next = UInt8.random(in: range)
            var attempts = 0
            while tried.contains(next) && attempts < 64 {
                next = UInt8.random(in: range)
                attempts += 1
            }
            candidate = next
        }

        probingNode = nil
        throw AppleTalkIOError.addressAcquisitionFailed
    }

    private func waitProbeInterval() async {
        if collisionDetected { return }
        let interval = probeInterval
        collisionWaiterGen &+= 1
        let gen = collisionWaiterGen
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            if self.collisionDetected || !self.isOpen {
                cont.resume()
                return
            }
            self.collisionWaiter = cont
            Task { [weak self] in
                try? await Task.sleep(for: interval)
                await self?.wakeCollisionWaiter(generation: gen)
            }
        }
    }

    private func wakeCollisionWaiter(generation: UInt64? = nil) {
        if let generation, generation != collisionWaiterGen { return }
        if let cw = collisionWaiter {
            collisionWaiter = nil
            cw.resume()
        }
    }

    private func expireReadWaiter(generation: UInt64) {
        guard generation == readWaiterGen else { return }
        if let rw = readWaiter {
            readWaiter = nil
            rw.resume(returning: nil)
        }
    }

    // MARK: - TX / RX Framing

    private func transmitFrame(_ frame: LLAPFrame) async throws {
        guard let stream else { throw AppleTalkIOError.deviceNotOpen }
        let encoded = try TashTalkFrameCodec.encodeTransmit(frame)
        try await stream.write(encoded)
    }

    private func handleIncomingSerialChunk(_ chunk: Data) async {
        guard isOpen else { return }
        let events = rxDecoder.feed(chunk)
        for event in events {
            switch event {
            case .frame(let frame):
                await handleIncomingLLAPFrame(frame)
            case .crcError:
                tashTalkLogger.debug("TashTalk RX frame dropped (CRC error)")
            case .framingError:
                tashTalkLogger.debug("TashTalk RX framing error (0x00 0xFE)")
            case .frameAborted:
                tashTalkLogger.debug("TashTalk RX frame aborted (0x00 0xFA)")
            }
        }
    }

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
        if let candidate = probingNode {
            if frame.lapType == TashTalkConstants.lapACK
                && (frame.destinationNode == candidate || frame.sourceNode == candidate) {
                collisionDetected = true
                wakeCollisionWaiter()
                return
            }
            if frame.lapType == TashTalkConstants.lapENQ && frame.destinationNode == candidate {
                collisionDetected = true
                wakeCollisionWaiter()
                return
            }
            if frame.sourceNode == candidate && frame.destinationNode != 0xFF {
                collisionDetected = true
                wakeCollisionWaiter()
                return
            }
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
            guard isForUs else { return }
        } else {
            // While still probing, only observe broadcasts (e.g. RTMP Data)
            guard frame.destinationNode == 0xFF else { return }
        }

        let currentNet = localAddress?.network ?? routerInfo?.networkRange.start ?? 0
        guard let parsed = frame.toDDPDatagram(localNetwork: currentNet) else { return }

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

        if let rw = readWaiter {
            readWaiter = nil
            rw.resume(returning: datagram)
        } else if pendingDatagrams.count < 1024 {
            pendingDatagrams.append(datagram)
        }
    }
}
