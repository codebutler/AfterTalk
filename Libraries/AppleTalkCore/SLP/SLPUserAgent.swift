// SLPUserAgent.swift
// AppleTalkCore
//
// Client-side SLPv1 (RFC 2165, 224.0.1.22:427) + SLPv2 (RFC 2608, 239.255.255.253:427)
// User Agent (UA) for discovering AFP-over-TCP servers (Mac OS 8.5–9 Personal File Sharing,
// AppleShare IP, Netatalk, AfterTalk) and other SLP services over pure TCP/IP.

#if os(WASI)
import FoundationEssentials
#else
import Foundation
import Dispatch
#endif
import Logging

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// MARK: - Discovered Server Model (WASI-safe)

/// A service endpoint discovered via SLPv1 or SLPv2.
public struct SLPDiscoveredServer: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    /// Human-readable server name (from URL `?NAME=`, `AttrRply`, or host fallback).
    public var name: String
    /// Target hostname or IPv4/IPv6 address.
    public let host: String
    /// Target TCP port (e.g. 548 for AFP, 515 for LPR).
    public let port: UInt16
    /// Raw SLP service URL returned in `SrvRply`.
    public let url: String
    /// Advertised service type (e.g. `"service:afpovertcp"`, `"afp"`, `"service:lpr"`).
    public let serviceType: String
    /// Scope queried when discovering this service (e.g. `"DEFAULT"`).
    public let scope: String
    /// SLP version used by the responding Service Agent.
    public let slpVersion: SLPVersion
    /// Advertised URL lifetime in seconds.
    public let lifetime: UInt16
    /// Responder IP address (from UDP source address).
    public let responderAddress: String
    /// Optional attributes retrieved via `AttrRqst`.
    public var attributes: [SLPAttribute]

    public init(
        id: String? = nil,
        name: String,
        host: String,
        port: UInt16,
        url: String,
        serviceType: String,
        scope: String = SLPConstants.defaultScope,
        slpVersion: SLPVersion,
        lifetime: UInt16 = SLPConstants.defaultLifetime,
        responderAddress: String = "",
        attributes: [SLPAttribute] = []
    ) {
        self.id = id ?? "\(host.lowercased()):\(port)"
        self.name = name
        self.host = host
        self.port = port
        self.url = url
        self.serviceType = serviceType
        self.scope = scope
        self.slpVersion = slpVersion
        self.lifetime = lifetime
        self.responderAddress = responderAddress
        self.attributes = attributes
    }
}

// MARK: - SLPUserAgent (non-WASI)

#if !os(WASI)

private let slpUALogger = Logger(label: "com.codebutler.aftertalk.slp.ua")

/// Client-side SLPv1 + SLPv2 User Agent for multicast and unicast service discovery.
public struct SLPUserAgent: Sendable {
    public let targetPort: UInt16
    public let v1MulticastGroup: String
    public let v2MulticastGroup: String
    /// Optional unicast target host (e.g. `"127.0.0.1"` for tests or direct SA queries).
    /// When nil, queries are sent to the SLPv1 and SLPv2 multicast addresses.
    public let unicastHost: String?
    /// Optional deterministic in-process packet bus for tests.
    private let bus: SLPPacketBus?

    public init(
        targetPort: UInt16 = SLPConstants.port,
        v1MulticastGroup: String = SLPConstants.v1MulticastAddress,
        v2MulticastGroup: String = SLPConstants.v2MulticastAddress,
        unicastHost: String? = nil,
        bus: SLPPacketBus? = nil
    ) {
        self.targetPort = targetPort
        self.v1MulticastGroup = v1MulticastGroup
        self.v2MulticastGroup = v2MulticastGroup
        self.unicastHost = unicastHost
        self.bus = bus
    }

