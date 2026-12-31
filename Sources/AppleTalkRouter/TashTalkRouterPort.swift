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
