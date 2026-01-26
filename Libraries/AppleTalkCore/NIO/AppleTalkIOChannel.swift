// AppleTalkIOChannel.swift
// AppleTalkCore
//
// High-level async AppleTalk I/O using RawFrameSource.
// Provides an async sequence of parsed DDP datagrams with automatic AARP handling.

import Foundation
import NIOCore
import NIOConcurrencyHelpers
import Logging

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
public final class AppleTalkIOChannel: @unchecked Sendable {
    private let logger = Logger(label: "com.codebutler.aftertalk.appletalkio")
    private let frameSource: RawFrameSource
    private let device: RawEthernetIO
    private let sourceMac: [UInt8]
    private var localAddress: AppleTalkAddress?

    /// AARP cache for address resolution (thread-safe via NIOLock)
    /// Stores MAC address and timestamp for TTL expiration per AARP spec (4-5 minutes)
    private var aarpCache: [AppleTalkAddress: (mac: [UInt8], timestamp: Date)] = [:]
    private let cacheLock = NIOLock()

    /// AARP cache TTL: entries expire after 4 minutes per AARP specification
    private let aarpCacheTTL: TimeInterval = 240

    /// Pending AARP responses (thread-safe via NIOLock)
    private var aarpWaiters: [AppleTalkAddress: CheckedContinuation<[UInt8]?, Never>] = [:]
    private let waitersLock = NIOLock()

    /// Create an AppleTalk I/O channel
    /// - Parameters:
    ///   - device: The raw Ethernet device
    ///   - sourceMac: Our MAC address
    public init(device: RawEthernetIO, sourceMac: [UInt8]) {
        self.device = device
        self.sourceMac = sourceMac
        self.frameSource = RawFrameSource(device: device)
    }

    /// Set the local AppleTalk address
    public func setLocalAddress(_ address: AppleTalkAddress) {
        localAddress = address
    }

    /// Start receiving frames
    public func start() {
        frameSource.start()
    }

    /// Stop and clean up
    public func stop() {
        frameSource.stop()

        // Cancel any pending AARP waiters
        let waiters = waitersLock.withLock { () -> [AppleTalkAddress: CheckedContinuation<[UInt8]?, Never>] in
            let copy = aarpWaiters
            aarpWaiters.removeAll()
            return copy
        }

        for (_, continuation) in waiters {
            continuation.resume(returning: nil)
        }
    }