    /// Discover AFP-over-TCP servers via both SLPv2 (`service:afpovertcp`, `afp`)
    /// and SLPv1 (`service:afpovertcp`, `afp`), deduplicating by `(host, port)`.
    public func discoverAFPServers(
        scopes: [String] = [SLPConstants.defaultScope],
        versions: [SLPVersion] = [.v2, .v1],
        timeout: Duration = .seconds(2),
        retries: Int = 2,
        fetchMissingNames: Bool = true
    ) async throws -> [SLPDiscoveredServer] {
        try await discover(
            serviceTypes: [SLPConstants.afpOverTCPServiceType, SLPConstants.afpLegacyServiceType],
            scopes: scopes,
            versions: versions,
            timeout: timeout,
            retries: retries,
            fetchMissingNames: fetchMissingNames,
            afpOnly: true
        )
    }

    /// Discover services matching the given `serviceTypes` across the requested SLP versions.
    public func discover(
        serviceTypes: [String],
        scopes: [String] = [SLPConstants.defaultScope],
        versions: [SLPVersion] = [.v2, .v1],
        predicate: String = "",
        timeout: Duration = .seconds(2),
        retries: Int = 2,
        fetchMissingNames: Bool = false,
        afpOnly: Bool = false
    ) async throws -> [SLPDiscoveredServer] {
        guard !serviceTypes.isEmpty, !versions.isEmpty else { return [] }

        let collectedReplies: [(packet: SLPPacket, responderHost: String, responderPort: UInt16)]
        if let bus {
            collectedReplies = try await executeBusDiscovery(
                bus: bus,
                serviceTypes: serviceTypes,
                scopes: scopes,
                versions: versions,
                predicate: predicate,
                timeout: timeout,
                retries: max(1, retries)
            )
        } else {
            collectedReplies = try await executeUDPDiscovery(
                serviceTypes: serviceTypes,
                scopes: scopes,
                versions: versions,
                predicate: predicate,
                timeout: timeout,
                retries: max(1, retries)
            )
        }

        // Parse & deduplicate replies by (host, port), preferring entries with explicit display names
        // and preferring SLPv2 over SLPv1 when both answer for the same endpoint.
        var byKey: [String: SLPDiscoveredServer] = [:]
        var hasExplicitName = Set<String>()

        for (reply, responderHost, _) in collectedReplies {
            guard case .srvRply(let srvRply) = reply.body, srvRply.errorCode == SLPErrorCode.ok.rawValue else {
                continue
            }
            for entry in srvRply.entries {
                guard let parsed = SLPServiceURL.parse(entry.url) else { continue }
                if afpOnly && !parsed.isAFPOverTCP { continue }
                guard let host = parsed.host, !host.isEmpty else { continue }
                let port = parsed.port > 0 ? parsed.port : (afpOnly ? SLPConstants.defaultAFPPort : 0)
                let key = "\(host.lowercased()):\(port)"
                let explicitName = parsed.name?.trimmingCharacters(in: .whitespacesAndNewlines)
                let displayName = (explicitName?.isEmpty == false) ? explicitName! : host

                let candidate = SLPDiscoveredServer(
                    id: key,
                    name: displayName,
                    host: host,
                    port: port,
                    url: entry.url,
                    serviceType: parsed.serviceType,
                    scope: scopes.first ?? SLPConstants.defaultScope,
                    slpVersion: reply.version,
                    lifetime: entry.lifetime,
                    responderAddress: responderHost
                )

                let candidateHasName = (explicitName?.isEmpty == false)
                if let existing = byKey[key] {
                    let existingHasName = hasExplicitName.contains(key)
                    if candidateHasName && !existingHasName {
                        byKey[key] = candidate
                        hasExplicitName.insert(key)
                    } else if candidateHasName == existingHasName
                                && candidate.slpVersion == .v2 && existing.slpVersion == .v1 {
                        byKey[key] = candidate
                    }
                } else {
                    byKey[key] = candidate
                    if candidateHasName { hasExplicitName.insert(key) }
                }
            }
        }

        // Optionally query `AttrRqst` for any discovered server whose URL lacked `?NAME=...`
        if fetchMissingNames {
            for (key, var server) in byKey where !hasExplicitName.contains(key) && !server.responderAddress.isEmpty {
                if let attrs = try? await queryAttributes(
                    urlOrServiceType: server.url,
                    from: server.responderAddress,
                    port: targetPort,
                    scopes: scopes,
                    version: server.slpVersion,
                    timeout: .milliseconds(500)
                ) {
                    server.attributes = attrs
                    if let attrName = attrs.first(where: {
                        let t = $0.tag.lowercased()
                        return t == "name" || t == "server-name"
                    })?.firstValue, !attrName.isEmpty {
                        server.name = attrName
                    }
                    byKey[key] = server
                }
            }
        }

        return byKey.values.sorted { a, b in
            let cmp = a.name.localizedCaseInsensitiveCompare(b.name)
            if cmp != .orderedSame { return cmp == .orderedAscending }
            return a.id < b.id
        }
    }

