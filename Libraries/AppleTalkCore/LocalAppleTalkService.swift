#if os(WASI)
import FoundationEssentials
#else
import Foundation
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
/// Reads follow the device's `waitForFrames(until:)` contract. On BPF and
/// AF_PACKET the device's read timeout paces each call, and `readDDP()`
/// returns nil when it expires, as it always has. On a device that parks
/// (`QueuedFrameDevice`), `readDDP()` suspends until a datagram arrives or
/// the task is cancelled.
public actor LocalAppleTalkService: AppleTalkDatagramIO, AppleTalkFrameIO, AppleTalkHardwareAddressProviding {
    private var device: (any RawFrameDevice)?
    private var receiveDevice: (any RawFrameDevice)?
    /// The device was handed in by the caller, who owns its lifetime.
    private let injected: Bool
    private var sourceMac: MacAddress?
    private var localAddress: AppleTalkAddress?
    private let aarpCache = AARPCache()

    /// Datagrams read but not yet returned by `readDDP()`.
    private var pendingDatagrams: [AppleTalkDatagram] = []
    /// Raw frames read by `readFrame()` but not yet returned.
    private var pendingFrames: [Data] = []
    /// Reads answered from a queue without suspending, since the last
    /// suspension (see `paceBurst()`).
    private var unsuspendedReads = 0

    public init() {
        injected = false
    }

    /// Run over a device the caller owns, with the caller's MAC address.
    ///
    /// `open(interface:promiscuous:)` is then a no-op, and `close()` detaches
    /// from the device without closing it.
    public init(device: any RawFrameDevice, mac: [UInt8]) {
        self.device = device
        self.sourceMac = MacAddress(bytes: mac)
        self.injected = true
    }

    public func hardwareAddress() async throws -> [UInt8] {
        guard let sourceMac else { throw AppleTalkIOError.deviceNotOpen }
        return sourceMac.bytes
    }

    public func open(interface: String, promiscuous: Bool) async throws {
        if injected { return }
        #if os(WASI)
        throw AppleTalkIOError.rawDevicesUnavailable
        #else
        logger.debug(">>> LocalAppleTalkService opening on \(interface) <<<")
        let spec = AppleTalkInterfaceSpec.parse(interface)
        device = try PlatformFactory.createRawEthernetDevice(
            interface: spec.sendInterface,
            promiscuous: promiscuous
        )
        sourceMac = try MacAddress(bytes: PlatformFactory.macAddress(for: spec.sendInterface))
        if let receiveInterface = spec.receiveInterface {
            receiveDevice = try PlatformFactory.createRawEthernetDevice(
                interface: receiveInterface,
                promiscuous: false,
                enableSNAPFilter: true
            )
        }
        #endif
    }

    public func close() async {
        if !injected {
            device?.close()
            receiveDevice?.close()
            sourceMac = nil
        }
        device = nil
        receiveDevice = nil
        localAddress = nil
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
        logger.trace("TX frame (\(frame.count) bytes): \(frame.hex(separator: " "))")
        try device.writeFrame(frame)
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
            logger.trace("TX frame (\(frame.count) bytes): \(frame.hex(separator: " "))")
            try device.writeFrame(frame)
        }
    }

    /// The next datagram. Nil when a blocking device's read timed out with
    /// none; a parking device waits for one instead.
    public func readDDP() async throws -> AppleTalkDatagram? {
        try await readDDP(until: nil)
    }

    /// The next datagram, waiting no later than `deadline` on a parking
    /// device (`nil`: no deadline). Nil when none arrived in time, or when a
    /// blocking device's read timed out.
    public func readDDP(until deadline: ContinuousClock.Instant?) async throws -> AppleTalkDatagram? {
        while true {
            if !pendingDatagrams.isEmpty {
                await paceBurst()
                return pendingDatagrams.isEmpty ? nil : pendingDatagrams.removeFirst()
            }
            guard let readDevice = receiveDevice ?? device else { throw AppleTalkIOError.deviceNotOpen }
            ingest(try readDevice.readFrames())
            if !pendingDatagrams.isEmpty {
                await paceBurst()
                return pendingDatagrams.isEmpty ? nil : pendingDatagrams.removeFirst()
            }
            if let deadline, ContinuousClock.now >= deadline { return nil }
            unsuspendedReads = 0
            guard try await readDevice.waitForFrames(until: deadline) else { return nil }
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

    /// The next raw frame, after one paced read (blocking devices) or no
    /// wait at all (parking devices). Frames read here are also ingested.
    public func readFrame() async throws -> Data? {
        try await readFrame(until: .now)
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
            guard ContinuousClock.now < deadline,
                  try await readDevice.waitForFrames(until: deadline) else { return nil }
        }
    }

    // MARK: - Frame intake

    /// Queue DDP datagrams for `readDDP()` and handle AARP.
    private func ingest(_ frames: [Data]) {
        for frame in frames {
            logger.trace("received frame (\(frame.count) bytes)")
            guard let parsed = EtherTalkFramer.parse(frame) else { continue }
            if parsed.isAppleTalk {
                guard let ddp = DDPHelper.parse(parsed.payload) else { continue }
                logger.trace("DDP \(ddp.source.network).\(ddp.source.node).\(ddp.source.socket) -> \(ddp.destination.network).\(ddp.destination.node).\(ddp.destination.socket), type \(ddp.protocolType)")
                pendingDatagrams.append(AppleTalkDatagram(
                    sourceNet: ddp.source.network,
                    sourceNode: ddp.source.node,
                    sourceSocket: ddp.source.socket,
                    destinationNet: ddp.destination.network,
                    destinationNode: ddp.destination.node,
                    destinationSocket: ddp.destination.socket,
                    protocolType: ddp.protocolType,
                    payload: ddp.payload
                ))
            } else if let message = AARPHelper.parse(parsed.payload), let device {
                handleAARP(message, device: device)
            }
        }
    }

    /// AARP addresses whose resolution we asked for and are awaiting.
    private var outstandingResolutions: [AppleTalkAddress: Int] = [:]

    /// Update the address mapping table from one AARP packet (Inside
    /// AppleTalk ch. 2), conservatively, since anyone can send AARP:
    /// - nothing that claims our own address (any network: see
    ///   `AppleTalkNodeRouting.accepts`), comes from our MAC, or from a
    ///   group address;
    /// - a Probe's address is tentative: never learned; an entry we hold
    ///   for it is dropped as suspect, so the next send asks again;
    /// - a Response may replace an entry only while we are asking for that
    ///   address; otherwise it, like a gleaned Request, only fills an empty
    ///   entry. A mapping therefore changes only after a probe (a node
    ///   (re)starting) or an answer to our own request.
    func learn(_ function: UInt16, address: AppleTalkAddress, mac: MacAddress) {
        if let localAddress, address.node == localAddress.node { return }
        if mac == sourceMac || mac.bytes.first.map({ $0 & 0x01 != 0 }) ?? true { return }
        switch function {
        case 3:
            aarpCache.remove(address)
        case 2 where outstandingResolutions[address] != nil:
            aarpCache.update(address, mac: mac)
        case 1, 2:
            if aarpCache.mac(for: address) == nil { aarpCache.update(address, mac: mac) }
        default:
            return
        }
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

    /// Wait for an AARP answer for `cacheKey` until `deadline`.
    private func awaitAARP(for cacheKey: AppleTalkAddress, until deadline: ContinuousClock.Instant) async throws -> MacAddress? {
        while true {
            if let cached = aarpCache.mac(for: cacheKey) {
                return cached
            }
            guard let readDevice = receiveDevice ?? device else { throw AppleTalkIOError.deviceNotOpen }
            ingest(try readDevice.readFrames())
            if let cached = aarpCache.mac(for: cacheKey) {
                return cached
            }
            guard ContinuousClock.now < deadline else { return nil }
            // A blocking device has already waited its read timeout; loop.
            _ = try await readDevice.waitForFrames(until: deadline)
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

    private func resolveMac(for address: AppleTalkAddress, sourceMac: MacAddress, device: any RawFrameDevice) async throws -> MacAddress {
        if address.node == 0xFF {
            return EtherTalkConstants.broadcastMac
        }
        // AARP cache is keyed by (network, node) only - socket is not part of MAC resolution
        let cacheKey = AppleTalkAddress(network: address.network, node: address.node, socket: 0)
        if let cached = aarpCache.mac(for: cacheKey) {
            return cached
        }
        beginResolution(cacheKey)
        defer { endResolution(cacheKey) }
        try sendAARPRequest(for: address, sourceMac: sourceMac, device: device, fallbackNetwork: 0, fallbackNode: 0)
        if let mac = try await awaitAARP(for: cacheKey, until: .now + .seconds(1)) {
            return mac
        }
        return EtherTalkConstants.broadcastMac
    }

    private func handleAARP(
        _ message: (function: UInt16, sourceMac: MacAddress, sourceProto: [UInt8], targetMac: MacAddress, targetProto: [UInt8]),
        device: any RawFrameDevice
    ) {
        guard message.sourceProto.count == 4 else { return }
        let network = UInt16(message.sourceProto[1]) << 8 | UInt16(message.sourceProto[2])
        let node = message.sourceProto[3]
        let address = AppleTalkAddress(network: network, node: node, socket: 0)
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

    /// Attempt to resolve MAC address for given AppleTalk address via AARP.
    /// Returns true if resolution succeeded within timeout, false otherwise.
    public func resolveMAC(for address: AppleTalkAddress, timeoutSeconds: Double) async throws -> Bool {
        try await resolveMACAddress(for: address, timeoutSeconds: timeoutSeconds) != nil
    }
}
