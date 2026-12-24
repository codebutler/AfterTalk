#if !os(WASI)
import Foundation
import Logging

#if os(macOS)
import Darwin
#elseif os(Linux)
import Glibc
#endif
import Utilities

public actor AppleTalkUDPTunnelService: AppleTalkDatagramIO {
    /// Packets are traced up to the end of the ATP header (LLAP 3 + long
    /// DDP 13 + ATP 8): what follows may be an AFP command block carrying a
    /// password.
    static let loggedHeaderBytes = 24
    private let logger = Logger(label: "com.codebutler.aftertalk.udp")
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
    private let clientIdleTimeout: TimeInterval = 300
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

    /// Returns true if `spec` is an IPv4 UDP tunnel bind specification of the form
    /// `"<ipv4>:<port>"` (with a valid IPv4 address and non-zero port), distinguishing
    /// it from EtherTalk interface names like `"en0"`, `"vmenet0"`, or `"en0:en1"`.
    public static func isBindSpec(_ spec: String) -> Bool {
        let trimmed = spec.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let lastColon = trimmed.lastIndex(of: ":") else {
            return false
        }
        let host = String(trimmed[..<lastColon])
        let portString = String(trimmed[trimmed.index(after: lastColon)...])
        guard !host.isEmpty,
              let port = UInt16(portString),
              port > 0 else {
            return false
        }
        var addr = in_addr()
        return host.withCString { inet_pton(AF_INET, $0, &addr) == 1 }
    }

    deinit {
        if socketFD != -1 {
            platformClose(socketFD)
        }
    }

    public func open(interface: String, promiscuous: Bool) async throws {
        _ = promiscuous
        if socketFD != -1 {
            platformClose(socketFD)
            socketFD = -1
        }

        let (bindAddress, bindPort) = parseBindSpec(interface, defaultPort: defaultPort)
        let bindAddrValue: in_addr
        if bindAddress == "0.0.0.0" || bindAddress.isEmpty {
            bindAddrValue = in_addr(s_addr: INADDR_ANY)
        } else if let parsedAddr = ipv4Address(bindAddress) {
            bindAddrValue = parsedAddr
        } else {
            throw NSError(
                domain: "AppleTalkCore",
                code: Int(EINVAL),
                userInfo: [NSLocalizedDescriptionKey: "Invalid IPv4 bind address: \(bindAddress)"]
            )
        }

        #if os(Linux)
        let fd = socket(AF_INET, Int32(SOCK_DGRAM.rawValue), Int32(IPPROTO_UDP))
        #else
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        #endif
        guard fd >= 0 else {
            let err = errno
            throw errnoError("Failed to create UDP socket", code: err)
        }

        var yes: Int32 = 1
        if setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size)) < 0 {
            logger.warning("SO_REUSEADDR failed: errno=\(errno)")
        }
        if setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &yes, socklen_t(MemoryLayout<Int32>.size)) < 0 {
            logger.warning("SO_REUSEPORT failed: errno=\(errno)")
        }
        if stateless {
            if setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &yes, socklen_t(MemoryLayout<Int32>.size)) < 0 {
                let err = errno
                platformClose(fd)
                throw errnoError("Failed to enable SO_BROADCAST on UDP socket", code: err)
            }
        }
        let flags = fcntl(fd, F_GETFL, 0)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) >= 0 else {
            let err = errno
            platformClose(fd)
            throw errnoError("Failed to set O_NONBLOCK on UDP socket", code: err)
        }

        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        #if os(macOS)
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        addr.sin_port = hostToNetworkShort(bindPort)
        addr.sin_addr = bindAddrValue
        var bindAddr = addr
        let bindResult = withUnsafePointer(to: &bindAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            let err = errno
            platformClose(fd)
            throw errnoError("Failed to bind UDP socket", code: err)
        }

        socketFD = fd
        boundAddress = bindAddrValue.s_addr
        if stateless {
            busEndpoint = Endpoint(address: 0xFFFF_FFFF, port: bindPort)
            // TODO (multicast): Allow selecting and joining a multicast group
            // (e.g., 239.x.y.z) for the UDP bus. This needs IP_ADD_MEMBERSHIP,
            // TTL configuration, and a config surface to pick the group.
        }
        logger.debug("UDP tunnel bound to \(bindAddress):\(bindPort)")
    }

    public func close() async {
        if socketFD != -1 {
            platformClose(socketFD)
            socketFD = -1
        }
        clientsByEndpoint.removeAll()
        endpointsByNode.removeAll()
    }

    public func setLocalAddress(network: UInt16, node: UInt8) async throws {
        // Keep network 0 as-is for UDP tunnel (matches Classic Mac on network 0)
        let resolvedNode: UInt8 = node == 0 ? 1 : node
        localAddress = AppleTalkAddress(network: network, node: resolvedNode, socket: 0)
    }

    public func sendDDP(
        destination: AppleTalkAddress,
        sourceSocket: UInt8,
        protocolType: UInt8,
        payload: Data
    ) async throws {
        let ddpSource = AppleTalkAddress(network: localAddress.network, node: localAddress.node, socket: sourceSocket)
        let useLongHeader = destination.network != 0 || localAddress.network != 0
        let ddp: Data
        let lapType: UInt8
        if useLongHeader {
            ddp = DDPHelper.buildLongHeader(
                destination: destination,
                source: ddpSource,
                protocolType: protocolType,
                payload: payload
            )
            lapType = 2 // LAP type 2 = long DDP header
        } else {
            ddp = DDPHelper.buildShortHeader(
                destination: destination,
                source: ddpSource,
                protocolType: protocolType,
                payload: payload
            )
            lapType = 1 // LAP type 1 = short DDP header
        }
        var packet = Data()
        // 4-byte header (matches AfterTalk UDP driver format)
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

    public func sendDDPBatch(
        destination: AppleTalkAddress,
        sourceSocket: UInt8,
        protocolType: UInt8,
        payloads: [Data]
    ) async throws {
        // For UDP tunnel, just call sendDDP for each payload
        // (less benefit from batching since there's no actor contention with BPF)
        for payload in payloads {
            try await sendDDP(
                destination: destination,
                sourceSocket: sourceSocket,
                protocolType: protocolType,
                payload: payload
            )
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
            let err = errno
            if err == EAGAIN || err == EWOULDBLOCK {
                return nil
            }
            logger.error("recvfrom error: \(err) \(String(cString: strerror(err)))")
            throw errnoError("UDP recvfrom failed", code: err)
        }
        if bytesRead == 0 {
            logger.trace("recvfrom returned 0 bytes")
            return nil
        }

        let endpoint = Endpoint(address: networkToHostLong(addr.sin_addr.s_addr), port: networkToHostShort(addr.sin_port))
        let packet = Data(buffer.prefix(bytesRead))
        // Skip packets sent from the bound address (avoid loopback)
        if boundAddress != in_addr_t(INADDR_ANY),
           endpoint.address == networkToHostLong(boundAddress) {
            logger.trace("filtering own packet (boundAddr=\(formatIPAddress(networkToHostLong(boundAddress))))")
            return nil
        }
        let addrStr = formatIPAddress(endpoint.address)
        logger.debug("RX: \(bytesRead) bytes from \(addrStr):\(endpoint.port)")
        logger.trace("RX: \(packet.prefix(Self.loggedHeaderBytes).hex(separator: " ", uppercase: false))")
        return try handlePacket(packet, from: endpoint)
    }

    private func handlePacket(_ packet: Data, from endpoint: Endpoint) throws -> AppleTalkDatagram? {
        guard packet.count >= 2 else {
            logger.trace("PARSE: packet too short (\(packet.count) bytes)")
            return nil
        }
        let base = packet.startIndex
        let status = packet[base]
        let command = packet[base + 1]
        let now = Date()

        let cmdName: String
        switch command {
        case AppleTalkUDPConstants.protocolENQ: cmdName = "ENQ"
        case AppleTalkUDPConstants.protocolData: cmdName = "DATA"
        case AppleTalkUDPConstants.protocolLogoff: cmdName = "LOGOFF"
        case AppleTalkUDPConstants.protocolKeepalive: cmdName = "KEEPALIVE"
        case AppleTalkUDPConstants.protocolAuth: cmdName = "AUTH"
        default: cmdName = "UNKNOWN(\(command))"
        }
        logger.trace("PARSE: status=\(status) cmd=\(cmdName)")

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
                try handleENQ(endpoint: endpoint, now: now)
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
            guard let node = assignedNode(for: endpoint, now: now) else {
                logger.warning("UDP tunnel node pool exhausted; rejecting auth from \(formatIPAddress(endpoint.address))")
                try? sendPacket(Data([1]), to: endpoint)
                return nil
            }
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
            guard let client = existing else { return nil }
            let cookieStart = packet.startIndex + AppleTalkUDPConstants.headerLength
            let cookieEnd = cookieStart + AppleTalkUDPConstants.authCookieLength
            guard packet.count >= AppleTalkUDPConstants.headerLength + AppleTalkUDPConstants.authCookieLength else {
                logger.warning("UDP tunnel auth challenge response too short from \(formatIPAddress(endpoint.address))")
                try? sendPacket(Data([1]), to: endpoint)
                return nil
            }
            let providedCookie = Array(packet[cookieStart..<cookieEnd])
            guard constantTimeEquals(providedCookie, client.cookie) else {
                logger.warning("UDP tunnel auth cookie mismatch from \(formatIPAddress(endpoint.address))")
                removeClient(endpoint: endpoint)
                try? sendPacket(Data([1]), to: endpoint)
                return nil
            }
            clientsByEndpoint[endpoint]?.authState = .authed
            clientsByEndpoint[endpoint]?.lastSeen = now
            try? sendPacket(Data([0]), to: endpoint)
        case .authed:
            clientsByEndpoint[endpoint]?.lastSeen = now
            try? sendPacket(Data([0]), to: endpoint)
        }
        return nil
    }

    private func handleENQ(endpoint: Endpoint, now: Date) throws {
        guard let node = assignedNode(for: endpoint, now: now) else {
            logger.warning("UDP tunnel node pool exhausted; ignoring ENQ from \(formatIPAddress(endpoint.address))")
            return
        }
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
            logger.trace("DATA: too short for RHA (\(packet.count) bytes, need \(AppleTalkUDPConstants.headerLength + 5))")
            return nil
        }
        if stateless, boundAddress != in_addr_t(INADDR_ANY), endpoint.address == networkToHostLong(boundAddress) {
            logger.trace("DATA: drop packet from bound address \(formatIPAddress(endpoint.address))")
            return nil
        }
        var authenticatedClient: ClientState?
        if !stateless {
            guard let client = clientsByEndpoint[endpoint], client.authState == .authed else {
                logger.trace("DATA: drop packet from unauthenticated endpoint \(formatIPAddress(endpoint.address))")
                return nil
            }
            authenticatedClient = client
        }
        // RHA starts right after 4-byte header (slice-safe)
        let base = packet.startIndex
        let rhaOffset = AppleTalkUDPConstants.headerLength
        let destNode = packet[base + rhaOffset]
        let srcNode = packet[base + rhaOffset + 1]
        let lapType = packet[base + rhaOffset + 2]

        // In stateful mode, reject spoofed source nodes to prevent hijacking other clients' node IDs
        if let client = authenticatedClient {
            guard srcNode == client.assignedNode else {
                logger.warning("DATA: drop spoofed srcNode=\(srcNode) from endpoint assigned node=\(client.assignedNode)")
                return nil
            }
            clientsByEndpoint[endpoint]?.lastSeen = now
        }

        let rhaSize = UInt16(packet[base + rhaOffset + 3]) << 8 | UInt16(packet[base + rhaOffset + 4])
        let ddpStart = rhaOffset + 5
        let ddpEnd = min(packet.count, ddpStart + Int(rhaSize))

        logger.trace("RHA: destNode=\(destNode) srcNode=\(srcNode) lapType=\(lapType) size=\(rhaSize)")
        logger.trace("DDP: offset=\(ddpStart) end=\(ddpEnd) len=\(ddpEnd - ddpStart)")
        if ddpStart + Int(rhaSize) > packet.count {
            logger.trace("DATA: RHA length exceeds packet (\(ddpStart + Int(rhaSize)) > \(packet.count))")
        }

        guard ddpStart < ddpEnd else {
            logger.trace("DATA: invalid DDP bounds")
            return nil
        }
        let ddpPayload = Data(packet[(base + ddpStart)..<(base + ddpEnd)])

        guard let ddp = DDPHelper.parse(ddpPayload, lapType: lapType) else {
            let ddpHex = ddpPayload.prefix(16).hex(separator: " ", uppercase: false)
            logger.trace("DDP PARSE FAILED: \(ddpHex)")
            return nil
        }

        logger.trace("DDP: src=\(ddp.source.network).\(ddp.source.node):\(ddp.source.socket) dst=\(ddp.destination.network).\(ddp.destination.node):\(ddp.destination.socket) type=\(ddp.protocolType) payload=\(ddp.payload.count)b")
        // Preserve Long DDP network/node addresses when lapType == 2; use RHA node + local network for Short DDP
        let source: AppleTalkAddress
        let destination: AppleTalkAddress
        if lapType == 2 {
            source = ddp.source
            destination = ddp.destination
        } else {
            source = AppleTalkAddress(network: localAddress.network, node: srcNode, socket: ddp.source.socket)
            destination = AppleTalkAddress(network: localAddress.network, node: destNode, socket: ddp.destination.socket)
        }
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

    private func assignedNode(for endpoint: Endpoint, now: Date) -> UInt8? {
        if let existing = clientsByEndpoint[endpoint]?.assignedNode {
            return existing
        }
        // Evict stale clients before scanning so abandoned nodes are reclaimed
        pruneStaleClients(now: now)

        var candidate: UInt8 = 2
        for _ in 0..<253 {
            if candidate != 0 && candidate != 0xFF && candidate != localAddress.node && endpointsByNode[candidate] == nil {
                return candidate
            }
            candidate &+= 1
            if candidate == 0 || candidate == 0xFF {
                candidate = 2
            }
        }
        return nil
    }

    private func pruneStaleClients(now: Date) {
        let staleEndpoints = clientsByEndpoint.compactMap { (endpoint, state) -> Endpoint? in
            now.timeIntervalSince(state.lastSeen) > clientIdleTimeout ? endpoint : nil
        }
        for endpoint in staleEndpoints {
            removeClient(endpoint: endpoint)
        }
    }

    private func constantTimeEquals(_ lhs: [UInt8], _ rhs: [UInt8]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<lhs.count {
            diff |= lhs[i] ^ rhs[i]
        }
        return diff == 0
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
        #if os(macOS)
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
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
            let err = errno
            throw errnoError("UDP sendto failed", code: err)
        }
        let addrStr = formatIPAddress(endpoint.address)
        logger.debug("TX: \(packet.count) bytes to \(addrStr):\(endpoint.port)")
        logger.trace("TX: \(packet.prefix(Self.loggedHeaderBytes).hex(separator: " ", uppercase: false))")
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

    private func errnoError(_ message: String, code: Int32 = errno) -> NSError {
        NSError(domain: "AppleTalkCore", code: Int(code), userInfo: [NSLocalizedDescriptionKey: "\(message): \(String(cString: strerror(code)))"])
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

// Platform-specific close function
@discardableResult
private func platformClose(_ fd: Int32) -> Int32 {
    #if os(macOS)
    return Darwin.close(fd)
    #elseif os(Linux)
    return Glibc.close(fd)
    #endif
}
#endif // !os(WASI)
