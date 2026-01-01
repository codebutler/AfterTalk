import Foundation
import Darwin

public actor LocalAppleTalkService: AppleTalkDatagramIO {
    private var device: BPFDevice?
    private var sourceMac: MacAddress?
    private var localAddress: AppleTalkAddress?
    private let aarpCache = AARPCache()

    public init() {}

    public func open(interface: String, promiscuous: Bool) async throws {
        device = try BPFDevice(interfaceName: interface, promiscuous: promiscuous)
        sourceMac = try macAddress(for: interface)
    }

    public func close() async {
        device?.close()
        device = nil
        sourceMac = nil
        localAddress = nil
    }

    public func setLocalAddress(network: UInt16, node: UInt8) async throws {
        localAddress = AppleTalkAddress(network: network, node: node, socket: 0)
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
        let ddp = DDPHelper.buildShortHeader(destination: destination, source: sourceAddress, protocolType: protocolType, payload: payload)
        let mac = try resolveMac(for: destination, sourceMac: sourceMac, device: device)
        let frame = EtherTalkFramer.buildAppleTalkFrame(destination: mac, source: sourceMac, payload: ddp)
        try device.writeFrame(frame)
    }

    public func readDDP() async throws -> AppleTalkDatagram? {
        guard let device else {
            throw NSError(domain: "AppleTalkCore", code: 2, userInfo: [NSLocalizedDescriptionKey: "BPF device not open"])
        }
        let packets = try device.readPackets()
        for packet in packets {
            if let parsed = EtherTalkFramer.parse(packet.data) {
                if parsed.isAppleTalk, let ddp = DDPHelper.parse(parsed.payload) {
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
                if !parsed.isAppleTalk, let message = AARPHelper.parse(parsed.payload) {
                    handleAARP(message, device: device)
                }
            }
        }
        return nil
    }

    private func resolveMac(for address: AppleTalkAddress, sourceMac: MacAddress, device: BPFDevice) throws -> MacAddress {
        if address.node == 0xFF {
            return EtherTalkConstants.broadcastMac
        }
        if let cached = aarpCache.mac(for: address) {
            return cached
        }
        let localNet = localAddress?.network ?? 0
        let sourceProto = [UInt8(0), UInt8(localNet >> 8), UInt8(localNet & 0xFF), localAddress?.node ?? 0]
        let targetProto = [UInt8(0), UInt8(address.network >> 8), UInt8(address.network & 0xFF), address.node]
        let request = AARPHelper.buildRequest(sourceMac: sourceMac, sourceProto: sourceProto, targetProto: targetProto)
        let frame = EtherTalkFramer.buildAARPFrame(destination: EtherTalkConstants.broadcastMac, source: sourceMac, payload: request)
        try device.writeFrame(frame)

        let deadline = Date().addingTimeInterval(1.0)
        while Date() < deadline {
            let packets = try device.readPackets()
            for packet in packets {
                if let parsed = EtherTalkFramer.parse(packet.data), !parsed.isAppleTalk,
                   let message = AARPHelper.parse(parsed.payload) {
                    handleAARP(message, device: device)
                    let mapped = AppleTalkAddress(network: address.network, node: message.sourceProto.last ?? 0, socket: address.socket)
                    if mapped.node == address.node, let cached = aarpCache.mac(for: mapped) {
                        return cached
                    }
                }
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return EtherTalkConstants.broadcastMac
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
            if targetNode == localAddress.node && targetNet == localAddress.network {
                let sourceProto = [UInt8(0), UInt8(localAddress.network >> 8), UInt8(localAddress.network & 0xFF), localAddress.node]
                let response = AARPHelper.buildResponse(sourceMac: sourceMac, sourceProto: sourceProto, targetMac: message.sourceMac, targetProto: message.sourceProto)
                let frame = EtherTalkFramer.buildAARPFrame(destination: message.sourceMac, source: sourceMac, payload: response)
                try? device.writeFrame(frame)
            }
        }
    }

    private func macAddress(for interface: String) throws -> MacAddress {
        var ifaddrsPointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrsPointer) == 0, let first = ifaddrsPointer else {
            throw NSError(domain: "AppleTalkCore", code: 3, userInfo: [NSLocalizedDescriptionKey: "Unable to query interfaces"])
        }
        defer { freeifaddrs(ifaddrsPointer) }

        var current = first
        while true {
            let name = String(cString: current.pointee.ifa_name)
            if name == interface,
               let addr = current.pointee.ifa_addr,
               addr.pointee.sa_family == UInt8(AF_LINK) {
                let sdl = addr.withMemoryRebound(to: sockaddr_dl.self, capacity: 1) { $0.pointee }
                let length = Int(sdl.sdl_alen)
                guard length == 6 else {
                    throw NSError(domain: "AppleTalkCore", code: 4, userInfo: [NSLocalizedDescriptionKey: "Invalid MAC length"])
                }
                let addressStart = Int(sdl.sdl_nlen)
                let bytes = withUnsafePointer(to: sdl.sdl_data) { dataPtr -> [UInt8] in
                    let base = UnsafeRawPointer(dataPtr).assumingMemoryBound(to: UInt8.self)
                    return (0..<length).map { index in
                        base[addressStart + index]
                    }
                }
                return MacAddress(bytes: bytes)
            }
            guard let next = current.pointee.ifa_next else { break }
            current = next
        }
        throw NSError(domain: "AppleTalkCore", code: 5, userInfo: [NSLocalizedDescriptionKey: "Interface not found"])
    }
}