    /// Send a `SrvTypeRqst` and return all discovered service type strings.
    public func discoverServiceTypes(
        namingAuthority: SLPNamingAuthority = .all,
        scopes: [String] = [SLPConstants.defaultScope],
        versions: [SLPVersion] = [.v2, .v1],
        timeout: Duration = .seconds(1)
    ) async throws -> [String] {
        var requests: [(packet: SLPPacket, destHost: String, isMulticast: Bool)] = []
        var baseXID = UInt16.random(in: 1...60000)

        for version in versions {
            let isMcast = (unicastHost == nil)
            let dest = unicastHost ?? (version == .v1 ? v1MulticastGroup : v2MulticastGroup)
            let reqScopes = (version == .v1 && scopes == [SLPConstants.defaultScope]) ? [] : scopes
            let pkt = SLPPacket(
                version: version,
                xid: baseXID,
                isMulticast: isMcast,
                body: .srvTypeRqst(SLPSrvTypeRqst(namingAuthority: namingAuthority, scopes: reqScopes))
            )
            baseXID &+= 1
            requests.append((pkt, dest, isMcast))
        }

        let replies = try await sendAndCollect(requests: requests, timeout: timeout)
        var results: [String] = []
        var seen = Set<String>()
        for (pkt, _, _) in replies {
            guard case .srvTypeRply(let rply) = pkt.body, rply.errorCode == SLPErrorCode.ok.rawValue else {
                continue
            }
            for st in rply.serviceTypes {
                if seen.insert(st.lowercased()).inserted {
                    results.append(st)
                }
            }
        }
        return results
    }

    /// Send a unicast `AttrRqst` to a specific Service Agent and return its parsed attributes.
    public func queryAttributes(
        urlOrServiceType: String,
        from host: String,
        port: UInt16? = nil,
        scopes: [String] = [SLPConstants.defaultScope],
        tags: [String] = [],
        version: SLPVersion = .v2,
        timeout: Duration = .seconds(1)
    ) async throws -> [SLPAttribute] {
        let xid = UInt16.random(in: 1...65535)
        let pkt = SLPPacket(
            version: version,
            xid: xid,
            isMulticast: false,
            body: .attrRqst(SLPAttrRqst(
                urlOrServiceType: urlOrServiceType,
                scopes: scopes,
                tags: tags
            ))
        )
        let effectivePort = port ?? targetPort
        let replies = try await sendAndCollect(
            requests: [(pkt, host, false)],
            overridePort: effectivePort,
            timeout: timeout,
            stopOnFirstReply: true
        )
        for (reply, _, _) in replies {
            if case .attrRply(let attrRply) = reply.body, attrRply.errorCode == SLPErrorCode.ok.rawValue {
                return attrRply.attributes
            }
        }
        return []
    }

    // MARK: - Transport Execution (UDP & Bus)

