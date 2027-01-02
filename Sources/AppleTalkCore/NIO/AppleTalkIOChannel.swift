#if !os(WASI)
// AppleTalkIOChannel.swift
// AppleTalkCore
//
// High-level async AppleTalk I/O using RawFrameSource.
// Provides an async sequence of parsed DDP datagrams with automatic AARP handling.

public import Foundation
import NIOCore
import NIOConcurrencyHelpers
import Logging
import Utilities

/// Parsed DDP datagram for consumers
public struct DDPMessage: Sendable {
    public let source: AppleTalkAddress
    public let destination: AppleTalkAddress
    public let protocolType: UInt8
    public let payload: Data
    public let sourceMac: [UInt8]

    public init(source: AppleTalkAddress, destination: AppleTalkAddress,
                protocolType: UInt8, payload: Data, sourceMac: [UInt8]) {
        self.source = source
        self.destination = destination
        self.protocolType = protocolType
        self.payload = payload
        self.sourceMac = sourceMac
    }
}

/// High-level AppleTalk I/O channel using efficient event-driven reads.
/// Replaces actor-based LocalAppleTalkService for better performance.
public final class AppleTalkIOChannel: Sendable {
    private let logger = Logger(label: "com.codebutler.aftertalk.appletalkio")
    private let frameSource: RawFrameSource
    private let device: any RawEthernetIO
    private let sourceMac: [UInt8]
    private let localAddress = Locked<AppleTalkAddress?>(nil)
    private let frameObserver = Locked<(@Sendable (Data) -> Void)?>(nil)

    /// The cache and those who wait for an answer share one lock, so that no answer arrives between looking in the
    /// cache and starting to wait.
    private struct AARPState {
        var cache: [AppleTalkAddress: (mac: [UInt8], timestamp: Date)] = [:]
        var waiters: [AppleTalkAddress: [(id: UUID, continuation: CheckedContinuation<[UInt8]?, Never>)]] = [:]
        var isStopped = false

        mutating func store(key: AppleTalkAddress, mac: [UInt8], now: Date) {
            if cache[key] == nil && cache.count >= AppleTalkIOChannel.maxAARPCacheEntries {
                cache = cache.filter { now.timeIntervalSince($0.value.timestamp) <= AppleTalkIOChannel.aarpCacheTTL }
                if cache.count >= AppleTalkIOChannel.maxAARPCacheEntries,
                   let oldest = cache.min(by: { $0.value.timestamp < $1.value.timestamp })?.key {
                    cache.removeValue(forKey: oldest)
                }
            }
            cache[key] = (mac: mac, timestamp: now)
        }

        mutating func cachedMac(for key: AppleTalkAddress, now: Date) -> [UInt8]? {
            guard let entry = cache[key] else { return nil }
            if now.timeIntervalSince(entry.timestamp) > AppleTalkIOChannel.aarpCacheTTL {
                cache.removeValue(forKey: key)
                return nil
            }
            return entry.mac
        }
    }

    private let aarpState = Locked(AARPState())

    /// AARP cache TTL: entries expire after 4 minutes per AARP specification
    private static let aarpCacheTTL: TimeInterval = 240
    private static let maxAARPCacheEntries = 1024

    /// Create an AppleTalk I/O channel
    /// - Parameters:
    ///   - device: The raw Ethernet device
    ///   - sourceMac: Our MAC address
    public init(device: any RawEthernetIO, sourceMac: [UInt8]) {
        self.device = device
        self.sourceMac = sourceMac
        self.frameSource = RawFrameSource(device: device)
    }

    deinit {
        stop()
    }

    /// Set the local AppleTalk address
    public func setLocalAddress(_ address: AppleTalkAddress) {
        localAddress.withLock { $0 = address }
    }

    /// Also hand every received frame to `observer`, before it is parsed.
    func setFrameObserver(_ observer: @escaping @Sendable (Data) -> Void) {
        frameObserver.withLock { $0 = observer }
    }

    private var currentLocalAddress: AppleTalkAddress? {
        localAddress.withLock { $0 }
    }

    /// Start receiving frames
    public func start() {
        frameSource.start()
    }

    /// Stop and clean up
    public func stop() {
        frameSource.stop()

        // Mark stopped and resume any pending AARP waiters with nil
        let waiters = aarpState.withLock { aarp -> [CheckedContinuation<[UInt8]?, Never>] in
            aarp.isStopped = true
            let all = aarp.waiters.values.flatMap { $0.map(\.continuation) }
            aarp.waiters.removeAll()
            return all
        }

        for continuation in waiters {
            continuation.resume(returning: nil)
        }
    }

