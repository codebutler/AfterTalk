import Foundation
import Logging

#if os(macOS)
import Darwin
#elseif os(Linux)
import Glibc
#endif

private let logger = Logger(label: "com.codebutler.aftertalk.local")

public actor LocalAppleTalkService: AppleTalkDatagramIO, AppleTalkFrameIO {
    private var device: (any RawEthernetIO)?
    private var receiveDevice: (any RawEthernetIO)?
    private var sourceMac: MacAddress?
    private var localAddress: AppleTalkAddress?
    private let aarpCache = AARPCache()

    // Queue for pending datagrams when multiple packets arrive in one read
    private var pendingDatagrams: [AppleTalkDatagram] = []

    public init() {}

    public func open(interface: String, promiscuous: Bool) async throws {
        logger.debug(">>> LocalAppleTalkService opening on \(interface) <<<")
        await close()
        let spec = AppleTalkInterfaceSpec.parse(interface)
        let primaryDevice = try PlatformFactory.createRawEthernetDevice(
            interface: spec.sendInterface,
            promiscuous: promiscuous
        )
        do {
            let mac = try MacAddress(bytes: PlatformFactory.macAddress(for: spec.sendInterface))
            var secondaryDevice: (any RawEthernetIO)?
            if let receiveInterface = spec.receiveInterface {
                secondaryDevice = try PlatformFactory.createRawEthernetDevice(
                    interface: receiveInterface,
                    promiscuous: false,
                    enableSNAPFilter: true
                )
            }
            device = primaryDevice
            sourceMac = mac
            receiveDevice = secondaryDevice
        } catch {
            primaryDevice.close()
            throw error
        }
    }

    public func close() async {
        device?.close()
        receiveDevice?.close()
        device = nil
        receiveDevice = nil
        sourceMac = nil
        localAddress = nil
        pendingDatagrams.removeAll()
        aarpCache.removeAll()
    }

    public func setLocalAddress(network: UInt16, node: UInt8) async throws {
        localAddress = AppleTalkAddress(network: network, node: node, socket: 0)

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
        guard let device, let sourceMac else {
            throw NSError(domain: "AppleTalkCore", code: 1, userInfo: [NSLocalizedDescriptionKey: "Device not open"])
        }
        let sourceAddress = AppleTalkAddress(network: localAddress?.network ?? 0, node: localAddress?.node ?? 0, socket: sourceSocket)
        let ddp = DDPHelper.buildLongHeader(destination: destination, source: sourceAddress, protocolType: protocolType, payload: payload)
        let mac = try await resolveMac(for: destination, sourceMac: sourceMac, device: device)
        let frame = EtherTalkFramer.buildAppleTalkFrame(destination: mac, source: sourceMac, payload: ddp)
        // Log complete frame for verbose debugging (trace level to reduce noise)
        let frameHex = frame.map { String(format: "%02X", $0) }.joined(separator: " ")
        logger.trace("TX frame (\(frame.count) bytes): \(frameHex)")
        try device.writeFrame(frame)
    }

    public func sendDDPBatch(
        destination: AppleTalkAddress,
        sourceSocket: UInt8,
        protocolType: UInt8,
        payloads: [Data]
    ) async throws {
        guard let device, let sourceMac else {
            throw NSError(domain: "AppleTalkCore", code: 1, userInfo: [NSLocalizedDescriptionKey: "Device not open"])
        }
        // Resolve MAC once for all packets
        let mac = try await resolveMac(for: destination, sourceMac: sourceMac, device: device)
        let sourceAddress = AppleTalkAddress(network: localAddress?.network ?? 0, node: localAddress?.node ?? 0, socket: sourceSocket)

        // Send all packets in a single actor invocation
        for payload in payloads {
            let ddp = DDPHelper.buildLongHeader(destination: destination, source: sourceAddress, protocolType: protocolType, payload: payload)
            let frame = EtherTalkFramer.buildAppleTalkFrame(destination: mac, source: sourceMac, payload: ddp)
            logger.trace("TX frame (\(frame.count) bytes): \(frame.map { String(format: "%02X", $0) }.joined(separator: " "))")
            try device.writeFrame(frame)
        }
    }

    public func readDDP() async throws -> AppleTalkDatagram? {
        // Return from pending queue first (from previous multi-packet read)
        if !pendingDatagrams.isEmpty {
            return pendingDatagrams.removeFirst()
        }

        guard let readDevice = receiveDevice ?? device else {
            throw NSError(domain: "AppleTalkCore", code: 2, userInfo: [NSLocalizedDescriptionKey: "Device not open"])
        }
        let frames = try readDevice.readFrames()
        for frame in frames {
            processIncomingFrame(frame)
        }
        // Return first pending datagram if any were queued
        if !pendingDatagrams.isEmpty {
            return pendingDatagrams.removeFirst()
        }
        return nil
    }

    public func sendFrame(_ frame: Data) async throws {
        guard let device else {
            throw NSError(domain: "AppleTalkCore", code: 6, userInfo: [NSLocalizedDescriptionKey: "Device not open"])
        }
        try device.writeFrame(frame)
    }

    public func readFrame() async throws -> Data? {
        guard let readDevice = receiveDevice ?? device else {
            throw NSError(domain: "AppleTalkCore", code: 7, userInfo: [NSLocalizedDescriptionKey: "Device not open"])
        }
        return try readDevice.readFrame()
    }

    private func isAddressedToUs(_ destination: AppleTalkAddress) -> Bool {
        guard let localAddress else { return true }
        if destination.node == 0xFF { return true }
        guard destination.node == localAddress.node else { return false }
        return destination.network == 0 || destination.network == localAddress.network
    }

    private func processIncomingFrame(_ frame: Data) {
        logger.trace("received frame (\(frame.count) bytes)")
        guard frame.count >= 14 else { return }
        let base = frame.startIndex
        let frameSrcMac = MacAddress(bytes: Array(frame[(base + 6)..<(base + 12)]))
        // Filter out our own transmitted frames
        if let sourceMac, frameSrcMac == sourceMac {
            return
        }
        guard let parsed = EtherTalkFramer.parse(frame) else { return }
        let kind = parsed.isAppleTalk ? "AppleTalk" : "AARP"
        logger.trace("parsed \(kind) frame")
        if parsed.isAppleTalk {
            guard let ddp = DDPHelper.parse(parsed.payload, lapType: nil, requireLongHeader: true) else { return }
            aarpCache.update(ddp.source, mac: frameSrcMac)
            guard isAddressedToUs(ddp.destination) else { return }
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

    private func resolveMac(for address: AppleTalkAddress, sourceMac: MacAddress, device: any RawEthernetIO) async throws -> MacAddress {
        if address.node == 0xFF {
            return EtherTalkConstants.broadcastMac
        }
        // AARP cache is keyed by (network, node) only - socket is not part of MAC resolution
        let cacheKey = AppleTalkAddress(network: address.network, node: address.node, socket: 0)
        if let cached = aarpCache.mac(for: cacheKey) {
            return cached
        }
        let readDevice = receiveDevice ?? device
        let localNet = localAddress?.network ?? 0
        let sourceProto = [UInt8(0), UInt8(localNet >> 8), UInt8(localNet & 0xFF), localAddress?.node ?? 0]
        let targetProto = [UInt8(0), UInt8(address.network >> 8), UInt8(address.network & 0xFF), address.node]
        let request = AARPHelper.buildRequest(sourceMac: sourceMac, sourceProto: sourceProto, targetProto: targetProto)
        let frame = EtherTalkFramer.buildAARPFrame(destination: EtherTalkConstants.broadcastMac, source: sourceMac, payload: request)
        try device.writeFrame(frame)

        let deadline = Date().addingTimeInterval(1.0)
        var lastSend = Date()
        while Date() < deadline {
            try Task.checkCancellation()
            let frames = try readDevice.readFrames()
            for rxFrame in frames {
                // Process both DDP (queued into pendingDatagrams so nothing is lost) and AARP
                processIncomingFrame(rxFrame)
            }
            if let cached = aarpCache.mac(for: cacheKey) {
                return cached
            }
            // Retransmit AARP request every 200ms per AARP spec
            let now = Date()
            if now.timeIntervalSince(lastSend) >= 0.2 {
                try? device.writeFrame(frame)
                lastSend = now
            }
            try await Task.sleep(nanoseconds: 2_000_000) // 2ms pacing (avoids 100% CPU busy-spin)
        }
        return EtherTalkConstants.broadcastMac
    }

    private func handleAARP(
        _ message: (function: UInt16, sourceMac: MacAddress, sourceProto: [UInt8], targetMac: MacAddress, targetProto: [UInt8]),
        device: any RawEthernetIO
    ) {
        guard message.sourceProto.count == 4, message.targetProto.count == 4 else { return }
        // Ignore our own AARP packets
        if let sourceMac, message.sourceMac == sourceMac {
            return
        }
        let network = UInt16(message.sourceProto[1]) << 8 | UInt16(message.sourceProto[2])
        let node = message.sourceProto[3]
        let address = AppleTalkAddress(network: network, node: node, socket: 0)

        let targetNet = UInt16(message.targetProto[1]) << 8 | UInt16(message.targetProto[2])
        let targetNode = message.targetProto[3]

        if message.function == 3 {
            // Per AARP spec: NEVER glean MAC from Probe; invalidate any cached entry for probed address
            aarpCache.remove(AppleTalkAddress(network: targetNet, node: targetNode, socket: 0))
        } else {
            aarpCache.update(address, mac: message.sourceMac)
        }

        guard let localAddress, let sourceMac else { return }
        if message.function == 1 || message.function == 3 {
            logger.trace("AARP request for \(targetNet).\(targetNode), we are \(localAddress.network).\(localAddress.node)")
            // Only respond to AARP requests/probes for our exact network address.
            let networkMatches = targetNet == localAddress.network
            if targetNode == localAddress.node && networkMatches {
                let sourceProto = [UInt8(0), UInt8(localAddress.network >> 8), UInt8(localAddress.network & 0xFF), localAddress.node]
                let response = AARPHelper.buildResponse(sourceMac: sourceMac, sourceProto: sourceProto, targetMac: message.sourceMac, targetProto: message.sourceProto)
                let frame = EtherTalkFramer.buildAARPFrame(destination: message.sourceMac, source: sourceMac, payload: response)
                let protoHex = sourceProto.map { String(format: "%02X", $0) }.joined(separator: " ")
                let frameHex = frame.map { String(format: "%02X", $0) }.joined(separator: " ")
                logger.trace("AARP: responding to \(message.sourceMac) with proto=[\(protoHex)] srcMac=\(sourceMac)")
                logger.trace("AARP TX frame (\(frame.count) bytes): \(frameHex)")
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

        // Build and send AARP request
        let readDevice = receiveDevice ?? device
        let localNet = localAddress?.network ?? address.network
        let sourceProto = [UInt8(0), UInt8(localNet >> 8), UInt8(localNet & 0xFF), localAddress?.node ?? 1]
        let targetProto = [UInt8(0), UInt8(address.network >> 8), UInt8(address.network & 0xFF), address.node]
        let request = AARPHelper.buildRequest(sourceMac: sourceMac, sourceProto: sourceProto, targetProto: targetProto)
        let frame = EtherTalkFramer.buildAARPFrame(destination: EtherTalkConstants.broadcastMac, source: sourceMac, payload: request)
        try device.writeFrame(frame)

        // Wait for response
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        var lastSend = Date()
        while Date() < deadline {
            try Task.checkCancellation()
            let frames = try readDevice.readFrames()
            for rxFrame in frames {
                processIncomingFrame(rxFrame)
            }
            if let mac = aarpCache.mac(for: cacheKey) {
                return formatMAC(mac)
            }
            let now = Date()
            if now.timeIntervalSince(lastSend) >= 0.2 {
                try? device.writeFrame(frame)
                lastSend = now
            }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        return nil
    }

    private func formatMAC(_ mac: MacAddress) -> String {
        mac.bytes.map { String(format: "%02X", $0) }.joined(separator: ":")
    }

    /// Attempt to resolve MAC address for given AppleTalk address via AARP.
    /// Returns true if resolution succeeded within timeout, false otherwise.
    public func resolveMAC(for address: AppleTalkAddress, timeoutSeconds: Double) async throws -> Bool {
        try await resolveMACAddress(for: address, timeoutSeconds: timeoutSeconds) != nil
    }
}