    private func buildSrvRqstBatch(
        serviceTypes: [String],
        scopes: [String],
        versions: [SLPVersion],
        predicate: String,
        prList: [String],
        baseXID: inout UInt16
    ) -> [(packet: SLPPacket, destHost: String, isMulticast: Bool)] {
        var batch: [(SLPPacket, String, Bool)] = []
        let isMcast = (unicastHost == nil)
        for version in versions {
            let dest = unicastHost ?? (version == .v1 ? v1MulticastGroup : v2MulticastGroup)
            for st in serviceTypes {
                let xid = baseXID
                baseXID = baseXID == UInt16.max ? 1 : baseXID + 1
                let req = SLPSrvRqst(
                    prList: prList,
                    serviceType: st,
                    scopes: scopes,
                    predicate: predicate
                )
                let pkt = SLPPacket(
                    version: version,
                    xid: xid,
                    isMulticast: isMcast,
                    body: .srvRqst(req)
                )
                batch.append((pkt, dest, isMcast))
            }
        }
        return batch
    }

    private func executeBusDiscovery(
        bus: SLPPacketBus,
        serviceTypes: [String],
        scopes: [String],
        versions: [SLPVersion],
        predicate: String,
        timeout: Duration,
        retries: Int
    ) async throws -> [(packet: SLPPacket, responderHost: String, responderPort: UInt16)] {
        let localEndpoint = SLPBusEndpoint(host: "127.0.0.1", port: UInt16.random(in: 40000...60000))
        let (subID, stream) = await bus.subscribe(endpoint: localEndpoint)
        defer { Task { await bus.unsubscribe(subID) } }

        let state = ReplyCollector()
        let readerTask = Task {
            for await dgram in stream {
                if let pkt = try? SLPCodec.decode(dgram.data) {
                    state.record(packet: pkt, host: dgram.source.host, port: dgram.source.port)
                }
            }
        }
        defer { readerTask.cancel() }

        let totalNanos = max(10_000_000, timeout.totalNanoseconds)
        let perRetryNanos = totalNanos / Int64(retries)
        var nextXID = UInt16.random(in: 1...50000)

        for attempt in 0..<retries {
            if Task.isCancelled { break }
            let prList = attempt == 0 ? [] : state.responderHosts()
            let batch = buildSrvRqstBatch(
                serviceTypes: serviceTypes,
                scopes: scopes,
                versions: versions,
                predicate: predicate,
                prList: prList,
                baseXID: &nextXID
            )
            for (pkt, destHost, isMcast) in batch {
                state.expect(xid: pkt.xid)
                if let data = try? SLPCodec.encode(pkt) {
                    await bus.send(SLPBusDatagram(
                        data: data,
                        source: localEndpoint,
                        destination: SLPBusEndpoint(host: destHost, port: targetPort),
                        isMulticast: isMcast
                    ))
                }
            }
            try? await Task.sleep(for: .nanoseconds(perRetryNanos))
        }

        return state.matchingReplies()
    }

    private func executeUDPDiscovery(
        serviceTypes: [String],
        scopes: [String],
        versions: [SLPVersion],
        predicate: String,
        timeout: Duration,
        retries: Int
    ) async throws -> [(packet: SLPPacket, responderHost: String, responderPort: UInt16)] {
        let sock = try openEphemeralUDPSocket()
        let state = ReplyCollector()
        let readQueue = DispatchQueue(label: "com.codebutler.aftertalk.slp.ua.rx", qos: .utility)
        let source = DispatchSource.makeReadSource(fileDescriptor: sock, queue: readQueue)
        source.setEventHandler {
            Self.drainUDPReplySocket(sock, into: state)
        }
        source.setCancelHandler {
            _ = close(sock)
        }
        source.resume()
        defer { source.cancel() }

        let totalNanos = max(50_000_000, timeout.totalNanoseconds)
        let perRetryNanos = totalNanos / Int64(retries)
        var nextXID = UInt16.random(in: 1...50000)
        let multicastIfaces = SLPNetworkInterfaceHelper.activeMulticastInterfaceAddresses()

        for attempt in 0..<retries {
            if Task.isCancelled { break }
            let prList = attempt == 0 ? [] : state.responderHosts()
            let batch = buildSrvRqstBatch(
                serviceTypes: serviceTypes,
                scopes: scopes,
                versions: versions,
                predicate: predicate,
                prList: prList,
                baseXID: &nextXID
            )
            for (pkt, destHost, isMcast) in batch {
                state.expect(xid: pkt.xid)
                if let data = try? SLPCodec.encode(pkt) {
                    sendUDP(data, on: sock, host: destHost, port: targetPort, isMulticast: isMcast, multicastIfaces: multicastIfaces)
                }
            }
            try? await Task.sleep(for: .nanoseconds(perRetryNanos))
        }

        return state.matchingReplies()
    }