    /// Async sequence of incoming DDP datagrams
    public var incomingDatagrams: AsyncStream<DDPMessage> {
        let frames = self.frameSource.frames
        // Past this the newest are dropped, like a full receive ring.
        return AsyncStream(bufferingPolicy: .bufferingOldest(1024)) { continuation in
            let task = Task { [weak self] in
                for await frame in frames {
                    guard let self else { break }
                    if let message = self.processFrame(frame) {
                        continuation.yield(message)
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    /// Send a DDP datagram
    public func sendDDP(
        destination: AppleTalkAddress,
        sourceSocket: UInt8,
        protocolType: UInt8,
        payload: Data
    ) async throws {
        let local = currentLocalAddress
        let sourceAddress = AppleTalkAddress(
            network: local?.network ?? 0,
            node: local?.node ?? 0,
            socket: sourceSocket
        )

        // Build DDP packet
        let ddp = DDPHelper.buildLongHeader(
            destination: destination,
            source: sourceAddress,
            protocolType: protocolType,
            payload: payload
        )

        // Resolve MAC address
        let destMac = try await resolveMac(for: destination)

        // Build and send frame
        let frame = EtherTalkFramer.buildAppleTalkFrame(
            destination: MacAddress(bytes: destMac),
            source: MacAddress(bytes: sourceMac),
            payload: ddp
        )

        try frameSource.writeFrame(frame)
    }

    /// Send multiple DDP datagrams efficiently (batch)
    public func sendDDPBatch(
        destination: AppleTalkAddress,
        sourceSocket: UInt8,
        protocolType: UInt8,
        payloads: [Data]
    ) async throws {
        let local = currentLocalAddress
        let sourceAddress = AppleTalkAddress(
            network: local?.network ?? 0,
            node: local?.node ?? 0,
            socket: sourceSocket
        )

        // Resolve MAC once for all packets
        let destMac = try await resolveMac(for: destination)
        let destMacAddr = MacAddress(bytes: destMac)
        let srcMacAddr = MacAddress(bytes: sourceMac)

        // Send all packets
        for payload in payloads {
            let ddp = DDPHelper.buildLongHeader(
                destination: destination,
                source: sourceAddress,
                protocolType: protocolType,
                payload: payload
            )
            let frame = EtherTalkFramer.buildAppleTalkFrame(
                destination: destMacAddr,
                source: srcMacAddr,
                payload: ddp
            )
            try frameSource.writeFrame(frame)
        }
    }

    /// Write a raw Ethernet frame directly (used for AARP probing)
    public func writeRawFrame(_ frame: Data) throws {
        try frameSource.writeFrame(frame)
    }

    // MARK: - Private

    private func aarpKey(for address: AppleTalkAddress) -> AppleTalkAddress {
        AppleTalkAddress(network: address.network, node: address.node, socket: 0)
    }

    private func isAddressedToUs(_ destination: AppleTalkAddress) -> Bool {
        guard let local = currentLocalAddress else { return true }
        if destination.node == 0xFF { return true }
        guard destination.node == local.node else { return false }
        return destination.network == 0 || destination.network == local.network
    }

    private func processFrame(_ frame: Data) -> DDPMessage? {
        guard frame.count >= 14 else {
            logger.warning("Frame too short: \(frame.count) bytes")
            return nil
        }

        let base = frame.startIndex
        // Extract source MAC from Ethernet header (slice-safe)
        let frameMac = Array(frame[(base + 6)..<(base + 12)])

        // A frame with this computer's hardware address comes from another program on it, such as
        // AfterTalk's router: the device leaves out what it sent itself (`SentFrames`).
        frameObserver.withLock { $0 }?(frame)

        // Parse the frame
        guard let parsed = EtherTalkFramer.parse(frame) else {
            logger.warning("EtherTalkFramer.parse failed for frame: \(frame.prefix(30).map { $0.hex(2) }.joined(separator: " "))")
            return nil
        }

        if parsed.isAppleTalk {
            // EtherTalk only carries Long DDP headers (Inside AppleTalk, 2nd Ed., Ch. 4, p. 4-15)
            guard let ddp = DDPHelper.parse(parsed.payload, lapType: 2) else {
                logger.warning("DDPHelper.parse failed, payload=\(parsed.payload.prefix(20).map { $0.hex(2) }.joined(separator: " "))")
                return nil
            }

            // A datagram whose nonzero checksum is wrong was damaged on the way (p. 4-17), and one from node
            // 0 or 255 names no sender that could have sent it. Neither may reach a file or the AARP table.
            guard DDPHelper.verifyChecksum(ddp), DDPWireDoctor.isValidSource(ddp) else {
                logger.trace("Dropped a DDP datagram with a wrong checksum or source")
                return nil
            }

            // Log DDP packets at trace level
            logger.trace("DDP type=\(ddp.protocolType): \(ddp.source.network).\(ddp.source.node).\(ddp.source.socket) -> \(ddp.destination.network).\(ddp.destination.node).\(ddp.destination.socket) (\(ddp.payload.count) bytes)")

            // Update AARP cache with source (normalized to socket=0)
            updateAARPCache(ddp.source, mac: frameMac)

            // Filter out DDP packets addressed to other unicast nodes
            guard isAddressedToUs(ddp.destination) else {
                return nil
            }

            return DDPMessage(
                source: ddp.source,
                destination: ddp.destination,
                protocolType: ddp.protocolType,
                payload: ddp.payload,
                sourceMac: frameMac
            )
        } else {
            // Handle AARP
            logger.trace("AARP packet received from \(frameMac.map { $0.hex(2) }.joined(separator: ":"))")
            handleAARP(parsed.payload, sourceMac: frameMac)
            return nil
        }
    }

    private func handleAARP(_ payload: Data, sourceMac: [UInt8]) {
        guard let aarp = AARPHelper.parse(payload) else {
            logger.warning("Failed to parse AARP packet")
            return
        }

        let function = aarp.function
        let sourceProto = aarp.sourceProto
        let targetProto = aarp.targetProto

        // AppleTalk protocol address format in AARP: [0x00, net_hi, net_lo, node]
        guard sourceProto.count == 4, targetProto.count == 4 else { return }
        let network = UInt16(sourceProto[1]) << 8 | UInt16(sourceProto[2])
        let node = sourceProto[3]
        let address = AppleTalkAddress(network: network, node: node, socket: 0)

        let targetNet = UInt16(targetProto[1]) << 8 | UInt16(targetProto[2])
        let targetNode = targetProto[3]

        let local = currentLocalAddress
        let srcBytes = sourceProto.map { $0.hex(2) }.joined(separator: " ")
        let tgtBytes = targetProto.map { $0.hex(2) }.joined(separator: " ")
        logger.trace("AARP func=\(function) srcProto=[\(srcBytes)] tgtProto=[\(tgtBytes)] -> from \(network).\(node) asking for \(targetNet).\(targetNode), our addr=\(local?.network ?? 0).\(local?.node ?? 0)")

        switch function {
        case 1: // Request
            // Glean requester's MAC address per AARP spec
            updateAARPCache(address, mac: aarp.sourceMac.bytes)

            // If asking for our address, respond
            if let local {
                if targetNet == local.network && targetNode == local.node {
                    logger.debug("AARP request for OUR address - sending response!")
                    sendAARPResponse(to: aarp.sourceMac.bytes, targetProto: sourceProto)
                } else {
                    logger.trace("AARP request not for us (target: \(targetNet).\(targetNode), we are: \(local.network).\(local.node))")
                }
            } else {
                logger.warning("AARP request received but localAddress not set!")
            }

        case 2: // Response
            let resolvedMac = aarp.sourceMac.bytes
            // Update cache and wake up all waiters atomically
            let waiters = updateAARPCacheAndTakeWaiters(address, mac: resolvedMac)
            for continuation in waiters {
                continuation.resume(returning: resolvedMac)
            }

        case 3: // Probe
            // Per AARP spec: NEVER glean MAC from Probe; invalidate any stale cache entry for target
            let probedAddress = AppleTalkAddress(network: targetNet, node: targetNode, socket: 0)
            aarpState.withLock { aarp in
                _ = aarp.cache.removeValue(forKey: probedAddress)
            }

            // If probing for our address, respond (address conflict detection)
            if let local {
                if targetNet == local.network && targetNode == local.node {
                    sendAARPResponse(to: aarp.sourceMac.bytes, targetProto: sourceProto)
                }
            }

        default:
            break
        }
    }

    private func updateAARPCache(_ address: AppleTalkAddress, mac: [UInt8]) {
        let key = aarpKey(for: address)
        let now = Date()
        aarpState.withLock { aarp in
            aarp.store(key: key, mac: mac, now: now)
        }
    }

    private func updateAARPCacheAndTakeWaiters(
        _ address: AppleTalkAddress,
        mac: [UInt8]
    ) -> [CheckedContinuation<[UInt8]?, Never>] {
        let key = aarpKey(for: address)
        let now = Date()
        return aarpState.withLock { aarp in
            aarp.store(key: key, mac: mac, now: now)
            let entries = aarp.waiters.removeValue(forKey: key) ?? []
            return entries.map(\.continuation)
        }
    }

    private func resolveMac(for address: AppleTalkAddress) async throws -> [UInt8] {
        // Check broadcast
        if address.node == 0xFF {
            return EtherTalkConstants.broadcastMac.bytes
        }

        let key = aarpKey(for: address)

        // Check cache (synchronous operation)
        if let mac = getCachedMac(for: key) {
            return mac
        }

        // Build AARP request
        let local = currentLocalAddress
        let sourceProto = makeProtoAddress(local ?? AppleTalkAddress(network: 0, node: 0, socket: 0))
        let targetProto = makeProtoAddress(key)

        let request = AARPHelper.buildRequest(
            sourceMac: MacAddress(bytes: sourceMac),
            sourceProto: sourceProto,
            targetProto: targetProto
        )

        let frame = EtherTalkFramer.buildAARPFrame(
            destination: EtherTalkConstants.broadcastMac,
            source: MacAddress(bytes: sourceMac),
            payload: request
        )

        // Send request and wait for response (registering waiter BEFORE sending to prevent race)
        for attempt in 0..<10 {
            try Task.checkCancellation()
            let result = try await sendAndWaitForAARPResponse(
                key: key,
                frame: frame,
                timeoutNanoseconds: 100_000_000
            )

            if let mac = result {
                return mac
            }

            logger.trace("AARP retry \(attempt + 1) for \(key.network).\(key.node)")
        }

        // Fall back to broadcast
        return EtherTalkConstants.broadcastMac.bytes
    }

    /// Synchronous cache lookup with TTL expiration check
    private func getCachedMac(for address: AppleTalkAddress) -> [UInt8]? {
        let key = aarpKey(for: address)
        let now = Date()
        return aarpState.withLock { aarp in
            aarp.cachedMac(for: key, now: now)
        }
    }

    /// Register waiter, send AARP request frame, and await response or timeout without lost wakeups.
    private func sendAndWaitForAARPResponse(
        key: AppleTalkAddress,
        frame: Data,
        timeoutNanoseconds: UInt64
    ) async throws -> [UInt8]? {
        let waiterID = UUID()
        let writeErrorBox = NIOLockedValueBox<(any Error)?>(nil)

        let result: [UInt8]? = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<[UInt8]?, Never>) in
                let now = Date()
                // Atomically check stopped state & cache and register waiter BEFORE sending frame
                let immediateResult: [UInt8]?? = aarpState.withLock { aarp in
                    if aarp.isStopped {
                        return .some(nil)
                    }
                    if let cached = aarp.cachedMac(for: key, now: now) {
                        return .some(cached)
                    }
                    aarp.waiters[key, default: []].append((id: waiterID, continuation: continuation))
                    return nil
                }

                if let resolved = immediateResult {
                    continuation.resume(returning: resolved)
                    return
                }

                // Send AARP request frame; on failure, remove and resume this waiter immediately
                do {
                    try frameSource.writeFrame(frame)
                } catch {
                    writeErrorBox.withLockedValue { $0 = error }
                    cancelAARPWaiter(key: key, id: waiterID)
                    return
                }

                // Schedule timeout targeting only this specific waiterID
                Task.detached { [weak self] in
                    try? await Task.sleep(nanoseconds: timeoutNanoseconds)
                    self?.cancelAARPWaiter(key: key, id: waiterID)
                }
            }
        } onCancel: { [weak self] in
            self?.cancelAARPWaiter(key: key, id: waiterID)
        }

        if let error = writeErrorBox.withLockedValue({ $0 }) {
            throw error
        }
        try Task.checkCancellation()
        return result
    }

    /// Cancel a specific waiter by UUID
    private func cancelAARPWaiter(key: AppleTalkAddress, id: UUID) {
        let continuation = aarpState.withLock { aarp -> CheckedContinuation<[UInt8]?, Never>? in
            guard var list = aarp.waiters[key],
                  let idx = list.firstIndex(where: { $0.id == id }) else {
                return nil
            }
            let entry = list.remove(at: idx)
            if list.isEmpty {
                aarp.waiters.removeValue(forKey: key)
            } else {
                aarp.waiters[key] = list
            }
            return entry.continuation
        }
        continuation?.resume(returning: nil)
    }

    private func sendAARPResponse(to targetMac: [UInt8], targetProto: [UInt8]) {
        guard let local = currentLocalAddress else { return }

        let sourceProto = makeProtoAddress(local)
        let response = AARPHelper.buildResponse(
            sourceMac: MacAddress(bytes: sourceMac),
            sourceProto: sourceProto,
            targetMac: MacAddress(bytes: targetMac),
            targetProto: targetProto
        )

        let frame = EtherTalkFramer.buildAARPFrame(
            destination: MacAddress(bytes: targetMac),
            source: MacAddress(bytes: sourceMac),
            payload: response
        )

        try? frameSource.writeFrame(frame)
    }

    private func makeProtoAddress(_ address: AppleTalkAddress) -> [UInt8] {
        // Format: [unused, net_hi, net_lo, node] per Inside AppleTalk Ch. 2
        [
            0x00,
            UInt8((address.network >> 8) & 0xFF),
            UInt8(address.network & 0xFF),
            address.node
        ]
    }
}
#endif // !os(WASI)
