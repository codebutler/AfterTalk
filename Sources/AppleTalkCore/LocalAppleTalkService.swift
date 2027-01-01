#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
import Logging
import Utilities

private let logger = Logger(label: "com.codebutler.aftertalk.local")

/// DDP and AARP over one raw Ethernet device.
///
/// Every frame read, by any caller, goes through `ingest(_:)`: DDP datagrams
/// queue for `readDDP()`, AARP updates the cache and is answered. So a send
/// that has to resolve a MAC never drops the datagrams a concurrent
/// `readDDP()` is waiting for.
///
/// Reads follow the device's `waitForFrames(until:)` contract: `readDDP()`
/// suspends until a datagram arrives or the task is cancelled. On a device
/// that cannot wait, it returns nil after a short pause.
public actor LocalAppleTalkService: AppleTalkDatagramIO, AppleTalkFrameIO, AppleTalkHardwareAddressProviding, AppleTalkDeliveryFeedback, AppleTalkRouterConfigurable, AppleTalkSocketDirectReplying {
    /// Frames are traced up to the end of the ATP header (Ethernet 14 + SNAP
    /// 8 + long DDP 13 + ATP 8): what follows may be an AFP command block
    /// carrying a password.
    static let loggedHeaderBytes = 43
    private var device: (any RawFrameDevice)?
    private var receiveDevice: (any RawFrameDevice)?
    /// The device was handed in by the caller, who owns its lifetime.
    private let injected: Bool
    /// When true (default), automatically replies to AEP Echo Requests on DDP socket 4
    /// once `localAddress` is set (Inside AppleTalk Ch. 6).
    private var autoRespondToAEP: Bool
    private var sourceMac: MacAddress?
    private var localAddress: AppleTalkAddress?
    /// Interface name recorded on `open(interface:)` for standalone native traffic accounting
    /// (nil when `injected == true` inside `AppleTalkNode`, which tracks traffic itself).
    private var trackedInterface: String?
    private var routerInfo: AppleTalkRouterInfo?
    /// When a passively-learned router ages out (Inside AppleTalk Ch. 5 p. 5-19: 50s).
    /// Nil for explicitly pinned routers (or when no router is configured).
    private var routerExpiresAt: ContinuousClock.Instant?
    /// Best-router cache (Inside AppleTalk Ch. 4 p. 4-20): maps non-local `srcNet`
    /// to the 48-bit Ethernet MAC of the router that delivered it, aged after 40s.
    private var bestRouterCache: [UInt16: (mac: MacAddress, lastHeard: ContinuousClock.Instant)] = [:]
    private static let bestRouterMaxAge: Duration = .seconds(40)
    private static let bestRouterCapacity = 128

    /// Every router of this cable heard lately, with the hardware address its RTMP Data came from.
    ///
    /// With more than one, `A-ROUTER` is only the one heard last and "may be changing continually"
    /// (Inside AppleTalk Ch. 5 pp. 5-18–5-19), while a remote station's datagrams keep coming
    /// through the router they came through before.
    private var cableRouters: [AppleTalkAddress: (mac: MacAddress, lastHeard: ContinuousClock.Instant)] = [:]
    private static let cableRouterCapacity = 32
    /// The next hop each pinned binding was pinned at, newest last. By the time a session ends,
    /// `A-ROUTER` may be another router.
    private var pinnedHops: [AppleTalkAddress: [AppleTalkAddress]] = [:]

    /// Configure the local AppleTalk router (`A-ROUTER`) for off-network DDP forwarding
    /// (Inside AppleTalk Ch. 4, p. 4-19).
    public func setRouter(_ router: AppleTalkRouterInfo?) {
        setRouter(router, expiresAfter: nil)
    }

    /// Configure the local AppleTalk router (`A-ROUTER`) for off-network DDP forwarding
    /// (Inside AppleTalk Ch. 4, p. 4-19), optionally expiring after `expiresAfter`.
    public func setRouter(_ router: AppleTalkRouterInfo?, expiresAfter: Duration?) {
        self.routerInfo = router
        if let router, let expiresAfter {
            self.routerExpiresAt = ContinuousClock.now + expiresAfter
            _ = router
        } else {
            self.routerExpiresAt = nil
        }
        if router == nil {
            self.bestRouterCache.removeAll()
            self.cableRouters.removeAll()
        }
    }

    /// The currently active router (nil if none or if a dynamic router aged out).
    public var activeRouter: AppleTalkRouterInfo? {
        if let expiresAt = routerExpiresAt, ContinuousClock.now >= expiresAt {
            routerInfo = nil
            routerExpiresAt = nil
            bestRouterCache.removeAll()
            cableRouters.removeAll()
        }
        return routerInfo
    }

    private func isLocalNetwork(_ network: UInt16, router: AppleTalkRouterInfo) -> Bool {
        network == 0
            || router.networkRange.contains(network)
            || (0xFF00...0xFFFE).contains(network)
            || isDirectNetwork(network)
    }

    private func nextHopAddress(for destination: AppleTalkAddress) -> AppleTalkAddress {
        guard let router = activeRouter else { return destination }
        if isLocalNetwork(destination.network, router: router) {
            return destination
        }
        return router.address
    }

    /// The station whose hardware address a binding of `address` to `mac` is about: `address`
    /// itself on this cable, else the router of this cable that `mac` claims to be, or `A-ROUTER`
    /// if none does. The claim proves nothing: the binding is still verified with AARP.
    private func bindingKey(for address: AppleTalkAddress, mac: MacAddress) -> AppleTalkAddress {
        let hop = nextHopAddress(for: address)
        let isRemote = hop.network != address.network || hop.node != address.node
        if isRemote {
            let aging = Duration.seconds(Int64(RTMPConstants.agingTimeout))
            let claimed = cableRouters.first { $0.value.mac == mac && .now - $0.value.lastHeard < aging }
            if let claimed { return claimed.key }
        }
        return AppleTalkAddress(network: hop.network, node: hop.node, socket: 0)
    }

    private func rememberRouter(_ address: AppleTalkAddress, mac: MacAddress, now: ContinuousClock.Instant) {
        let key = AppleTalkAddress(network: address.network, node: address.node, socket: 0)
        if cableRouters[key] == nil, cableRouters.count >= Self.cableRouterCapacity,
           let oldest = cableRouters.min(by: { $0.value.lastHeard < $1.value.lastHeard })?.key {
            cableRouters[oldest] = nil
        }
        cableRouters[key] = (mac: mac, lastHeard: now)
    }

    private let isDirectNetwork: @Sendable (UInt16) -> Bool
    private let aarpCache = AARPCache()

    /// Datagrams read but not yet returned by `readDDP()`.
    private var pendingDatagrams: [AppleTalkDatagram] = []
    /// Raw frames read by `readFrame()` but not yet returned.
    private var pendingFrames: [Data] = []
    /// Address acquisitions that run while someone else reads datagrams.
    private var addressProbes = 0
    /// Reads answered from a queue without suspending, since the last
    /// suspension (see `paceBurst()`).
    private var unsuspendedReads = 0

    /// Default AARP Request retry count per `EtherTalk Phase 2` `atlk:10` (`0x5d8..0x632`)
    /// and *Inside AppleTalk, 2nd Ed.* Ch. 2 (pp. 2-10–2-11): `10` requests.
    public static let defaultAARPRequestCount = 10
    /// Default AARP Request retry interval per `EtherTalk Phase 2` `atlk:10` (`0x5d8..0x632`):
    /// `6` Mac ticks = `100 ms` (`1.0 s` total across 10 attempts).
    public static let defaultAARPRequestInterval: Duration = .milliseconds(100)

    private var aarpRequestCount: Int = defaultAARPRequestCount
    private var aarpRequestInterval: Duration = defaultAARPRequestInterval

    /// Configure AARP Request retry count and interval (primarily for fast deterministic tests).
    public func setAARPRequestTiming(count: Int, interval: Duration) {
        self.aarpRequestCount = max(1, count)
        self.aarpRequestInterval = interval
    }

    public init(autoRespondToAEP: Bool = true) {
        isDirectNetwork = { _ in false }
        injected = false
        self.autoRespondToAEP = autoRespondToAEP
    }

    /// Run over a device the caller owns, with the caller's MAC address.
    ///
    /// `open(interface:promiscuous:)` is then a no-op, and `close()` detaches
    /// from the device without closing it.
    ///
    /// - Parameter isDirectNetwork: Networks outside the cable range whose stations `device`
    ///   nevertheless reaches without the router, because the host answers AARP for them (Inside
    ///   AppleTalk Ch. 2), such as peers on a point-to-point link. They are resolved and verified
    ///   like stations on the cable. By default there are none.
    public init(
        device: any RawFrameDevice, mac: [UInt8], autoRespondToAEP: Bool = true,
        isDirectNetwork: @escaping @Sendable (UInt16) -> Bool = { _ in false }
    ) {
        self.isDirectNetwork = isDirectNetwork
        self.device = device
        self.sourceMac = MacAddress(bytes: mac)
        self.injected = true
        self.autoRespondToAEP = autoRespondToAEP
    }

    /// Enable or disable the built-in AEP Echoer responder on DDP socket 4.
    public func setAutoRespondToAEP(_ enabled: Bool) {
        self.autoRespondToAEP = enabled
    }

    public func hardwareAddress() async throws -> [UInt8] {
        guard let sourceMac else { throw AppleTalkIOError.deviceNotOpen }
        return sourceMac.bytes
    }

    private var isOpening = false
    private var openGeneration: UInt64 = 0

    public func open(interface: String, promiscuous: Bool) async throws {
        if injected { return }
        #if os(WASI)
        throw AppleTalkIOError.rawDevicesUnavailable
        #else
        guard device == nil, !isOpening else { return }
        isOpening = true
        openGeneration &+= 1
        let gen = openGeneration
        defer {
            if openGeneration == gen {
                isOpening = false
            }
        }
        logger.debug(">>> LocalAppleTalkService opening on \(interface) <<<")
        let spec = AppleTalkInterfaceSpec.parse(interface)
        let openedDevice = try await PlatformFactory.createRawEthernetDeviceAsync(
            interface: spec.sendInterface,
            promiscuous: promiscuous
        )
        guard openGeneration == gen else {
            openedDevice.close()
            throw CancellationError()
        }
        let mac: MacAddress
        do {
            if let deviceMac = openedDevice.hardwareAddressBytes {
                mac = MacAddress(bytes: deviceMac)
            } else {
                mac = try MacAddress(bytes: PlatformFactory.macAddress(for: spec.sendInterface))
            }
        } catch {
            // Never leak `openedDevice`'s file descriptor if MAC lookup fails.
            openedDevice.close()
            throw error
        }
        var openedReceiveDevice: (any RawFrameDevice)?
        if let receiveInterface = spec.receiveInterface {
            do {
                let rxDev = try await PlatformFactory.createRawEthernetDeviceAsync(
                    interface: receiveInterface,
                    promiscuous: false,
                    enableSNAPFilter: true
                )
                guard openGeneration == gen else {
                    rxDev.close()
                    openedDevice.close()
                    throw CancellationError()
                }
                openedReceiveDevice = rxDev
            } catch {
                // Never leak `openedDevice`'s file descriptor if receive-device open fails.
                openedDevice.close()
                throw error
            }
        }
        device = openedDevice
        sourceMac = mac
        receiveDevice = openedReceiveDevice
        trackedInterface = interface
        #endif
    }

    public func close() async {
        openGeneration &+= 1
        isOpening = false
        if !injected {
            device?.close()
            receiveDevice?.close()
            sourceMac = nil
        }
        device = nil
        receiveDevice = nil
        localAddress = nil
        trackedInterface = nil
        pendingDatagrams.removeAll()
        pendingFrames.removeAll()
    }

    public func setLocalAddress(network: UInt16, node: UInt8) async throws {
        localAddress = AppleTalkAddress(network: network, node: node, socket: 0)
        // Raw frames buffered for address acquisition are of no further use.
        pendingFrames.removeAll()

        // Send gratuitous AARP announcement to inform the network of our address
        // This helps avoid delays when other nodes need to resolve our MAC
        if let device, let sourceMac {
            let sourceProto = [UInt8(0), UInt8(network >> 8), UInt8(network & 0xFF), node]
            let announce = AARPHelper.buildResponse(
                sourceMac: sourceMac,
                sourceProto: sourceProto,
                targetMac: sourceMac,
                targetProto: sourceProto
            )
            let frame = EtherTalkFramer.buildAARPFrame(
                destination: EtherTalkConstants.broadcastMac,
                source: sourceMac,
                payload: announce
            )
            try? device.writeFrame(frame)
        }
    }

    /// Finds a free address on the cable while another task goes on reading datagrams. That task hands over
    /// the AARP packets it reads, or a station that objects to the address might not be noticed (*Inside
    /// AppleTalk, 2nd Ed.*, Ch. 2 pp. 2-12–2-16). ``setLocalAddress(network:node:)`` then takes the address.
    func acquireAddressWhileReading(
        in range: AppleTalkNetworkRange, probeInterval: Double = AppleTalkAddressAcquirer.defaultProbeIntervalSeconds
    ) async throws -> AppleTalkAddress {
        addressProbes += 1
        defer {
            addressProbes -= 1
            if addressProbes == 0 { pendingFrames.removeAll() }
        }
        return try await AppleTalkAddressAcquirer.acquire(
            interface: trackedInterface ?? "", io: self, probeIntervalSeconds: probeInterval,
            networkRange: range.start...range.end
        )
    }

    public func sendDDP(
        destination: AppleTalkAddress,
        sourceSocket: UInt8,
        protocolType: UInt8,
        payload: Data
    ) async throws {
        guard let device, let sourceMac else { throw AppleTalkIOError.deviceNotOpen }
        let sourceAddress = AppleTalkAddress(network: localAddress?.network ?? 0, node: localAddress?.node ?? 0, socket: sourceSocket)
        let ddp = DDPHelper.buildLongHeader(destination: destination, source: sourceAddress, protocolType: protocolType, payload: payload)
        let mac = try await resolveMac(for: destination, sourceMac: sourceMac, device: device)
        let frame = EtherTalkFramer.buildAppleTalkFrame(destination: mac, source: sourceMac, payload: ddp)
        logger.trace("TX frame (\(frame.count) bytes): \(frame.prefix(Self.loggedHeaderBytes).hex(separator: " "))")
        try device.writeFrame(frame)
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
        guard let device, let sourceMac else { throw AppleTalkIOError.deviceNotOpen }
        // Resolve MAC once for all packets
        let mac = try await resolveMac(for: destination, sourceMac: sourceMac, device: device)
        let sourceAddress = AppleTalkAddress(network: localAddress?.network ?? 0, node: localAddress?.node ?? 0, socket: sourceSocket)

        for payload in payloads {
            let ddp = DDPHelper.buildLongHeader(destination: destination, source: sourceAddress, protocolType: protocolType, payload: payload)
            let frame = EtherTalkFramer.buildAppleTalkFrame(destination: mac, source: sourceMac, payload: ddp)
            logger.trace("TX frame (\(frame.count) bytes): \(frame.prefix(Self.loggedHeaderBytes).hex(separator: " "))")
            try device.writeFrame(frame)
        }
        if let trackedInterface, !payloads.isEmpty {
            AppleTalkInterfaceTrafficRegistry.shared.recordTx(
                interface: trackedInterface,
                destinationNetwork: destination.network,
                destinationNode: destination.node,
                count: UInt64(payloads.count)
            )
        }
    }

    /// The next datagram. Nil only on a device that cannot wait for one.
    public func readDDP() async throws -> AppleTalkDatagram? {
        try await readDDP(until: nil)
    }

    /// The next datagram, waiting no later than `deadline` (`nil`: no deadline). Nil when none
    /// arrived in time, or, after a short pause, on a device that cannot wait.
    public func readDDP(until deadline: ContinuousClock.Instant?) async throws -> AppleTalkDatagram? {
        while true {
            if !pendingDatagrams.isEmpty {
                await paceBurst()
                return pendingDatagrams.isEmpty ? nil : pendingDatagrams.removeFirst()
            }
            guard let readDevice = receiveDevice ?? device else { throw AppleTalkIOError.deviceNotOpen }
            let frames = try readDevice.readFrames()
            ingest(frames)
            if addressProbes > 0 {
                pendingFrames.append(contentsOf: frames.filter { EtherTalkFramer.parse($0)?.isAppleTalk == false })
            }
            if !pendingDatagrams.isEmpty {
                await paceBurst()
                return pendingDatagrams.isEmpty ? nil : pendingDatagrams.removeFirst()
            }
            if let deadline, ContinuousClock.now >= deadline { return nil }
            unsuspendedReads = 0
            guard try await waitForDatagram(on: readDevice, until: deadline) else {
                // This device cannot wait. Pause for it: callers read again at once after a nil.
                try await Task.sleep(for: .milliseconds(5))
                return nil
            }
        }
    }

    /// Reads of ``readDDP(until:)`` that sleep on the device.
    private var parkedDatagramReads: [UInt64: Task<Bool, any Error>] = [:]
    private var nextParkedRead: UInt64 = 0

    /// Sleep until `readDevice` has frames or ``ingest(_:)`` queued a datagram.
    ///
    /// Address resolution and verification read the device too, and may take the frame this read
    /// waits for. The device then has nothing left to wake it with, so `ingest` ends the wait.
    /// The wait is registered before the actor is released, so that cannot be missed.
    private func waitForDatagram(
        on readDevice: any RawFrameDevice, until deadline: ContinuousClock.Instant?
    ) async throws -> Bool {
        let wait = Task { try await readDevice.waitForFrames(until: deadline) }
        nextParkedRead &+= 1
        let id = nextParkedRead
        parkedDatagramReads[id] = wait
        defer { parkedDatagramReads[id] = nil }
        do {
            return try await withTaskCancellationHandler { try await wait.value } onCancel: { wait.cancel() }
        } catch is CancellationError {
            try Task.checkCancellation()
            return true
        }
    }

    /// Yield to the executor after every 32 reads answered without
    /// suspending. On wasm32, which has no tail calls, each await that
    /// completes without suspending nests the caller's continuation one
    /// level deeper, so a read loop draining a burst of queued frames
    /// (hundreds after a flood) overflows the stack. A yield lets the stack
    /// unwind; elsewhere it costs one reschedule per 32 frames.
    private func paceBurst() async {
        unsuspendedReads += 1
        guard unsuspendedReads >= 32 else { return }
        unsuspendedReads = 0
        await Task.yield()
    }

    public func sendFrame(_ frame: Data) async throws {
        guard let device else { throw AppleTalkIOError.deviceNotOpen }
        try device.writeFrame(frame)
    }

    /// The next raw frame, without waiting for one. Frames read here are also ingested.
    public func readFrame() async throws -> Data? {
        try await readFrame(until: .now)
    }

    /// Discard queued DDP datagrams when a caller only consumes raw frames via `readFrame()`.
    public func clearPendingDatagrams() {
        pendingDatagrams.removeAll(keepingCapacity: true)
    }

    public func readFrame(until deadline: ContinuousClock.Instant) async throws -> Data? {
        while true {
            if !pendingFrames.isEmpty {
                await paceBurst()
                return pendingFrames.isEmpty ? nil : pendingFrames.removeFirst()
            }
            guard let readDevice = receiveDevice ?? device else { throw AppleTalkIOError.deviceNotOpen }
            let frames = try readDevice.readFrames()
            ingest(frames)
            pendingFrames.append(contentsOf: frames)
            if !pendingFrames.isEmpty {
                await paceBurst()
                return pendingFrames.isEmpty ? nil : pendingFrames.removeFirst()
            }
            unsuspendedReads = 0
            let remaining = deadline - ContinuousClock.now
            guard remaining > .zero else { return nil }
            let waited = try await readDevice.waitForFrames(until: deadline)
            if !waited {
                // A device that cannot wait: pause for it, or this spins until `deadline`.
                let nap = min(remaining, .milliseconds(5))
                try await Task.sleep(for: nap)
            }
        }
    }

    // MARK: - Frame intake

    /// Queue DDP datagrams for `readDDP()` and handle AARP.
    ///
    /// Per *Inside AppleTalk, Second Edition*, Chapter 4 (pp. 4-15–4-17) and verified in
    /// Open Transport 1.1.2 `OTLib$ddp` (`CD20:20`, `FUN_10003f24`, `FUN_10005380`), EtherTalk
    /// Phase 2 carries Long DDP headers exclusively (`lapType: 2`) and any datagram carrying a
    /// non-zero DDP checksum that fails ROL16 verification is silently discarded.
    private func ingest(_ frames: [Data]) {
        for frame in frames {
            logger.trace("received frame (\(frame.count) bytes)")
            guard let parsed = EtherTalkFramer.parse(frame) else { continue }
            if parsed.isAppleTalk {
                // EtherTalk Phase 2 forbids Short DDP headers (lapType: 2 enforces 13-byte Long DDP)
                // and requires verifying any non-zero DDP checksum (OTLib$ddp FUN_10003f24 / FUN_10005380).
                guard let ddp = DDPHelper.parse(parsed.payload, lapType: 2),
                      DDPHelper.verifyChecksum(ddp) else {
                    logger.trace("DDP: dropped malformed or bad-checksum EtherTalk frame (\(parsed.payload.count) bytes)")
                    continue
                }
                // Wire Doctor guard (`tashrouter #8`): drop bogus Linux 6.9+ 0.0 / 0xFF source
                // datagrams (*Inside AppleTalk* Ch. 1 p. 1-5, Ch. 4 pp. 4-6–4-7).
                guard DDPWireDoctor.isValidSource(ddp) else {
                    logger.trace("DDP: dropped bogus source \(ddp.source.network).\(ddp.source.node) datagram")
                    continue
                }
                let linkSrc: [UInt8]? = frame.count >= 12 ? Array(frame[frame.startIndex + 6..<frame.startIndex + 12]) : nil
                observePassiveRTMP(ddp, linkSource: linkSrc)
                glean(ddp, frame: frame)
                logger.trace("DDP \(ddp.source.network).\(ddp.source.node).\(ddp.source.socket) -> \(ddp.destination.network).\(ddp.destination.node).\(ddp.destination.socket), type \(ddp.protocolType)")
                let datagram = AppleTalkDatagram(
                    sourceNet: ddp.source.network,
                    sourceNode: ddp.source.node,
                    sourceSocket: ddp.source.socket,
                    destinationNet: ddp.destination.network,
                    destinationNode: ddp.destination.node,
                    destinationSocket: ddp.destination.socket,
                    protocolType: ddp.protocolType,
                    payload: ddp.payload,
                    linkSource: linkSrc
                )
                if let trackedInterface {
                    let isSelfEcho = localAddress.map { local in
                        ddp.source.node == local.node && (local.network == 0 || ddp.source.network == local.network || ddp.source.network == 0)
                    } ?? false
                    if !isSelfEcho {
                        AppleTalkInterfaceTrafficRegistry.shared.recordRx(
                            interface: trackedInterface,
                            sourceNetwork: ddp.source.network,
                            sourceNode: ddp.source.node
                        )
                    }
                }
                if autoRespondToAEP,
                   let reply = AEPResponder.makeReply(
                       for: datagram,
                       localAddress: localAddress,
                       networkRange: activeRouter?.networkRange
                   ) {
                    sendImmediateAEPReply(reply)
                    continue
                }
                pendingDatagrams.append(datagram)
            } else if let message = AARPHelper.parse(parsed.payload), let device {
                handleAARP(message, device: device)
            }
        }
        if !pendingDatagrams.isEmpty {
            for wait in parkedDatagramReads.values { wait.cancel() }
        }
    }

    /// AARP addresses whose resolution we asked for and are awaiting.
    private var outstandingResolutions: [AppleTalkAddress: Int] = [:]

    /// Pseudo AARP function for a mapping gleaned from a data packet.
    static let gleanedFromData: UInt16 = 0x100

    /// Update the address mapping table (AMT) from one AARP packet or one
    /// gleaned data packet, by Inside AppleTalk ch. 2:
    /// - Probe: "AARP should not glean an address mapping from an AARP
    ///   Probe packet": never creates or changes an entry. A probe from
    ///   another MAC for a mapped address makes the entry suspect (the
    ///   second aging method: a probe means the entry "should be considered
    ///   suspect"), without displacing it.
    /// - Response to an AARP Request of ours: sets the entry ("extracting
    ///   mappings from AARP Response packets").
    /// - Request, unsolicited Response: gleaned ("AARP can glean information
    ///   from every AARP Request"), but only to fill an empty entry or
    ///   confirm it from the same MAC (the first aging method's timer
    ///   reset). A different MAC only makes the entry suspect: the next send
    ///   verifies with an AARP Request, and keeps the entry if unanswered.
    /// - Data packet: only fills an empty entry or confirms it; a different
    ///   MAC changes nothing (see `glean`).
    /// Never for this node (any network) or a group address.
    /// Passively track `A-ROUTER` from periodic RTMP Data broadcasts (Ch. 5 pp. 5-19–5-20).
    /// Validates `THIS-NET-RANGE` consistency when a router is already known and resets the 50s timer.
    private func observePassiveRTMP(_ ddp: DDPDatagram, linkSource: [UInt8]?) {
        guard ddp.protocolType == RTMPConstants.dataProtocolType,
              ddp.destination.socket == RTMPConstants.socket,
              let rtmp = RTMPParser.parseData(ddp.payload) else { return }
        let now = ContinuousClock.now
        let aging = Duration.seconds(Int64(RTMPConstants.agingTimeout))
        if let existing = activeRouter {
            // Ch. 5 p. 5-20: reject RTMP Data whose cable range disagrees with THIS-NET-RANGE.
            guard rtmp.networkRange == existing.networkRange else { return }
            routerInfo = AppleTalkRouterInfo(
                address: rtmp.routerAddress,
                networkRange: existing.networkRange,
                isExtended: existing.isExtended,
                defaultZone: existing.defaultZone,
                multicastAddress: existing.multicastAddress,
                onlyOneZone: existing.onlyOneZone,
                useBroadcast: existing.useBroadcast
            )
            if routerExpiresAt != nil {
                routerExpiresAt = now + aging
            }
        } else {
            routerInfo = AppleTalkRouterInfo(
                address: rtmp.routerAddress,
                networkRange: rtmp.networkRange,
                isExtended: rtmp.isExtended
            )
            routerExpiresAt = now + aging
        }
        if let linkSource {
            rememberRouter(rtmp.routerAddress, mac: MacAddress(bytes: linkSource), now: now)
        }
    }

    func learn(_ function: UInt16, address: AppleTalkAddress, mac: MacAddress) {
        if let localAddress, address.node == localAddress.node,
           address.network == localAddress.network || address.network == 0 { return }
        if address.node == 0 || address.node == 0xFF { return }
        // Our own hardware address is also the one of every other node on this computer. Before this node
        // has an address, such a frame can be its own.
        if mac == sourceMac, localAddress == nil { return }
        if mac.bytes.first.map({ $0 & 0x01 != 0 }) ?? true { return }
        let existing = aarpCache.entry(for: address)
        switch function {
        case 3:
            if let existing, existing.mac != mac { aarpCache.markSuspect(address) }
        case 2 where outstandingResolutions[address] != nil:
            // Usable for sending at once; trusted as an answer only once
            // its window closes without a conflicting one (`closeWindow`).
            aarpCache.confirm(address, mac: mac)
        case 1, 2:
            if existing == nil || existing?.mac == mac {
                aarpCache.confirm(address, mac: mac)
            } else {
                aarpCache.markSuspect(address)
            }
        case Self.gleanedFromData:
            if existing == nil || existing?.mac == mac { aarpCache.confirm(address, mac: mac) }
        default:
            return
        }
    }

    /// Glean the sender of a data packet sent to this node (Inside
    /// AppleTalk ch. 3: optional) or update the best-router cache for a
    /// remote network (Inside AppleTalk ch. 4 p. 4-20).
    private func glean(_ ddp: DDPDatagram, frame: Data) {
        guard frame.count >= 14, let localAddress, ddp.destination.node == localAddress.node,
              frame[frame.startIndex] & 0x01 == 0 else { return }
        let mac = MacAddress(bytes: Array(frame[frame.startIndex + 6..<frame.startIndex + 12]))
        guard (mac.bytes.first ?? 1) & 0x01 == 0 else { return }
        if let router = activeRouter, !isLocalNetwork(ddp.source.network, router: router) {
            // Remote network packet arrived via a router: record in best-router cache.
            let now = ContinuousClock.now
            if bestRouterCache[ddp.source.network] == nil,
               bestRouterCache.count >= Self.bestRouterCapacity,
               let oldest = bestRouterCache.min(by: { $0.value.lastHeard < $1.value.lastHeard })?.key {
                bestRouterCache[oldest] = nil
            }
            bestRouterCache[ddp.source.network] = (mac: mac, lastHeard: now)
            return
        }
        learn(Self.gleanedFromData, address: AppleTalkAddress(network: ddp.source.network, node: ddp.source.node, socket: 0), mac: mac)
    }

    /// Transmit an immediate AEP Echo Reply from socket 4 without waiting for an AARP round-trip.
    private func sendImmediateAEPReply(_ reply: AEPResponder.Reply) {
        guard let device, let sourceMac, let localAddress else { return }
        let sourceAddress = AppleTalkAddress(
            network: localAddress.network,
            node: localAddress.node,
            socket: reply.sourceSocket
        )
        let ddp = DDPHelper.buildLongHeader(
            destination: reply.destination,
            source: sourceAddress,
            protocolType: reply.protocolType,
            payload: reply.payload
        )
        let destMac: MacAddress
        if let macBytes = reply.replyHardwareAddress, macBytes.count == 6, (macBytes[0] & 0x01) == 0 {
            destMac = MacAddress(bytes: macBytes)
        } else {
            let nextHop = nextHopAddress(for: reply.destination)
            if nextHop.node == 0xFF {
                destMac = EtherTalkConstants.broadcastMac
            } else {
                let key = AppleTalkAddress(network: nextHop.network, node: nextHop.node, socket: 0)
                // Never broadcast unicast packets when MAC is unresolved (EtherTalk2 atlk:10 0x632).
                guard let cachedMac = aarpCache.mac(for: key) else { return }
                destMac = cachedMac
            }
        }
        let frame = EtherTalkFramer.buildAppleTalkFrame(destination: destMac, source: sourceMac, payload: ddp)
        logger.trace("AEP: Echo Reply (\(reply.payload.count)B) -> \(reply.destination.network).\(reply.destination.node):\(reply.destination.socket)")
        try? device.writeFrame(frame)
        if let trackedInterface {
            AppleTalkInterfaceTrafficRegistry.shared.recordTx(
                interface: trackedInterface,
                destinationNetwork: reply.destination.network,
                destinationNode: reply.destination.node
            )
        }
    }

    /// Send one datagram to an explicit hardware address: the direct reply
    /// to a datagram that arrived from `hardwareAddress`. The table is not
    /// consulted or changed. A group address falls back to the table.
    public func sendDDP(
        destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payload: Data,
        replyingTo hardwareAddress: [UInt8]
    ) async throws {
        guard hardwareAddress.count == 6, hardwareAddress[0] & 0x01 == 0, let device, let sourceMac else {
            try await sendDDP(destination: destination, sourceSocket: sourceSocket, protocolType: protocolType, payload: payload)
            return
        }
        let sourceAddress = AppleTalkAddress(network: localAddress?.network ?? 0, node: localAddress?.node ?? 0, socket: sourceSocket)
        let ddp = DDPHelper.buildLongHeader(destination: destination, source: sourceAddress, protocolType: protocolType, payload: payload)
        try device.writeFrame(EtherTalkFramer.buildAppleTalkFrame(destination: MacAddress(bytes: hardwareAddress), source: sourceMac, payload: ddp))
        if let trackedInterface {
            AppleTalkInterfaceTrafficRegistry.shared.recordTx(
                interface: trackedInterface,
                destinationNetwork: destination.network,
                destinationNode: destination.node
            )
        }
    }

    /// Whether the mapping for `address` is trusted without verification.
    func isTrusted(_ address: AppleTalkAddress) -> Bool {
        aarpCache.isTrusted(AppleTalkAddress(network: address.network, node: address.node, socket: 0))
    }

    /// The table's current mapping for `address`, trusted or not.
    func mapping(for address: AppleTalkAddress) -> [UInt8]? {
        aarpCache.mac(for: AppleTalkAddress(network: address.network, node: address.node, socket: 0))?.bytes
    }

    public func deliveryFailed(to address: AppleTalkAddress) async {
        invalidateMapping(for: address)
    }

    /// Mark a mapping suspect: a delivery to it failed or its session timed
    /// out. The next send verifies it.
    public func invalidateMapping(for address: AppleTalkAddress) {
        let key = AppleTalkAddress(network: address.network, node: address.node, socket: 0)
        aarpCache.markSuspect(key)
    }

    /// AARP Responses collected while a request of ours is open, by
    /// address: one collector shared by resolutions and verifications.
    private struct Collector {
        var answers: [MacAddress] = []
        var users = 0
    }
    private var collectors: [AppleTalkAddress: Collector] = [:]

    /// The window every AARP Request of ours stays open for: every answer
    /// in it counts, so a conflicting second answer is seen.
    public static let verificationWindow: Duration = .milliseconds(300)

    /// Join (or open, sending the request) the collection for `key`.
    private func beginCollecting(_ address: AppleTalkAddress, key: AppleTalkAddress, sourceMac: MacAddress, device: any RawFrameDevice) throws {
        var collector = collectors[key] ?? Collector()
        let first = collector.users == 0
        collector.users += 1
        collectors[key] = collector
        if first {
            do {
                try sendAARPRequest(for: address, sourceMac: sourceMac, device: device, fallbackNetwork: 0, fallbackNode: 0)
            } catch {
                endCollecting(key)
                throw error
            }
        }
    }

    /// Leave the collection; the answers seen so far.
    @discardableResult
    private func endCollecting(_ key: AppleTalkAddress) -> [MacAddress] {
        guard var collector = collectors[key] else { return [] }
        collector.users -= 1
        collectors[key] = collector.users > 0 ? collector : nil
        return collector.answers
    }

    /// After a resolution's window: exactly one distinct MAC answered and
    /// the entry still names it → trusted as an answer; conflicting answers
    /// → suspect (and not trusted).
    private func closeWindow(_ key: AppleTalkAddress) {
        let distinct = endCollecting(key).reduce(into: [MacAddress]()) { if !$0.contains($1) { $0.append($1) } }
        if distinct.count > 1 {
            aarpCache.markSuspect(key)
        }
        // A resolution never creates trust: only a binding verification
        // (something that needs it) does.
    }

    /// How long a trusted MAC outlives the last time its owner was heard
    /// (at least `AARPCache.minimumTrustLifetime`). A station that returns
    /// with the same protocol address but another hardware address cannot
    /// be verified until then.
    public func setTrustLifetime(_ lifetime: Duration) {
        aarpCache.trustLifetime = max(lifetime, AARPCache.minimumTrustLifetime)
    }

    /// The bound owner of `address` was heard from `mac` (session traffic
    /// the server accepted): its trust is renewed.
    public func trustedOwnerHeard(_ address: AppleTalkAddress, mac: [UInt8]) {
        let owner = MacAddress(bytes: mac)
        aarpCache.trustedOwnerHeard(bindingKey(for: address, mac: owner), mac: owner)
    }

    /// Tests: the mapping and trusted table sizes, and trust refusals.
    func tableCounts() -> (entries: Int, trusted: Int, pinned: Int) {
        (aarpCache.count, aarpCache.trustedCount, aarpCache.pinnedCount)
    }

    /// A session bound to `address` at `mac` was accepted / ended.
    public func pinBinding(_ address: AppleTalkAddress, mac: [UInt8]) -> Bool {
        let station = AppleTalkAddress(network: address.network, node: address.node, socket: 0)
        let owner = MacAddress(bytes: mac)
        let key = bindingKey(for: address, mac: owner)
        guard aarpCache.pin(key, mac: owner) else { return false }
        pinnedHops[station, default: []].append(key)
        return true
    }

    public func unpinBinding(_ address: AppleTalkAddress) {
        let station = AppleTalkAddress(network: address.network, node: address.node, socket: 0)
        guard let key = pinnedHops[station]?.popLast() else { return }
        if pinnedHops[station]?.isEmpty == true { pinnedHops[station] = nil }
        aarpCache.unpin(key)
    }

    /// Tests: make a trust lifetime shorter than the floor.
    func setTrustLifetimeForTesting(_ lifetime: Duration) {
        aarpCache.trustLifetime = lifetime
    }

    /// The trusted MAC for `address` (tests and diagnostics).
    func trustedHardwareAddress(for address: AppleTalkAddress) -> [UInt8]? {
        let hop = nextHopAddress(for: address)
        return aarpCache.trustedMac(for: AppleTalkAddress(network: hop.network, node: hop.node, socket: 0))?.bytes
    }

    /// Whether a trusted answer already binds `address` to `expected`:
    /// verification then needs no request.
    public func isTrustedBinding(_ address: AppleTalkAddress, expected: [UInt8]) -> Bool {
        let expectedMac = MacAddress(bytes: expected)
        let key = bindingKey(for: address, mac: expectedMac)
        return aarpCache.isTrustedAnswer(key) && aarpCache.mac(for: key) == expectedMac
    }

    /// Whether `address` provably belongs to `expected` (a datagram claimed
    /// it): fails closed.
    /// - An entry trusted as an answer (see `closeWindow`) decides at once:
    ///   the same MAC verified, another refused.
    /// - Otherwise an AARP Request goes out and EVERY Response for the
    ///   address in the window is collected: verified only if at least one
    ///   came and all name `expected`. None: refused. Conflicting: refused,
    ///   and the entry is marked suspect.
    /// While a trusted MAC for the address is live (its owner heard within
    /// the trust lifetime), any other MAC is refused, whoever answers; a new
    /// MAC can be trusted only after the old one has aged out.
    public func verifyBinding(_ address: AppleTalkAddress, expected: [UInt8], window: Duration = verificationWindow) async -> Bool {
        let expectedMac = MacAddress(bytes: expected)
        let key = bindingKey(for: address, mac: expectedMac)
        guard let device, let sourceMac, expected.count == 6, expected[0] & 0x01 == 0 else { return false }
        let trusted = aarpCache.trustedMac(for: key)
        // A live trusted MAC that is not `expected`: refused, always.
        if let trusted, trusted != expectedMac { return false }
        if trusted == expectedMac, aarpCache.isTrustedAnswer(key) { return true }
        do {
            try beginCollecting(key, key: key, sourceMac: sourceMac, device: device)
        } catch {
            return false
        }
        // Wait the full verification window so conflicting second AARP answers are still observed,
        // while reading the device meanwhile, so AARP
        // replies queued in the device ring are ingested promptly under heavy parallel load.
        let deadline = ContinuousClock.now + window
        while ContinuousClock.now < deadline {
            if let readDevice = receiveDevice ?? self.device,
               let parked = try? await readDevice.waitForFrames(until: deadline),
               parked {
                if let frames = try? readDevice.readFrames() {
                    ingest(frames)
                } else {
                    // A failing device may report itself readable at once each time.
                    try? await Task.sleep(for: .milliseconds(5))
                }
            } else {
                let remaining = deadline - ContinuousClock.now
                if remaining > .zero {
                    try? await Task.sleep(for: remaining)
                }
                break
            }
        }
        let answers = endCollecting(key)
        guard !answers.isEmpty else { return false }
        guard answers.allSatisfy({ $0 == expectedMac }) else {
            aarpCache.markSuspect(key)
            return false
        }
        // Every answer in the full window named `expected`: trusted (and its
        // owner heard), unless another MAC became trusted meanwhile.
        return aarpCache.confirmAnswered(key, mac: expectedMac)
    }

    /// Where a datagram to `address` goes: this node, a hardware address
    /// (through the table, resolving with AARP like any send), or nowhere
    /// known.
    public func linkTarget(for address: AppleTalkAddress) async -> AppleTalkLinkTarget {
        if let localAddress, address.node == localAddress.node,
           address.network == localAddress.network || address.network == 0 {
            return .local
        }
        guard let device, let sourceMac else { return .unresolved }
        guard let mac = try? await resolveMac(for: address, sourceMac: sourceMac, device: device),
              mac != EtherTalkConstants.broadcastMac else { return .unresolved }
        return .hardware(mac.bytes)
    }

    private func beginResolution(_ key: AppleTalkAddress) {
        outstandingResolutions[key, default: 0] += 1
    }

    private func endResolution(_ key: AppleTalkAddress) {
        if let count = outstandingResolutions[key], count > 1 {
            outstandingResolutions[key] = count - 1
        } else {
            outstandingResolutions[key] = nil
        }
    }

    /// Wait until `cacheKey` has a trusted mapping (an AARP answer), or
    /// `deadline`. Nil when none came.
    private func awaitAARP(for cacheKey: AppleTalkAddress, until deadline: ContinuousClock.Instant) async throws -> MacAddress? {
        while true {
            try Task.checkCancellation()
            if aarpCache.isTrusted(cacheKey) { return aarpCache.mac(for: cacheKey) }
            guard let readDevice = receiveDevice ?? device else { throw AppleTalkIOError.deviceNotOpen }
            let frames = try readDevice.readFrames()
            ingest(frames)
            if addressProbes > 0 {
                pendingFrames.append(contentsOf: frames.filter { EtherTalkFramer.parse($0)?.isAppleTalk == false })
            }
            if aarpCache.isTrusted(cacheKey) { return aarpCache.mac(for: cacheKey) }
            let remaining = deadline - ContinuousClock.now
            guard remaining > .zero else { return nil }
            // A device that cannot wait returns false at once: pause for it, or this spins.
            let waited = try await readDevice.waitForFrames(until: deadline)
            if !waited {
                let nap = min(remaining, .milliseconds(5))
                try await Task.sleep(for: nap)
            }
        }
    }

    private func sendAARPRequest(
        for address: AppleTalkAddress, sourceMac: MacAddress, device: any RawFrameDevice,
        fallbackNetwork: UInt16, fallbackNode: UInt8
    ) throws {
        let localNet = localAddress?.network ?? fallbackNetwork
        let sourceProto = [UInt8(0), UInt8(localNet >> 8), UInt8(localNet & 0xFF), localAddress?.node ?? fallbackNode]
        let targetProto = [UInt8(0), UInt8(address.network >> 8), UInt8(address.network & 0xFF), address.node]
        let request = AARPHelper.buildRequest(sourceMac: sourceMac, sourceProto: sourceProto, targetProto: targetProto)
        let frame = EtherTalkFramer.buildAARPFrame(destination: EtherTalkConstants.broadcastMac, source: sourceMac, payload: request)
        try device.writeFrame(frame)
    }

    /// Resolve the destination Ethernet MAC for `address` via best-router cache, AMT, or AARP.
    ///
    /// Per *Inside AppleTalk, Second Edition*, Chapter 2 (pp. 2-10–2-11) and verified in
    /// `EtherTalk Phase 2` (`atlk:10`, `0x5d8..0x632`):
    /// - Broadcast destinations (`node == 0xFF`) use the AppleTalk broadcast MAC `09-00-07-FF-FF-FF`.
    /// - Unknown unicast destinations issue up to `aarpRequestCount` (default `10`) AARP Requests
    ///   spaced by `aarpRequestInterval` (default `100 ms`). If all go unanswered, this method
    ///   throws ``AppleTalkIOError/addressUnresolved(_:)`` (Classic Mac OS error `-95`) so the
    ///   unicast DDP packet is dropped rather than broadcast to `09-00-07-FF-FF-FF`.
    /// - Suspect/stale existing AMT entries are verified briefly (250 ms) and retained on silence.
    private func resolveMac(for address: AppleTalkAddress, sourceMac: MacAddress, device: any RawFrameDevice) async throws -> MacAddress {
        let target = nextHopAddress(for: address)
        let now = ContinuousClock.now
        // Best-router cache (Inside AppleTalk Ch. 4 p. 4-20): for non-local destinations,
        // send directly to the router MAC that recently forwarded from that network.
        if target.network != address.network || target.node != address.node {
            if let cached = bestRouterCache[address.network] {
                if now - cached.lastHeard < Self.bestRouterMaxAge {
                    return cached.mac
                }
                bestRouterCache[address.network] = nil
            }
        }
        if target.node == 0xFF {
            return EtherTalkConstants.broadcastMac
        }
        // AARP cache is keyed by (network, node) only - socket is not part of MAC resolution
        let cacheKey = AppleTalkAddress(network: target.network, node: target.node, socket: 0)
        if aarpCache.isTrusted(cacheKey, now: now) {
            return aarpCache.mac(for: cacheKey)!
        }
        // Suspect or stale: verify briefly, and keep using the mapping if nobody answers.
        let existing = aarpCache.entry(for: cacheKey)
        if let existing, let failed = existing.failedVerification, now - failed < AARPCache.verifyBackoff {
            return existing.mac
        }
        beginResolution(cacheKey)
        defer { endResolution(cacheKey) }
        // The request's collection window stays open after we return the
        // first answer for sending; it decides trust when it closes.
        try beginCollecting(target, key: cacheKey, sourceMac: sourceMac, device: device)
        Task {
            try? await Task.sleep(for: Self.verificationWindow)
            self.closeWindow(cacheKey)
        }
        if let existing {
            if let mac = try await awaitAARP(for: cacheKey, until: now + .milliseconds(250)) {
                return mac
            }
            aarpCache.verificationFailed(cacheKey)
            return existing.mac
        }

        // Unknown unicast address: EtherTalk Phase 2 atlk:10 (0x5d8..0x632) transmits up to
        // 10 AARP Requests spaced by 6 ticks (100 ms); the first was sent by `beginCollecting`.
        let maxAttempts = max(1, aarpRequestCount)
        for attempt in 0..<maxAttempts {
            if attempt > 0 {
                try sendAARPRequest(for: target, sourceMac: sourceMac, device: device, fallbackNetwork: 0, fallbackNode: 0)
            }
            let stepDeadline = ContinuousClock.now + aarpRequestInterval
            if let mac = try await awaitAARP(for: cacheKey, until: stepDeadline) {
                return mac
            }
        }

        // EtherTalk Phase 2 atlk:10 (0x632): return error -95 and drop the unicast packet;
        // never fall back to broadcasting unicast DDP traffic to 09-00-07-FF-FF-FF.
        logger.debug("AARP: unresolved unicast destination \(cacheKey.network).\(cacheKey.node) after \(maxAttempts) requests; dropping packet (error -95)")
        throw AppleTalkIOError.addressUnresolved(cacheKey)
    }

    private func handleAARP(
        _ message: (function: UInt16, sourceMac: MacAddress, sourceProto: [UInt8], targetMac: MacAddress, targetProto: [UInt8]),
        device: any RawFrameDevice
    ) {
        guard message.sourceProto.count == 4 else { return }
        let network = UInt16(message.sourceProto[1]) << 8 | UInt16(message.sourceProto[2])
        let node = message.sourceProto[3]
        let address = AppleTalkAddress(network: network, node: node, socket: 0)
        if message.function == 2, collectors[address] != nil {
            collectors[address]?.answers.append(message.sourceMac)
        }
        learn(message.function, address: address, mac: message.sourceMac)

        guard let localAddress, let sourceMac else { return }
        if message.function == 1 || message.function == 3 {
            let targetNode = message.targetProto.count == 4 ? message.targetProto[3] : 0
            let targetNet = message.targetProto.count == 4 ? (UInt16(message.targetProto[1]) << 8 | UInt16(message.targetProto[2])) : 0
            logger.trace("AARP request for \(targetNet).\(targetNode), we are \(localAddress.network).\(localAddress.node)")
            // Only respond to AARP requests for our exact network address.
            // Network 0 requests ("this network") should be ignored - real Macs don't respond to them.
            // The requester should use the full network address from previous exchanges.
            let networkMatches = targetNet == localAddress.network
            if targetNode == localAddress.node && networkMatches {
                let sourceProto = [UInt8(0), UInt8(localAddress.network >> 8), UInt8(localAddress.network & 0xFF), localAddress.node]
                let response = AARPHelper.buildResponse(sourceMac: sourceMac, sourceProto: sourceProto, targetMac: message.sourceMac, targetProto: message.sourceProto)
                let frame = EtherTalkFramer.buildAARPFrame(destination: message.sourceMac, source: sourceMac, payload: response)
                logger.trace("AARP: responding to \(message.sourceMac) with proto=[\(sourceProto.hex(separator: " "))] srcMac=\(sourceMac)")
                logger.trace("AARP TX frame (\(frame.count) bytes): \(frame.hex(separator: " "))")
                do {
                    try device.writeFrame(frame)
                    logger.trace("AARP: response sent successfully")
                } catch {
                    logger.error("AARP: failed to send response: \(error)")
                }
            }
        }
    }

    /// Attempt to resolve MAC address for given AppleTalk address via AARP.
    /// Returns the MAC address as a string (e.g., "00:1A:2B:3C:4D:5E") if resolution succeeded, nil if timeout.
    public func resolveMACAddress(for address: AppleTalkAddress, timeoutSeconds: Double) async throws -> String? {
        guard let device, let sourceMac else {
            return nil
        }

        // Check cache first (normalized to socket=0)
        let cacheKey = AppleTalkAddress(network: address.network, node: address.node, socket: 0)
        if let cached = aarpCache.mac(for: cacheKey) {
            return formatMAC(cached)
        }

        beginResolution(cacheKey)
        defer { endResolution(cacheKey) }
        try sendAARPRequest(for: address, sourceMac: sourceMac, device: device, fallbackNetwork: address.network, fallbackNode: 1)
        let deadline = ContinuousClock.now + .milliseconds(Int(timeoutSeconds * 1000))
        return try await awaitAARP(for: cacheKey, until: deadline).map(formatMAC)
    }

    private func formatMAC(_ mac: MacAddress) -> String {
        mac.bytes.hex(separator: ":")
    }
}