    private func sendAndCollect(
        requests: [(packet: SLPPacket, destHost: String, isMulticast: Bool)],
        overridePort: UInt16? = nil,
        timeout: Duration,
        stopOnFirstReply: Bool = false
    ) async throws -> [(packet: SLPPacket, responderHost: String, responderPort: UInt16)] {
        let port = overridePort ?? targetPort
        let state = ReplyCollector()
        for (pkt, _, _) in requests { state.expect(xid: pkt.xid) }

        if let bus {
            let localEndpoint = SLPBusEndpoint(host: "127.0.0.1", port: UInt16.random(in: 40000...60000))
            let (subID, stream) = await bus.subscribe(endpoint: localEndpoint)
            defer { Task { await bus.unsubscribe(subID) } }

            let reader = Task {
                for await dgram in stream {
                    if let pkt = try? SLPCodec.decode(dgram.data) {
                        state.record(packet: pkt, host: dgram.source.host, port: dgram.source.port)
                    }
                }
            }
            defer { reader.cancel() }

            for (pkt, destHost, isMcast) in requests {
                if let data = try? SLPCodec.encode(pkt) {
                    await bus.send(SLPBusDatagram(
                        data: data,
                        source: localEndpoint,
                        destination: SLPBusEndpoint(host: destHost, port: port),
                        isMulticast: isMcast
                    ))
                }
            }
            try await waitForReplies(state: state, timeout: timeout, stopOnFirst: stopOnFirstReply)
            return state.matchingReplies()
        }

        let sock = try openEphemeralUDPSocket()
        let readQueue = DispatchQueue(label: "com.codebutler.aftertalk.slp.ua.oneshot", qos: .utility)
        let source = DispatchSource.makeReadSource(fileDescriptor: sock, queue: readQueue)
        source.setEventHandler {
            Self.drainUDPReplySocket(sock, into: state)
        }
        source.setCancelHandler {
            _ = close(sock)
        }
        source.resume()
        defer { source.cancel() }

        let multicastIfaces = SLPNetworkInterfaceHelper.activeMulticastInterfaceAddresses()
        for (pkt, destHost, isMcast) in requests {
            if let data = try? SLPCodec.encode(pkt) {
                sendUDP(data, on: sock, host: destHost, port: port, isMulticast: isMcast, multicastIfaces: multicastIfaces)
            }
        }
        try await waitForReplies(state: state, timeout: timeout, stopOnFirst: stopOnFirstReply)
        return state.matchingReplies()
    }

