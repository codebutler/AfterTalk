import Foundation
import Darwin

public actor AppleTalkUDPTunnelService: AppleTalkDatagramIO {
    private enum AuthState {
        case none
        case challenged
        case authed
    }

    private struct Endpoint: Hashable {
        let address: UInt32
        let port: UInt16
    }

    private struct ClientState {
        var authState: AuthState
        var assignedNode: UInt8
        var cookie: [UInt8]
        var lastSeen: Date
    }

    private let defaultPort: UInt16
    private let stateless: Bool
    private var socketFD: Int32 = -1
    private var boundAddress: UInt32 = 0
    private var localAddress = AppleTalkAddress(network: 0x0001, node: 1, socket: 0)
    private var clientsByEndpoint: [Endpoint: ClientState] = [:]
    private var endpointsByNode: [UInt8: Endpoint] = [:]
    private var busEndpoint: Endpoint?

    public init(defaultPort: UInt16 = 1029, stateless: Bool = true) {
        self.defaultPort = defaultPort
        self.stateless = stateless
    }

    public func open(interface: String, promiscuous: Bool) async throws {
        _ = promiscuous
        if socketFD != -1 {
            Darwin.close(socketFD)
            socketFD = -1
        }

        let (bindAddress, bindPort) = parseBindSpec(interface, defaultPort: defaultPort)
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else {
            throw errnoError("Failed to create UDP socket")
        }

        var yes: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &yes, socklen_t(MemoryLayout<Int32>.size))
        if stateless {
            _ = setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &yes, socklen_t(MemoryLayout<Int32>.size))
        }
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)

        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_port = hostToNetworkShort(bindPort)
        let bindAddrValue = ipv4Address(bindAddress) ?? in_addr(s_addr: INADDR_ANY)
        addr.sin_addr = bindAddrValue
        var bindAddr = addr
        let bindResult = withUnsafePointer(to: &bindAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            Darwin.close(fd)
            throw errnoError("Failed to bind UDP socket")
        }

        socketFD = fd
        boundAddress = bindAddrValue.s_addr
        if stateless {
            busEndpoint = Endpoint(address: 0xFFFF_FFFF, port: bindPort)
            // TODO (multicast): Allow selecting and joining a multicast group
            // (e.g., 239.x.y.z) for the UDP bus. This needs IP_ADD_MEMBERSHIP,
            // TTL configuration, and a config surface to pick the group.
        }
        if debugAppleTalkTraffic {
            print("AppleTalk: UDP tunnel bound to \(bindAddress):\(bindPort)")
        }
    }

    public func close() async {
        if socketFD != -1 {
            Darwin.close(socketFD)
            socketFD = -1
        }
        clientsByEndpoint.removeAll()
        endpointsByNode.removeAll()
    }

    public func setLocalAddress(network: UInt16, node: UInt8) async throws {
        let resolvedNetwork: UInt16 = network == 0 ? 0x0001 : network
        let resolvedNode: UInt8 = node == 0 ? 1 : node
        localAddress = AppleTalkAddress(network: resolvedNetwork, node: resolvedNode, socket: 0)
    }

    public func sendDDP(
        destination: AppleTalkAddress,
        sourceSocket: UInt8,
        protocolType: UInt8,
        payload: Data
    ) async throws {
        let ddpSource = AppleTalkAddress(network: localAddress.network, node: localAddress.node, socket: sourceSocket)
        let ddp = DDPHelper.buildShortHeader(
            destination: destination,
            source: ddpSource,
            protocolType: protocolType,
            payload: payload
        )
        let lapType: UInt8 = 1
        var packet = Data()
        // 4-byte header (matches ClassicShare UDP driver format)
        packet.append(0) // status
        packet.append(UInt8(AppleTalkUDPConstants.protocolData)) // command
        packet.append(lapType) // LAP type
        packet.append(destination.node) // dest node

        // RHA (5 bytes): dest, src, lapType, lengthHi, lengthLo
        let length = UInt16(ddp.count)
        packet.append(destination.node)
        packet.append(localAddress.node)
        packet.append(lapType)
        packet.append(UInt8((length >> 8) & 0xFF))
        packet.append(UInt8(length & 0xFF))
        packet.append(ddp)

        let targets = stateless ? targetEndpointsStateless() : targetEndpoints(for: destination.node)
        for endpoint in targets {
            try sendPacket(packet, to: endpoint)
        }
    }

    public func readDDP() async throws -> AppleTalkDatagram? {
        guard socketFD != -1 else {
            throw NSError(domain: "AppleTalkCore", code: 20, userInfo: [NSLocalizedDescriptionKey: "UDP tunnel socket not open"])
        }

        var addr = sockaddr_in()
        var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        var buffer = [UInt8](repeating: 0, count: 2048)
        let bytesRead = withUnsafeMutablePointer(to: &addr) { addrPtr in
            addrPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                recvfrom(socketFD, &buffer, buffer.count, 0, sockPtr, &addrLen)
            }
        }

        if bytesRead < 0 {
            if errno == EAGAIN || errno == EWOULDBLOCK {
                return nil
            }
            throw errnoError("UDP recvfrom failed")
        }
        if bytesRead == 0 {
            return nil
        }

        let endpoint = Endpoint(address: networkToHostLong(addr.sin_addr.s_addr), port: networkToHostShort(addr.sin_port))
        let packet = Data(buffer.prefix(bytesRead))
        // Skip our own broadcast packets
        if endpoint.address == networkToHostLong(boundAddress) ||
           (boundAddress == in_addr_t(INADDR_ANY) && isLocalAddress(endpoint.address)) {
            return nil
        }
        if debugAppleTalkTraffic {
            let addrStr = formatIPAddress(endpoint.address)
            let hexDump = packet.prefix(32).map { String(format: "%02x", $0) }.joined(separator: " ")
            print("UDP RX: \(bytesRead) bytes from \(addrStr):\(endpoint.port)")
            print("        \(hexDump)")
        }
        return try handlePacket(packet, from: endpoint)
    }

    private func handlePacket(_ packet: Data, from endpoint: Endpoint) throws -> AppleTalkDatagram? {
        guard packet.count >= 2 else {
            if debugAppleTalkTraffic {
                print("        PARSE: packet too short (\(packet.count) bytes)")
            }
            return nil
        }
        let status = packet[0]
        let command = packet[1]
        let now = Date()

        if debugAppleTalkTraffic {
            let cmdName: String
            switch command {
            case AppleTalkUDPConstants.protocolENQ: cmdName = "ENQ"
            case AppleTalkUDPConstants.protocolData: cmdName = "DATA"
            case AppleTalkUDPConstants.protocolLogoff: cmdName = "LOGOFF"
            case AppleTalkUDPConstants.protocolKeepalive: cmdName = "KEEPALIVE"
            case AppleTalkUDPConstants.protocolAuth: cmdName = "AUTH"
            default: cmdName = "UNKNOWN(\(command))"
            }
            print("        PARSE: status=\(status) cmd=\(cmdName)")
        }

        switch command {
        case AppleTalkUDPConstants.protocolAuth:
            if stateless { return nil }
            return handleAuth(packet, endpoint: endpoint, now: now)
        case AppleTalkUDPConstants.protocolKeepalive:
            if !stateless {
                updateClient(endpoint: endpoint, now: now)
            }
            return nil
        case AppleTalkUDPConstants.protocolLogoff:
            if !stateless {
                removeClient(endpoint: endpoint)
            }
            return nil
        case AppleTalkUDPConstants.protocolENQ:
            if !stateless {
                try handleENQ(endpoint: endpoint)
            }
            return nil
        case AppleTalkUDPConstants.protocolData:
            return try handleData(packet, endpoint: endpoint, now: now)
        default:
            return nil
        }
    }

    private func handleAuth(_ packet: Data, endpoint: Endpoint, now: Date) -> AppleTalkDatagram? {
        let existing = clientsByEndpoint[endpoint]
        switch existing?.authState ?? .none {
        case .none:
            let node = assignedNode(for: endpoint)
            let cookie = randomCookie()
            clientsByEndpoint[endpoint] = ClientState(authState: .challenged, assignedNode: node, cookie: cookie, lastSeen: now)
            endpointsByNode[node] = endpoint

            var response = Data()
            response.append(0)
            response.append(UInt8(AppleTalkUDPConstants.protocolAuth))
            response.append(0)
            response.append(node)
            response.append(contentsOf: cookie)
            try? sendPacket(response, to: endpoint)
        case .challenged:
            clientsByEndpoint[endpoint]?.authState = .authed
            clientsByEndpoint[endpoint]?.lastSeen = now
            try? sendPacket(Data([0]), to: endpoint)
        case .authed:
            clientsByEndpoint[endpoint]?.lastSeen = now
            try? sendPacket(Data([0]), to: endpoint)
        }
        return nil
    }

    private func handleENQ(endpoint: Endpoint) throws {
        let node = assignedNode(for: endpoint)
        var response = Data()
        response.append(0)
        response.append(UInt8(AppleTalkUDPConstants.protocolENQ))
        response.append(0)
        response.append(node)
        try sendPacket(response, to: endpoint)
    }

    private func handleData(_ packet: Data, endpoint: Endpoint, now: Date) throws -> AppleTalkDatagram? {
        // 4-byte header + 5-byte RHA minimum
        guard packet.count >= AppleTalkUDPConstants.headerLength + 5 else {
            if debugAppleTalkTraffic {
                print("        DATA: too short for RHA (\(packet.count) bytes, need \(AppleTalkUDPConstants.headerLength + 5))")
            }
            return nil
        }
        if stateless, boundAddress != in_addr_t(INADDR_ANY), endpoint.address == networkToHostLong(boundAddress) {
            return nil
        }
        if !stateless {
            guard let client = clientsByEndpoint[endpoint], client.authState == .authed else {
                return nil
            }
        }
        // RHA starts right after 4-byte header
        let rhaOffset = AppleTalkUDPConstants.headerLength
        let destNode = packet[rhaOffset]
        let srcNode = packet[rhaOffset + 1]
        let lapType = packet[rhaOffset + 2]

        let rhaSize = UInt16(packet[rhaOffset + 3]) << 8 | UInt16(packet[rhaOffset + 4])
        let ddpStart = rhaOffset + 5
        let ddpEnd = min(packet.count, ddpStart + Int(rhaSize == 0 ? UInt16(packet.count - ddpStart) : rhaSize))

        if debugAppleTalkTraffic {
            print("        RHA: destNode=\(destNode) srcNode=\(srcNode) lapType=\(lapType) size=\(rhaSize)")
            print("        DDP: offset=\(ddpStart) end=\(ddpEnd) len=\(ddpEnd - ddpStart)")
        }

        guard ddpStart < ddpEnd else {
            if debugAppleTalkTraffic {
                print("        DATA: invalid DDP bounds")
            }
            return nil
        }
        let ddpPayload = packet.subdata(in: ddpStart..<ddpEnd)

        if !stateless {
            clientsByEndpoint[endpoint]?.lastSeen = now
            clientsByEndpoint[endpoint]?.assignedNode = srcNode
            endpointsByNode[srcNode] = endpoint
        }

        // Try parsing as-is first (includes DDP length field)
        var ddp = DDPHelper.parse(ddpPayload)

        // If that fails, try Classic Mac format where DDP length is omitted
        // (length is in RHA, DDP data starts with dst socket, src socket, type)
        if ddp == nil && ddpPayload.count >= 3 {
            // Reconstruct DDP with length field from RHA
            let ddpLen = UInt16(ddpPayload.count + 2)  // +2 for length field we're adding
            var reconstructed = Data()
            reconstructed.append(UInt8((ddpLen >> 8) & 0xFF))
            reconstructed.append(UInt8(ddpLen & 0xFF))
            reconstructed.append(ddpPayload)
            ddp = DDPHelper.parse(reconstructed)
            if debugAppleTalkTraffic && ddp != nil {
                print("        DDP: reconstructed with length=\(ddpLen) (Classic Mac format)")
            }
        }

        guard let ddp else {
            if debugAppleTalkTraffic {
                let ddpHex = ddpPayload.prefix(16).map { String(format: "%02x", $0) }.joined(separator: " ")
                print("        DDP PARSE FAILED: \(ddpHex)")
            }
            return nil
        }

        if debugAppleTalkTraffic {
            print("        DDP: src=\(ddp.source.network).\(ddp.source.node):\(ddp.source.socket) dst=\(ddp.destination.network).\(ddp.destination.node):\(ddp.destination.socket) type=\(ddp.protocolType) payload=\(ddp.payload.count)b")
        }
        let source = AppleTalkAddress(network: localAddress.network, node: srcNode, socket: ddp.source.socket)
        let destination = AppleTalkAddress(network: localAddress.network, node: destNode, socket: ddp.destination.socket)
        return AppleTalkDatagram(
            sourceNet: source.network,
            sourceNode: source.node,
            sourceSocket: source.socket,
            destinationNet: destination.network,
            destinationNode: destination.node,
            destinationSocket: destination.socket,
            protocolType: ddp.protocolType,
            payload: ddp.payload
        )
    }

    private func assignedNode(for endpoint: Endpoint) -> UInt8 {
        if let existing = clientsByEndpoint[endpoint]?.assignedNode {
            return existing
        }
        var candidate: UInt8 = 2
        while endpointsByNode[candidate] != nil || candidate == localAddress.node {
            candidate &+= 1
            if candidate == 0 || candidate == 0xFF {
                candidate = 2
            }
        }
        return candidate
    }

    private func updateClient(endpoint: Endpoint, now: Date) {
        if var client = clientsByEndpoint[endpoint] {
            client.lastSeen = now
            clientsByEndpoint[endpoint] = client
        }
    }

    private func removeClient(endpoint: Endpoint) {
        if let client = clientsByEndpoint.removeValue(forKey: endpoint) {
            endpointsByNode.removeValue(forKey: client.assignedNode)
        }
    }


    private func targetEndpointsStateless() -> [Endpoint] {
        if let busEndpoint {
            return [busEndpoint]
        }
        return []
    }

    private func targetEndpoints(for destinationNode: UInt8) -> [Endpoint] {
        if destinationNode == 0xFF {
            return clientsByEndpoint
                .filter { $0.value.authState == .authed }
                .map { $0.key }
        }
        if let endpoint = endpointsByNode[destinationNode],
           let client = clientsByEndpoint[endpoint],
           client.authState == .authed {
            return [endpoint]
        }
        return []
    }

    private func sendPacket(_ packet: Data, to endpoint: Endpoint) throws {
        guard socketFD != -1 else {
            throw NSError(domain: "AppleTalkCore", code: 21, userInfo: [NSLocalizedDescriptionKey: "UDP tunnel socket not open"])
        }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_port = hostToNetworkShort(endpoint.port)
        addr.sin_addr = in_addr(s_addr: hostToNetworkLong(endpoint.address))
        var target = addr
        let result = packet.withUnsafeBytes { ptr in
            withUnsafePointer(to: &target) { addrPtr in
                addrPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    sendto(socketFD, ptr.baseAddress, packet.count, 0, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        if result < 0 {
            throw errnoError("UDP sendto failed")
        }
        if debugAppleTalkTraffic {
            let addrStr = formatIPAddress(endpoint.address)
            let hexDump = packet.prefix(32).map { String(format: "%02x", $0) }.joined(separator: " ")
            print("UDP TX: \(packet.count) bytes to \(addrStr):\(endpoint.port)")
            print("        \(hexDump)")
        }
    }

    private func parseBindSpec(_ spec: String, defaultPort: UInt16) -> (String, UInt16) {
        let trimmed = spec.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return ("0.0.0.0", defaultPort)
        }
        if let lastColon = trimmed.lastIndex(of: ":") {
            let host = String(trimmed[..<lastColon])
            let portString = String(trimmed[trimmed.index(after: lastColon)...])
            if let port = UInt16(portString), !host.isEmpty {
                return (host, port)
            }
        }
        return (trimmed, defaultPort)
    }

    private func ipv4Address(_ value: String) -> in_addr? {
        var addr = in_addr()
        if value.isEmpty {
            return nil
        }
        let result = value.withCString { cString in
            inet_pton(AF_INET, cString, &addr)
        }
        return result == 1 ? addr : nil
    }

    private func randomCookie() -> [UInt8] {
        (0..<AppleTalkUDPConstants.authCookieLength).map { _ in UInt8.random(in: 0...255) }
    }

    private func errnoError(_ message: String) -> NSError {
        NSError(domain: "AppleTalkCore", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "\(message): \(String(cString: strerror(errno)))"])
    }

    private func hostToNetworkShort(_ value: UInt16) -> UInt16 {
        value.bigEndian
    }

    private func hostToNetworkLong(_ value: UInt32) -> UInt32 {
        value.bigEndian
    }

    private func networkToHostShort(_ value: UInt16) -> UInt16 {
        UInt16(bigEndian: value)
    }

    private func networkToHostLong(_ value: UInt32) -> UInt32 {
        UInt32(bigEndian: value)
    }

    private func formatIPAddress(_ addr: UInt32) -> String {
        let b0 = (addr >> 24) & 0xFF
        let b1 = (addr >> 16) & 0xFF
        let b2 = (addr >> 8) & 0xFF
        let b3 = addr & 0xFF
        return "\(b0).\(b1).\(b2).\(b3)"
    }

    private func isLocalAddress(_ addr: UInt32) -> Bool {
        // Check if address matches any local interface
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0 else { return false }
        defer { freeifaddrs(ifaddr) }

        var ptr = ifaddr
        while let ifa = ptr {
            if ifa.pointee.ifa_addr?.pointee.sa_family == sa_family_t(AF_INET) {
                let sockaddr = ifa.pointee.ifa_addr!.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                let localAddr = networkToHostLong(sockaddr.sin_addr.s_addr)
                if localAddr == addr {
                    return true
                }
            }
            ptr = ifa.pointee.ifa_next
        }
        return false
    }
}

private enum AppleTalkUDPConstants {
    static let headerLength = 4  // Simplified: status, command, lapType, destNode
    static let authCookieLength = 8  // Only used for non-stateless auth handshake
    static let protocolENQ: UInt8 = 1
    static let protocolData: UInt8 = 2
    static let protocolLogoff: UInt8 = 3
    static let protocolKeepalive: UInt8 = 4
    static let protocolAuth: UInt8 = 5
}
