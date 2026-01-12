import Foundation
import Darwin
import Logging

private let logger = Logger(label: "com.classicshare.local")

public actor LocalAppleTalkService: AppleTalkDatagramIO, AppleTalkFrameIO {
    private var device: BPFDevice?
    private var receiveDevice: BPFDevice?
    private var receivePcap: PcapDevice?
    private var sourceMac: MacAddress?
    private var localAddress: AppleTalkAddress?
    private let aarpCache = AARPCache()

    // Queue for pending datagrams when multiple packets arrive in one BPF read
    private var pendingDatagrams: [AppleTalkDatagram] = []

    public init() {}

    public func open(interface: String, promiscuous: Bool) async throws {
        logger.error(">>> LocalAppleTalkService opening on \(interface) <<<")
        let spec = AppleTalkInterfaceSpec.parse(interface)
        device = try BPFDevice(interfaceName: spec.sendInterface, promiscuous: promiscuous)
        sourceMac = try AppleTalkNetworkInterfaces.macAddress(for: spec.sendInterface)
        if let receiveInterface = spec.receiveInterface {
            if receiveInterface.lowercased().hasPrefix("pktap") {
                receivePcap = try PcapDevice(interfaceName: receiveInterface)
            } else {
                receiveDevice = try BPFDevice(
                    interfaceName: receiveInterface,
                    promiscuous: false,
                    enableSNAPFilter: true
                )
            }
        }
    }

    public func close() async {
        device?.close()
        receiveDevice?.close()
        receivePcap?.close()
        device = nil
        receiveDevice = nil
        receivePcap = nil
        sourceMac = nil
        localAddress = nil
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
            throw NSError(domain: "AppleTalkCore", code: 1, userInfo: [NSLocalizedDescriptionKey: "BPF device not open"])
        }
        let sourceAddress = AppleTalkAddress(network: localAddress?.network ?? 0, node: localAddress?.node ?? 0, socket: sourceSocket)
        let ddp = DDPHelper.buildLongHeader(destination: destination, source: sourceAddress, protocolType: protocolType, payload: payload)
        let mac = try resolveMac(for: destination, sourceMac: sourceMac, device: device)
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
            throw NSError(domain: "AppleTalkCore", code: 1, userInfo: [NSLocalizedDescriptionKey: "BPF device not open"])
        }
        // Resolve MAC once for all packets
        let mac = try resolveMac(for: destination, sourceMac: sourceMac, device: device)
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
        // Return from pending queue first (from previous multi-packet BPF read)
        if !pendingDatagrams.isEmpty {
            return pendingDatagrams.removeFirst()
        }

        if let pcap = receivePcap {
            if let packet = try pcap.readPacket() {
                logger.trace("received frame (\(packet.count) bytes)")
                if let sourceMac, isSelfFrame(packet, mac: sourceMac) {
                    logger.trace("skipping self-sent frame")
                    return nil
                }
                if let parsed = EtherTalkFramer.parse(packet) {
                    let kind = parsed.isAppleTalk ? "AppleTalk" : "AARP"
                    logger.trace("parsed \(kind) frame")
                    if parsed.isAppleTalk, let ddp = DDPHelper.parse(parsed.payload) {
                        logger.trace("DDP \(ddp.source.network).\(ddp.source.node).\(ddp.source.socket) -> \(ddp.destination.network).\(ddp.destination.node).\(ddp.destination.socket), type \(ddp.protocolType)")
                        return AppleTalkDatagram(
                            sourceNet: ddp.source.network,
                            sourceNode: ddp.source.node,
                            sourceSocket: ddp.source.socket,
                            destinationNet: ddp.destination.network,
                            destinationNode: ddp.destination.node,
                            destinationSocket: ddp.destination.socket,
                            protocolType: ddp.protocolType,
                            payload: ddp.payload
                        )
                    }
                    if !parsed.isAppleTalk, let message = AARPHelper.parse(parsed.payload), let device {
                        handleAARP(message, device: device)
                    }
                } else {
                    logSNAPSearch(in: packet)
                }
            }
            return nil
        }

        guard let readDevice = receiveDevice ?? device else {
            throw NSError(domain: "AppleTalkCore", code: 2, userInfo: [NSLocalizedDescriptionKey: "BPF device not open"])
        }
        let packets = try readDevice.readPackets()
        for packet in packets {
            logger.trace("received frame (\(packet.data.count) bytes)")
            if let parsed = EtherTalkFramer.parse(packet.data) {
                let kind = parsed.isAppleTalk ? "AppleTalk" : "AARP"
                logger.trace("parsed \(kind) frame")
                if parsed.isAppleTalk, let ddp = DDPHelper.parse(parsed.payload) {
                    logger.trace("DDP \(ddp.source.network).\(ddp.source.node).\(ddp.source.socket) -> \(ddp.destination.network).\(ddp.destination.node).\(ddp.destination.socket), type \(ddp.protocolType)")
                    // Queue the datagram instead of returning immediately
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
                }
                if !parsed.isAppleTalk,
                   let message = AARPHelper.parse(parsed.payload),
                   let device {
                    handleAARP(message, device: device)
                }
            }
        }
        // Return first pending datagram if any were queued
        if !pendingDatagrams.isEmpty {
            return pendingDatagrams.removeFirst()
        }
        return nil
    }

    public func sendFrame(_ frame: Data) async throws {
        guard let device else {
            throw NSError(domain: "AppleTalkCore", code: 6, userInfo: [NSLocalizedDescriptionKey: "BPF device not open"])
        }
        try device.writeFrame(frame)
    }

    public func readFrame() async throws -> Data? {
        if let pcap = receivePcap {
            return try pcap.readPacket()
        }
        guard let readDevice = receiveDevice ?? device else {
            throw NSError(domain: "AppleTalkCore", code: 7, userInfo: [NSLocalizedDescriptionKey: "BPF device not open"])
        }
        return try readDevice.readPackets().first?.data
    }

    private func resolveMac(for address: AppleTalkAddress, sourceMac: MacAddress, device: BPFDevice) throws -> MacAddress {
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
        while Date() < deadline {
            if let pcap = receivePcap {
                if let packet = try pcap.readPacket(),
                   let parsed = EtherTalkFramer.parse(packet), !parsed.isAppleTalk,
                   let message = AARPHelper.parse(parsed.payload) {
                    handleAARP(message, device: device)
                    if message.sourceProto.last == address.node, let cached = aarpCache.mac(for: cacheKey) {
                        return cached
                    }
                }
            } else {
                let packets = try readDevice.readPackets()
                for packet in packets {
                    if let parsed = EtherTalkFramer.parse(packet.data), !parsed.isAppleTalk,
                       let message = AARPHelper.parse(parsed.payload) {
                        handleAARP(message, device: device)
                        if message.sourceProto.last == address.node, let cached = aarpCache.mac(for: cacheKey) {
                            return cached
                        }
                    }
                }
            }
            // No sleep needed - BPF has 1ms read timeout that provides natural pacing
        }
        return EtherTalkConstants.broadcastMac
    }

    private func logSNAPSearch(in data: Data) {
        let bytes = [UInt8](data)
        for index in 0..<(max(0, bytes.count - 3)) {
            if bytes[index] == EtherTalkConstants.dsap,
               bytes[index + 1] == EtherTalkConstants.ssap,
               bytes[index + 2] == EtherTalkConstants.control {
                let start = max(0, index - 8)
                let end = min(bytes.count, index + 16)
                let slice = bytes[start..<end].map { String(format: "%02x", $0) }.joined(separator: " ")
                logger.trace("SNAP candidate at \(index) bytes: \(slice)")
                return
            }
        }
        let maxDump = min(bytes.count, 64)
        let head = bytes.prefix(maxDump).map { String(format: "%02x", $0) }.joined(separator: " ")
        logger.trace("no SNAP header found in frame; head=\(head)")
    }

    private func isSelfFrame(_ data: Data, mac: MacAddress) -> Bool {
        guard data.count >= 12 else { return false }
        let source = [UInt8](data[6..<12])
        return source == mac.bytes
    }

    private func handleAARP(
        _ message: (function: UInt16, sourceMac: MacAddress, sourceProto: [UInt8], targetMac: MacAddress, targetProto: [UInt8]),
        device: BPFDevice
    ) {
        guard message.sourceProto.count == 4 else { return }
        let network = UInt16(message.sourceProto[1]) << 8 | UInt16(message.sourceProto[2])
        let node = message.sourceProto[3]
        let address = AppleTalkAddress(network: network, node: node, socket: 0)
        aarpCache.update(address, mac: message.sourceMac)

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
        while Date() < deadline {
            if let pcap = receivePcap {
                if let packet = try pcap.readPacket(),
                   let parsed = EtherTalkFramer.parse(packet), !parsed.isAppleTalk,
                   let message = AARPHelper.parse(parsed.payload) {
                    handleAARP(message, device: device)
                    if message.sourceProto.count == 4 && message.sourceProto[3] == address.node {
                        if let mac = aarpCache.mac(for: cacheKey) {
                            return formatMAC(mac)
                        }
                    }
                }
            } else {
                let packets = try readDevice.readPackets()
                for packet in packets {
                    if let parsed = EtherTalkFramer.parse(packet.data), !parsed.isAppleTalk,
                       let message = AARPHelper.parse(parsed.payload) {
                        handleAARP(message, device: device)
                        if message.sourceProto.count == 4 && message.sourceProto[3] == address.node {
                            if let mac = aarpCache.mac(for: cacheKey) {
                                return formatMAC(mac)
                            }
                        }
                    }
                }
            }
            // No sleep needed - BPF has 1ms read timeout that provides natural pacing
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