    private func waitForReplies(state: ReplyCollector, timeout: Duration, stopOnFirst: Bool) async throws {
        if !stopOnFirst {
            try? await Task.sleep(for: timeout)
            return
        }
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline && !Task.isCancelled {
            if !state.matchingReplies().isEmpty {
                return
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    // MARK: - Low-Level UDP Helpers

    private func openEphemeralUDPSocket() throws -> Int32 {
        #if canImport(Darwin)
        let sockFD = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        #elseif canImport(Glibc)
        let sockFD = Glibc.socket(AF_INET, Int32(SOCK_DGRAM.rawValue), Int32(IPPROTO_UDP))
        #endif
        guard sockFD >= 0 else {
            throw SLPAgentError.socketFailed(operation: "socket", errno: errno)
        }

        var ttl: UInt8 = 16
        _ = setsockopt(sockFD, Int32(IPPROTO_IP), IP_MULTICAST_TTL, &ttl, socklen_t(MemoryLayout<UInt8>.size))
        var loop: UInt8 = 1
        _ = setsockopt(sockFD, Int32(IPPROTO_IP), IP_MULTICAST_LOOP, &loop, socklen_t(MemoryLayout<UInt8>.size))

        var bindAddr = sockaddr_in()
        #if canImport(Darwin)
        bindAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        bindAddr.sin_family = sa_family_t(AF_INET)
        bindAddr.sin_port = 0 // ephemeral port
        bindAddr.sin_addr = in_addr(s_addr: INADDR_ANY)

        let bindRes = withUnsafePointer(to: &bindAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                bind(sockFD, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0 else {
            let err = errno
            _ = close(sockFD)
            throw SLPAgentError.socketFailed(operation: "bind(:0)", errno: err)
        }

        let flags = fcntl(sockFD, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(sockFD, F_SETFL, flags | O_NONBLOCK)
        }
        return sockFD
    }

    private func sendUDP(
        _ data: Data,
        on sockFD: Int32,
        host: String,
        port: UInt16,
        isMulticast: Bool,
        multicastIfaces: [in_addr]
    ) {
        var dst = sockaddr_in()
        #if canImport(Darwin)
        dst.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        dst.sin_family = sa_family_t(AF_INET)
        dst.sin_port = port.bigEndian
        guard inet_pton(AF_INET, host, &dst.sin_addr) == 1 else {
            slpUALogger.debug("SLP UA skipping non-IPv4 destination '\(host)'")
            return
        }

        func transmit() {
            data.withUnsafeBytes { rawBuf in
                guard let base = rawBuf.baseAddress else { return }
                _ = withUnsafePointer(to: &dst) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        sendto(sockFD, base, data.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
        }

        if isMulticast && !multicastIfaces.isEmpty {
            // Send multicast query out each active IPv4 interface so multi-homed hosts reach all LANs
            for var ifAddr in multicastIfaces {
                _ = setsockopt(sockFD, Int32(IPPROTO_IP), IP_MULTICAST_IF, &ifAddr, socklen_t(MemoryLayout<in_addr>.size))
                transmit()
            }
        } else {
            transmit()
        }
    }

    private static func drainUDPReplySocket(_ sockFD: Int32, into collector: ReplyCollector) {
        var buf = [UInt8](repeating: 0, count: 4096)
        while true {
            var peer = sockaddr_in()
            var peerLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n: Int = buf.withUnsafeMutableBytes { rawBuf in
                withUnsafeMutablePointer(to: &peer) { peerPtr in
                    peerPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        recvfrom(sockFD, rawBuf.baseAddress, rawBuf.count, 0, sa, &peerLen)
                    }
                }
            }
            if n <= 0 { break }
            let data = Data(buf[0..<n])
            if let pkt = try? SLPCodec.decode(data) {
                let host = SLPNetworkInterfaceHelper.formatIPv4(peer.sin_addr)
                let port = UInt16(bigEndian: peer.sin_port)
                collector.record(packet: pkt, host: host, port: port)
            }
        }
    }
}

private final class ReplyCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var expectedXIDs = Set<UInt16>()
    private var replies: [(packet: SLPPacket, responderHost: String, responderPort: UInt16)] = []
    private var responders = Set<String>()

    func expect(xid: UInt16) {
        lock.withLock { _ = expectedXIDs.insert(xid) }
    }

    func record(packet: SLPPacket, host: String, port: UInt16) {
        lock.withLock {
            guard expectedXIDs.contains(packet.xid) else { return }
            replies.append((packet, host, port))
            if !host.isEmpty {
                responders.insert(host)
            }
        }
    }

    func responderHosts() -> [String] {
        lock.withLock { Array(responders).sorted() }
    }

    func matchingReplies() -> [(packet: SLPPacket, responderHost: String, responderPort: UInt16)] {
        lock.withLock { replies }
    }
}

private extension Duration {
    var totalNanoseconds: Int64 {
        let (secs, attos) = components
        return secs * 1_000_000_000 + attos / 1_000_000_000
    }
}

#endif // !os(WASI)
