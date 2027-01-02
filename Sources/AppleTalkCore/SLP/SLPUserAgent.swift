// SLPUserAgent.swift
// AppleTalkCore
//
// Client-side SLPv1 (RFC 2165, 224.0.1.22:427) + SLPv2 (RFC 2608, 239.255.255.253:427)
// User Agent (UA) for discovering AFP-over-TCP servers (Mac OS 8.5–9 Personal File Sharing,
// AppleShare IP, Netatalk 2.x, AfterTalk) and other SLP services over pure TCP/IP.

#if os(WASI)
import FoundationEssentials
#else
import Foundation
import Dispatch
#endif
import Logging
import Utilities

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// MARK: - Discovered Server Model (WASI-Safe)

/// A TCP/IP service endpoint discovered via SLPv1 (RFC 2165) or SLPv2 (RFC 2608).
public struct SLPDiscoveredServer: Identifiable, Equatable, Hashable, Sendable {
    /// Stable deduplication key formatted as `"\(host.lowercased()):\(port)"`.
    public let id: String
    /// Human-readable server name (extracted from URL `?NAME=`, unicast `AttrRply`, or host fallback).
    public var name: String
    /// Target hostname or IPv4/IPv6 address parsed from the SLP service URL.
    public let host: String
    /// Target TCP port (e.g. `548` for AFP over TCP, `515` for LPR).
    public let port: UInt16
    /// Raw SLP service URL string returned in `SrvRply`.
    public let url: String
    /// Advertised service type prefix (e.g. `"service:afpovertcp"`, `"afp"`, `"service:lpr"`).
    public let serviceType: String
    /// Scope queried when discovering this service (e.g. `"DEFAULT"`).
    public let scope: String
    /// Protocol version used by the responding Service Agent (`.v1` or `.v2`).
    public let slpVersion: SLPVersion
    /// Advertised URL cache lifetime in seconds (RFC 2165 §4.4, RFC 2608 §4.3).
    public let lifetime: UInt16
    /// IPv4 address of the SA that sent the `SrvRply` (used for follow-up unicast `AttrRqst` queries).
    public let responderAddress: String
    /// Optional attributes retrieved via follow-up `AttrRqst` (`AttrRply`).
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

/// Client-side SLPv1 (RFC 2165) and SLPv2 (RFC 2608) User Agent (UA) for multicast and unicast discovery.
///
/// Opens an ephemeral UDP socket (requiring zero root privileges), transmits multicast `SrvRqst`
/// packets out every active IPv4 multicast interface to both `224.0.1.22:427` (SLPv1) and
/// `239.255.255.253:427` (SLPv2) with `PRList` convergence across retries (RFC 2608 §6.3, RFC 2165 §21.2),
/// collects unicast `SrvRply` datagrams matching the transmitted XIDs, and optionally sends a unicast
/// `AttrRqst` to enrich servers whose service URL omitted `?NAME=`.
public struct SLPUserAgent: Sendable {
    /// Servers listed at most, and names asked for at once.
    private static let maxServers = 1_024
    private static let maxConcurrentNameQueries = 16

    /// Destination UDP port for SLP requests (defaults to `427`, RFC 2165 §23, RFC 2608 §6.1).
    public let targetPort: UInt16
    /// SLPv1 multicast group address (defaults to `224.0.1.22`, RFC 2165 §23).
    public let v1MulticastGroup: String
    /// SLPv2 multicast group address (defaults to `239.255.255.253`, RFC 2608 §6.1).
    public let v2MulticastGroup: String
    /// Optional unicast target host (e.g. `"127.0.0.1"` for loopback tests or direct SA queries).
    /// When `nil`, requests are sent to the SLPv1 and SLPv2 multicast groups with `REQUEST_MCAST` set.
    public let unicastHost: String?
    /// Optional deterministic in-process packet bus for unit tests.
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

    /// Discover AFP-over-TCP servers by querying both `"service:afpovertcp"` (RFC 2609) and `"afp"`
    /// (Mac OS 8.5–9 Network Browser, Mac OS X 10.0–10.1 NSL, Netatalk 2.x) across SLPv2 and SLPv1.
    ///
    /// Non-TCP AppleTalk `:/at/` URLs are filtered out (`afpOnly: true`), and duplicate replies for
    /// the same `(host, port)` are coalesced preferring explicit `?NAME=` labels and SLPv2 over SLPv1.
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