    /// Async sequence of incoming DDP datagrams
    public var incomingDatagrams: AsyncStream<DDPMessage> {
        AsyncStream { continuation in
            Task {
                for await frame in frameSource.frames {
                    if let message = self.processFrame(frame) {
                        continuation.yield(message)
                    }
                    // Filtered frames already log their reason in processFrame()
                }
                continuation.finish()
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
        let sourceAddress = AppleTalkAddress(
            network: localAddress?.network ?? 0,
            node: localAddress?.node ?? 0,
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
        let sourceAddress = AppleTalkAddress(
            network: localAddress?.network ?? 0,
            node: localAddress?.node ?? 0,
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

    // MARK: - Private

    private func processFrame(_ frame: Data) -> DDPMessage? {
        guard frame.count >= 14 else {
            logger.warning("Frame too short: \(frame.count) bytes")
            return nil
        }

        // Extract source MAC from Ethernet header
        let frameMac = Array(frame[6..<12])

        // Filter out our own frames
        if frameMac == sourceMac {
            return nil  // Don't log - too noisy
        }


        // Parse the frame
        guard let parsed = EtherTalkFramer.parse(frame) else {
            logger.warning("EtherTalkFramer.parse failed for frame: \(frame.prefix(30).map { String(format: "%02X", $0) }.joined(separator: " "))")
            return nil
        }

        if parsed.isAppleTalk {
            // Parse DDP
            guard let ddp = DDPHelper.parse(parsed.payload) else {
                logger.warning("DDPHelper.parse failed, payload=\(parsed.payload.prefix(20).map { String(format: "%02X", $0) }.joined(separator: " "))")
                return nil
            }

            // Log DDP packets at trace level
            logger.trace("DDP type=\(ddp.protocolType): \(ddp.source.network).\(ddp.source.node).\(ddp.source.socket) -> \(ddp.destination.network).\(ddp.destination.node).\(ddp.destination.socket) (\(ddp.payload.count) bytes)")

            // Update AARP cache with source
            updateAARPCache(ddp.source, mac: frameMac)

            return DDPMessage(
                source: ddp.source,
                destination: ddp.destination,
                protocolType: ddp.protocolType,
                payload: ddp.payload,
                sourceMac: frameMac
            )
        } else {
            // Handle AARP
            logger.trace("AARP packet received from \(frameMac.map { String(format: "%02X", $0) }.joined(separator: ":"))")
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

        // Extract AppleTalk address from protocol address
        // Format appears to be: [unused, net_hi, net_lo, node] based on observed packets
        guard sourceProto.count >= 4 else { return }
        let network = UInt16(sourceProto[1]) << 8 | UInt16(sourceProto[2])
        let node = sourceProto[3]
        let address = AppleTalkAddress(network: network, node: node, socket: 0)

        let targetProto = aarp.targetProto
        let targetNet = targetProto.count >= 4 ? UInt16(targetProto[1]) << 8 | UInt16(targetProto[2]) : 0
        let targetNode = targetProto.count >= 4 ? targetProto[3] : 0

        // Log raw bytes at trace level
        let srcBytes = sourceProto.map { String(format: "%02X", $0) }.joined(separator: " ")
        let tgtBytes = targetProto.map { String(format: "%02X", $0) }.joined(separator: " ")
        logger.trace("AARP func=\(function) srcProto=[\(srcBytes)] tgtProto=[\(tgtBytes)] -> from \(network).\(node) asking for \(targetNet).\(targetNode), our addr=\(localAddress?.network ?? 0).\(localAddress?.node ?? 0)")

        switch function {
        case 1: // Request
            // If asking for our address, respond
            if let local = localAddress {
                if targetProto.count >= 3 {
                    if targetNet == local.network && targetNode == local.node {
                        logger.debug("AARP request for OUR address - sending response!")
                        sendAARPResponse(to: aarp.sourceMac.bytes, targetProto: sourceProto)
                    } else {
                        logger.trace("AARP request not for us (target: \(targetNet).\(targetNode), we are: \(local.network).\(local.node))")
                    }
                }
            } else {
                logger.warning("AARP request received but localAddress not set!")
            }

        case 2: // Response
            // Update cache
            updateAARPCache(address, mac: sourceMac)

            // Wake up any waiters
            let continuation = waitersLock.withLock { () -> CheckedContinuation<[UInt8]?, Never>? in
                aarpWaiters.removeValue(forKey: address)
            }
            continuation?.resume(returning: sourceMac)

        case 3: // Probe
            // If probing for our address, respond (address conflict detection)
            if let local = localAddress {
                let targetProto = aarp.targetProto
                if targetProto.count >= 3 {
                    let targetNet = UInt16(targetProto[0]) << 8 | UInt16(targetProto[1])
                    let targetNode = targetProto[2]
                    if targetNet == local.network && targetNode == local.node {
                        sendAARPResponse(to: aarp.sourceMac.bytes, targetProto: sourceProto)
                    }
                }
            }

        default:
            break
        }
    }

    private func updateAARPCache(_ address: AppleTalkAddress, mac: [UInt8]) {
        cacheLock.withLock {
            aarpCache[address] = (mac: mac, timestamp: Date())
        }
    }

    private func resolveMac(for address: AppleTalkAddress) async throws -> [UInt8] {
        // Check broadcast
        if address.node == 0xFF {
            return EtherTalkConstants.broadcastMac.bytes
        }

        // Check cache (synchronous operation)
        if let mac = getCachedMac(for: address) {
            return mac
        }

        // Build AARP request
        let sourceProto = makeProtoAddress(localAddress ?? AppleTalkAddress(network: 0, node: 0, socket: 0))
        let targetProto = makeProtoAddress(address)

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

        // Send request and wait for response
        for attempt in 0..<10 {
            try frameSource.writeFrame(frame)

            // Wait with timeout using a nonisolated helper
            let result = await waitForAARPResponse(address: address, timeout: 100_000_000)

            if let mac = result {
                return mac
            }

            logger.trace("AARP retry \(attempt + 1) for \(address.network).\(address.node)")
        }

        // Fall back to broadcast
        return EtherTalkConstants.broadcastMac.bytes
    }

    /// Synchronous cache lookup with TTL expiration check
    private func getCachedMac(for address: AppleTalkAddress) -> [UInt8]? {
        cacheLock.withLock {
            guard let entry = aarpCache[address] else { return nil }

            // Check if entry has expired
            let age = Date().timeIntervalSince(entry.timestamp)
            if age > aarpCacheTTL {
                // Entry expired, remove it and return nil
                aarpCache.removeValue(forKey: address)
                return nil
            }

            return entry.mac
        }
    }

    /// Wait for AARP response with timeout
    private func waitForAARPResponse(address: AppleTalkAddress, timeout: UInt64) async -> [UInt8]? {
        // Register the waiter synchronously
        let waiterRegistered = await withCheckedContinuation { (outerCont: CheckedContinuation<Bool, Never>) in
            // Must use a non-async closure for withLock
            let registered = waitersLock.withLock { () -> Bool in
                // Check if we already have a waiter
                guard aarpWaiters[address] == nil else { return false }
                return true
            }
            outerCont.resume(returning: registered)
        }

        guard waiterRegistered else {
            // Someone else is already waiting
            try? await Task.sleep(nanoseconds: timeout)
            return getCachedMac(for: address)
        }

        // Now wait for the response
        return await withCheckedContinuation { (continuation: CheckedContinuation<[UInt8]?, Never>) in
            waitersLock.withLock {
                aarpWaiters[address] = continuation
            }

            // Schedule timeout in a non-isolated context
            Task.detached { [weak self] in
                try? await Task.sleep(nanoseconds: timeout)

                guard let self = self else { return }
                self.timeoutAARPWaiter(for: address)
            }
        }
    }

    /// Handle AARP timeout (called from detached task)
    private func timeoutAARPWaiter(for address: AppleTalkAddress) {
        let continuation = waitersLock.withLock { () -> CheckedContinuation<[UInt8]?, Never>? in
            aarpWaiters.removeValue(forKey: address)
        }
        continuation?.resume(returning: nil)
    }

    private func sendAARPResponse(to targetMac: [UInt8], targetProto: [UInt8]) {
        guard let local = localAddress else { return }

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
        // Format: [unused, net_hi, net_lo, node] to match observed AARP packets
        [
            0x00,  // Unused/padding byte at start
            UInt8((address.network >> 8) & 0xFF),
            UInt8(address.network & 0xFF),
            address.node
        ]
    }
}