    /// Discover services matching `serviceTypes` across the requested SLP versions, deduplicating by `(host, port)`.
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

        var (servers, named) = Self.servers(in: collectedReplies, scopes: scopes, afpOnly: afpOnly)
        if fetchMissingNames {
            await fetchNames(of: &servers, except: named, scopes: scopes, timeout: timeout)
        }

        return servers.values.sorted { a, b in
            let cmp = a.name.localizedCaseInsensitiveCompare(b.name)
            if cmp != .orderedSame { return cmp == .orderedAscending }
            return a.id < b.id
        }
    }

    /// Parse & deduplicate replies by normalized `(host, port)`, preferring entries that carry
    /// an explicit `?NAME=` display name and preferring SLPv2 over SLPv1 on ties.
    /// - Returns: The servers by that key, and the keys of those with an explicit name.
    private static func servers(
        in replies: [(packet: SLPPacket, responderHost: String, responderPort: UInt16)],
        scopes: [String],
        afpOnly: Bool
    ) -> (servers: [String: SLPDiscoveredServer], named: Set<String>) {
        var byKey: [String: SLPDiscoveredServer] = [:]
        var hasExplicitName = Set<String>()

        reading: for (reply, responderHost, _) in replies {
            guard case .srvRply(let srvRply) = reply.body, srvRply.errorCode == SLPErrorCode.ok.rawValue else {
                continue
            }
            for entry in srvRply.entries {
                guard byKey.count < Self.maxServers else { break reading }
                guard let parsed = SLPServiceURL.parse(entry.url) else { continue }
                if afpOnly && !parsed.isAFPOverTCP { continue }
                guard let host = parsed.host, !host.isEmpty else { continue }
                let port = parsed.port > 0 ? parsed.port : (afpOnly ? SLPConstants.defaultAFPPort : 0)
                // Deduplicate AFP-over-TCP endpoints by `(host, port)` so `service:afpovertcp://` and
                // legacy `afp://` replies for the same server coalesce cleanly. For non-AFP services
                // (e.g. `service:lpr://host:515/queue1` vs `/queue2`), preserve the resource path in
                // the identity key so distinct queues on the same host never collide.
                let key: String
                if parsed.isAFPOverTCP {
                    key = "\(host.lowercased()):\(port)"
                } else {
                    let normPath = parsed.path.map { "/\($0.lowercased())" } ?? ""
                    key = "\(SLPMatcher.canonicalServiceTypeKey(parsed.serviceType))|\(host.lowercased()):\(port)\(normPath)"
                }
                let explicitName = parsed.name?.trimmingCharacters(in: .whitespacesAndNewlines)
                let fallbackName = (!parsed.isAFPOverTCP ? parsed.path : nil) ?? host
                let displayName = (explicitName?.isEmpty == false) ? explicitName! : fallbackName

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
        return (byKey, hasExplicitName)
    }

    /// Asks the servers that are not in `named` for their `NAME` or `server-name` attribute, with a unicast
    /// `AttrRqst` (RFC 2608 §10.3 / RFC 2165 §12).
    private func fetchNames(
        of servers: inout [String: SLPDiscoveredServer],
        except named: Set<String>,
        scopes: [String],
        timeout: Duration
    ) async {
        // Ask several at once and for at most `timeout` in all; the others keep the name made from their address.
        var unnamed = servers.filter { !named.contains($0.key) && !$0.value.responderAddress.isEmpty }
            .sorted { $0.key < $1.key }[...]
        let deadline = ContinuousClock.now + timeout
        await withTaskGroup(of: (String, [SLPAttribute]?).self) { group in
            func askNext() {
                let remaining = deadline - .now
                guard remaining > .zero, let (key, server) = unnamed.popFirst() else { return }
                group.addTask {
                    (key, try? await self.queryAttributes(
                        urlOrServiceType: server.url,
                        from: server.responderAddress,
                        port: self.targetPort,
                        scopes: scopes,
                        version: server.slpVersion,
                        timeout: min(.seconds(1), remaining)
                    ))
                }
            }
            for _ in 0..<Self.maxConcurrentNameQueries { askNext() }
            for await (key, attributes) in group {
                askNext()
                guard let attributes else { continue }
                servers[key]?.attributes = attributes
                if let name = attributes.first(where: { ["name", "server-name"].contains($0.tag.lowercased()) })?.firstValue,
                   !name.isEmpty {
                    servers[key]?.name = name
                }
            }
        }
    }

    /// Send `SrvTypeRqst` (RFC 2165 §7, RFC 2608 §10.1) across `versions` and return all unique
    /// discovered service type strings.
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
            // RFC 2165 §7: empty scope in SLPv1 SrvTypeRqst returns all types for the requested NA.
            let reqScopes = Self.wireScopes(for: version, scopes: scopes)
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

    /// Send a unicast `AttrRqst` (RFC 2165 §12, RFC 2608 §10.3) to `host:port` and return its parsed attributes.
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

    // MARK: - Transport Execution (Per-Query Multicast Convergence over UDP & Bus)

    /// One question of a search, for one SLP version and service type.
    ///
    /// It keeps its XID (RFC 2165 §4.1, RFC 2608 §8) and its own list of previous responders when it is asked again
    /// (RFC 2608 §6.3).
    private struct ConvergenceQuery {
        let version: SLPVersion
        let serviceType: String
        let destHost: String
        let isMulticast: Bool
        let xid: UInt16
    }

    /// Normalize requested scope list for wire encoding according to SLP protocol version.
    ///
    /// - SLPv2 (RFC 2608 §6.4.1 / Mac OS 9.2.2 `SLPPlugin 1.1.5` `SetUpAndStartLookupThreads @ 0x1001d598`):
    ///   Requires explicit `"DEFAULT"` scope on `SrvRqst` / `SrvTypeRqst`.
    /// - SLPv1 (RFC 2165 §5, §7 / Mac OS 8.5–8.6 SLPv1):
    ///   Uses an empty scope string (`""`, producing `<srvtype>//<predicate>/`) for unscoped default queries;
    ///   the `"DEFAULT"` scope name was introduced in SLPv2 (RFC 2608 Appendix A).
    internal static func wireScopes(for version: SLPVersion, scopes: [String]) -> [String] {
        if version == .v1,
           scopes.count == 1,
           scopes[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == SLPConstants.defaultScope.lowercased() {
            return []
        }
        return scopes
    }

    private func makeConvergenceQueries(
        serviceTypes: [String],
        versions: [SLPVersion]
    ) -> [ConvergenceQuery] {
        var queries: [ConvergenceQuery] = []
        let isMcast = (unicastHost == nil)
        var nextXID = UInt16.random(in: 1...50000)
        for version in versions {
            let dest = unicastHost ?? (version == .v1 ? v1MulticastGroup : v2MulticastGroup)
            for st in serviceTypes {
                let xid = nextXID
                nextXID = nextXID == UInt16.max ? 1 : nextXID + 1
                queries.append(ConvergenceQuery(
                    version: version,
                    serviceType: st,
                    destHost: dest,
                    isMulticast: isMcast,
                    xid: xid
                ))
            }
        }
        return queries
    }

    /// Execute per-query multicast convergence retries over the deterministic in-memory `SLPPacketBus`.
    private func executeBusDiscovery(
        bus: SLPPacketBus,
        serviceTypes: [String],
        scopes: [String],
        versions: [SLPVersion],
        predicate: String,
        timeout: Duration,
        retries: Int
    ) async throws -> [(packet: SLPPacket, responderHost: String, responderPort: UInt16)] {
        let localPort = await bus.allocateEphemeralPort()
        let localEndpoint = SLPBusEndpoint(host: "127.0.0.1", port: localPort)
        let queries = makeConvergenceQueries(serviceTypes: serviceTypes, versions: versions)
        let state = ReplyCollector()
        for q in queries { state.expect(xid: q.xid) }

        // Subscribe synchronously via direct handler before transmitting the first request so
        // every handler-backed SA reply is recorded deterministically inside `await bus.send(...)`.
        let subID = await bus.subscribe(endpoint: localEndpoint) { dgram in
            if let pkt = try? SLPCodec.decode(dgram.data) {
                state.record(packet: pkt, host: dgram.source.host, port: dgram.source.port)
            }
        }

        let waitBetweenRetries = await bus.hasStreamSubscribers
        let totalNanos = max(10_000_000, timeout.totalNanoseconds)
        let perRetryNanos = totalNanos / Int64(retries)

        for attempt in 0..<retries {
            if Task.isCancelled { break }
            for q in queries {
                // RFC 2608 §6.3 / RFC 2165 §21.2: each (version, serviceType) query maintains its own
                // isolated PRList and reuses its stable XID across retransmissions so a reply for one
                // service type never suppresses retries for another service type on the same SA.
                let prList = attempt == 0 ? [] : state.responderHosts(forXID: q.xid)
                // RFC 2165 §5: SLPv1 unscoped default SrvRqst MUST send empty scope `[]` (`<type>//<pred>/`),
                // NOT `"DEFAULT"` (which was introduced in SLPv2 RFC 2608 / `SLPPlugin 1.1.5`).
                let reqScopes = Self.wireScopes(for: q.version, scopes: scopes)
                let pkt = SLPPacket(
                    version: q.version,
                    xid: q.xid,
                    isMulticast: q.isMulticast,
                    body: .srvRqst(SLPSrvRqst(
                        prList: prList,
                        serviceType: q.serviceType,
                        scopes: reqScopes,
                        predicate: predicate
                    ))
                )
                if let data = try? SLPCodec.encode(pkt) {
                    await bus.send(SLPBusDatagram(
                        data: data,
                        source: localEndpoint,
                        destination: SLPBusEndpoint(host: q.destHost, port: targetPort),
                        isMulticast: q.isMulticast
                    ))
                }
            }
            if waitBetweenRetries {
                try? await Task.sleep(for: .nanoseconds(perRetryNanos))
            }
        }

        await bus.unsubscribe(subID)
        return state.matchingReplies()
    }

    /// Execute per-query multicast convergence retries over a real ephemeral POSIX UDP socket.
    private func executeUDPDiscovery(
        serviceTypes: [String],
        scopes: [String],
        versions: [SLPVersion],
        predicate: String,
        timeout: Duration,
        retries: Int
    ) async throws -> [(packet: SLPPacket, responderHost: String, responderPort: UInt16)] {
        let sock = try openEphemeralUDPSocket()
        let queries = makeConvergenceQueries(serviceTypes: serviceTypes, versions: versions)
        let state = ReplyCollector()
        for q in queries { state.expect(xid: q.xid) }

        let readQueue = DispatchQueue(label: "com.codebutler.aftertalk.slp.ua.rx", qos: .utility)
        let source = DispatchSource.makeReadSource(fileDescriptor: sock, queue: readQueue)
        source.setEventHandler {
            Self.drainUDPReplySocket(sock, into: state)
        }
        // Close socket strictly in cancel handler to prevent FD-reuse races with libdispatch.
        source.setCancelHandler {
            _ = close(sock)
        }
        source.resume()
        defer { source.cancel() }

        let totalNanos = max(50_000_000, timeout.totalNanoseconds)
        let perRetryNanos = totalNanos / Int64(retries)
        // Include loopback (`lo0` / `127.0.0.1`) in multicast fan-out so same-host SAs receive
        // multicast queries even when non-loopback interfaces are firewalled (macOS ALF) or offline.
        let multicastIfaces = SLPNetworkInterfaceHelper.activeMulticastInterfaceAddresses(includeLoopback: true)
        let localHostIPs = Set(SLPNetworkInterfaceHelper.localIPv4Addresses() + ["127.0.0.1"])

        for attempt in 0..<retries {
            if Task.isCancelled { break }
            for q in queries {
                // RFC 2608 §6.3 / RFC 2165 §21.2: maintain dedicated PRList + stable XID per query.
                let prList = attempt == 0 ? [] : state.responderHosts(forXID: q.xid)
                // RFC 2165 §5: SLPv1 unscoped default SrvRqst MUST send empty scope `[]` (`<type>//<pred>/`),
                // NOT `"DEFAULT"` (which was introduced in SLPv2 RFC 2608 / `SLPPlugin 1.1.5`).
                let reqScopes = Self.wireScopes(for: q.version, scopes: scopes)
                let pkt = SLPPacket(
                    version: q.version,
                    xid: q.xid,
                    isMulticast: q.isMulticast,
                    body: .srvRqst(SLPSrvRqst(
                        prList: prList,
                        serviceType: q.serviceType,
                        scopes: reqScopes,
                        predicate: predicate
                    ))
                )
                if let data = try? SLPCodec.encode(pkt) {
                    sendUDP(data, on: sock, host: q.destHost, port: targetPort, isMulticast: q.isMulticast, multicastIfaces: multicastIfaces)
                }
            }

            if attempt == 0 && unicastHost == nil {
                // Give multicast loopback a short window first; if no local SA responded (for example,
                // macOS Application Firewall dropped multicast on `en0`/`lo0` or a local SA did not join
                // `lo0`), send a direct unicast fallback probe to `127.0.0.1:<targetPort>` so local
                // services are still discovered without disturbing LAN multicast convergence.
                let fallbackDelayNanos = min(perRetryNanos / 2, 250_000_000)
                try? await Task.sleep(for: .nanoseconds(fallbackDelayNanos))
                if !Task.isCancelled {
                    for q in queries {
                        let responders = state.responderHosts(forXID: q.xid)
                        let heardFromLocal = responders.contains { localHostIPs.contains($0) }
                        if !heardFromLocal {
                            let reqScopes = Self.wireScopes(for: q.version, scopes: scopes)
                            let unicastPkt = SLPPacket(
                                version: q.version,
                                xid: q.xid,
                                isMulticast: false,
                                body: .srvRqst(SLPSrvRqst(
                                    prList: responders,
                                    serviceType: q.serviceType,
                                    scopes: reqScopes,
                                    predicate: predicate
                                ))
                            )
                            if let data = try? SLPCodec.encode(unicastPkt) {
                                sendUDP(data, on: sock, host: "127.0.0.1", port: targetPort, isMulticast: false, multicastIfaces: [])
                            }
                        }
                    }
                }
                let remainingNanos = perRetryNanos - fallbackDelayNanos
                if remainingNanos > 0 {
                    try? await Task.sleep(for: .nanoseconds(remainingNanos))
                }
            } else {
                try? await Task.sleep(for: .nanoseconds(perRetryNanos))
            }
        }

        return state.matchingReplies()
    }

    /// Send a one-shot batch of SLP requests (`SrvTypeRqst` or unicast `AttrRqst`) and collect matching replies.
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
            let localPort = await bus.allocateEphemeralPort()
            let localEndpoint = SLPBusEndpoint(host: "127.0.0.1", port: localPort)
            let subID = await bus.subscribe(endpoint: localEndpoint) { dgram in
                if let pkt = try? SLPCodec.decode(dgram.data) {
                    state.record(packet: pkt, host: dgram.source.host, port: dgram.source.port)
                }
            }
            let waitForStream = await bus.hasStreamSubscribers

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
            if waitForStream {
                try await waitForReplies(state: state, timeout: timeout, stopOnFirst: stopOnFirstReply)
            }
            await bus.unsubscribe(subID)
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

        let multicastIfaces = SLPNetworkInterfaceHelper.activeMulticastInterfaceAddresses(includeLoopback: true)
        var multicastRequests: [SLPPacket] = []
        for (pkt, destHost, isMcast) in requests {
            if isMcast { multicastRequests.append(pkt) }
            if let data = try? SLPCodec.encode(pkt) {
                sendUDP(data, on: sock, host: destHost, port: port, isMulticast: isMcast, multicastIfaces: multicastIfaces)
            }
        }

        if !multicastRequests.isEmpty && unicastHost == nil && !stopOnFirstReply {
            // Same-host unicast `127.0.0.1:<port>` fallback for multicast `SrvTypeRqst` when
            // multicast loopback is blocked by macOS Application Firewall or unjoined on `lo0`.
            let totalNanos = max(50_000_000, timeout.totalNanoseconds)
            let fallbackDelayNanos = min(totalNanos / 3, 250_000_000)
            try? await Task.sleep(for: .nanoseconds(fallbackDelayNanos))
            if !Task.isCancelled {
                let localHostIPs = Set(SLPNetworkInterfaceHelper.localIPv4Addresses() + ["127.0.0.1"])
                for pkt in multicastRequests {
                    let responders = state.responderHosts(forXID: pkt.xid)
                    if !responders.contains(where: { localHostIPs.contains($0) }) {
                        let unicastPkt = SLPPacket(
                            version: pkt.version,
                            xid: pkt.xid,
                            languageTag: pkt.languageTag,
                            isMulticast: false,
                            charEncoding: pkt.charEncoding,
                            body: pkt.body
                        )
                        if let data = try? SLPCodec.encode(unicastPkt) {
                            sendUDP(data, on: sock, host: "127.0.0.1", port: port, isMulticast: false, multicastIfaces: [])
                        }
                    }
                }
            }
            let remainingNanos = totalNanos - fallbackDelayNanos
            if remainingNanos > 0 {
                try? await Task.sleep(for: .nanoseconds(remainingNanos))
            }
        } else {
            try await waitForReplies(state: state, timeout: timeout, stopOnFirst: stopOnFirstReply)
        }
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

    /// Open a non-blocking IPv4 UDP socket bound to an exclusively owned ephemeral local port
    /// (`port == 0`) with multicast loopback enabled (RFC 2165 §3.6, RFC 2608 §6.1).
    ///
    /// Leaves `SO_REUSEADDR` and `SO_REUSEPORT` disabled because this socket always binds
    /// ephemeral port `0`; on Linux (`net/ipv4/udp.c` `udp_lib_get_port()`), enabling either
    /// option before `bind(..., port: 0)` allows the kernel to assign the same ephemeral UDP
    /// port to concurrent sockets, causing reply packets to be stolen across parallel tasks.
    private func openEphemeralUDPSocket() throws -> Int32 {
        #if canImport(Darwin)
        let sockFD = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        #elseif canImport(Glibc)
        let sockFD = Glibc.socket(AF_INET, Int32(SOCK_DGRAM.rawValue), Int32(IPPROTO_UDP))
        #endif
        guard sockFD >= 0 else {
            throw SLPAgentError.socketFailed(operation: "socket", errno: errno)
        }

        // Do NOT set SO_REUSEADDR / SO_REUSEPORT on an ephemeral `port == 0` UDP socket:
        // Linux `udp_lib_get_port()` will otherwise assign duplicate ephemeral ports to
        // concurrent UDP sockets in parallel processes/tests, and SO_REUSEPORT can steal
        // unicast SrvRply/AttrRply datagrams across concurrent client sockets.

        // Multicast TTL=16 reaches local routed subnets; IP_MULTICAST_LOOP=1 lets local SA respond too.
        // Darwin `ip(4)` expects `u_char` (`UInt8`) for IP_MULTICAST_TTL / IP_MULTICAST_LOOP,
        // whereas Linux `ip(7)` expects `int` (`Int32`).
        #if canImport(Darwin)
        var ttl: UInt8 = 16
        _ = unsafe setsockopt(sockFD, Int32(IPPROTO_IP), IP_MULTICAST_TTL, &ttl, socklen_t(MemoryLayout<UInt8>.size))
        var loop: UInt8 = 1
        _ = unsafe setsockopt(sockFD, Int32(IPPROTO_IP), IP_MULTICAST_LOOP, &loop, socklen_t(MemoryLayout<UInt8>.size))
        #elseif canImport(Glibc)
        var ttl: Int32 = 16
        _ = unsafe setsockopt(sockFD, Int32(IPPROTO_IP), IP_MULTICAST_TTL, &ttl, socklen_t(MemoryLayout<Int32>.size))
        var loop: Int32 = 1
        _ = unsafe setsockopt(sockFD, Int32(IPPROTO_IP), IP_MULTICAST_LOOP, &loop, socklen_t(MemoryLayout<Int32>.size))
        #endif

        var bindAddr = sockaddr_in()
        #if canImport(Darwin)
        bindAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        bindAddr.sin_family = sa_family_t(AF_INET)
        bindAddr.sin_port = 0 // Kernel-assigned ephemeral source port (RFC 2165 §3.6, RFC 2608 §6.1)
        bindAddr.sin_addr = in_addr(s_addr: INADDR_ANY)

        let bindRes = unsafe withSockAddr(&bindAddr) { sa in
            unsafe bind(sockFD, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
        guard bindRes == 0 else {
            let err = errno
            _ = close(sockFD)
            throw SLPAgentError.socketFailed(operation: "bind(:0)", errno: err)
        }

        let flags = fcntl(sockFD, F_GETFL, 0)
        guard flags >= 0, fcntl(sockFD, F_SETFL, flags | O_NONBLOCK) == 0 else {
            let err = errno
            _ = close(sockFD)
            throw SLPAgentError.socketFailed(operation: "fcntl(O_NONBLOCK)", errno: err)
        }
        return sockFD
    }

    /// Transmit an encoded SLP datagram, fanning out across all active multicast interfaces when `isMulticast` is true.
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
        guard unsafe inet_pton(AF_INET, host, &dst.sin_addr) == 1 else {
            slpUALogger.debug("SLP UA skipping non-IPv4 destination '\(host)'")
            return
        }

        func transmit() {
            unsafe data.withUnsafeBytes { rawBuf in
                guard let base = rawBuf.baseAddress else { return }
                while true {
                    let sent = unsafe withSockAddr(&dst) { sa in
                        unsafe sendto(sockFD, base, data.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                    if sent >= 0 || errno != EINTR { break }
                }
            }
        }

        if isMulticast && !multicastIfaces.isEmpty {
            // Fan out multicast queries across every active IPv4 interface so multi-homed hosts
            // (e.g. Wi-Fi + Ethernet + VM bridge) discover servers on all attached LANs.
            for var ifAddr in multicastIfaces {
                _ = unsafe setsockopt(sockFD, Int32(IPPROTO_IP), IP_MULTICAST_IF, &ifAddr, socklen_t(MemoryLayout<in_addr>.size))
                transmit()
            }
        } else {
            transmit()
        }
    }

    /// Drain all pending unicast replies from the UA's ephemeral UDP socket and filter by expected XID.
    /// Allocates a full 65,535-byte UDP datagram buffer so oversized replies from third-party SAs/DAs
    /// are never silently truncated by `recvfrom`.
    private static func drainUDPReplySocket(_ sockFD: Int32, into collector: ReplyCollector) {
        var buf = [UInt8](repeating: 0, count: 65_535)
        while true {
            var peer = sockaddr_in()
            var peerLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n: Int = unsafe withMutableByteBuffer(&buf) { rawBuf in
                unsafe withMutableSockAddr(&peer) { sa in
                    unsafe recvfrom(sockFD, rawBuf.baseAddress, rawBuf.count, 0, sa, &peerLen)
                }
            }
            if n < 0 {
                if errno == EINTR { continue }
                break
            }
            if n == 0 { continue }
            let data = Data(buf[0..<n])
            if let pkt = try? SLPCodec.decode(data) {
                let host = SLPNetworkInterfaceHelper.formatIPv4(peer.sin_addr)
                let port = UInt16(bigEndian: peer.sin_port)
                collector.record(packet: pkt, host: host, port: port)
            }
        }
    }
}

/// The replies to the requests of one search, and for each request who has answered it (the `PRList`).
private final class ReplyCollector: Sendable {
    private struct State {
        var expectedXIDs = Set<UInt16>()
        var replies: [(packet: SLPPacket, responderHost: String, responderPort: UInt16)] = []
        var respondersByXID: [UInt16: Set<String>] = [:]
    }

    private let state = Locked(State())
    /// Far more than a local network has servers, while anyone on it can send replies without end.
    private static let maxReplies = 4_096

    func expect(xid: UInt16) {
        state.withLock { _ = $0.expectedXIDs.insert(xid) }
    }

    func record(packet: SLPPacket, host: String, port: UInt16) {
        state.withLock { state in
            // RFC 2165 §4.1 & RFC 2608 §8: correlate replies strictly by matching request XID.
            guard state.expectedXIDs.contains(packet.xid), state.replies.count < Self.maxReplies else { return }
            state.replies.append((packet, host, port))
            if !host.isEmpty {
                state.respondersByXID[packet.xid, default: []].insert(host)
            }
        }
    }

    func responderHosts(forXID xid: UInt16) -> [String] {
        state.withLock { Array($0.respondersByXID[xid] ?? []).sorted() }
    }

    func matchingReplies() -> [(packet: SLPPacket, responderHost: String, responderPort: UInt16)] {
        state.withLock { $0.replies }
    }
}

private extension Duration {
    var totalNanoseconds: Int64 {
        let (secs, attos) = components
        return secs * 1_000_000_000 + attos / 1_000_000_000
    }
}

#endif // !os(WASI)
